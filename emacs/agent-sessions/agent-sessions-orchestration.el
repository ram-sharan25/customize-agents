;;; agent-sessions-orchestration.el --- Mail delivery, spawn and the emacs-agent verbs of agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'json)
(require 'format-spec)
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

;;;; Delivery into a resting terminal

(defun rsr/agent-orchestration--receptive-p (session)
  "Non-nil when SESSION can be handed a message right now.

Two conditions, and both are stated as what they exclude, because the
alternative — enumerating the states that are fine — has already been wrong
once: `needs-attention' becomes `stopped' as soon as the user looks at the
terminal (`rsr/agent-session--clear-attention-on-focus'), which silently ended
delivery to exactly the session an orchestrator is most likely to be watching.

- Not mid-turn.  `running' is the only status that means a turn is in progress;
  anything else is an agent sitting at its prompt, however it got there.
- Something holds the terminal's foreground.  Nil there means the shell's own
  prompt is in front, and a paste plus Enter would not reach a TUI at all — the
  *shell* would run the message as a command line.  That is not merely untidy:
  a message body is written by another agent, and executing it is a hazard the
  queue does not have.  Mail for a bare shell therefore stays queued for
  `emacs-agent check', which is the right way to read it anyway."
  (let ((buf (plist-get session :buffer)))
    (and (not (eq (plist-get session :status) 'running))
         (buffer-live-p buf)
         (rsr/agent-sessions--foreground-command buf)
         t)))

(defun rsr/agent-orchestration--codex-session-p (session)
  "Non-nil when SESSION is a Codex conversation with a durable id."
  (and (equal (downcase (format "%s" (plist-get session :agent-type))) "codex")
       (let ((sid (plist-get session :agent-session-id)))
         (and (stringp sid) (not (string-empty-p sid))))))

(defun rsr/agent-orchestration--codex-empty-prompt-p (session)
  "Non-nil when SESSION visibly has Codex's empty idle composer.
Only inspect the bottom four buffer lines.  An older prompt in terminal
scrollback must not make a running conversation look receptive, and a nonempty
human draft deliberately does not match."
  (let ((buf (plist-get session :buffer)))
    (and (buffer-live-p buf)
         (rsr/agent-sessions--sync-screen buf)
         (with-current-buffer buf
           (save-restriction
             (widen)
             (goto-char (point-max))
             (when (re-search-backward
                    rsr/agent-orchestration-codex-empty-prompt-regexp nil t)
               (<= (count-lines (line-beginning-position) (point-max)) 4)))))))

(defun rsr/agent-orchestration--claude-session-p (session)
  "Non-nil when SESSION is a Claude conversation."
  (equal (downcase (format "%s" (plist-get session :agent-type))) "claude"))

(defun rsr/agent-orchestration--claude-normalize-prompt (text)
  "Normalize Claude prompt TEXT for rendered-versus-submitted comparison."
  (string-trim
   (replace-regexp-in-string "[[:space:]\u00a0]+" " " text)))

(defun rsr/agent-orchestration--face-inherits-p (face parent)
  "Non-nil when FACE names or inherits from PARENT."
  (cond
   ((eq face parent) t)
   ((and (listp face) (keywordp (car face)))
    (rsr/agent-orchestration--face-inherits-p
     (plist-get face :inherit) parent))
   ((listp face)
    (seq-some (lambda (item)
                (rsr/agent-orchestration--face-inherits-p item parent))
              face))))

;; ghostel renders SGR 2 as a `:foreground' blended from the cell's colours
;; (src/style_face.zig `dimColor'), and its native module offers no query for a
;; cell's attributes, so the colour is all a buffer keeps of faint.
(declare-function ghostel--face-hex-color "ghostel-faces")

(defun rsr/agent-orchestration--ghostel-dim (fg bg)
  "The \"#rrggbb\" ghostel draws faint FG on BG as: 166/256 FG, 90/256 BG."
  (apply #'format "#%02x%02x%02x"
         (cl-mapcar (lambda (f b) (/ (+ (* f 166) (* b 90)) 256))
                    (rsr/agent-orchestration--hex-rgb fg)
                    (rsr/agent-orchestration--hex-rgb bg))))

(defun rsr/agent-orchestration--hex-rgb (hex)
  "The three 0-255 channels of HEX, a \"#rrggbb\" string."
  (mapcar (lambda (i) (string-to-number (substring hex i (+ i 2)) 16))
          '(1 3 5)))

(defun rsr/agent-orchestration--ghostel-faint-p (face)
  "Non-nil when FACE is ghostel's rendering of faint text in the default colour.
ghostel keeps only the blend of the default foreground into the cell's
background, so this recomputes that blend from `ghostel-default' as ghostel
does when it draws, and compares.  Faint over an explicit foreground colour
is not recognised, nor is anything drawn before `ghostel-default' last
changed and not redrawn since: both read as typed text, the safe side."
  (let ((hex-p (lambda (c)
                 (and (stringp c)
                      (string-match-p "\\`#[[:xdigit:]]\\{6\\}\\'" c)))))
    (and (fboundp 'ghostel--face-hex-color)
         (consp face) (keywordp (car face))
         (let ((color (plist-get face :foreground))
               (bg (plist-get face :background)))
           (and (funcall hex-p color)
                (string= (downcase color)
                         (rsr/agent-orchestration--ghostel-dim
                          (ghostel--face-hex-color 'ghostel-default :foreground)
                          (if (funcall hex-p bg)
                              bg
                            (ghostel--face-hex-color
                             'ghostel-default :background)))))))))

(defun rsr/agent-orchestration--claude-ghost-completion-p (text)
  "Non-nil when every non-whitespace character in TEXT is Claude ghost text.
Claude renders its Tab completion with the terminal's ANSI faint face.  A
typed prefix is not faint, so a partially accepted or edited completion remains
a real draft rather than becoming eligible for mail delivery.
Eat marks faint text with `eat-term-faint'.  ghostel,
which draws keel panes, leaves no face to inherit; there
`rsr/agent-orchestration--ghostel-faint-p' recognises its blended colour."
  (let ((pos 0)
        (end (length text))
        saw-text
        (all-faint t))
    (while (and all-faint (< pos end))
      (let* ((next (next-property-change pos text end))
             (chunk (substring-no-properties text pos next)))
        (unless (string-match-p "\\`[[:space:]\u00a0]*\\'" chunk)
          (setq saw-text t)
          (unless (seq-some
                   (lambda (faint)
                     (or (rsr/agent-orchestration--face-inherits-p
                          (get-text-property pos 'face text) faint)
                         (rsr/agent-orchestration--face-inherits-p
                          (get-text-property pos 'font-lock-face text) faint)))
                   '(eat-term-faint))
            (unless (rsr/agent-orchestration--ghostel-faint-p
                     (get-text-property pos 'face text))
              (setq all-faint nil))))
        (setq pos next)))
    (and saw-text all-faint)))

(defun rsr/agent-sessions--sync-screen (buf)
  "Make BUF's text the terminal's current screen; return non-nil if usable.
Terminal buffers are their screen already.  A keel pane is brought up to
date first; when that fails it returns nil, so callers treat the screen as
unknown."
  (cond ((rsr/agent-keel-pane-p buf) (rsr/agent-keel-sync-screen buf))
        (t t)))

(defun rsr/agent-orchestration--claude-composer-text (session)
  "Return SESSION's visibly rendered Claude composer text, or nil if unknown.
Claude renders the current input between a line beginning with its `❯' prompt
and a horizontal separator.  Inspect only the most recent prompt near the end
of the terminal buffer."
  (let ((buf (plist-get session :buffer)))
    (and (buffer-live-p buf)
         (rsr/agent-sessions--sync-screen buf)
         (with-current-buffer buf
           (save-restriction
             (widen)
             (goto-char (point-max))
             (when (re-search-backward
                    "^❯[ \t\u00a0]*" (max (point-min) (- (point-max) 4000)) t)
               (let ((input-start (match-end 0)))
                 (and (re-search-forward "^─+[ \t]*$" nil t)
                      ;; Preserve terminal faces: Claude's inline completion is
                      ;; distinguishable from typed input by its ANSI faint
                      ;; styling even though both occupy the composer visually.
                      (buffer-substring
                       input-start (match-beginning 0))))))))))

(defun rsr/agent-orchestration--claude-receptive-composer-p (session)
  "Non-nil when SESSION's Claude composer can safely receive agent mail.
An empty composer is receptive, as is an all-faint inline completion that has
not been accepted.  Claude also retains the last submitted text in the input
box during redraws and sometimes after a turn; that exact text is receptive too
because `UserPromptSubmit' proves it is no longer a draft.  Anything
unrecognized, non-faint, or changed from the submitted prompt is treated as a
live human draft and left untouched."
  (let* ((visible (rsr/agent-orchestration--claude-composer-text session))
         (submitted (plist-get session :submitted-prompt))
         (normalized-visible
          (and (stringp visible)
               (rsr/agent-orchestration--claude-normalize-prompt visible))))
    (and normalized-visible
         (or (string-empty-p normalized-visible)
             (rsr/agent-orchestration--claude-ghost-completion-p visible)
             (and (stringp submitted)
                  (equal normalized-visible
                         (rsr/agent-orchestration--claude-normalize-prompt
                          submitted)))))))

(defun rsr/agent-orchestration--terminal-input (buf string)
  "Send raw terminal input STRING to BUF without paste handling or Enter."
  (rsr/agent-keel-ensure-connected buf)
  (with-current-buffer buf
    (cond
     ((derived-mode-p 'vterm-mode) (vterm-send-string string))
     ((derived-mode-p 'eat-mode) (eat-term-send-string eat-terminal string))
     ((derived-mode-p 'ghostel-mode) (ghostel-send-string string))
     (t (user-error "Current buffer is not an Eat, vterm or ghostel terminal")))))

(defun rsr/agent-orchestration--call-with-timeout (program args timeout)
  "Run PROGRAM with ARGS, returning its exit status within TIMEOUT seconds.
Process output goes to the current buffer.  Return nil after an error or
timeout, inserting the diagnostic into that buffer.  Unlike `process-file',
this cannot freeze Emacs indefinitely if a native queue client gets stuck."
  (let (process timed-out)
    (condition-case err
        (unwind-protect
            (progn
              (setq process
                    (make-process
                     :name (generate-new-buffer-name "agent-sessions-native-queue")
                     :buffer (current-buffer)
                     :command (cons program args)
                     :connection-type 'pipe
                     :noquery t))
              (let ((deadline (+ (float-time) timeout)))
                (while (and (process-live-p process)
                            (< (float-time) deadline))
                  (accept-process-output
                   process (min 0.1 (max 0 (- deadline (float-time))))))
                (when (process-live-p process)
                  (setq timed-out t)
                  (delete-process process)))
              (if timed-out
                  (progn (insert (format "timed out after %ss" timeout)) nil)
                (process-exit-status process)))
          (when (and process (process-live-p process))
            (delete-process process)))
      (error
       (insert (error-message-string err))
       nil))))

(defun rsr/agent-orchestration--codex-queue (session messages)
  "Queue MESSAGES into running Codex SESSION; return non-nil when accepted.
Use Codex's session-aware command rather than writing into a busy terminal.
Failure deliberately leaves the messages unread for idle delivery or an
explicit inbox check."
  (let ((program (executable-find "codex"))
        (sid (plist-get session :agent-session-id)))
    (when (and program sid)
      (with-temp-buffer
        (let* ((text
                (concat "$orca (/orca) agent mail arrived.\n\n"
                        (rsr/agent-orchestration--format-messages messages)))
               (status
                (rsr/agent-orchestration--call-with-timeout
                 program (list "queue" "--thread" sid "--message" text)
                 rsr/agent-orchestration--native-queue-timeout)))
          (if (and (integerp status) (zerop status))
              t
            (message "agent-sessions: could not queue Codex mail for %s%s"
                     sid
                     (let ((detail (string-trim (buffer-string))))
                       (if (string-empty-p detail) "" (format " (%s)" detail))))
            nil))))))

(defun rsr/agent-orchestration--claude-submit-mail (buf)
  "Queue the prepared agent-mail prompt in Claude BUF."
  (when (buffer-live-p buf)
    (rsr/agent-orchestration--terminal-input
     buf rsr/agent-orchestration-claude-queue-submit-key)))

(defun rsr/agent-orchestration--claude-paste-mail (buf text)
  "Paste agent-mail TEXT into the now-empty composer in Claude BUF."
  (when (buffer-live-p buf)
    (rsr/agent-sessions--terminal-paste buf text)
    (run-at-time rsr/agent-orchestration--submit-delay nil
                 #'rsr/agent-orchestration--claude-submit-mail buf)))

(defun rsr/agent-orchestration--claude-queue (session messages)
  "Queue MESSAGES in Claude SESSION after its composer becomes available.
Claude Code has no session-addressed queue command.  The caller must establish
that the composer is empty, or that `UserPromptSubmit' has just reported the
human's draft submitted.  Delay the paste once so Claude can clear a freshly
submitted prompt, then use its `chat:queueSubmit' action."
  (let ((buf (plist-get session :buffer)))
    (when (buffer-live-p buf)
      (run-at-time
       rsr/agent-orchestration--submit-delay nil
       #'rsr/agent-orchestration--claude-paste-mail buf
       (concat "$orca (/orca) agent mail arrived.\n\n"
               (rsr/agent-orchestration--format-messages messages)))
      t)))

(defun rsr/agent-orchestration--paste (buf text)
  "Paste TEXT into BUF's terminal as one bracketed paste, then submit it.
Bracketed paste rather than plain input because a TUI submits on every newline
it is *typed*, which would fire the agent's turn on the message's first line and
feed it the rest as separate prompts."
  (rsr/agent-sessions--terminal-paste buf text)
  ;; The buffer travels as a timer argument, not in a closure: this file is
  ;; loaded with dynamic binding, so a lambda over `buf' would find it void
  ;; when the timer fires (the same reason `rsr/agent-sessions-restore' passes
  ;; its row this way).
  (run-at-time
   rsr/agent-orchestration--submit-delay nil
   (lambda (target)
     (when (buffer-live-p target)
       (with-current-buffer target
         (pcase (rsr/agent-sessions--terminal-backend target)
           ('vterm (vterm-send-return))
           ('eat (eat-term-send-string eat-terminal "\r"))
           ('ghostel (ghostel-send-string "\r"))))))
   buf))

;;; Sending selected text to an agent

(defun rsr/agent-sessions--prompt-agent-p (entry)
  "Non-nil when ENTRY names a live Claude or Codex terminal.
The foreground-process check is important: a registry row survives an agent
exiting back to its shell, where submitting prose would execute it as a shell
command instead of sending it to an agent."
  (let* ((session (plist-get entry :session))
         (buf (plist-get session :buffer))
         (agent (downcase (format "%s" (plist-get session :agent-type))))
         (foreground (and (buffer-live-p buf)
                          (rsr/agent-sessions--foreground-command buf))))
    (and foreground
         (not (equal (plist-get session :last-event) "SessionEnd"))
         (or (member agent '("claude" "codex" "pi" "agy"))
             (member (downcase foreground) '("claude" "codex" "pi" "agy"))))))

(defun rsr/agent-sessions--prompt-entry-viewed-at (entry)
  "Return when ENTRY's terminal was most recently selected, or nil."
  (let ((buf (plist-get (plist-get entry :session) :buffer)))
    (and (buffer-live-p buf)
         (buffer-local-value 'rsr/agent-session--viewed-at buf))))

(defun rsr/agent-sessions--sort-prompt-entries (entries)
  "Return promptable ENTRIES ordered by most recently viewed terminal."
  (sort (copy-sequence entries)
        (lambda (a b)
          (let ((ta (rsr/agent-sessions--prompt-entry-viewed-at a))
                (tb (rsr/agent-sessions--prompt-entry-viewed-at b)))
            (cond ((and ta tb (not (time-equal-p ta tb))) (time-less-p tb ta))
                  (ta t)
                  ((rsr/agent-sessions--entry-created a)
                   (if (rsr/agent-sessions--entry-created b)
                       (time-less-p (rsr/agent-sessions--entry-created b)
                                    (rsr/agent-sessions--entry-created a))
                     t))
                  ((rsr/agent-sessions--entry-created b) nil)
                  (t (string< (rsr/agent-sessions--entry-buffer-name a)
                              (rsr/agent-sessions--entry-buffer-name b))))))))

(defun rsr/agent-sessions--entry-shared-file (entry truename)
  "Return ENTRY's shared-file record for TRUENAME, or nil."
  (seq-find
   (lambda (file)
     (equal (ignore-errors (file-truename (plist-get file :path))) truename))
   (rsr/agent-sessions--session-files (plist-get entry :session))))

(defun rsr/agent-sessions--prompt-entries (source-file)
  "Return live agent entries in picker order for SOURCE-FILE.
The agent that most recently shared SOURCE-FILE comes first.  Every remaining
agent is ordered by when the user last viewed its terminal."
  (let* ((entries (rsr/agent-sessions--sort-prompt-entries
                   (seq-filter #'rsr/agent-sessions--prompt-agent-p
                               (rsr/agent-sessions--live-entries))))
         (truename (and source-file (file-truename source-file)))
         owner owner-updated)
    (when truename
      (dolist (entry entries)
        (when-let ((file (rsr/agent-sessions--entry-shared-file entry truename)))
          (let ((updated (plist-get file :updated-at)))
            (when (or (null owner)
                      (> (or updated 0) (or owner-updated 0)))
              (setq owner entry owner-updated updated))))))
    (if owner
        (cons owner (delq owner entries))
      entries)))

(defun rsr/agent-sessions--prompt-entry-label (entry)
  "Return a unique, human-readable completion label for ENTRY."
  (let* ((session (plist-get entry :session))
         (buf (plist-get session :buffer)))
    (format "%s — %s"
            (buffer-name buf)
            (rsr/agent-sessions--session-label session))))

(defun rsr/agent-sessions--region-prompt (remark selection source beg end)
  "Combine REMARK and SELECTION with their SOURCE location.
BEG and END are the selected buffer positions."
  (let ((where (if source
                   (format "%s, lines %d-%d"
                           (abbreviate-file-name source)
                           (line-number-at-pos beg)
                           (line-number-at-pos (max beg (1- end))))
                 (format "buffer %s, lines %d-%d"
                         (buffer-name)
                         (line-number-at-pos beg)
                         (line-number-at-pos (max beg (1- end)))))))
    (concat (unless (string-empty-p remark) (concat remark "\n\n"))
            (format "Selected text from %s:\n\n" where)
            selection)))

;;;###autoload
(defun rsr/agent-sessions-send-region (beg end)
  "Prompt for a remark and send it with the active region to an agent.
When the current file was shared through the agent dashboard, its sharing
agent is the default choice.  Other live Claude/Codex agents are offered in
most-recently-viewed order."
  (interactive
   (if (use-region-p)
       (list (region-beginning) (region-end))
     (user-error "Select some text first")))
  (let* ((source buffer-file-name)
         (selection (buffer-substring-no-properties beg end))
         (entries (rsr/agent-sessions--prompt-entries source)))
    (unless entries
      (user-error "No live Claude or Codex agents are available"))
    (let* ((candidates
            (mapcar (lambda (entry)
                      (cons (rsr/agent-sessions--prompt-entry-label entry) entry))
                    entries))
           ;; Keep the ownership/recency ordering in completion UIs that honor
           ;; standard completion metadata.
           (completion-extra-properties
            '(:display-sort-function identity :cycle-sort-function identity))
           (choice (completing-read "Send region to agent: "
                                    (mapcar #'car candidates) nil t nil nil
                                    (caar candidates)))
           (entry (cdr (assoc choice candidates)))
           (remark (read-string "Question or remark: "))
           (text (rsr/agent-sessions--region-prompt
                  remark selection source beg end))
           (buf (plist-get (plist-get entry :session) :buffer)))
      (unless (and (buffer-live-p buf)
                   (rsr/agent-sessions--foreground-command buf))
        (user-error "The selected agent is no longer running"))
      (rsr/agent-orchestration--paste buf text)
      (message "Sent selected text to %s" (buffer-name buf)))))

(defun rsr/agent-orchestration-deliver (id &optional user-prompt-submitted)
  "Hand ID's pending mail to its agent when safe; return the delivery method.
The result is `delivered' for a generic idle-terminal paste, `queued' for an
agent-specific queue, and nil when mail remains unread.  Called both on arrival
and from the hook path.  USER-PROMPT-SUBMITTED means this call handles a
`UserPromptSubmit' event, so Claude mail withheld behind a human draft can now
be queued.  Terminal delivery consumes before its asynchronous keystrokes to
stay idempotent; Codex consumes only after its CLI acknowledges ownership.
Nothing is delivered while ID's own `emacs-agent wait' is polling: the wait
would not see mail delivered here and would poll on until its timeout."
  (when (and rsr/agent-orchestration-push-when-idle
             (not (rsr/agent-orchestration--waiting-p id)))
    (let* ((session (rsr/agent-sessions--session-for-id id))
           (buf (and session (plist-get session :buffer)))
           (pending (and session (rsr/agent-orchestration--pending id))))
      (cond
       ;; An interrupted Codex turn does not fire Stop, so our hook status can
       ;; still say `running' while the TUI is visibly back at its empty prompt.
       ;; Codex accepts native queue writes in that state but intentionally does
       ;; not dispatch them.  Bypass the native queue only for the empty
       ;; composer: a human draft must remain untouched.
       ((and pending
             (rsr/agent-orchestration--codex-session-p session)
             (rsr/agent-orchestration--codex-empty-prompt-p session))
        (rsr/agent-orchestration--consume pending)
        (rsr/agent-orchestration--paste
         buf (concat "$orca (/orca) agent mail arrived while you were idle.\n\n"
                     (rsr/agent-orchestration--format-messages pending)))
        (rsr/agent-sessions--refresh-if-visible)
        'delivered)
       ((and pending
             (rsr/agent-orchestration--codex-session-p session)
             (or (not (eq (plist-get session :status) 'running))
                 (seq-some
                  (lambda (message)
                    (member (plist-get message :type)
                            rsr/agent-orchestration-actionable-message-types))
                  pending)))
        ;; This branch owns Codex delivery even when the command fails.  Do not
        ;; fall through to terminal paste: preserving the human's draft is more
        ;; important than immediate delivery, and the unread record is safe.
        (when (rsr/agent-orchestration--codex-queue session pending)
          (rsr/agent-orchestration--consume pending)
          (rsr/agent-sessions--refresh-if-visible)
          'queued))
       ((and pending
             (rsr/agent-orchestration--claude-session-p session)
             (buffer-live-p buf)
             (rsr/agent-sessions--foreground-command buf))
        ;; This branch owns Claude delivery even when it deliberately waits,
        ;; preventing the generic idle paste below from absorbing a draft.
        (when (and
               (or user-prompt-submitted
                   (rsr/agent-orchestration--claude-receptive-composer-p session))
               (rsr/agent-orchestration--claude-queue session pending))
          (rsr/agent-orchestration--consume pending)
          (rsr/agent-sessions--refresh-if-visible)
          'queued))
       ((and pending (buffer-live-p buf)
             (rsr/agent-orchestration--receptive-p session))
        (rsr/agent-orchestration--consume pending)
        (rsr/agent-orchestration--paste
         buf (concat "$orca (/orca) agent mail arrived while you were idle.\n\n"
                     (rsr/agent-orchestration--format-messages pending)))
        (rsr/agent-sessions--refresh-if-visible)
        'delivered)))))

;;;; The worker brief

(defun rsr/agent-orchestration--worker-preamble (coordinator-id task)
  "The protocol a spawned worker is launched with, followed by TASK."
  (format "You are a worker agent in an Emacs-managed terminal, dispatched by another
agent — your coordinator.  You were started with this file as your prompt.

  Your terminal id   $EMACS_AGENT_SESSION_ID   (`emacs-agent' reads it for you)
  Your coordinator   %s                        (also $EMACS_AGENT_COORDINATOR)
  Your worktree      the directory this shell started in

=== HOW YOU REPORT ===

`emacs-agent' is on your PATH; `emacs-agent guide' prints the full reference.
It is your only channel to the coordinator — do not try to reach a human
through Slack, a PR comment, or anything else during the run.

  # REQUIRED when you finish, including when you fail or give up.  Send it
  # exactly once.  --summary is three sentences: what you did, what you found,
  # what is left.
  emacs-agent done --summary \"...\" [--files a.el,b.el] [--report path/to/notes.md]

  # Blocked on a decision only the coordinator can make.  Blocks until it
  # answers and prints the answer.
  emacs-agent ask --question \"...\" [--timeout 600]

  # A progress note, when there is something worth knowing mid-task.  Optional.
  emacs-agent send --type status --subject \"...\" --body \"...\"

RULES

- Never ask a question through an interactive prompt (no AskUserQuestion, no
  reading stdin).  Your coordinator is another agent and cannot see a TUI
  prompt; your turn would hang until a human noticed.  Use `emacs-agent ask'.
- Failure is still a `done', with a subject that says so.  Never exit silently.
- After `done', end your turn and sit at your prompt.  Do not poll for more
  work and do not start something unrelated; further work arrives as new input.
  Reply to that later mail with the `Reply:' command it includes, which sends an
  `answer' rather than a second `done'.
- You may be sharing this worktree with other workers.  Touch only the files
  your task names, and leave git state alone — no `git add', `commit',
  `checkout', `rebase' or `stash' — unless the task says this worktree is
  yours.  The index and HEAD are shared by everyone in a worktree, so staging
  anything would clobber a co-tenant's work in progress.
- `emacs-share file FILE \"why\"' hands a file to the human in the dashboard.
  That is for the human, and is not a substitute for reporting `done'.

=== YOUR TASK ===

%s"
          coordinator-id (string-trim task)))

(defun rsr/agent-orchestration--write-brief (coordinator-id task)
  "Write the brief for TASK to a file and return its path."
  (make-directory rsr/agent-orchestration--brief-dir t)
  (let ((path (expand-file-name
               (format "%s-%s.md" coordinator-id
                       (rsr/agent-orchestration--next-id "brief"))
               rsr/agent-orchestration--brief-dir)))
    (with-temp-file path
      (insert (rsr/agent-orchestration--worker-preamble coordinator-id task)))
    path))

(defun rsr/agent-orchestration--trust-claude (dir)
  "Record DIR as trusted in Claude Code's config; nil when it already was.
Reads and rewrites through this package's own JSON helpers, so everything else
in that file (it holds the user's whole Claude state) round-trips untouched and
a `.bak' is left behind.  Only written when something actually changes: live
Claude sessions rewrite this file themselves, and every needless write of ours
is another chance to land between one of their reads and writes."
  (let* ((file rsr/agent-orchestration-claude-config-file)
         (config (rsr/agent-sessions--read-json file))
         (projects (or (gethash "projects" config) (make-hash-table :test 'equal)))
         (entry (or (gethash dir projects) (make-hash-table :test 'equal))))
    (unless (eq (gethash "hasTrustDialogAccepted" entry) t)
      (puthash "hasTrustDialogAccepted" t entry)
      (puthash dir entry projects)
      (puthash "projects" projects config)
      (rsr/agent-sessions--write-json file config)
      (format "pre-trusted %s for claude" (abbreviate-file-name dir)))))

(defun rsr/agent-orchestration--trust-codex (dir)
  "Record DIR as trusted in Codex's config; nil when it already had an entry.
Appends a `[projects.\"DIR\"]' table rather than parsing the file: a new table
header is always a legal thing to add at the end of a TOML file, and there is
no TOML reader here that could round-trip the rest of it safely.  An existing
entry is left exactly as it is, even if it says untrusted — that would be the
user's own decision about this directory."
  (let* ((file rsr/agent-orchestration-codex-config-file)
         (header (format "[projects.\"%s\"]" dir))
         (existing (and (file-exists-p file)
                        (with-temp-buffer
                          (insert-file-contents file)
                          (buffer-string)))))
    (unless (and existing (string-search header existing))
      (when (file-exists-p file) (copy-file file (concat file ".bak") t))
      (make-directory (file-name-directory file) t)
      (with-temp-buffer
        (when existing
          (insert existing)
          (unless (string-suffix-p "\n" existing) (insert "\n")))
        (insert (format "\n%s\ntrust_level = \"trusted\"\n" header))
        (write-region (point-min) (point-max) file nil 'quiet))
      (format "pre-trusted %s for codex" (abbreviate-file-name dir)))))

(defun rsr/agent-orchestration--ensure-trusted (agent dir)
  "Make AGENT trust DIR before it is launched there.  Returns a note or nil.
The path is canonicalised because that is what the agent's own process will
see: on macOS a spawn into `/tmp/x' runs in `/private/tmp/x', and a trust entry
under the other spelling would not match.  A config we cannot read is reported
rather than raised: a spawn that works and warns beats a spawn that fails."
  (when rsr/agent-orchestration-trust-new-worktrees
    (let ((path (directory-file-name (file-truename dir))))
      (condition-case err
          (pcase agent
            ('claude (rsr/agent-orchestration--trust-claude path))
            ('codex (rsr/agent-orchestration--trust-codex path))
            ;; A type the user added themselves: we have no idea where it keeps
            ;; trust, so say nothing rather than guess.
            (_ nil))
        (error (format "could not pre-trust %s for %s (%s) — the worker may be sitting at a trust prompt"
                       (abbreviate-file-name path) agent
                       (error-message-string err)))))))

(defun rsr/agent-orchestration--skill-dir ()
  "The repo's top-level `skills/orca', which install.sh links for every harness."
  (expand-file-name (format "../../skills/%s/" rsr/agent-orchestration--skill-name)
                    rsr/agent-sessions--dir))

(defun rsr/agent-orchestration--link (target link)
  "Point LINK at TARGET, returning a string describing what happened.
Symlinks rather than copies so editing the guide in this package takes effect
at the agent's next invocation; and refuses to replace anything that is not
already our own link, because both directories belong to the user."
  (cond
   ((and (file-symlink-p link)
         (equal (file-truename link) (file-truename target)))
    (format "%s already linked" (abbreviate-file-name link)))
   ((or (file-exists-p link) (file-symlink-p link))
    (if (file-symlink-p link)
        (progn (delete-file link)
               (make-symbolic-link target link)
               (format "%s relinked" (abbreviate-file-name link)))
      (format "%s exists and is not a symlink — left alone"
              (abbreviate-file-name link))))
   (t
    (make-directory (file-name-directory link) t)
    (make-symbolic-link target link)
    (format "%s linked" (abbreviate-file-name link)))))

;;;###autoload
(defun rsr/agent-orchestration-install-skill ()
  "Make the orchestration skill loadable by Codex as `/orca'.
The repo's install.sh links `skills/orca' for Claude, Pi, agy and
~/.agents like every other skill; this adds what Codex needs beyond that:
its skill directory, and its prompts directory so `/orca' works there as a
slash command too.  The guides themselves are served by `emacs-agent guide',
so what is installed is a stub that cannot go stale.  Idempotent."
  (interactive)
  (let* ((dir (rsr/agent-orchestration--skill-dir))
         (results
          (list
           (rsr/agent-orchestration--link
            (directory-file-name dir)
            (expand-file-name rsr/agent-orchestration--skill-name
                              rsr/agent-orchestration-codex-skills-dir))
           (rsr/agent-orchestration--link
            (expand-file-name "orca-prompt.md" dir)
            (expand-file-name (format "%s.md" rsr/agent-orchestration--skill-name)
                              rsr/agent-orchestration-codex-prompts-dir)))))
    (unless (file-directory-p dir)
      (error "agent-sessions: missing skill directory %s" dir))
    (unless (server-running-p) (server-start))
    (message "agent-sessions: %s" (string-join results "; "))))

(defun rsr/agent-orchestration--model-flag (agent model)
  "Render MODEL as AGENT's model flag, nil when MODEL is empty.
Returns the symbol `unsupported' when a model was asked for and AGENT has no
spelling for one — the caller refuses the spawn rather than launching a worker
on a model nobody chose."
  (let ((model (string-trim (or model ""))))
    (cond
     ((string-empty-p model) nil)
     ((alist-get agent rsr/agent-orchestration-model-flags)
      (format (alist-get agent rsr/agent-orchestration-model-flags)
              (shell-quote-argument model)))
     (t 'unsupported))))

(defun rsr/agent-orchestration--effort-flag (agent effort)
  "Render EFFORT as AGENT's effort flag, nil when EFFORT is empty.
Returns `unsupported' when AGENT has no spelling for one, as
`rsr/agent-orchestration--model-flag' does."
  (let ((effort (string-trim (or effort ""))))
    (cond
     ((string-empty-p effort) nil)
     ((alist-get agent rsr/agent-orchestration-effort-flags)
      (format (alist-get agent rsr/agent-orchestration-effort-flags)
              (shell-quote-argument effort)))
     (t 'unsupported))))

(defun rsr/agent-orchestration--launch-command (template brief model-flag)
  "Render TEMPLATE into the shell line that launches a worker on BRIEF.
MODEL-FLAG is the already-spelled flag or nil.  A template carrying neither
`%b' nor `%m' is the pre-model single-`%s' form and is rendered as such, so an
old customisation keeps working."
  (let ((quoted (shell-quote-argument brief)))
    (if (string-match-p "%[bm]" template)
        (format-spec template `((?b . ,quoted) (?m . ,(or model-flag ""))))
      (format template quoted))))

(defun rsr/agent-orchestration--mark-worker (buf coordinator-id coordinator title)
  "Attach BUF to COORDINATOR-ID as a worker and give it TITLE."
  (let ((parent-sid (plist-get coordinator :agent-session-id)))
    (with-current-buffer buf
      (when parent-sid
        (setq-local rsr/agent-session--branched-from
                    (cons parent-sid
                          (rsr/agent-sessions--session-short-label coordinator))))
      (setq-local rsr/agent-orchestration-coordinator coordinator-id)
      (when (and title (not (string-empty-p title)))
        (setq-local rsr/agent-session-title-override title)))))

(defun rsr/agent-orchestration-spawn (coordinator-id type worktree task
                                                    &optional title model effort)
  "Start a TYPE agent in WORKTREE on TASK, dispatched by COORDINATOR-ID.
MODEL, when given, is the model name to launch that agent on, spelled into its
command line by `rsr/agent-orchestration-model-flags'; EFFORT likewise by
`rsr/agent-orchestration-effort-flags'.
Returns a string to print.  WORKTREE must already exist: allocating checkouts
is the orchestrator's job, not this package's, so that nothing here can leave a
stray worktree or branch behind."
  (let* ((coordinator (rsr/agent-sessions--session-for-id coordinator-id))
         (agent (and type (not (string-empty-p type)) (intern type)))
         (template (and agent (alist-get agent rsr/agent-orchestration-launch-commands)))
         (model (string-trim (or model "")))
         (model-flag (and agent (rsr/agent-orchestration--model-flag agent model)))
         (effort (string-trim (or effort "")))
         (effort-flag (and agent (rsr/agent-orchestration--effort-flag agent effort)))
         (flags (and (not (eq model-flag 'unsupported))
                     (not (eq effort-flag 'unsupported))
                     (let ((both (delq nil (list model-flag effort-flag))))
                       (and both (string-join both " ")))))
         (dir (and worktree (not (string-empty-p worktree))
                   (file-name-as-directory (expand-file-name worktree)))))
    (cond
     ((null coordinator)
      (format "No Emacs terminal registered for session id %s" coordinator-id))
     ((null template)
      (format "Unknown agent type `%s'; known types: %s" type
              (mapconcat (lambda (cell) (symbol-name (car cell)))
                         rsr/agent-orchestration-launch-commands ", ")))
     ((eq model-flag 'unsupported)
      (format "Agent type `%s' has no --model flag configured; types that take one: %s"
              type
              (if rsr/agent-orchestration-model-flags
                  (mapconcat (lambda (cell) (symbol-name (car cell)))
                             rsr/agent-orchestration-model-flags ", ")
                "none")))
     ((eq effort-flag 'unsupported)
      (format "Agent type `%s' has no effort flag configured; types that take one: %s"
              type
              (if rsr/agent-orchestration-effort-flags
                  (mapconcat (lambda (cell) (symbol-name (car cell)))
                             rsr/agent-orchestration-effort-flags ", ")
                "none")))
     ((and flags (not (string-match-p "%m" template)))
      (format "The launch command for `%s' has no `%%m' for a model flag: %s"
              type template))
     ((or (null dir) (not (file-directory-p dir)))
      (format "No such worktree directory: %s (create it first, or pass one from `emacs-agent worktrees')"
              (or worktree "")))
     ((string-empty-p (string-trim (or task "")))
      "Refusing to spawn a worker with an empty --task")
     (t
      (let* ((trust-note (rsr/agent-orchestration--ensure-trusted agent dir))
             (brief (rsr/agent-orchestration--write-brief coordinator-id task))
             (label (if (and title (not (string-empty-p (string-trim title))))
                        (string-trim title)
                      (rsr/agent-orchestration--task-title task)))
             ;; `--create-terminal' shows the new terminal in another window,
             ;; which is right when the user pressed `+' and wrong when an agent
             ;; spawned three workers in a row: the layout the user is reading
             ;; must not be rearranged by a background action.  The buffer and
             ;; its process outlive the restored configuration.
             (buf (rsr/agent-sessions--save-window-excursion
                    (let* ((default-directory dir)
                           (rsr/agent-workspace--landing-override
                            (rsr/agent-workspace--landing-for
                             (rsr/agent-workspace--session-key coordinator) nil))
                           (rsr/agent-sessions--open-options '(:silent t))
                           (rsr/agent-workspace--restoring t)
                           (rsr/agent-sessions--extra-terminal-env
                            (list "EMACS_AGENT_ROLE=worker"
                                 (format "EMACS_AGENT_COORDINATOR=%s" coordinator-id)
                                 (format "EMACS_AGENT_TASK_BRIEF=%s" brief))))
                      (rsr/agent-sessions--create-terminal
                       dir (plist-get (rsr/agent-session--repo-info dir) :worktree))))))
        (if (not (buffer-live-p buf))
            "Could not create a terminal for the worker"
          (let ((worker-id (buffer-local-value 'rsr/agent-session-id buf)))
            (rsr/agent-orchestration--mark-worker
             buf coordinator-id coordinator label)
            (rsr/agent-sessions--terminal-send
             buf (rsr/agent-orchestration--launch-command template brief flags))
            (rsr/agent-sessions--refresh-if-visible)
            (format "Spawned %s (%s) in %s\nTask: %s\nBrief: %s%s"
                    worker-id
                    (string-join (seq-remove #'string-empty-p (list type model effort))
                                 ", ")
                    (abbreviate-file-name dir) label brief
                    (if trust-note (concat "\nNote: " trust-note) "")))))))))

;;;; Launched sessions (called from bin/agent-launch)

(defun rsr/agent-sessions-launch-spawn (parent-id session cwd name attach title
                                                  command env &optional detached
                                                  attach-label opener-id)
  "Open a session window for `agent-launch' and type COMMAND into it.
The launcher (`bin/agent-launch', used by the workflow stage keys, review and
bug-fix children, and explore-session) calls this over emacsclient so the new
session gets what only Emacs can give it: a tracked id in its environment
(hooks, the session log, restore, `emacs-share') and a dashboard row.  The
script keeps every other decision: the command and its environment.  The
session always opens under keel.

PARENT-ID, when non-empty, is the terminal id of the session this one is a
child of: the row nests under it and the child learns it as
`EMACS_AGENT_PARENT'.  A child joins its parent's workspace and folder;
otherwise use the opener's placement or the current workspace.  SESSION is
accepted for launcher compatibility; keel groups use workspace names.
CWD is the working directory, NAME the window name, ATTACH a
file to show under the new row (labelled ATTACH-LABEL, default \"brief\"),
TITLE the row's title, COMMAND the shell line that starts the agent and ENV
its extra `VAR=VALUE' entries, one per line.  DETACHED is accepted for the
script's sake and changes nothing: the new terminal is never shown, and
Emacs's own window layout is never rearranged.
OPENER-ID is the terminal a top-level session was opened from, when it was
opened from a dashboard session: the new session starts in that session's
folder, as a fork starts in its parent's, without being nested under it.
Returns \"Opened KEEL-ID TERMINAL-ID\" on success; failures are returned as
text because emacsclient's printed value is the script's only channel back."
  (ignore session) ; Retained for older launchers.
  (let* ((parent-id (and parent-id (not (string-empty-p parent-id)) parent-id))
         (parent (and parent-id (rsr/agent-sessions--session-for-id parent-id)))
         (opener (and opener-id (not (string-empty-p opener-id))
                      (rsr/agent-sessions--session-for-id opener-id)))
         (cwd (and cwd (not (string-empty-p cwd))
                   (file-name-as-directory (expand-file-name cwd))))
         (attach (and attach (not (string-empty-p attach)) (expand-file-name attach)))
         (title (and title (not (string-empty-p title)) title))
         (name (if (or (null name) (string-empty-p name)) "session" name))
         (env (and env (split-string env "\n" t))))
    (cond
     ((and parent-id (null parent))
      (format "No Emacs terminal registered for session id %s" parent-id))
     ((or (null cwd) (not (file-directory-p cwd)))
      (format "No such directory for the session: %s" (or cwd "")))
     ((and attach (not (file-exists-p attach)))
      (format "No file to attach at %s" attach))
     ((string-empty-p (string-trim (or command "")))
      "Refusing to open a session with an empty command")
     (t
      (let ((buf (rsr/agent-sessions--save-window-excursion
                   (let* ((default-directory cwd)
                          (rsr/agent-sessions-terminal 'keel)
                          (rsr/agent-workspace--landing-override
                           (rsr/agent-workspace--landing-for
                            (and parent (rsr/agent-workspace--session-key parent))
                            (and opener (rsr/agent-workspace--session-key opener))))
                          (rsr/agent-workspace--restoring t)
                         (rsr/agent-sessions--open-options
                          (list :name name :silent t))
                         (rsr/agent-sessions--extra-terminal-env
                          (append env
                                  (and parent-id
                                       (list (format "EMACS_AGENT_PARENT=%s" parent-id))))))
                     (condition-case err
                         (rsr/agent-sessions--create-terminal cwd name)
                       (error (error-message-string err)))))))
        (cond
         ((stringp buf) buf)
         ((not (buffer-live-p buf)) "Could not create a terminal for the session")
         (t
          (let ((parent-sid (and parent (plist-get parent :agent-session-id)))
                (child-id (buffer-local-value 'rsr/agent-session-id buf)))
            (with-current-buffer buf
              (when parent-sid
                (setq-local rsr/agent-session--branched-from
                            (cons parent-sid
                                  (rsr/agent-sessions--session-short-label parent))))
              (when title
                (setq-local rsr/agent-session-title-override title)))
            ;; The brief is what the session was told; it is a plain `file'
            ;; attachment of its row, not an unread item: nothing was sent.
            (when attach
              (rsr/agent-sessions--share-attach
               child-id "file" attach (or attach-label "brief") nil nil 'attachment))
            (rsr/agent-sessions--terminal-send buf command)
            (rsr/agent-sessions--refresh-if-visible)
            (format "Opened %s %s"
                    (buffer-local-value 'rsr/agent-keel--id buf)
                    child-id)))))))))

(defun rsr/agent-orchestration--logged-recipient (value &optional by-agent-session)
  "Return the most recent resumable session matching VALUE.
Match an agent session id when BY-AGENT-SESSION is non-nil, otherwise a
terminal id."
  (when-let ((row (car (sqlite-select
                        (rsr/agent-sessions--db)
                        (concat
                         "SELECT agent_type, agent_sid, worktree, title
                           FROM sessions
                          WHERE " (if by-agent-session "agent_sid" "emacs_sid") " = ?
                            AND agent_type IS NOT NULL
                            AND agent_sid IS NOT NULL
                          ORDER BY opened_at DESC, id DESC
                          LIMIT 1")
                        (list value)))))
    (pcase-let ((`(,agent-type ,agent-sid ,worktree ,title) row))
      (list :agent-type agent-type :agent-session-id agent-sid
            :worktree worktree :worktree-path worktree :title title))))

(defun rsr/agent-orchestration--link-recipient (address)
  "Return resumable session metadata encoded by agent-session ADDRESS."
  (when (string-prefix-p "agent-session:" address)
    (pcase (rsr/agent-sessions--parse-session-link address)
      (`(,agent ,session-id ,worktree)
       (list :agent-type agent :agent-session-id session-id
             :worktree worktree :worktree-path worktree)))))

(defun rsr/agent-orchestration--live-session-recipient (session-id)
  "Resolve agent SESSION-ID to (TERMINAL-ID SESSION nil), or nil."
  (when-let* ((buf (rsr/agent-sessions--buffer-for-agent-session session-id))
              (id (buffer-local-value 'rsr/agent-session-id buf))
              (session (rsr/agent-sessions--session-for-id id)))
    (list id session nil)))

(defun rsr/agent-orchestration--resumable-recipient (address recipient)
  "Resolve RECIPIENT metadata to a live terminal or revival from ADDRESS."
  (when recipient
    (let ((key (rsr/agent-orchestration--mail-key address recipient)))
      (if-let ((current (rsr/agent-orchestration--live-id-for-key key)))
          (list current (rsr/agent-sessions--session-for-id current) nil)
        (list address recipient t)))))

(defun rsr/agent-orchestration--resolve-recipient (address)
  "Resolve ADDRESS to (CURRENT-ID SESSION REVIVE-P), or nil.
ADDRESS may be a terminal id, raw agent session id, or `agent-session:' link."
  (or (when-let ((session (rsr/agent-sessions--session-for-id address)))
        (list address session nil))
      (when-let ((link (rsr/agent-orchestration--link-recipient address)))
        (or (rsr/agent-orchestration--live-session-recipient
             (plist-get link :agent-session-id))
            (rsr/agent-orchestration--resumable-recipient address link)))
      (rsr/agent-orchestration--live-session-recipient address)
      (rsr/agent-orchestration--resumable-recipient
       address (rsr/agent-orchestration--logged-recipient address))
      (rsr/agent-orchestration--resumable-recipient
       address (rsr/agent-orchestration--logged-recipient address t))))

(defun rsr/agent-orchestration--restart-pending-p (recipient)
  "Non-nil when `R' is already restarting RECIPIENT's lost terminal."
  (when-let* ((lost (rsr/agent-keel-lost-for-agent
                     (plist-get recipient :agent-session-id))))
    (member (plist-get lost :owner-id) rsr/agent-keel--restarting)))

(defun rsr/agent-orchestration--revive-recipient
    (coordinator-id coordinator recipient message)
  "Resume RECIPIENT as COORDINATOR-ID's child and submit MESSAGE.
A recipient lost with the owner is restarted in place of its not-running
row (`rsr/agent-keel-restart-lost').  Return the new terminal id."
  (let* ((prompt (concat "$orca (/orca) agent mail revived this session.\n\n"
                         (rsr/agent-orchestration--format-message message)))
         (env (list "EMACS_AGENT_ROLE=worker"
                    (format "EMACS_AGENT_COORDINATOR=%s" coordinator-id)))
         (lost (rsr/agent-keel-lost-for-agent
                (plist-get recipient :agent-session-id)))
         (title (or (plist-get recipient :title)
                    (and lost (plist-get lost :title))))
         (buf
          (if lost
              (let ((owner-id (plist-get lost :owner-id)))
                (when (member owner-id rsr/agent-keel--restarting)
                  (error "Could not revive %s: R is restarting it" title))
                (push owner-id rsr/agent-keel--restarting)
                (let ((result
                       (unwind-protect
                           (let ((rsr/agent-sessions--extra-terminal-env env))
                             (rsr/agent-keel-restart-lost lost prompt))
                         (setq rsr/agent-keel--restarting
                               (delete owner-id rsr/agent-keel--restarting)))))
                  (unless (car result)
                    (error "Could not revive %s: %s" title (cdr result)))
                  (rsr/agent-keel--buffer-for-owner-id (car result))))
            (rsr/agent-sessions--save-window-excursion
              (let ((rsr/agent-sessions--extra-terminal-env env))
                (rsr/agent-session-start
                 (plist-get recipient :worktree-path)
                 (plist-get recipient :agent-type)
                 (plist-get recipient :agent-session-id)
                 prompt)))))
         (id (and (buffer-live-p buf)
                  (buffer-local-value 'rsr/agent-session-id buf))))
    (unless id
      (error "Could not create a terminal for the revived session"))
    (rsr/agent-orchestration--mark-worker
     buf coordinator-id coordinator title)
    id))

(defun rsr/agent-orchestration--store-message (id message)
  "Record MESSAGE in terminal ID's in-memory and durable mailboxes."
  (plist-put message :to id)
  (rsr/agent-orchestration--mail-insert message)
  (puthash id (append (rsr/agent-orchestration--messages id) (list message))
           rsr/agent-orchestration--mail))

(defun rsr/agent-orchestration-send (from-id to type subject body files report)
  "Send a message from FROM-ID to TO, reviving a killed recipient if needed."
  (let ((type (if (or (null type) (string-empty-p type)) "status" type))
        (sender (rsr/agent-sessions--session-for-id from-id)))
    (cond
     ((null sender)
      (format "No Emacs terminal registered for session id %s" from-id))
     ((not (member type rsr/agent-orchestration-message-types))
      (format "Unknown message type `%s'; known types: %s" type
              (string-join rsr/agent-orchestration-message-types ", ")))
     ((or (null to) (string-empty-p to))
      "A message needs a --to (an Emacs terminal id)")
     ((or (null subject) (string-empty-p (string-trim subject)))
      "A message needs a --subject")
     (t
      (if-let ((resolved (rsr/agent-orchestration--resolve-recipient to)))
          (pcase-let* ((`(,current-id ,recipient ,revive-p) resolved)
                       (msg (list :id (rsr/agent-orchestration--next-id "msg")
                                  :from from-id
                                  :from-key (rsr/agent-orchestration--mail-key
                                             from-id sender)
                                  :from-label (rsr/agent-sessions--session-short-label
                                               sender)
                                  :to current-id
                                  :to-key (rsr/agent-orchestration--mail-key
                                           current-id recipient)
                                  :type type :subject (string-trim subject)
                                  :body (or body "") :files (or files "")
                                  :report (or report "")
                                  :sent-at (rsr/agent-sessions--now) :read nil)))
            (condition-case err
                (if (and revive-p
                         (rsr/agent-orchestration--restart-pending-p recipient))
                    ;; A second start would duplicate the agent.  Filed under
                    ;; its session key, the mail reaches the restarted terminal
                    ;; at its first hook, as `R''s mail always does.
                    (progn
                      (rsr/agent-orchestration--mail-insert msg)
                      (format "Sent %s to %s (held: R is restarting it; it reads the mail once it is back)"
                              type to))
                  (progn
                    (when revive-p
                      (setq current-id
                            (rsr/agent-orchestration--revive-recipient
                             from-id sender recipient msg)))
                    (rsr/agent-orchestration--store-message current-id msg)
                    (let ((delivery
                           (if revive-p
                               (progn
                                 (rsr/agent-orchestration--consume (list msg))
                                 'revived)
                             (rsr/agent-orchestration-deliver current-id))))
                      (rsr/agent-sessions--refresh-if-visible)
                      (concat
                       (format "Sent %s to %s" type to)
                       (let ((details nil))
                         (when revive-p
                           (push (format "revived as %s" current-id) details))
                         (when (and (not revive-p) (not (equal current-id to)))
                           (push (format "routed to %s" current-id) details))
                         (pcase delivery
                           ('queued (push "queued into agent" details))
                           ('delivered (push "delivered to idle agent" details)))
                         (if details
                             (format " (%s)" (string-join (nreverse details) "; "))
                           ""))))))
              (error (format "Could not send to recipient %s%s: %s"
                             to (if revive-p " while reviving it" "")
                             (error-message-string err)))))
        (format "No live or resumable agent session for recipient %s" to))))))

(defun rsr/agent-orchestration-check (id types consume)
  "Return ID's unread mail, marking it read unless CONSUME is nil.
TYPES is a comma-separated filter or nil."
  (if (null (rsr/agent-sessions--session-for-id id))
      (format "No Emacs terminal registered for session id %s" id)
    (rsr/agent-orchestration--hydrate id)
    (let* ((filter (and types (not (string-empty-p types))
                        (split-string types "," t "[ \t]+")))
           (unknown (seq-remove
                     (lambda (candidate)
                       (member candidate rsr/agent-orchestration-message-types))
                     (or filter '()))))
      (if unknown
          (format "Unknown message type(s) in --types: %s" (string-join unknown ", "))
        (let ((pending (rsr/agent-orchestration--pending id filter)))
          (when consume (rsr/agent-orchestration--consume pending))
          (when pending (rsr/agent-sessions--refresh-if-visible))
          (rsr/agent-orchestration--format-messages pending))))))

(defun rsr/agent-orchestration-wait-check (id types &optional interval)
  "Consume and return all of ID's mail, stopping on TYPES.
The first output line is `wait: stop', `wait: continue', or `wait: error'.
TYPES only controls the stop decision; every pending message is returned and
consumed in the same snapshot so progress cannot become stale or race a later
terminal message.  INTERVAL is the seconds until the next poll: until two of
them (and a margin) pass, `rsr/agent-orchestration-deliver' holds ID's mail for
this wait.  A poll that stops the wait releases the hold."
  (if (null (rsr/agent-sessions--session-for-id id))
      (format "wait: error\nNo Emacs terminal registered for session id %s" id)
    (rsr/agent-orchestration--hydrate id)
    (let* ((filter (and types (not (string-empty-p types))
                        (split-string types "," t "[ \t]+")))
           (unknown (seq-remove
                     (lambda (candidate)
                       (member candidate rsr/agent-orchestration-message-types))
                     (or filter '())))
           (pending (rsr/agent-orchestration--pending id)))
      (if unknown
          (format "wait: error\nUnknown message type(s) in --types: %s"
                  (string-join unknown ", "))
        (let ((stop (and pending
                         (or (null filter)
                             (seq-some (lambda (message)
                                         (member (plist-get message :type) filter))
                                       pending)))))
          (rsr/agent-orchestration--consume pending)
          (if stop
              (remhash id rsr/agent-orchestration--waiting)
            (puthash id (+ (float-time) (* 2 (or interval 3)) 2)
                     rsr/agent-orchestration--waiting))
          (when pending (rsr/agent-sessions--refresh-if-visible))
          (concat (if stop "wait: stop\n" "wait: continue\n")
                  (rsr/agent-orchestration--format-messages pending)))))))

(defun rsr/agent-orchestration-list (id)
  "Describe the workers ID spawned, and ID's own coordinator if it has one."
  (if (null (rsr/agent-sessions--session-for-id id))
      (format "No Emacs terminal registered for session id %s" id)
    (let* ((entries (rsr/agent-sessions--live-entries))
           (mine (seq-filter
                  (lambda (entry)
                    (let ((buf (plist-get (plist-get entry :session) :buffer)))
                      (and (buffer-live-p buf)
                           (equal id (buffer-local-value
                                      'rsr/agent-orchestration-coordinator buf)))))
                  entries))
           (buf (plist-get (rsr/agent-sessions--session-for-id id) :buffer))
           (my-coordinator (and (buffer-live-p buf)
                                (buffer-local-value
                                 'rsr/agent-orchestration-coordinator buf))))
      (concat
       (if my-coordinator (format "your coordinator: %s\n" my-coordinator) "")
       (format "workers: %d\n" (length mine))
       (mapconcat
        (lambda (entry)
          (let* ((wid (plist-get entry :id))
                 (session (plist-get entry :session))
                 (unread (rsr/agent-orchestration--pending-count wid)))
            (format "%s  %-7s %-15s %s%s\n"
                    wid
                    (plist-get session :agent-type)
                    (plist-get session :status)
                    (or (plist-get entry :title) "")
                    (if (> unread 0) (format "  (%d unread for it)" unread) ""))))
        mine "")))))

(defun rsr/agent-orchestration-worktrees (id)
  "List the worktrees of ID's repo with what is running in each.
Reads git rather than the render path's cache: the caller is about to allocate
a worktree, and a cache that predates the last `git worktree add' would hand
out one that is already taken — or hide one that just became available."
  (let ((session (rsr/agent-sessions--session-for-id id)))
    (if (null session)
        (format "No Emacs terminal registered for session id %s" id)
      (let* ((root (or (plist-get session :repo-root)
                       (let ((buf (plist-get session :buffer)))
                         (and (buffer-live-p buf)
                              (plist-get (rsr/agent-sessions--buffer-repo-info buf)
                                         :repo-root)))))
             (worktrees (and root (rsr/agent-sessions--compute-worktrees root)))
             (entries (rsr/agent-sessions--live-entries)))
        (if (null worktrees)
            "Not inside a git repository Emacs knows about"
          (concat
           (format "repo: %s\n" (abbreviate-file-name root))
           (mapconcat
            (lambda (wt)
              (let* ((path (plist-get wt :path))
                     (canon (rsr/agent-sessions--canonical-path path))
                     (busy (seq-filter
                            (lambda (entry)
                              (equal canon (rsr/agent-sessions--canonical-path
                                            (plist-get (plist-get entry :session)
                                                       :worktree-path))))
                            entries))
                     (dirty (let ((default-directory path))
                              (ignore-errors (magit-anything-modified-p)))))
                ;; A count rather than free/busy: several agents can share a
                ;; worktree when their writes do not overlap, so what the
                ;; caller needs is who is there, not our verdict on whether it
                ;; may use the place.
                (format "%-9s %-40s %-28s %-6s%s\n"
                        (format "%d agent%s" (length busy)
                                (if (= (length busy) 1) "" "s"))
                        (abbreviate-file-name path)
                        (plist-get wt :label)
                        (if dirty "dirty" "clean")
                        (if busy
                            (concat "  "
                                    (mapconcat
                                     (lambda (entry)
                                       (format "%s(%s)"
                                               (plist-get (plist-get entry :session) :agent-type)
                                               (plist-get (plist-get entry :session) :status)))
                                     busy " "))
                          ""))))
            worktrees "")))))))

;;;; Ending workers

(defun rsr/agent-orchestration--worker-of-p (buf coordinator-id)
  "Non-nil when terminal buffer BUF was spawned by COORDINATOR-ID.
The tag holds the id the coordinator had then, so an alias an Emacs restart
replaced counts when it still reaches the same buffer."
  (let ((tag (buffer-local-value 'rsr/agent-orchestration-coordinator buf)))
    (and tag
         (or (equal tag coordinator-id)
             (let ((coordinator (gethash coordinator-id rsr/agent-session-id->buffer)))
               (and (buffer-live-p coordinator)
                    (eq coordinator (gethash tag rsr/agent-session-id->buffer))))))))

(defun rsr/agent-orchestration--last-mail-type (id session)
  "The type of the last message the terminal ID (SESSION) sent, or nil.
Read from the mail record under both identities the sender could have been
filed under: its agent session id and its terminal id.  Only mail sent since
the terminal began counts: a revived worker carries the conversation's id, and
a `done' an earlier terminal of it sent is not this one's."
  (let ((buf (plist-get session :buffer)))
    (caar (sqlite-select
           (rsr/agent-sessions--db)
           "SELECT type FROM mail
             WHERE ((from_kind = 'terminal' AND from_key = ?)
                 OR (from_kind = 'session' AND from_key = ?))
               AND sent_at >= ?
             ORDER BY sent_at DESC, rowid DESC LIMIT 1"
           (list id (or (plist-get session :agent-session-id) "")
                 (if-let* (((buffer-live-p buf))
                           (born (buffer-local-value 'rsr/agent-session--created-at buf)))
                     (truncate (float-time born))
                   0))))))

(defun rsr/agent-orchestration--worktree-dirty-p (session)
  "Non-nil when SESSION's worktree has uncommitted or untracked changes.
A directory git does not know is not dirty: there is nothing in it to lose."
  (let ((dir (or (plist-get session :worktree-path)
                 (let ((buf (plist-get session :buffer)))
                   (and (buffer-live-p buf)
                        (buffer-local-value 'default-directory buf))))))
    (when (and dir (file-directory-p dir))
      (let ((default-directory (file-name-as-directory dir)))
        (with-temp-buffer
          (and (eq 0 (process-file "git" nil t nil "status" "--porcelain"))
               (> (buffer-size) 0)))))))

(defun rsr/agent-orchestration--kill-label (id session)
  "ID with the title of SESSION, for a message."
  (let ((title (rsr/agent-sessions--session-title session)))
    (if title (format "%s (%s)" id title) id)))

(defun rsr/agent-orchestration-kill (caller-id to force)
  "End the worker TO of CALLER-ID the way the dashboard's `k' does.
TO is an address as `send --to' reads it.  Refused, with a one-line reason,
when the terminal is CALLER-ID's own, or is not a worker CALLER-ID spawned
unless FORCE, or when the worker has not sent `done' and its worktree is not
clean unless FORCE.  Returns a string to print: \"Killed ...\" or the reason."
  (let* ((caller (rsr/agent-sessions--session-for-id caller-id))
         (session (and caller
                       (condition-case nil
                           (rsr/agent-sessions--session-for-address to)
                         (user-error nil))))
         (buf (plist-get session :buffer))
         (id (and (buffer-live-p buf)
                  (buffer-local-value 'rsr/agent-session-id buf)))
         (label (and id (rsr/agent-orchestration--kill-label id session))))
    (cond
     ((null caller)
      (format "No Emacs terminal registered for session id %s" caller-id))
     ((not (buffer-live-p buf))
      (format "No live terminal for %s (a not-running row goes with k in the dashboard)" to))
     ((eq buf (plist-get caller :buffer))
      (format "Refusing to kill %s: it is your own terminal" label))
     ((and (not force) (not (rsr/agent-orchestration--worker-of-p buf caller-id)))
      (format "Refusing to kill %s: it is not a worker you spawned (--force to end it anyway)"
              label))
     ((and (not force)
           (not (equal "done" (rsr/agent-orchestration--last-mail-type id session)))
           (rsr/agent-orchestration--worktree-dirty-p session))
      (format "Refusing to kill %s: it has not sent done and its worktree has uncommitted changes (--force to end it anyway)"
              label))
     (t
      (if-let* ((reason (rsr/agent-sessions-end-terminal buf)))
          (format "Refusing to kill %s: %s" label reason)
        (rsr/agent-sessions--refresh-if-visible)
        (format "Killed %s" label))))))

(defun rsr/agent-orchestration-kill-done (caller-id)
  "End every worker of CALLER-ID that has sent `done' and left its worktree clean.
Returns the lines to print: one per worker, `killed ID ...' or `skipped ID ...:
REASON', then a summary line."
  (if (null (rsr/agent-sessions--session-for-id caller-id))
      (format "No Emacs terminal registered for session id %s" caller-id)
    (let ((killed 0) (skipped 0) (lines nil))
      (dolist (entry (seq-filter
                      (lambda (entry)
                        (let ((buf (plist-get (plist-get entry :session) :buffer)))
                          (and (buffer-live-p buf)
                               (rsr/agent-orchestration--worker-of-p buf caller-id))))
                      (rsr/agent-sessions--live-entries)))
        (let* ((id (plist-get entry :id))
               (session (plist-get entry :session))
               (label (rsr/agent-orchestration--kill-label id session))
               (last (rsr/agent-orchestration--last-mail-type id session))
               (reason
                (cond
                 ((not (equal last "done"))
                  (format "has not sent done%s"
                          (if last (format " (last mail: %s)" last) "")))
                 ((rsr/agent-orchestration--worktree-dirty-p session)
                  "worktree not clean")
                 (t (rsr/agent-sessions-end-terminal
                     (plist-get session :buffer))))))
          (if reason
              (progn (cl-incf skipped)
                     (push (format "skipped %s: %s" label reason) lines))
            (cl-incf killed)
            (push (format "killed %s" label) lines))))
      (rsr/agent-sessions--refresh-if-visible)
      (concat (mapconcat (lambda (line) (concat line "\n")) (nreverse lines) "")
              (format "Done: killed %d, skipped %d" killed skipped)))))

(provide 'agent-sessions-orchestration)

;;; agent-sessions-orchestration.el ends here
