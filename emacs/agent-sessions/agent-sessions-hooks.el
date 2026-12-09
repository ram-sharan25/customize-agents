;;; agent-sessions-hooks.el --- Desktop notification and hook ingest for agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)
(require 'agent-sessions-terminals)
(require 'agent-sessions-store)
(require 'agent-sessions-shared)
(require 'agent-sessions-render)
(require 'agent-sessions-display)
(require 'agent-sessions-commands)
(require 'agent-sessions-restore)
(require 'agent-sessions-orchestration)
(require 'agent-sessions-worktrees)

(defcustom rsr/agent-sessions-hook-refresh-delay 0.05
  "Wall-clock seconds to coalesce hook-driven dashboard redraws.
Uses `run-at-time' rather than an idle timer so continuous output or
typing cannot starve redraws."
  :type 'number
  :group 'rsr/agent-sessions)

(defun rsr/agent-sessions--flush-hook-refresh ()
  "Run the deferred hook dashboard redraw."
  (setq rsr/agent-sessions--hook-refresh-timer nil)
  (rsr/agent-sessions--refresh-if-visible))

(defun rsr/agent-sessions--schedule-hook-refresh ()
  "Schedule one dashboard redraw after `rsr/agent-sessions-hook-refresh-delay'.
Events arriving while a redraw is already pending share it, so a burst
coalesces into one redraw and a steady stream redraws at most once per
delay after its first pending event."
  (unless (rsr/agent-sessions--hook-refresh-pending-p)
    (let ((delay (if (numberp rsr/agent-sessions-hook-refresh-delay)
                     (max 0 rsr/agent-sessions-hook-refresh-delay)
                   0.05)))
      (setq rsr/agent-sessions--hook-refresh-timer
            (run-at-time delay nil #'rsr/agent-sessions--flush-hook-refresh)))))

(defun rsr/agent-sessions--program-status-changed (id old new)
  "React to OSC 7501 record ID of the current terminal changing from OLD to NEW.
On `ghostel-program-status-functions', which ghostel runs with the terminal
current; OLD is nil for a new record and NEW for a removed one.  The status
source beside `rsr/agent-hook-notify': a change to the root record (\"\") can
change the row's status, so it alerts on the transition into attention
\(`rsr/agent-sessions--alert-on-attention'; a removed record hands the status
back to the hooks) and redraws; a child appearing or going changes the row's
subagent count, so it redraws too, but a child's own changes show nowhere.
ghostel runs this for a report that repeats the record unchanged as well;
that notes its job and nothing more.
Both sides of the change are read by `rsr/agent-sessions--source-status', the
rule the row is drawn by, so an alert follows what the row does.  Every
report the program sends also notes the job now in front as the one its
records describe (`rsr/agent-sessions--records-job'); a removal is ghostel's
\(an acknowledgement, a drop, a clear) and notes nothing.  The redraw is the coalesced one hook
events use.  Records a keel replay writes again are old news and alert
nothing, even when ghostel applies them from a timer after the replay ended
\(`rsr/agent-keel--replayed' rides with the effect).  A terminal the dashboard
does not track is left alone."
  (when rsr/agent-session-id
    (let* ((buf (current-buffer))
           (root (string-empty-p id))
           ;; The registry entry, nil before any hook: only its `:status' is read.
           (session (gethash rsr/agent-session-id rsr/agent-sessions))
           (before (and root (not (equal old new))
                        (plist-get (rsr/agent-sessions--source-status
                                    session buf
                                    (rsr/agent-sessions--records-before id old))
                                   :status))))
      (when new
        (setq-local rsr/agent-sessions--records-job
                    (rsr/agent-sessions--foreground-job buf)))
      ;; The program speaks for its turn from now on, after its record too:
      ;; an OSC 7501 report, which ghostel marks as seen before it runs this.
      ;; ConEmu OSC 9;4 progress also lands on the root record, but only says
      ;; how far a bar is; a bar that comes and goes speaks for no turn.
      (when (and root new (bound-and-true-p ghostel-status--osc7501-seen))
        (setq-local rsr/agent-session--turn-reported t))
      (unless (equal old new)
        (when (and root (not rsr/agent-keel--replayed))
          (rsr/agent-sessions--alert-on-attention
           buf before
           (plist-get (rsr/agent-sessions--source-status session buf) :status)))
        (when (or root (not (eq (null old) (null new))))
          (rsr/agent-sessions--schedule-hook-refresh))))))

(defun rsr/agent-sessions--records-before (id old)
  "The current terminal's records as they were before record ID was OLD's.
OLD nil means ID did not exist yet."
  (let ((others (seq-remove (lambda (entry) (equal (car entry) id))
                            (rsr/agent-sessions--program-records (current-buffer)))))
    (if old (cons (cons id old) others) others)))

(with-eval-after-load 'ghostel-status
  (add-hook 'ghostel-program-status-functions
            #'rsr/agent-sessions--program-status-changed))

;; A reload of this module alone must also replace any pending timer.
(rsr/agent-sessions--reload-hook-refresh)

(defun rsr/agent-session-focus-from-notification (name)
  "Raise Emacs and show the session terminal buffer called NAME.
The click action of a `terminal-notifier' notification, run via emacsclient."
  (let ((buf (get-buffer name)))
    (select-frame-set-input-focus (selected-frame))
    (if (buffer-live-p buf)
        (rsr/agent-sessions--show-terminal buf)
      (message "Session %s is gone." name))))

(defun rsr/agent-sessions--emacsclient ()
  "The emacsclient program to reach this Emacs with, or nil.
$EMACSCLIENT when set (the only one tried then), else `emacsclient' on
`exec-path', else the one installed with this Emacs, else the first in
/Applications/Emacs.app/Contents/MacOS/bin, /opt/homebrew/bin and
/usr/local/bin, as emacsclient.sh looks.  An Emacs started from the Dock
has only the system PATH, and Emacs.app keeps emacsclient inside the app.
Terminals get the answer as EMACSCLIENT, so their scripts use the same one."
  (let ((env (getenv "EMACSCLIENT")))
    (if (and env (not (string-empty-p env)))
        (if (string-search "/" env)
            (and (file-executable-p env) env)
          (executable-find env))
      (or (executable-find "emacsclient")
          (seq-find #'file-executable-p
                    (mapcar (lambda (dir) (expand-file-name "emacsclient" dir))
                            (list (expand-file-name "bin" invocation-directory)
                                  invocation-directory
                                  "/Applications/Emacs.app/Contents/MacOS/bin"
                                  "/opt/homebrew/bin" "/usr/local/bin")))))))

(defun rsr/agent-session--notify-click-command (buf)
  "Shell command that focuses BUF when its notification is clicked, or nil.
Needs emacsclient and a running server, which the click talks to."
  (let ((client (rsr/agent-sessions--emacsclient)))
    (when (and client (buffer-live-p buf)
               (fboundp 'server-running-p) (server-running-p))
      (format "%s -n -e %s"
              (shell-quote-argument client)
              (shell-quote-argument
               (format "(rsr/agent-session-focus-from-notification %S)"
                       (buffer-name buf)))))))

(defun rsr/agent-session--desktop-notify (title body &optional buf)
  "Show a desktop notification with TITLE and BODY.
On macOS, `terminal-notifier' is used when installed so that clicking the
notification jumps to session terminal BUF; otherwise `osascript', whose
notifications only open Script Editor when clicked.  D-Bus
`notifications-notify' where available, and the echo area otherwise.  Always
non-blocking."
  (let ((notifier (and (eq system-type 'darwin)
                       (file-executable-p rsr/agent-session-terminal-notifier)
                       rsr/agent-session-terminal-notifier))
        (click (and buf (rsr/agent-session--notify-click-command buf))))
    (cond
     (notifier
      ;; One group per buffer, so a newer notice replaces the stale one.
      (apply #'call-process notifier nil 0 nil
             "-title" title "-message" body
             "-group" (format "agent-session:%s" (if buf (buffer-name buf) title))
             (and click (list "-execute" click))))
     ((eq system-type 'darwin)
      (call-process "osascript" nil 0 nil
                    "-e" (format "display notification %S with title %S"
                                 body title)))
     ((fboundp 'notifications-notify)
      (notifications-notify :title title :body body))
     (t (message "%s: %s" title body)))))

(defun rsr/agent-session--notify-attention (buf agent-type info status)
  "Notify that BUF's AGENT-TYPE session needs attention.
INFO is the repo plist from `rsr/agent-session--repo-info'; STATUS is the new
\(attention-worthy) status.  The notification title is `<repo> - <worktree>';
the body names the agent type, state, and its terminal title (task summary)."
  (let* ((repo (plist-get info :repo))
         (wt (plist-get info :worktree))
         (where (cond ((and repo wt) (format "%s - %s" repo wt))
                      (wt wt)
                      (repo repo)
                      (t (buffer-name buf))))
         (title (or (buffer-local-value 'rsr/agent-session-title buf)
                    (buffer-name buf))))
    (rsr/agent-session--desktop-notify
     where
     (format "%s %s: %s"
             agent-type
             (if (eq status 'error) "error" "needs attention")
             title)
     buf)))

(defun rsr/agent-sessions--alert-on-attention (buf before after)
  "Alert that BUF's session needs attention, when its status went BEFORE -> AFTER.
Only the transition *into* an attention status alerts, so a session that stays
waiting isn't re-announced on every later event.  Both sources of a row's
status call this with the status the row takes from its source before and
after their change (`rsr/agent-sessions--source-status'): `rsr/agent-hook-notify'
and `rsr/agent-sessions--program-status-changed'.  Where a terminal has a
record, a hook event leaves that status as it was, so a turn both report
alerts once.  Gated by `rsr/agent-session-notify-on-attention' and the working
view (`rsr/agent-workspace--alerts-p')."
  (when (and rsr/agent-session-notify-on-attention
             (rsr/agent-sessions--attention-p after)
             (not (rsr/agent-sessions--attention-p before)))
    (let ((session (rsr/agent-sessions--session-for-id
                    (buffer-local-value 'rsr/agent-session-id buf))))
      (when (and session
                 (rsr/agent-workspace--alerts-p
                  (rsr/agent-workspace--session-key session)))
        (rsr/agent-session--notify-attention
         buf (plist-get session :agent-type)
         (rsr/agent-sessions--buffer-repo-info buf) after)))))

(defun rsr/agent-sessions--taken-over-p (existing agent-type buf)
  "Non-nil when a new AGENT-TYPE session has replaced EXISTING in terminal BUF.
Either the old agent reported `SessionEnd', or the program now running in BUF
is AGENT-TYPE while EXISTING recorded another type (an agent killed without
saying so).  A stray event from a daemon with a stale environment meets
neither, so it is still turned away.  An exited agent is gone from the
dashboard for good; its own resume menu brings it back."
  (and existing
       (or (equal (plist-get existing :last-event) "SessionEnd")
           (and (not (equal agent-type (plist-get existing :agent-type)))
                (equal agent-type
                       (rsr/agent-sessions--foreground-command buf))))))

(defun rsr/agent-sessions--payload-string (payload &rest keys)
  "The first non-empty string PAYLOAD holds under any of KEYS, else nil.
An empty string counts as absent: agy sends `\"cwd\": \"\"' for a session
with no workspace, and reading that as a path made it Emacs's own directory."
  (and payload
       (seq-some (lambda (key)
                   (let ((value (gethash key payload)))
                     (and (stringp value) (not (string-empty-p value)) value)))
                 keys)))

(defun rsr/agent-sessions--follow-agent-dir (buf canonical-cwd)
  "Non-nil when CANONICAL-CWD, a hook's `cwd', is where BUF's agent runs.
That is the directory BUF's terminal was opened in."
  (equal canonical-cwd
         (ignore-errors
           (rsr/agent-sessions--canonical-path
            (buffer-local-value 'default-directory buf)))))

(defun rsr/agent-sessions--hook-buffer (transport-id agent-type payload)
  "Resolve a hook PAYLOAD to its terminal buffer.
TRANSPORT-ID is the `EMACS_AGENT_SESSION_ID' inherited by the hook process.
Normally it names the terminal directly.  A shared agent daemon can retain an
older terminal's environment, however, so prefer an already-known agent
session id and reject a direct buffer that belongs to a different session.
As a final fallback, return the unique unresolved AGENT-TYPE terminal whose
directory matches PAYLOAD's `cwd'; return nil rather than guess if ambiguous."
  (let* ((agent-sid (or (and payload (gethash "session_id" payload))
                        (and payload (gethash "conversation_id" payload))
                        (and payload (gethash "conversationId" payload))
                        (and payload (gethash "thread_id" payload))))
         (cwd (rsr/agent-sessions--payload-string payload "cwd"))
         (canonical-cwd (and cwd (ignore-errors
                                   (rsr/agent-sessions--canonical-path cwd))))
         (direct (gethash transport-id rsr/agent-session-id->buffer))
         (known
          (and agent-sid
               (catch 'found
                 (maphash
                  (lambda (_id session)
                    (when (equal agent-sid
                                 (plist-get session :agent-session-id))
                      (let ((buf (plist-get session :buffer)))
                        (when (buffer-live-p buf)
                          (throw 'found buf)))))
                  rsr/agent-sessions)
                 nil))))
    (or known
        (and (buffer-live-p direct)
             (let ((existing (gethash transport-id rsr/agent-sessions)))
               (and (or (null agent-sid)
                        (null (plist-get existing :agent-session-id))
                        (equal agent-sid
                               (plist-get existing :agent-session-id))
                        (rsr/agent-sessions--taken-over-p
                         existing agent-type direct))
                    (or (null canonical-cwd)
                        (rsr/agent-sessions--follow-agent-dir
                         direct canonical-cwd))
                    direct)))
        (and canonical-cwd
             (let (candidates)
               (maphash
                (lambda (id buf)
                  (when (buffer-live-p buf)
                    (let ((existing (gethash id rsr/agent-sessions)))
                      (when (and
                             ;; A terminal already owned by another durable
                             ;; session cannot be this hook's origin.
                             (or (null (plist-get existing :agent-session-id))
                                 (equal agent-sid
                                        (plist-get existing :agent-session-id)))
                             (equal canonical-cwd
                                    (ignore-errors
                                      (rsr/agent-sessions--canonical-path
                                       (buffer-local-value 'default-directory
                                                           buf))))
                             (equal agent-type
                                    (or (plist-get existing :agent-type)
                                        (rsr/agent-sessions--foreground-command
                                         buf))))
                        (push buf candidates)))))
                rsr/agent-session-id->buffer)
               (and (= (length candidates) 1) (car candidates)))))))

(defun rsr/agent-hook-notify (session-id agent-type payload-file)
  "Entry point called via emacsclient from the Claude/Codex hook scripts.
SESSION-ID is the terminal id inherited by the hook process.  The payload's
agent session id and working directory can reroute a stale daemon environment
to the terminal that actually owns the event."
  (let* ((payload (unwind-protect
                      (ignore-errors
                        (json-parse-string (with-temp-buffer
                                              (insert-file-contents payload-file)
                                              (buffer-string))))
                    (ignore-errors (delete-file payload-file))))
         (buf (rsr/agent-sessions--hook-buffer session-id agent-type payload))
         ;; From here onward SESSION-ID must mean the actual terminal being
         ;; updated, not the possibly stale environment value the hook used.
         (session-id (or (and (buffer-live-p buf)
                              (buffer-local-value 'rsr/agent-session-id buf))
                         session-id))
         (event-name (or (and payload (gethash "hook_event_name" payload))
                         (and payload (gethash "type" payload))
                         "unknown"))
         (previous (gethash session-id rsr/agent-sessions))
         (existing (let ((old previous)
                         (sid (and payload
                                   (or (gethash "session_id" payload)
                                       (gethash "conversation_id" payload)
                                       (gethash "conversationId" payload)
                                       (gethash "thread_id" payload)))))
                     ;; A new agent in the same terminal starts fresh rather
                     ;; than inheriting the exited one's parent, prompt or id.
                     (unless (and old sid (plist-get old :agent-session-id)
                                  (not (equal sid (plist-get old :agent-session-id)))
                                  (buffer-live-p buf)
                                  (rsr/agent-sessions--taken-over-p
                                   old agent-type buf))
                       old)))
         ;; Whether a turn is in progress: opened by the prompt, closed by
         ;; anything that ends one.  Only the status table's own events move
         ;; it, so a straggler cannot reopen a turn that has ended.
         (turn-open (pcase event-name
                      ((or "UserPromptSubmit" "PreInvocation") t)
                      ((or "Stop" "StopFailure" "SessionEnd" "SessionStart"
                           "agent-turn-complete")
                       nil)
                      (_ (and existing (plist-get existing :turn-open)))))
         (status (or (rsr/agent-session--status-for agent-type event-name)
                     ;; A tool finishing mid-turn means the agent is working
                     ;; again: the permission or question that set
                     ;; needs-attention (and looking at it, `stopped') was
                     ;; answered.  Without this the row kept `○' for the rest
                     ;; of the turn.  Not PreToolUse: it races the
                     ;; PermissionRequest of the same tool and would clear the
                     ;; attention before the user saw it.
                     (and turn-open
                          (member event-name '("PostToolUse" "PostToolUseFailure"))
                          'running)
                     (and existing (plist-get existing :status))
                     'running))
         ;; The agent's *own* session id (a UUID), as opposed to our
         ;; per-buffer EMACS_AGENT_SESSION_ID. This is what `claude --resume'
         ;; / `codex resume' need. Not every event carries it, so fall back
         ;; to the previously captured value.
         (agent-session-id (or (and payload (gethash "session_id" payload))
                               (and payload (gethash "conversation_id" payload))
                               (and payload (gethash "conversationId" payload))
                               (and payload (gethash "thread_id" payload))
                               (and existing (plist-get existing :agent-session-id))))
         ;; Path to this session's transcript (Claude includes it on every
         ;; hook, notably SessionStart). Used to auto-detect fork parentage.
         (transcript-path (or (rsr/agent-sessions--payload-string
                               payload "transcript_path" "transcriptPath")
                              (and existing (plist-get existing :transcript-path))))
         ;; Claude leaves the submitted text rendered in its composer while a
         ;; turn starts and sometimes after it stops.  Remember the hook's
         ;; authoritative value so that retained text is not mistaken for a
         ;; new human draft.  Other events preserve the last submitted value.
         (submitted-prompt
          (or (and (equal event-name "UserPromptSubmit")
                   payload
                   (gethash "user_prompt" payload))
              (and existing (plist-get existing :submitted-prompt)))))
    (when (buffer-live-p buf)
      (let* ((source (rsr/agent-sessions--source-status existing buf))
             (before (plist-get source :status))
             (info (rsr/agent-sessions--buffer-repo-info buf))
             ;; Parentage, in priority order: what a previous event already
             ;; recorded; the marker a fresh `b'-branch left on the buffer; or,
             ;; the first time we see this session, an auto-detected fork parent
             ;; (a manual `claude … --fork-session' shares the parent's history).
             (branched-from (or (and existing (plist-get existing :branched-from))
                                (buffer-local-value 'rsr/agent-session--branched-from buf)
                                (and (not existing)
                                     (not (buffer-local-value
                                           'rsr/agent-session--parent-detached-p buf))
                                     (equal agent-type "claude")
                                     transcript-path
                                     (rsr/agent-sessions--detect-parent
                                      agent-session-id transcript-path session-id)))))
        (puthash session-id
                 (list :buffer buf
                       :agent-type agent-type
                       :agent-session-id agent-session-id
                       :transcript-path transcript-path
                       :submitted-prompt submitted-prompt
                       :status status
                       :turn-open turn-open
                       :last-event event-name
                       :repo (plist-get info :repo)
                       :repo-root (plist-get info :repo-root)
                       :worktree (plist-get info :worktree)
                       :worktree-name (plist-get info :worktree-name)
                       :branch (plist-get info :branch)
                       :worktree-path (plist-get info :worktree-path)
                       :branched-from branched-from)
                 rsr/agent-sessions)
        (when (and agent-session-id
                   (not (equal agent-session-id (plist-get existing :agent-session-id))))
          ;; A new agent in the terminal the old one left takes the old one's
          ;; place, with its things; its key was the old agent's id.
          (when (and previous (not existing))
            (rsr/agent-sessions--rekey-session
             (plist-get previous :agent-session-id) agent-session-id))
          (rsr/agent-sessions--adopt-agent-id (gethash session-id rsr/agent-sessions)))
        ;; A hook never reads point or a placement bound for another opening.
        ;; Reuse the terminal's stored placement, or file one started outside
        ;; our launchers by the background rule.
        (rsr/agent-workspace--register-terminal buf)
        ;; Keep the restore log in step.  `SessionEnd' is the agent telling us
        ;; it is going away while its terminal stays; every other event just
        ;; describes a session that is still running.  Note this deliberately
        ;; does not appear in `rsr/agent-session-status-alist': ending is not a
        ;; status a straggler event should be able to undo.
        (if (equal event-name "SessionEnd")
            (rsr/agent-sessions--log-end buf)
          (rsr/agent-sessions--log-update buf agent-type agent-session-id))
        ;; A keel terminal outlives this Emacs: what a crash would restore
        ;; must be what the last hook said, not the last sync.
        (when (rsr/agent-keel-pane-p buf)
          (ignore-errors (rsr/agent-keel--record buf)))
        ;; A new turn, a new agent, or a teammate gone idle between turns
        ;; (news of another agent, not a late hook of the reported turn):
        ;; what the program said of its last turn no longer decides the row.
        ;; Mid-turn, with the program's record holding, the program still
        ;; speaks for its turn, and settles it if it goes.
        (when (or (null existing)
                  (member event-name '("UserPromptSubmit" "PreInvocation"))
                  (and (equal event-name "TeammateIdle")
                       (not (plist-get source :program-status))))
          (with-current-buffer buf (setq-local rsr/agent-session--turn-reported nil)))
        ;; The row's status moves with this event only when the hooks are its
        ;; source; with a record that holds it is the record's either way.
        (rsr/agent-sessions--alert-on-attention
         buf before
         (plist-get (rsr/agent-sessions--source-status
                     (gethash session-id rsr/agent-sessions) buf)
                    :status))
        ;; This event is where a session's durable identity becomes known, so
        ;; it is also where mail stored for it under that identity — by a
        ;; previous Emacs, or before this terminal had an agent id — is picked
        ;; up.  Then deliver: Codex has a session-aware native queue, while an
        ;; agent without one may have been waiting for this event to make a
        ;; terminal paste safe.
        (rsr/agent-orchestration--hydrate session-id)
        (rsr/agent-orchestration-deliver
         session-id (equal event-name "UserPromptSubmit"))))
    (rsr/agent-sessions--schedule-hook-refresh))
  nil)

(defun rsr/agent-sessions--adopt-agent-id (session)
  "Move what SESSION's terminal key holds onto its agent session id key.
Called when a hook first reports the id, so a brief attached at spawn moves
with the session instead of waiting for the next share to collapse it: its
member row and attachments (`rsr/agent-sessions--rekey-session'), its note
and its workflow state."
  (let ((keys (rsr/agent-sessions--session-note-keys session))
        (member-keys (rsr/agent-sessions--member-keys session)))
    (when (cdr keys)
      (dolist (old (cdr member-keys))
        (rsr/agent-sessions--rekey-session old (car member-keys)))
      (rsr/agent-sessions--shared-paths-invalidate)
      (let ((note (cdr (rsr/agent-sessions--note-find keys)))
            (state (rsr/agent-sessions--session-state session)))
        (when note (rsr/agent-sessions--note-set keys note))
        (when state (rsr/agent-sessions--state-set keys state))))))

(provide 'agent-sessions-hooks)

;;; agent-sessions-hooks.el ends here
