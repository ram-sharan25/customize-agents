;;; agent-sessions-terminals.el --- Terminal introspection, advice, primitives and mail model for agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)

(declare-function rsr/agent-sessions--previewing-p "agent-sessions-picker")
(declare-function rsr/agent-sessions--set-visited "agent-sessions-shared")
(declare-function rsr/agent-sessions--shared-path-p "agent-sessions-shared")
(declare-function rsr/agent-workspace--register-terminal "agent-workspace")
(declare-function rsr/agent-workspace--member-ended "agent-workspace")
(declare-function rsr/agent-workspace--session-key "agent-workspace")
(defvar rsr/agent-workspace--replacing nil)

(defun rsr/agent-sessions--take-status-alerts (buf)
  "Make the dashboard the one that alerts on the program status in BUF.
ghostel alerts by itself when a record enters blocked, done or error
\(`ghostel-status-notify'); in a terminal the dashboard tracks that is a
second alert for the change the dashboard already alerts on, and one that
ignores the working view.  `ghostel-status-inhibit-notify', made local, turns
off just that alert: other terminals, and the OSC 9 and 777 notifications of
this one, are left as they are."
  (with-current-buffer buf
    (setq-local ghostel-status-inhibit-notify t)))

(defun rsr/agent-sessions--register-native-terminal (buf id)
  "Give the native backend's new BUF its terminal ID and membership."
  (puthash id buf rsr/agent-session-id->buffer)
  (rsr/agent-sessions--take-status-alerts buf)
  (with-current-buffer buf
    (setq-local rsr/agent-session-id id)
    (setq-local rsr/agent-session--created-at (current-time))
    (add-hook 'kill-buffer-hook #'rsr/agent-session--cleanup nil t))
  (rsr/agent-sessions--log-open buf)
  (when (fboundp 'rsr/agent-workspace--register-terminal)
    (rsr/agent-workspace--register-terminal buf t))
  (rsr/agent-sessions--refresh-if-visible))

(defun rsr/agent-session--cleanup ()
  ;; A keel pane detached on purpose keeps its log row open and its identity
  ;; for the next adoption.
  (when (and rsr/agent-session-id (not (bound-and-true-p rsr/agent-keel--detach-only)))
    (let* ((session (or (gethash rsr/agent-session-id rsr/agent-sessions)
                        (list :buffer (current-buffer))))
           (key (and (not rsr/agent-workspace--replacing)
                     (not (rsr/agent-keel-pane-p))
                     (fboundp 'rsr/agent-workspace--member-ended)
                     (rsr/agent-workspace--session-key session)))
           (title (or (rsr/agent-sessions--session-title session) (buffer-name))))
      (when (eq rsr/agent-sessions--last-focused-buffer (current-buffer))
        (setq rsr/agent-sessions--last-focused-buffer nil))
      (rsr/agent-sessions--log-close-buffer)
      (remhash rsr/agent-session-id rsr/agent-session-id->buffer)
      (when rsr/agent-session--previous-id
        (remhash rsr/agent-session--previous-id rsr/agent-session-id->buffer))
      (remhash rsr/agent-session-id rsr/agent-sessions)
      (remhash rsr/agent-session-id rsr/agent-orchestration--mail)
      ;; The buffer is dying anyway: a failure here must not abort its kill.
      (when key
        (condition-case err (rsr/agent-workspace--member-ended key title)
          (error (message "agent-sessions: could not end %s: %s" key
                          (error-message-string err)))))
      (rsr/agent-sessions--refresh-if-visible))))

(defun rsr/agent-sessions--vterm-advice (orig-fun pop-to-buf-fun &optional arg)
  (let* ((id (format "%d-%d" (emacs-pid) (cl-incf rsr/agent-session-counter)))
         (vterm-environment (append (rsr/agent-sessions--terminal-environment id)
                                    vterm-environment))
         (buf (funcall orig-fun pop-to-buf-fun arg)))
    (when (buffer-live-p buf) (rsr/agent-sessions--register-native-terminal buf id))
    buf))

(defun rsr/agent-sessions--capture-title (title)
  (setq-local rsr/agent-session-title title))

(defun rsr/agent-sessions--eat-advice (orig-fun program arg display-fn)
  "Give eat sessions the same id injection/registration as vterm.
Injects EMACS_AGENT_SESSION_ID and the agent command directory via
`process-environment' (which `eat-exec' inherits when it spawns the shell) and
registers the resulting buffer."
  (let* ((id (format "%d-%d" (emacs-pid) (cl-incf rsr/agent-session-counter)))
         (process-environment
          (append (rsr/agent-sessions--terminal-environment id)
                  process-environment))
         (buf (funcall orig-fun program arg display-fn)))
    (when (buffer-live-p buf) (rsr/agent-sessions--register-native-terminal buf id))
    buf))

;; eat's default title handler is `ignore', so instead capture the title by
;; advising the emulator's title setter, which runs with the eat buffer
;; current (same idea as the `vterm--set-title' advice above).
(defun rsr/agent-sessions--eat-capture-title (title &rest _)
  (setq-local rsr/agent-session-title title))

(defun rsr/agent-sessions--ghostel-advice (orig-fun &rest args)
  "Give ghostel sessions the same id injection/registration as vterm.
Wraps `ghostel-create', the one constructor behind `ghostel', `ghostel-new' and
`ghostel-project'.  `ghostel-environment' is prepended to the child's
environment at spawn, so binding it here reaches the shell the same way
`vterm-environment' does."
  (let* ((id (format "%d-%d" (emacs-pid) (cl-incf rsr/agent-session-counter)))
         (ghostel-environment (append (rsr/agent-sessions--terminal-environment id)
                                      ghostel-environment))
         (buf (apply orig-fun args)))
    (when (buffer-live-p buf) (rsr/agent-sessions--register-native-terminal buf id))
    buf))

(defun rsr/agent-session--clear-attention-on-focus ()
  "Downgrade needs-attention to `stopped' for the session in the selected window.
A needs-attention session has stopped and is waiting for the user; once the
user looks at it the highlight should clear, but the agent is still idle, so
the status becomes `stopped' rather than `running' (which would wrongly imply
it is thinking/outputting).

Deliberately does not rely on `current-buffer' here: vterm's process filter
briefly makes its buffer current while inserting output even when it isn't
the buffer the user is actually looking at, which would clear the flag
spuriously.  Also skips while a picker preview is on screen."
  (unless (and (fboundp 'rsr/agent-sessions--previewing-p)
               (rsr/agent-sessions--previewing-p))
    (rsr/agent-session--clear-attention (window-buffer (selected-window)))))

(defun rsr/agent-session--clear-attention (buf)
  "Record that the user is looking at BUF, clearing what that settles.
See `rsr/agent-session--clear-attention-on-focus'."
  (let* ((id (and (buffer-live-p buf) (buffer-local-value 'rsr/agent-session-id buf)))
         (changed nil))
    (unless (eq buf rsr/agent-sessions--last-focused-buffer)
      (setq rsr/agent-sessions--last-focused-buffer buf)
      (when id
        (with-current-buffer buf
          (setq-local rsr/agent-session--viewed-at (current-time)))))
    (when id
      (let ((session (gethash id rsr/agent-sessions)))
        ;; A user-set unread mark clears the same way, and for the same reason:
        ;; the user has now looked at the session.
        (when (buffer-local-value 'rsr/agent-session--marked-unread buf)
          (with-current-buffer buf (setq-local rsr/agent-session--marked-unread nil))
          (setq changed t))
        (when (and session (eq (plist-get session :status) 'needs-attention))
          (puthash id (plist-put session :status 'stopped) rsr/agent-sessions)
          (setq changed t))))
    ;; A shared file stops nagging once it has been read, however it was
    ;; opened — `RET' in the dashboard is the common way, but a file the agent
    ;; also mentioned by path and you jumped to yourself has still been read.
    ;; Gated on the database being open, which it is whenever a terminal has
    ;; ever been created, so an Emacs with no sessions pays nothing for this
    ;; on a hook that runs at every buffer switch.
    (when (and (buffer-live-p buf) (sqlitep rsr/agent-sessions--db))
      (let ((truename (buffer-local-value 'buffer-file-truename buf)))
        (when (and truename
                   (rsr/agent-sessions--shared-path-p truename)
                   (rsr/agent-sessions--set-visited
                    (lambda (f) (equal (file-truename (plist-get f :path))
                                       truename))
                    t))
          (setq changed t))))
    (when changed
      (rsr/agent-sessions--refresh-if-visible))))

(defun rsr/agent-sessions--buffer-terminal-type (buf)
  "Return a symbol naming BUF's terminal backend (`vterm', `eat', `ghostel', or `term')."
  (if (rsr/agent-keel-pane-p buf)
      'keel
    (pcase (buffer-local-value 'major-mode buf)
      ('vterm-mode 'vterm)
      ('eat-mode 'eat)
      ('ghostel-mode 'ghostel)
      (_ 'term))))

(defun rsr/agent-sessions--foreground-groups (buf)
  "Return (TPGID . PGRP) for BUF's terminal, or nil when the platform can't say.
TPGID is the pty's foreground process group, PGRP the shell's own.  ghostel
owns its pty natively, so `get-buffer-process' is only an event pipe there and
the pair comes from ghostel's own probe instead."
  (with-current-buffer buf
    (if (and (derived-mode-p 'ghostel-mode)
             (not (integerp (bound-and-true-p rsr/agent-keel--pid))))
        (let ((fg (ignore-errors (ghostel-foreground-pid))))
          (and (integerp fg) (cons fg (ghostel--shell-pgid fg))))
      (let* ((pid (cond ((integerp (bound-and-true-p rsr/agent-keel--pid))
                         rsr/agent-keel--pid)
                        (t (let ((proc (get-buffer-process buf)))
                             (and proc (process-live-p proc) (process-id proc))))))
             (attrs (and pid (ignore-errors (process-attributes pid)))))
        (and (assq 'tpgid attrs)
             (cons (cdr (assq 'tpgid attrs)) (cdr (assq 'pgrp attrs))))))))

(defun rsr/agent-sessions--foreground-command (buf)
  "Name of the command running in the foreground of BUF's terminal, or nil.
Nil means BUF's own shell is in the foreground — nothing is running — so the
caller should fall back to naming the terminal backend.

Reads the pty's foreground process *group* (`tpgid') straight out of Emacs's
native process table: two `process-attributes' calls, no subprocess and no
walk of the process list.  When a command is in the foreground the kernel
points `tpgid' at that job's leader; when it exits, `tpgid' returns to the
shell's own `pgrp', so a row tracks start and finish with no bookkeeping and
nothing to keep in sync.

The name comes from `args', not `comm': Claude's executable lives in a
version-numbered directory, so its `comm' reads \"2.1.231\".  Platforms whose
`process-attributes' omits `tpgid' just get nil, and rows read as before.

The foreground group is re-read on every call, and only the *name* is cached,
reused while that group is unchanged.  That test is exact rather than a
heuristic — the same foreground group is the same job, so its name cannot have
changed — which is why there is no time-based reuse here.  A timed cache was
tried and removed: reading the group for 12 terminals costs ~3.6ms against a
~22ms refresh, and skipping that check bought back only those 3.6ms in
exchange for a label that could be up to a third of a second out of date.  For
a display whose whole purpose is showing what is running now, that is the
wrong side of the trade; `g' already costs ~1.4s, so this is not the expensive
thing on the path.  What the cache does save is real: reading a *command line*
is the costly half, and a job that sits there never pays it twice."
  (with-current-buffer buf
    (let* ((groups (rsr/agent-sessions--foreground-groups buf))
           (tpgid (car groups))
           (pgrp (cdr groups))
           ;; Non-nil only when some job other than the shell holds the
           ;; terminal, i.e. a command is actually running.
           (fg (and (integerp tpgid) (> tpgid 0) (not (eql tpgid pgrp)) tpgid))
           (cache rsr/agent-sessions--foreground-cache))
      (cond
       ((null fg)
        (setq-local rsr/agent-sessions--foreground-cache nil)
        nil)
       ((and cache (eql fg (car cache)))
        (cdr cache))
       (t
        (let* ((args (cdr (assq 'args (ignore-errors (process-attributes fg)))))
               (name (and (stringp args) (not (string-empty-p args))
                          (file-name-nondirectory
                           (car (split-string args nil t))))))
          (setq-local rsr/agent-sessions--foreground-cache (cons fg name))
          name))))))

(defun rsr/agent-sessions--terminal-session (buf)
  "Synthesize a session plist for a plain terminal BUF with no agent session.
These fill in for vterm/eat buffers that have not (yet) fired an agent hook,
so idle terminals still appear in the dashboard tree."
  (let ((info (rsr/agent-sessions--buffer-repo-info buf)))
    (list :buffer buf
          :synthetic-terminal t
          :agent-session-id
          (buffer-local-value 'rsr/agent-session--resuming-session-id buf)
          ;; Whatever is running right now, agent or not; the backend name only
          ;; when the terminal is sitting at its shell prompt.
          :agent-type (or (rsr/agent-sessions--foreground-command buf)
                          (rsr/agent-sessions--buffer-terminal-type buf))
          :status 'idle
          :last-event nil
          ;; What the buffer already knows about its parentage, so a terminal
          ;; that was just branched or spawned nests under the session that
          ;; created it straight away rather than only once its first hook
          ;; event promotes the marker into a registry entry.
          :branched-from (buffer-local-value 'rsr/agent-session--branched-from buf)
          :repo (plist-get info :repo)
          :repo-root (plist-get info :repo-root)
          :worktree (plist-get info :worktree)
          :worktree-name (plist-get info :worktree-name)
          :branch (plist-get info :branch)
          :worktree-path (plist-get info :worktree-path))))

(defun rsr/agent-sessions--session-for-id (id)
  "Return the session plist for ID.
Prefers a real agent session (`rsr/agent-sessions'); falls back to a
synthesized terminal session for a plain terminal buffer that has no
agent hook yet, or nil if no live buffer is registered for ID.  A keel
pane whose terminal went with the owner is no session."
  (let ((session (or (gethash id rsr/agent-sessions)
                     (let ((buf (gethash id rsr/agent-session-id->buffer)))
                       (and (buffer-live-p buf)
                            (rsr/agent-sessions--terminal-session buf))))))
    (unless (rsr/agent-keel-gone-pane-p (plist-get session :buffer))
      session)))

(defun rsr/agent-sessions--session-for-share (terminal-id agent-session-id)
  "Resolve a share command's TERMINAL-ID and AGENT-SESSION-ID.
Prefer a supplied durable agent identity.  If it is unknown, return nil rather
than fall back to TERMINAL-ID: a stale daemon environment can name a different
live terminal, and attaching work to that session would be worse than failing."
  (if (and agent-session-id (not (string-empty-p agent-session-id)))
      (rsr/agent-sessions--session-for-agent-id agent-session-id)
    (rsr/agent-sessions--session-for-id terminal-id)))

(defun rsr/agent-sessions--session-title (session)
  "The title for SESSION's buffer: the user override if any, else the OSC title."
  (let ((buf (plist-get session :buffer)))
    (and (buffer-live-p buf)
         (or (buffer-local-value 'rsr/agent-session-title-override buf)
             (buffer-local-value 'rsr/agent-session-title buf)))))

(defun rsr/agent-sessions--session-short-label (session)
  "A concise human label for SESSION: its terminal title, else worktree, else id."
  (or (rsr/agent-sessions--session-title session)
      (plist-get session :worktree)
      (plist-get session :agent-session-id)
      "?"))

(defun rsr/agent-sessions--session-label (session)
  "A disambiguating label for SESSION: `<worktree> [<agent>] <title>'.
Used when prompting the user to pick a session."
  (format "%s [%s] %s"
          (or (plist-get session :worktree) "?")
          (plist-get session :agent-type)
          (or (rsr/agent-sessions--session-title session)
              (plist-get session :agent-session-id)
              "")))

(defun rsr/agent-sessions--transcript-uuids (path)
  "Return (ROOT-UUID . SET) of message uuids in the JSONL transcript at PATH.
ROOT-UUID is the first message uuid (the conversation root, shared by every
fork of a lineage); SET is a hash-set of all message uuids.  Cached by mtime.
Returns nil when PATH is unreadable or has no message uuids."
  (when (and path (file-readable-p path))
    (let* ((mtime (file-attribute-modification-time (file-attributes path)))
           (cached (gethash path rsr/agent-sessions--uuid-cache)))
      (if (and cached (equal (car cached) mtime))
          (cdr cached)
        (let ((set (make-hash-table :test 'equal))
              (root nil))
          (with-temp-buffer
            (insert-file-contents path)
            (goto-char (point-min))
            (while (re-search-forward
                    "\"uuid\"[[:space:]]*:[[:space:]]*\"\\([0-9a-fA-F-]+\\)\"" nil t)
              (let ((u (match-string 1)))
                (unless root (setq root u))
                (puthash u t set))))
          (if (zerop (hash-table-count set))
              (progn (puthash path (cons mtime nil) rsr/agent-sessions--uuid-cache) nil)
            (cdr (puthash path (cons mtime (cons root set))
                          rsr/agent-sessions--uuid-cache))))))))

(defun rsr/agent-sessions--detect-parent (child-sid child-transcript self-id)
  "Return (PARENT-SID . LABEL) if CHILD-TRANSCRIPT looks like a fork, else nil.
CHILD-SID is the child's own agent session id and SELF-ID its EMACS session id
\(both used to avoid matching the child against itself).  A fork copies its
parent's messages verbatim, so among tracked Claude sessions sharing the
child's root uuid, the parent is the one whose uuids are (almost) fully
contained in the child's; the largest such match is the immediate parent."
  (when rsr/agent-session-auto-detect-branches
    (let ((child (rsr/agent-sessions--transcript-uuids child-transcript)))
      (when (and child (cdr child) (> (hash-table-count (cdr child)) 1))
        (let ((child-root (car child))
              (child-set (cdr child))
              (best nil) (best-overlap 0))
          (maphash
           (lambda (id session)
             (let ((p-path (plist-get session :transcript-path))
                   (p-sid (plist-get session :agent-session-id)))
               (when (and p-path
                          (equal (plist-get session :agent-type) "claude")
                          (not (equal id self-id))
                          (not (and child-sid p-sid (equal p-sid child-sid)))
                          (not (equal p-path child-transcript)))
                 (let ((p (rsr/agent-sessions--transcript-uuids p-path)))
                   (when (and p (cdr p) (equal (car p) child-root))
                     (let ((p-set (cdr p)) (p-size 0) (overlap 0))
                       (maphash (lambda (u _)
                                  (cl-incf p-size)
                                  (when (gethash u child-set) (cl-incf overlap)))
                                p-set)
                       ;; Parent must be (nearly) wholly contained in the child
                       ;; and smaller than it; pick the most-contained match.
                       (when (and (> p-size 0)
                                  (>= overlap 2)
                                  (< p-size (hash-table-count child-set))
                                  (>= (/ (float overlap) p-size) 0.85)
                                  (> overlap best-overlap))
                         (setq best session best-overlap overlap))))))))
           rsr/agent-sessions)
          (when best
            (cons (plist-get best :agent-session-id)
                  (rsr/agent-sessions--session-short-label best))))))))

(defun rsr/agent-sessions--foreground-job (buf)
  "Who holds BUF's terminal: a job's process group, `shell', or nil.
Read once, from the pair `rsr/agent-sessions--foreground-groups' gives: a
positive group that is not the shell's is a job; the shell's own group is
`shell'; nil when the platform cannot say (no `tpgid', a group that is not
positive).  The job's name decides nothing: a group whose command line cannot
be read, or whose leader has exited, still holds the terminal.  A program
`exec'd in place of the shell keeps the shell's group and reads as `shell';
the terminals here start a shell and run programs as its jobs."
  (when (buffer-live-p buf)
    (pcase (rsr/agent-sessions--foreground-groups buf)
      (`(,tpgid . ,pgrp)
       (and (integerp tpgid) (> tpgid 0) (integerp pgrp) (> pgrp 0)
            (if (eql tpgid pgrp) 'shell tpgid))))))

(defun rsr/agent-sessions--shell-in-front-p (buf)
  "Non-nil when BUF's terminal names its foreground group and it is the shell's.
No program holds the terminal then, so none can be mid-turn.  Where the
platform cannot name the group, nil: that is `unknown', not `shell in front'."
  (eq (rsr/agent-sessions--foreground-job buf) 'shell))

(defun rsr/agent-sessions--reconcile-status (status buf)
  "STATUS, with `running' demoted to `stopped' when the shell is in front of BUF.
Status only becomes `running' from a hook event, and only a later event moves
it off — so an agent killed mid-turn (no `session_shutdown' / `SessionEnd'
fires) freezes there forever.  Demote only when the platform can name a
foreground group and it is empty: the shell then owns the terminal, so no turn
can be in progress.  An idle pi still holds the foreground with its TUI, which
is why the SessionStart mapping in `rsr/agent-session-status-alist' — not this
— covers the idle-at-prompt case."
  (if (and (eq status 'running)
           (rsr/agent-sessions--shell-in-front-p buf))
      'stopped
    status))

(defun rsr/agent-sessions--program-records (buf)
  "The OSC 7501 records BUF's terminal holds, as ghostel keeps them, or nil.
The one reader of ghostel's buffer-local `ghostel-program-status', an alist of
\(ID . RECORD), most recently updated first: \"\" is the program itself, any
other id a child (Claude sends one per running subagent).  A variable read, no
process or query, so the render path may call it.  Which of them still say
anything is `rsr/agent-sessions--holding-records'."
  (and (buffer-live-p buf)
       (buffer-local-boundp 'ghostel-program-status buf)
       (buffer-local-value 'ghostel-program-status buf)))

(defun rsr/agent-sessions--record-lasting-p (entry)
  "Non-nil when the (ID . RECORD) ENTRY waits to be seen: `done' or `error'."
  (memq (plist-get (cdr entry) :state) '(done error)))

(defun rsr/agent-sessions--holding-records (records buf)
  "The RECORDS of BUF's terminal that still say something.
`done' and `error' wait to be seen, and ghostel drops them on input.  Every
other state (`working', `blocked', `idle') describes the job that sent it, so
it holds only while that job holds the terminal: the one in front when the
program last reported (`rsr/agent-sessions--records-job').  ghostel drops
`working' and `blocked' itself at the program's exit or the next prompt, but a
keel pane sees neither (its process is the owner's connection, and its shell
sends no prompt marks), so without this a killed agent's report would live on
under the shell or the next job.  A report that arrived with the shell in front
had no job left to describe (output read after its program exited) and never
holds.  A sender never noted (reports from before a reload, or from before
the terminal was tracked) holds until the shell is in front: then no job is
left that it could describe.  Where the platform cannot say who is in front,
every record holds.  Reads the kernel only when a record that can lapse is
there."
  (let ((job (buffer-local-value 'rsr/agent-sessions--records-job buf)))
    (if (or (seq-every-p #'rsr/agent-sessions--record-lasting-p records)
            (and (not (eq job 'shell))
                 (let ((now (rsr/agent-sessions--foreground-job buf)))
                   (if job
                       (or (null now) (eql now job))
                     (not (eq now 'shell))))))
        records
      (seq-filter #'rsr/agent-sessions--record-lasting-p records))))

(cl-defun rsr/agent-sessions--source-status
    (session buf &optional (records (rsr/agent-sessions--program-records buf)))
  "What SESSION's row in BUF takes from its source: (:status :program-status :subagents).
The one decision of a row's status, made the same way for the row drawn
\(`rsr/agent-sessions--row-session') and for both sides of every change an
alert compares (`rsr/agent-hook-notify', `rsr/agent-sessions--program-status-changed').
A row has one source.  When its terminal has a root OSC 7501 record that still
holds (`rsr/agent-sessions--holding-records'), the record is the status
\(`rsr/agent-session-program-status-alist') and is `:program-status', for the
row to draw its detail.  Without one, a turn the program has reported on
\(`rsr/agent-session--turn-reported') is settled, `stopped': it was over and
seen, or the program went away in it, and the hooks of that turn, however
late, no longer say anything.  Otherwise the hooks' status, demoted by
`rsr/agent-sessions--reconcile-status'.  `:subagents' counts the child
records that hold.  RECORDS are the terminal's raw records, the current ones unless
the record hook passes those from before its change."
  (let* ((holding (rsr/agent-sessions--holding-records records buf))
         (record (cdr (assoc "" holding))))
    (list :status (cond
                   (record (rsr/agent-session--status-of-record record))
                   ((buffer-local-value 'rsr/agent-session--turn-reported buf)
                    'stopped)
                   (t (rsr/agent-sessions--reconcile-status
                       (plist-get session :status) buf)))
          :program-status record
          :subagents (cl-count-if-not (lambda (entry) (string-empty-p (car entry)))
                                      holding))))

(defun rsr/agent-sessions--row-session (session buf)
  "SESSION as the row of BUF's terminal shows it: a copy with its `:status'.
Every reader of a row's status gets it from here, through
`rsr/agent-sessions--live-entries': the status from its source
\(`rsr/agent-sessions--source-status'), with the `u' mark on top.  The mark
is the user's, not a source: it forces `needs-attention', unless the status
already claims attention (`error' outranks it), drops the record, which no
longer says what the row shows, and never alerts.  All of it is display-time
only: the registry entry is never changed, or the mark and the demotion would
leak into the status a later hook event inherits."
  (let* ((source (rsr/agent-sessions--source-status session buf))
         (marked (and (buffer-live-p buf)
                      (buffer-local-value 'rsr/agent-session--marked-unread buf)
                      (not (rsr/agent-sessions--attention-p
                            (plist-get source :status)))))
         (row (copy-sequence session)))
    (setq row (plist-put row :status (if marked
                                         'needs-attention
                                       (plist-get source :status))))
    (setq row (plist-put row :program-status
                         (unless marked (plist-get source :program-status))))
    (plist-put row :subagents (plist-get source :subagents))))

(defun rsr/agent-sessions--live-entries ()
  "Return (:id ID :session PLIST :title TITLE) for each live terminal buffer.
Includes both real agent sessions (those a hook event has fired for) and
plain vterm/eat buffers with no agent session yet, so idle terminals still
show up in the dashboard.  Opportunistically drops registry entries whose
buffer has been killed, since `kill-buffer-hook' cleanup can be missed (e.g.
buffer killed without running local hooks)."
  (let (entries)
    ;; Real agent sessions: a hook event has fired for these.
    (maphash
     (lambda (id session)
       (let ((buf (plist-get session :buffer)))
         (cond
          ;; Its terminal went with the owner: a lost row, not a live one.
          ((rsr/agent-keel-gone-pane-p buf))
          ((buffer-live-p buf)
           (push (list :id id
                       :session (rsr/agent-sessions--row-session session buf)
                       :title (or (buffer-local-value 'rsr/agent-session-title-override buf)
                                  (buffer-local-value 'rsr/agent-session-title buf)))
                 entries))
          (t
           (remhash id rsr/agent-sessions)
           (remhash id rsr/agent-session-id->buffer)))))
     rsr/agent-sessions)
    ;; Plain terminal buffers with no agent session yet.  An adopted keel
    ;; pane is also filed under its previous Emacs's id, an alias for hooks
    ;; and `emacs-share' only; listing it would show the buffer twice.
    (maphash
     (lambda (id buf)
       (cond ((rsr/agent-keel-gone-pane-p buf))
             ((not (buffer-live-p buf))
              (remhash id rsr/agent-session-id->buffer))
             ((not (equal id (buffer-local-value 'rsr/agent-session-id buf))))
             ((not (gethash id rsr/agent-sessions))
              (push (list :id id
                          :session (rsr/agent-sessions--row-session
                                    (rsr/agent-sessions--terminal-session buf) buf)
                          :title (or (buffer-local-value 'rsr/agent-session-title-override buf)
                                    (buffer-local-value 'rsr/agent-session-title buf)))
                    entries))))
     rsr/agent-session-id->buffer)
    ;; The terminals lost with the owner: not-running rows, from memory.
    (append (nreverse entries) (rsr/agent-keel-lost-entries))))

(defun rsr/agent-orchestration--messages (id)
  (gethash id rsr/agent-orchestration--mail))

(defun rsr/agent-orchestration--pending (id &optional types)
  "Unread messages for ID, optionally filtered to TYPES (a list of strings)."
  (seq-filter (lambda (m)
                (and (not (plist-get m :read))
                     (or (null types) (member (plist-get m :type) types))))
              (rsr/agent-orchestration--messages id)))

(defun rsr/agent-orchestration--pending-count (id)
  (length (rsr/agent-orchestration--pending id)))

(defun rsr/agent-orchestration--consume (messages)
  "Mark MESSAGES read, in memory and in the database.
Each plist carries `:read' from birth so this mutates the stored plist rather
than a copy.  The database write is what stops a message being delivered twice
across a restart; a failure to record it is reported rather than raised, since
an agent reading its inbox must not fail because the database is busy."
  (let ((now (rsr/agent-sessions--now)))
    (dolist (m messages)
      (plist-put m :read t)
      (condition-case err
          (sqlite-execute (rsr/agent-sessions--db)
                          "UPDATE mail SET read_at = ? WHERE id = ?"
                          (list now (plist-get m :id)))
        (error (message "agent-sessions: could not mark mail read (%s)"
                        (error-message-string err)))))))

(defun rsr/agent-orchestration--row-badge (id)
  "The dashboard suffix announcing unread mail for ID, or an empty string."
  (let ((n (rsr/agent-orchestration--pending-count id)))
    (if (> n 0) (format "  ✉%d" n) "")))

(defun rsr/agent-sessions--terminal-open (dir bufname)
  "Open the configured terminal in DIR in another window; return the buffer.
BUFNAME is the desired buffer name.  Loads the backend package lazily."
  (let ((default-directory (file-name-as-directory dir)))
    (pcase rsr/agent-sessions-terminal
      ('vterm (require 'vterm) (vterm-other-window bufname))
      ('eat (require 'eat)
            (let ((eat-buffer-name bufname))
              ;; arg non-nil, non-number => eat--1 uses `generate-new-buffer'.
              (eat-other-window nil t)))
      ('ghostel (require 'ghostel)
                (ghostel-create bufname rsr/agent-sessions-other-window-action))
      ('keel (rsr/agent-keel-open default-directory bufname))
      (_ (error "Unknown `rsr/agent-sessions-terminal': %S"
                rsr/agent-sessions-terminal)))))

(defun rsr/agent-sessions--terminal-send (buf string)
  "Send STRING followed by Enter to the terminal in BUF."
  (rsr/agent-keel-ensure-connected buf)
  (with-current-buffer buf
    (pcase (rsr/agent-sessions--terminal-backend buf)
      ('vterm (vterm-send-string string) (vterm-send-return))
      ('eat (eat-term-send-string eat-terminal string)
            (eat-term-send-string eat-terminal "\r"))
      ('ghostel (ghostel-send-string string)
                (when (rsr/agent-keel-pane-p buf)
                  (sleep-for rsr/agent-keel-enter-delay))
                (ghostel-send-string "\r")))))

(defun rsr/agent-sessions--terminal-paste (buf string)
  "Bracket-paste STRING into the terminal in BUF without submitting it."
  (rsr/agent-keel-ensure-connected buf)
  (with-current-buffer buf
    (cond
     ((derived-mode-p 'vterm-mode) (vterm-send-string string t))
     ((derived-mode-p 'eat-mode)
      (eat-term-send-string-as-yank eat-terminal string))
     ((derived-mode-p 'ghostel-mode) (ghostel-paste-string string))
     (t (user-error "Current buffer is not an Eat, vterm or ghostel terminal")))))

;;;; Ids and labels

(defun rsr/agent-orchestration--next-id (prefix)
  "An id unique across Emacs restarts, not just within one.
The pid is in it for the same reason it is in a terminal id: stored mail
outlives the Emacs that minted its ids, and a fresh counter would otherwise
hand a new message the id of a stored one."
  (format "%s-%d-%d" prefix (emacs-pid) (cl-incf rsr/agent-orchestration--counter)))

(defun rsr/agent-orchestration--task-title (task)
  "A short label for TASK: its first line, truncated."
  (let* ((line (car (split-string (string-trim task) "\n" t)))
         (line (or line "task")))
    (if (> (length line) 48) (concat (substring line 0 45) "…") line)))

(defun rsr/agent-orchestration--mail-key (id session)
  "The durable identity mail for SESSION in terminal ID is filed under.
The agent's own session id when it has one: that is what `R' resumes, so mail
filed under it comes back attached to the conversation it belongs to.  Failing
that the terminal id, which carries this Emacs's pid — unique for the life of
the terminal and never minted again, so a bare terminal's mail can never be
inherited by an unrelated one that happens to reuse its buffer name.  (Which is
also why mail under a terminal key is not restorable: nothing can resume a bare
shell, so there would be nothing to restore it to.)"
  (let ((sid (plist-get session :agent-session-id)))
    (if sid (list "session" sid) (list "terminal" id))))

(defun rsr/agent-orchestration--mail-insert (msg)
  "Record MSG in the database.  Reported, not raised, on failure: a message
already queued in memory should still be delivered when the record fails."
  (condition-case err
      (sqlite-execute
       (rsr/agent-sessions--db)
       "INSERT OR REPLACE INTO mail
          (id, from_kind, from_key, from_label, to_kind, to_key,
           type, subject, body, files, report, sent_at, read_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)"
       (append (list (plist-get msg :id))
               (plist-get msg :from-key)
               (list (plist-get msg :from-label))
               (plist-get msg :to-key)
               (list (plist-get msg :type)
                     (plist-get msg :subject)
                     (plist-get msg :body)
                     (plist-get msg :files)
                     (plist-get msg :report)
                     (plist-get msg :sent-at))))
    (error (message "agent-sessions: could not record mail (%s)"
                    (error-message-string err)))))

(defun rsr/agent-orchestration--hydrate (id)
  "Load ID's unread mail from the database into its in-memory inbox.
Called when a session's identity becomes known (a hook event) and when an agent
reads its inbox — never from the render path, which must not query the
database.  Safe to call repeatedly: messages already present are skipped by id,
and ids carry the pid of the Emacs that minted them, so one restored from a
previous run cannot collide with one from this one."
  (let* ((session (rsr/agent-sessions--session-for-id id))
         (key (and session (rsr/agent-orchestration--mail-key id session))))
    (when key
      (condition-case err
          (let* ((existing (rsr/agent-orchestration--messages id))
                 (known (mapcar (lambda (m) (plist-get m :id)) existing))
                 (rows (sqlite-select
                        (rsr/agent-sessions--db)
                        "SELECT id, from_kind, from_key, from_label, type, subject,
                                body, files, report, sent_at
                           FROM mail
                          WHERE to_kind = ? AND to_key = ? AND read_at IS NULL
                          ORDER BY sent_at, rowid"
                        key))
                 (fresh nil))
            (pcase-dolist (`(,mid ,fkind ,fkey ,flabel ,type ,subject
                                  ,body ,files ,report ,sent)
                           rows)
              (unless (member mid known)
                (push (list :id mid
                            ;; No `:from': the terminal that sent this belonged
                            ;; to a previous Emacs.  `:from-key' is how a live
                            ;; one is found again, if it was restored too.
                            :from nil :from-key (list fkind fkey) :from-label flabel
                            :to id :to-key key :type type :subject subject
                            :body body :files files :report report
                            :sent-at sent :read nil)
                      fresh)))
            (when fresh
              (puthash id (append existing (nreverse fresh))
                       rsr/agent-orchestration--mail)))
        (error (message "agent-sessions: could not read stored mail (%s)"
                        (error-message-string err)))))))

(defun rsr/agent-orchestration--live-id-for-key (key)
  "Terminal id of the live session filed under durable KEY, or nil.
How a restored conversation is found again: the id it had when it sent a
message is gone, but the identity it was filed under is not."
  (seq-some (lambda (entry)
              (let ((eid (plist-get entry :id)))
                (and (not (plist-get entry :lost))
                     (equal key (rsr/agent-orchestration--mail-key
                                 eid (plist-get entry :session)))
                     eid)))
            (rsr/agent-sessions--live-entries)))

(defun rsr/agent-orchestration--sender-terminal (msg)
  "The live terminal id MSG can be answered at, or nil when its sender is gone."
  (let ((from (plist-get msg :from))
        (key (plist-get msg :from-key)))
    (cond ((and from (rsr/agent-sessions--session-for-id from)) from)
          (key (rsr/agent-orchestration--live-id-for-key key)))))

(defun rsr/agent-orchestration--sender-address (msg)
  "The durable address for replying to MSG, or its live terminal id."
  (pcase (plist-get msg :from-key)
    (`("session" ,session-id) session-id)
    (_ (rsr/agent-orchestration--sender-terminal msg))))

;;;; Message rendering

(defun rsr/agent-orchestration--describe-sender (id)
  "How a message from ID is introduced: its agent type and worktree, if live."
  (let ((session (rsr/agent-sessions--session-for-id id)))
    (if (null session)
        " (terminal gone)"
      (format " (%s%s)"
              (plist-get session :agent-type)
              (let ((wt (plist-get session :worktree)))
                (if wt (concat ", " wt) ""))))))

(defun rsr/agent-orchestration--format-message (msg)
  "Render MSG for an agent to read, ending with the command that answers it.
A message restored from the database may have outlived the terminal that sent
it, so the sender is resolved through its durable key: answerable when that
conversation is live again, named but not addressable when it is not."
  (let* ((live (rsr/agent-orchestration--sender-terminal msg))
         (reply-to (rsr/agent-orchestration--sender-address msg))
         (label (or (plist-get msg :from-label) (plist-get msg :from) "unknown")))
    (concat (format "--- $orca (/orca) message from %s%s [%s]\n"
                    (or live label)
                    (if live
                        (rsr/agent-orchestration--describe-sender live)
                      (format " (%s — that terminal is gone)" label))
                    (plist-get msg :type))
            (format "Subject: %s\n" (plist-get msg :subject))
            (let ((body (plist-get msg :body)))
              (if (and body (not (string-empty-p body))) (concat body "\n") ""))
            (let ((files (plist-get msg :files)))
              (if (and files (not (string-empty-p files)))
                  (format "Files: %s\n" files) ""))
            (let ((report (plist-get msg :report)))
              (if (and report (not (string-empty-p report)))
                  (format "Report: %s\n" report) ""))
            (if reply-to
                (format "Reply: emacs-agent send --to %s --type answer --subject \"...\"\n"
                        reply-to)
              "Reply: the sender's terminal is not live here; nothing to reply to.\n"))))

(defun rsr/agent-orchestration--format-messages (messages)
  (concat (format "messages: %d\n" (length messages))
          (mapconcat #'rsr/agent-orchestration--format-message messages "\n")))

(defun rsr/agent-orchestration--waiting-p (id)
  "Non-nil while ID's `emacs-agent wait' is polling."
  (let ((until (gethash id rsr/agent-orchestration--waiting)))
    (and until (< (float-time) until))))

(defun rsr/agent-sessions--terminal-backend (buf)
  "The `rsr/agent-sessions-terminal' backend terminal BUF runs on."
  (with-current-buffer buf
    (cond ((derived-mode-p 'vterm-mode) 'vterm)
          ((derived-mode-p 'eat-mode) 'eat)
          ((derived-mode-p 'ghostel-mode) 'ghostel)
          (t rsr/agent-sessions-terminal))))

;; Terminals tracked before this was loaded (a reload into a running Emacs).
(maphash (lambda (_id buf)
           (when (buffer-live-p buf)
             (rsr/agent-sessions--take-status-alerts buf)))
         rsr/agent-session-id->buffer)

(provide 'agent-sessions-terminals)

;;; agent-sessions-terminals.el ends here
