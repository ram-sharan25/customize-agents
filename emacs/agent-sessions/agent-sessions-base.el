;;; agent-sessions-base.el --- Config, paths, identity, options and data for agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
;; The keel backend was loaded before any of this code ran, when it all lived
;; in one file, so the modules after this one may name its functions and
;; variables.  It requires nothing from this package at load.
(require 'agent-sessions-keel)
(require 'agent-sessions-keel-layout)

(declare-function rsr/agent-sessions--refresh "agent-sessions-render")
(declare-function rsr/agent-sessions--session-worktree-name "agent-sessions-render")
(declare-function rsr/agent-sessions--session-branch "agent-sessions-render")
(declare-function rsr/agent-sessions-note-newline "agent-sessions-commands")
(declare-function rsr/agent-sessions-restore-filter-repo "agent-sessions-restore")
(declare-function rsr/agent-sessions--schedule-hook-refresh "agent-sessions-hooks")

;;; Personal values (~/.customize-agents/config)

(defconst rsr/agent-sessions-config-file
  "~/.customize-agents/config"
  "The personal-values file install.sh writes: KEY=value lines.")

(defconst rsr/agent-sessions--config-defaults
  '(("PLANS_DIR" . "~/agent-plans")
    ("NOTES_DIR" . "~/notes"))
  "Values used when the config file does not set a key.
The same table as scripts/ca-config and extensions/pi/lib/config.ts.")

(defun rsr/agent-sessions-config (key)
  "KEY's value in `rsr/agent-sessions-config-file', expanded, or its default.
Nil for a key that is neither set nor defaulted.  A value must start with
/ or ~/; it comes back absolute, without a trailing slash, as
scripts/ca-config prints it, and any other value is an error.  Read on each
call: it only feeds `defcustom' defaults, which are computed once."
  (let ((value (cdr (assoc key rsr/agent-sessions--config-defaults)))
        (file (expand-file-name rsr/agent-sessions-config-file)))
    (when (file-readable-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (re-search-forward
                (concat "^[ \t]*" (regexp-quote key) "[ \t]*=[ \t]*\\(.*?\\)[ \t]*$")
                nil t)
          (unless (string-empty-p (match-string 1))
            (setq value (match-string 1))))))
    (when value
      (unless (or (equal value "~") (string-prefix-p "~/" value)
                  (string-prefix-p "/" value))
        (error "%s in %s must start with / or ~/: %s" key file value))
      ;; `expand-file-name' keeps a leading // (POSIX leaves its meaning open).
      (replace-regexp-in-string "\\`//+" "/"
                                (directory-file-name (expand-file-name value))))))

(defun rsr/agent-sessions--config-default (key)
  "KEY's value for a `defcustom' default: as `rsr/agent-sessions-config'.
A value that function refuses is reported as a warning, and the built-in
default is used instead, so a mistake in the file does not stop the
package from loading."
  (condition-case err
      (rsr/agent-sessions-config key)
    (error
     (display-warning 'agent-sessions
                      (format "%s; using %s" (error-message-string err)
                              (cdr (assoc key rsr/agent-sessions--config-defaults))))
     (directory-file-name
      (expand-file-name (cdr (assoc key rsr/agent-sessions--config-defaults)))))))

;;; Per-redraw file memo

(defvar rsr/agent-sessions--file-memo nil
  "Hash table memoizing per-redraw path and git-file lookups, or nil.
Dynamically bound to a fresh hash table by `rsr/agent-sessions--with-file-memo'
for the duration of one render, picker build, or search snapshot build.")

(defconst rsr/agent-sessions--memo-miss (make-symbol "miss")
  "Sentinel distinguishing a cache miss from a memoized nil value.")

(defmacro rsr/agent-sessions--with-file-memo (&rest body)
  "Evaluate BODY with `rsr/agent-sessions--file-memo' bound to a hash table.
Reuses an already-bound outer table so nested callers share one pass."
  (declare (indent 0) (debug t))
  `(let ((rsr/agent-sessions--file-memo
          (or rsr/agent-sessions--file-memo
              (make-hash-table :test #'equal))))
     ,@body))

(defmacro rsr/agent-sessions--memoize (tag arg &rest body)
  "Memoize BODY under (TAG . ARG) while `rsr/agent-sessions--file-memo' is bound.
When unbound (nil), evaluate BODY directly."
  (declare (indent 2))
  (let ((memo (make-symbol "memo"))
        (key (make-symbol "key"))
        (cached (make-symbol "cached")))
    `(let ((,memo rsr/agent-sessions--file-memo))
       (if ,memo
           (let* ((,key (cons ,tag ,arg))
                  (,cached (gethash ,key ,memo rsr/agent-sessions--memo-miss)))
             (if (eq ,cached rsr/agent-sessions--memo-miss)
                 (puthash ,key (progn ,@body) ,memo)
               ,cached))
         (progn ,@body)))))

;;; Repository and window helpers

(defun rsr/agent-sessions--safe-name (string)
  "STRING made safe as a group name (`.', `:' and spaces become `-')."
  (replace-regexp-in-string "[.: ]" "-" string))

(defun rsr/agent-sessions--recorded-repo-name (main)
  "The repo name recorded in the git config of the main checkout MAIN, or nil.
A repo laid out as REPO/<branch>/ has its main checkout named after a branch,
so its name is kept as `agent-sessions.repo-name' rather than read from a
folder.  Reads `.git/config' rather than running git."
  (when main
    (let ((dir (file-name-as-directory (expand-file-name main))))
      (rsr/agent-sessions--memoize 'repo-name dir
        (with-temp-buffer
          (ignore-errors
            (insert-file-contents (expand-file-name ".git/config" dir)))
          (let ((case-fold-search t))
            (and (re-search-forward "^\\[agent-sessions\\][ \t]*$" nil t)
                 (let ((end (save-excursion
                              (if (re-search-forward "^\\[" nil t)
                                  (match-beginning 0)
                                (point-max)))))
                   (and (re-search-forward
                         "^[ \t]*repo-name[ \t]*=[ \t]*\\(.*?\\)[ \t]*$" end t)
                        (match-string-no-properties 1))))))))))

(defun rsr/agent-sessions--checkout (dir)
  "For DIR inside a git checkout, return (REPO WORKTREE ROOT MAIN), else nil.
REPO is the repository's name, WORKTREE nil for the main checkout and the
linked worktree's name otherwise, ROOT the checkout's top directory and MAIN
the main checkout's, which is ROOT outside a linked worktree.  Reads
the `.git' file of a linked worktree (\"gitdir: <main>/.git/worktrees/X\")
rather than running git.  A worktree folder named REPO-X is called X.  REPO
is the name recorded by `rsr/agent-sessions--recorded-repo-name' when there is one."
  (when-let ((root (locate-dominating-file dir ".git")))
    (let* ((root (file-name-as-directory (expand-file-name root)))
           (dotgit (expand-file-name ".git" root))
           (folder (file-name-nondirectory (directory-file-name root))))
      (if (file-directory-p dotgit)
          (list (or (rsr/agent-sessions--recorded-repo-name root) folder) nil root root)
        (let* ((gitdir (with-temp-buffer
                         (ignore-errors (insert-file-contents dotgit))
                         (and (re-search-forward "^gitdir: *\\(.+\\)$" nil t)
                              (expand-file-name (match-string 1) root))))
               (main (and gitdir
                          (string-match "\\`\\(.*\\)/\\.git/worktrees/[^/]+/?\\'" gitdir)
                          (match-string 1 gitdir))))
          (if (not main)
              ;; A submodule or other `.git' file: a checkout of its own.
              (list folder nil root root)
            (let ((repo (or (rsr/agent-sessions--recorded-repo-name main)
                            (file-name-nondirectory (directory-file-name main)))))
              (list repo
                    (if (and (string-prefix-p (concat repo "-") folder)
                             (> (length folder) (1+ (length repo))))
                        (substring folder (1+ (length repo)))
                      folder)
                    root
                    (file-name-as-directory main)))))))))

(defconst rsr/agent-sessions-other-window-action
  '((display-buffer-reuse-window
     rsr/agent-sessions--display-buffer-in-selected-window
     display-buffer-use-some-window)
    (inhibit-same-window . t)
    (some-window . mru))
  "How a session, its file or its link is shown from the dashboard.
Reuse a window already showing the buffer, else replace the most recently used
other window; never split.  The dashboard sits in a side window, which
`display-buffer' will not reuse, so its default action split the frame anew
on every open.  From an ordinary window with no other beside it (a
notification click, an Org link, a new terminal), there is no other window,
so the selected one is used rather than split.")

(defun rsr/agent-sessions--pane-window-p (window)
  "Non-nil when a pane or file may be shown in WINDOW: live, and not a minibuffer.
The one rule behind every place agent-sessions or keel puts a buffer in a
window.  A buffer put in the active minibuffer window hides the prompt, and
stays there until a restore without DONT-SET-MINIWINDOW, or a hand, puts the
prompt's own buffer back."
  (and (window-live-p window) (not (window-minibuffer-p window))))

(defun rsr/agent-sessions--buffer-window (buffer &optional all-frames)
  "A window showing BUFFER that is not a minibuffer window, or nil.
Like `get-buffer-window' (the selected window first, ALL-FRAMES the same), but
a minibuffer window showing BUFFER does not count as BUFFER being on screen."
  (let ((selected (selected-window)))
    (if (and (eq (window-buffer selected) buffer)
             (rsr/agent-sessions--pane-window-p selected))
        selected
      (car (get-buffer-window-list buffer 'nomini all-frames)))))

(defun rsr/agent-sessions--window-for-pane (&optional window)
  "The window to show a pane in, starting from WINDOW (default the selected one).
WINDOW itself when it is an ordinary window, neither a minibuffer nor a side
window.  From a minibuffer window (selected while a prompt is up) the window
the minibuffer was entered from, if that is ordinary; else the first window of
the frame that is ordinary and not dedicated.  Nil when the frame has none."
  (let* ((window (or window (selected-window)))
         (usable (lambda (w) (and (rsr/agent-sessions--pane-window-p w)
                                  (not (window-parameter w 'window-side)))))
         (origin (if (window-minibuffer-p window) (minibuffer-selected-window) window)))
    (if (funcall usable origin)
        origin
      (seq-find (lambda (other) (and (funcall usable other)
                                     (not (window-dedicated-p other))))
                (window-list (window-frame (if (window-live-p origin) origin window))
                             'nomini)))))

(defun rsr/agent-sessions--put-buffer (window buffer)
  "Show BUFFER in WINDOW, as `set-window-buffer', but never in a minibuffer window.
Signals an error for one, so a caller that picked its window wrongly fails
where it did, rather than hiding a prompt."
  (unless (rsr/agent-sessions--pane-window-p window)
    (error "agent-sessions: refusing to put %s in %s"
           (buffer-name buffer)
           (if (window-live-p window) "a minibuffer window" "a dead window")))
  (set-window-buffer window buffer))

;; A window configuration restored without DONT-SET-MINIWINDOW (what
;; `save-window-excursion' does) writes the buffer it saved for the minibuffer
;; window into the ACTIVE minibuffer window, hiding the prompt: a timer that
;; wraps a terminal open in it, firing while a prompt is up, restores the echo
;; area's buffer, or a pane that was ever in that window, over the prompt.

(defun rsr/agent-sessions--call-with-window-excursion (fn)
  "Call FN, then put the windows back as they were, minibuffer window excepted.
Like `save-window-excursion', but the restore leaves the minibuffer window's
buffer alone, so a prompt that opened meanwhile stays visible."
  (let ((configuration (current-window-configuration)))
    (unwind-protect (funcall fn)
      (set-window-configuration configuration nil t))))

(defmacro rsr/agent-sessions--save-window-excursion (&rest body)
  "Run BODY, then restore the windows but not the minibuffer window's buffer.
Every timer or background action that shows a terminal uses this, not
`save-window-excursion'."
  (declare (indent 0) (debug t))
  `(rsr/agent-sessions--call-with-window-excursion (lambda () ,@body)))

;; A tripwire for what the placement rules cannot see: the C-level restore
;; above, from code outside this package, and anything else that leaves a pane
;; in the active minibuffer window.  It puts the prompt's own buffer back and
;; keeps the evidence (the command, the keys, a backtrace) in
;; `rsr/agent-sessions--minibuffer-trips'.

(defvar rsr/agent-sessions--minibuffer-trips nil
  "The newest-first record of panes found in a minibuffer window and put back.
Each entry is a plist (:time :buffer :command :last-command :keys :backtrace).")

(defun rsr/agent-sessions--guard-minibuffer-window (&rest _)
  "Put the prompt's buffer back when a pane has taken the active minibuffer window.
Run after `set-window-configuration' and from `window-buffer-change-functions'.
Silent when all is well.  The repair comes first and the evidence after, each
guarded: this is global advice on a core primitive, and an error here would
reach every caller of it, or drop the hook from redisplay.  (A tty Emacs
signalled from `backtrace' once, before the repair ran.)  Only the advice path
sees the caller; the hook runs from redisplay, at the next window change, so
its record names the redisplay's command, not who put the pane there."
  (condition-case nil
      (when-let* ((mini (active-minibuffer-window))
                  (buffer (window-buffer mini))
                  ((and (not (minibufferp buffer)) (rsr/agent-keel-pane-p buffer)))
                  (own (get-buffer (format " *Minibuf-%d*" (minibuffer-depth)))))
        (set-window-buffer mini own)
        (ignore-errors
          (push (list :time (current-time-string) :buffer (buffer-name buffer)
                      :command this-command :last-command last-command
                      :keys (ignore-errors (key-description (recent-keys)))
                      :backtrace (ignore-errors (with-output-to-string (backtrace))))
                rsr/agent-sessions--minibuffer-trips)
          (setq rsr/agent-sessions--minibuffer-trips
                (seq-take rsr/agent-sessions--minibuffer-trips 20)))
        (ignore-errors
          ;; Not `minibuffer-message': it sits out its 2 s timeout, nested
          ;; inside redisplay or the caller of `set-window-configuration'.
          (message "agent-sessions: %s was in the minibuffer window; prompt put back"
                   (buffer-name buffer))))
    (error nil)))

(defun rsr/agent-sessions--install-minibuffer-tripwire ()
  "Install the tripwire; idempotent.
Advising the primitive `set-window-configuration' needs no trampoline unless
the Emacs is native-compiled, where one is built if a compiler is available."
  (advice-add 'set-window-configuration :after #'rsr/agent-sessions--guard-minibuffer-window)
  (add-hook 'window-buffer-change-functions #'rsr/agent-sessions--guard-minibuffer-window))

(defun rsr/agent-sessions--remove-minibuffer-tripwire ()
  "Remove the tripwire: a stale advice would call a function that is gone."
  (advice-remove 'set-window-configuration #'rsr/agent-sessions--guard-minibuffer-window)
  (remove-hook 'window-buffer-change-functions #'rsr/agent-sessions--guard-minibuffer-window))

(defun agent-sessions-base-unload-function ()
  "Remove what loading this file installed in Emacs itself."
  (rsr/agent-sessions--remove-minibuffer-tripwire)
  nil)

(rsr/agent-sessions--install-minibuffer-tripwire)

(defun rsr/agent-sessions--display-buffer-in-selected-window (buffer alist)
  "`display-buffer' action: the selected window, when nothing else will do.
That is when it already shows BUFFER, or is the only ordinary window in the
frame.  `inhibit-same-window' would otherwise put a second copy of BUFFER
beside it, or split it.  The dashboard's side window is never used."
  (let ((window (selected-window)))
    (when (and (not (window-parameter window 'window-side))
               (not (window-dedicated-p window))
               (rsr/agent-sessions--pane-window-p window)
               (or (eq (window-buffer window) buffer)
                   (not (get-mru-window nil nil t))))
      (window--display-buffer buffer window 'reuse alist))))

(defconst rsr/agent-sessions--dir
  (file-name-directory (or load-file-name buffer-file-name
                           (locate-library "agent-sessions") default-directory))
  "Directory this package lives in; its hook forwarder scripts sit beside it.")

(defconst rsr/agent-sessions--bin-dir
  (expand-file-name "bin" rsr/agent-sessions--dir)
  "Directory of the commands an agent may run from inside a session terminal.
Placed on the PATH of every session terminal, so `emacs-share' is simply there
— nothing for the user to install and nothing for the agent to locate.")

(defvar rsr/agent-sessions--extra-terminal-env nil
  "Extra `VAR=VALUE' strings to inject into the next terminal created.
Bound around a terminal-creating call.  It exists because the environment is
assembled by the vterm/eat advice, deep inside those packages' own internals,
so there is no argument to thread through: see `rsr/agent-orchestration-spawn',
the only binder.  A worker learns its role and its coordinator from the
environment rather than from its launch command because the id it is addressed
by is minted by that same advice, and so is not known to the caller yet.")

(defvar rsr/agent-sessions--open-options nil
  "Options for the next terminal a backend opens.
A plist: `:name' names the terminal; `:silent' non-nil skips showing it in
Emacs afterwards.  Bound around a
terminal-creating call, for the reason `rsr/agent-sessions--extra-terminal-env'
is: the backend is reached through `rsr/agent-sessions--create-terminal',
which has no argument to carry them.  See `rsr/agent-sessions-launch-spawn'.")

(defun rsr/agent-sessions--terminal-environment (id)
  "Environment entries to inject into a session terminal identified by ID.
The PATH entry is built from the PATH the terminal was going to inherit anyway
\(`process-environment' is what the subprocess gets), so this is strictly
additive.  Assembling one from anywhere else could silently *shrink* the
shell's PATH, which is the failure mode worth designing away here."
  (append (list (format "EMACS_AGENT_SESSION_ID=%s" id)
                (format "AGENT_DEFAULT=%s" (rsr/agent-sessions-select-agent))
                (format "PATH=%s%s%s" rsr/agent-sessions--bin-dir path-separator
                        (or (getenv "PATH") "")))
          rsr/agent-sessions--extra-terminal-env))

(defvar rsr/agent-session-id->buffer (make-hash-table :test 'equal)
  "Session id -> vterm buffer, populated for every vterm buffer at creation.")

(defvar rsr/agent-sessions (make-hash-table :test 'equal)
  "Session id -> plist of live agent state and its terminal buffer.
Includes agent identity, hook status, repo/worktree, and Claude's most recently
submitted prompt when its `UserPromptSubmit' hook provided one.
Populated lazily: an entry only exists once a hook event has fired for it.")

(defvar rsr/agent-session-counter 0)

(defconst rsr/agent-orchestration-message-types
  '("status" "done" "blocked" "question" "answer")
  "The types an inter-agent message may carry.
Deliberately short: `done' is the one an orchestrator waits on, `blocked' and
`question' are the two ways a worker stops short of it, `answer' closes a
question or replies to later mail delivered to a resting worker, and `status'
is everything else.  A larger vocabulary would have to earn itself by changing
what some command *does*, not just what a row says.")

(defconst rsr/agent-orchestration-actionable-message-types
  '("done" "blocked" "question" "answer")
  "Mail types important enough to steer a running Codex turn.
Plain `status' mail waits for the recipient to become idle, unless actionable
mail is queued with it, so progress chatter cannot repeatedly steer active
work and earlier context still stays ordered with the actionable message.")

(defvar rsr/agent-orchestration--mail (make-hash-table :test 'equal)
  "Recipient terminal id -> list of message plists, oldest first.
A message is (:id :from :from-key :from-label :to :to-key :type :subject :body
:files :report :sent-at :read).

This is the working copy, keyed the way mail is *addressed* at runtime; the
record is the `mail' table, keyed by durable identity.  Both exist because they
answer different questions: the render path reads this one (it must never touch
the database), and a session that outlives this Emacs is found again through the
other.  Filled from the database by `rsr/agent-orchestration--hydrate' when a
session's identity becomes known, and dropped for a terminal when it is killed
\(`rsr/agent-session--cleanup') — dropping the working copy, never the record.")

(defvar rsr/agent-orchestration--waiting (make-hash-table :test 'equal)
  "Terminal id -> the time until which its `emacs-agent wait' counts as polling.
Each wait poll pushes the time forward; `rsr/agent-orchestration-deliver' leaves
mail unread until it passes, so the wait collects the mail instead of the
conversation receiving it while the wait polls on.")

(defvar rsr/agent-orchestration--counter 0
  "Source of message and brief ids within this Emacs.")

(defvar-local rsr/agent-orchestration-coordinator nil
  "Terminal id of the agent that spawned this one, when it was spawned by one.
Set on the worker's buffer at spawn, which is what `emacs-agent list' reads to
answer \"whose workers are these\" without consulting the message log.")

(defvar-local rsr/agent-session-id nil
  "Unique id injected into this vterm buffer's shell environment, if any.")

(defvar-local rsr/agent-session--created-at nil
  "When this terminal buffer was created; the dashboard's stable sort key.
Lives on the buffer rather than in the session plist because the plist is
rebuilt from scratch on every hook event, and because plain terminals that
have never fired a hook need the same key.  See
`rsr/agent-sessions--sort-entries'.")

(defvar-local rsr/agent-session--viewed-at nil
  "When the user most recently selected this terminal buffer.
Used to order the agent picker shown by `rsr/agent-sessions-send-region',
and as the history `rsr/agent-sessions-visit-last-agent' goes back through.")

(defvar rsr/agent-sessions--last-focused-buffer nil
  "Buffer seen by the previous focus-hook run.
This distinguishes actually selecting a terminal from hook runs caused by
output arriving in a terminal that was already selected.")

(defvar-local rsr/agent-session--resuming-session-id nil
  "Agent session id this terminal was opened to resume.
This bridges startup until the agent's first hook confirms its identity, so a
message addressed through an older terminal can find this live replacement.")

(defvar-local rsr/agent-session--folder-id nil
  "Folder chosen for this terminal before or between agent session ids.")

(defconst rsr/agent-sessions-buffer-name "*Agent Sessions*")
(defconst rsr/agent-sessions-working-view-buffer-name "*agent-sessions: working*")

(defgroup rsr/agent-sessions nil
  "Dashboard of agent sessions running in terminals."
  :group 'tools)

(defcustom rsr/agent-sessions-default-agent 'claude
  "Default agent for fresh sessions: `claude' or `pi'.
Set this in local.el before loading the package.  A prefix argument on
agent-launching commands selects the other agent.  Explicit agent choices
and existing-session identities are never changed by this preference."
  :type '(choice (const claude) (const pi))
  :group 'rsr/agent-sessions)

(defun rsr/agent-sessions-select-agent (&optional alternate)
  "Return the default agent name, or the other agent when ALTERNATE is non-nil."
  (unless (memq rsr/agent-sessions-default-agent '(claude pi))
    (user-error "Invalid default agent: %S (expected claude or pi)"
                rsr/agent-sessions-default-agent))
  (symbol-name (if alternate
                   (if (eq rsr/agent-sessions-default-agent 'pi) 'claude 'pi)
                 rsr/agent-sessions-default-agent)))

(defcustom rsr/agent-sessions-terminal 'vterm
  "Terminal emulator backend used for agent sessions.
One of `vterm', `eat', `ghostel' or `keel'.  Only the selected package
needs to be installed; it is loaded lazily the first time a session terminal is created.
`keel' runs each terminal under the keel owner and shows it in a ghostel pane;
see agent-sessions-keel.el."
  :type '(choice (const :tag "vterm" vterm)
                 (const :tag "eat" eat)
                 (const :tag "ghostel" ghostel)
                 (const :tag "keel" keel)))

(defcustom rsr/agent-session-notify-on-attention t
  "When non-nil, show a desktop notification when a session needs attention.
The notification fires only on the transition into `needs-attention'/`error',
not on every hook event, so a session that stays waiting is announced once."
  :type 'boolean)

(defcustom rsr/agent-sessions-icons t
  "When non-nil, start each dashboard line with an icon saying what it is.
Icons come from `nerd-icons' and are left out when it is not installed."
  :type 'boolean
  :group 'rsr/agent-sessions)

(defcustom rsr/agent-sessions-display-side 'left
  "Side of the frame `rsr/agent-sessions-list' opens the dashboard on.
A side window stays put while other buffers come and go, so the dashboard can
sit beside the work.  nil opens it in an ordinary window via `pop-to-buffer'."
  :type '(choice (const left) (const right) (const top) (const bottom)
                 (const :tag "Ordinary window" nil))
  :group 'rsr/agent-sessions)

(defcustom rsr/agent-sessions-window-width 45
  "Width in columns of the dashboard's side window on the left or right."
  :type 'integer
  :group 'rsr/agent-sessions)

(defvar rsr/agent-sessions--window-width nil
  "Width the dashboard's side window last had in this Emacs, or nil.
Reopening the dashboard uses it, so a width set by hand survives closing it;
a new Emacs starts again from `rsr/agent-sessions-window-width'.")

(defcustom rsr/agent-sessions-worktree-label 'branch
  "What a worktree is shown as after its `@': its branch or its folder name.
A branch label falls back to the folder name on a detached HEAD."
  :type '(choice (const branch) (const folder))
  :group 'rsr/agent-sessions)

(defconst rsr/agent-session-status-alist
  '((claude . ((SessionStart . stopped)
               (Stop . needs-attention)
               (StopFailure . error)
               (PermissionRequest . needs-attention)
               (TeammateIdle . needs-attention)
               (UserPromptSubmit . running)))
    (codex . ((Stop . needs-attention)
              (PermissionRequest . needs-attention)
              (UserPromptSubmit . running)
              (agent-turn-complete . needs-attention)))
    (pi . ((SessionStart . stopped)
           (Stop . needs-attention)
           (StopFailure . error)
           (UserPromptSubmit . running)))
    (agy . ((SessionStart . stopped)
            (PreInvocation . running)
            (Stop . needs-attention))))
  "Per-agent hook/notify event name -> status.
Events not listed here (PreToolUse, PostToolUse, SubagentStart/Stop, etc.)
leave a session's existing status unchanged rather than resetting it — hook
invocations are independent async processes with no delivery ordering
guarantee, so an informational event can arrive after Stop/PermissionRequest
and must not clobber the needs-attention state those set.  SessionStart maps
to `stopped', never `running': pi and Claude fire it when the TUI opens at an
idle prompt (and Claude on --resume), so a brand-new session would otherwise
fall through to the `running' default in `rsr/agent-hook-notify' and read as
mid-turn while sitting at its prompt.  No entry for Codex — its SessionStart
fires lazily on the first prompt, in the same instant as UserPromptSubmit, so
mapping it would risk clobbering `running' under unordered delivery.  agy has
no prompt event; `PreInvocation' (before each model call) marks the turn.")

(defun rsr/agent-session--status-for (agent-type event-name)
  "Return the status EVENT-NAME maps to, or nil if it shouldn't change status."
  (cdr (assq (intern event-name)
             (alist-get (intern agent-type) rsr/agent-session-status-alist))))

(defconst rsr/agent-session-program-status-alist
  '((working . running)
    (blocked . needs-attention)
    (done . needs-attention)
    (error . error)
    (idle . stopped))
  "OSC 7501 record state -> status.
The other source of a session's status, beside the hooks
(`rsr/agent-session-status-alist').  A program reports its own state in its
terminal's output with OSC 7501, and ghostel, which draws every keel pane,
keeps the reports as records (`ghostel-program-status'); the root record, id
\"\", is the program's own.  Where a terminal has one it is the status: the
reports arrive in output order, so no straggler can clobber them.  The record
also keeps what the status leaves out (the kind of block, done apart from
blocked, progress, a message), which the row draws.")

(defun rsr/agent-session--status-of-record (record)
  "The status OSC 7501 RECORD stands for, by `rsr/agent-session-program-status-alist'."
  (alist-get (plist-get record :state) rsr/agent-session-program-status-alist
             'stopped))

(defun rsr/agent-sessions--canonical-path (path)
  "Return PATH canonicalized to a directory name for use as a hash-table key."
  (when path
    (let ((dir (file-name-as-directory (expand-file-name path))))
      (rsr/agent-sessions--memoize 'canonical dir
        (file-name-as-directory (file-truename dir))))))

(defun rsr/agent-sessions--worktree-label (path branch)
  "Return the display label for the worktree at PATH on BRANCH.
Shows the worktree directory name and, when known, its branch as
`<dir> (<branch>)' so sessions sharing a repo but on different worktrees are
easy to tell apart.  Falls back to just the directory name when BRANCH is nil
(detached HEAD)."
  (let ((dir (file-name-nondirectory (directory-file-name path))))
    (if branch
        (format "%s (%s)" dir branch)
      dir)))

(defun rsr/agent-sessions--head-branch (path)
  "The branch checked out in the git worktree at PATH, read from its HEAD file.
Returns the branch name, `detached' for a detached HEAD, or nil when PATH is
not a readable worktree.  Reading the file rather than asking git keeps a
render free of subprocesses, yet still follows a branch switched since the
session was registered."
  (when path
    (let ((dir (file-name-as-directory (expand-file-name path))))
      (rsr/agent-sessions--memoize 'head-branch dir
        (ignore-errors
          (let* ((dotgit (expand-file-name ".git" dir))
                 (gitdir (if (file-directory-p dotgit)
                             dotgit
                           ;; A linked worktree's .git is a file naming its gitdir.
                           (with-temp-buffer
                             (insert-file-contents dotgit)
                             (and (looking-at "gitdir: *\\(.*\\)$")
                                  (expand-file-name (match-string 1) dir)))))
                 (head (with-temp-buffer
                         (insert-file-contents (expand-file-name "HEAD" gitdir))
                         (buffer-substring-no-properties
                          (point-min) (line-end-position)))))
            (if (string-prefix-p "ref: refs/heads/" head)
                (substring head (length "ref: refs/heads/"))
              'detached)))))))

(defun rsr/agent-sessions--at-label (path folder branch)
  "The `@' label for the worktree at PATH named FOLDER, last seen on BRANCH.
The live HEAD wins over BRANCH; BRANCH only stands in when HEAD is unreadable.
See `rsr/agent-sessions-worktree-label'."
  (let* ((head (rsr/agent-sessions--head-branch path))
         (branch (if head (and (stringp head) head) branch))
         (folder (or folder
                     (and path (file-name-nondirectory
                                (directory-file-name path)))
                     "?")))
    (concat "@" (if (and branch (eq rsr/agent-sessions-worktree-label 'branch))
                    branch
                  folder))))

(defun rsr/agent-sessions--repo-name (root)
  "The display name of the repo whose main checkout is ROOT.
The name recorded in its git config when it is laid out as REPO/<branch>/
\(see `rsr/agent-sessions-new-worktree'), else ROOT's folder name."
  (or (rsr/agent-sessions--recorded-repo-name root)
      (file-name-nondirectory (directory-file-name root))))

(defun rsr/agent-sessions--workspace-name-variant (name home)
  "NAME told apart by the folder HOME sits in: \"NAME (PARENT)\".
For a repo laid out as REPO/<branch>/ the folder named NAME is HOME's parent,
so the one above that is used; otherwise HOME's own parent."
  (let* ((parent (file-name-directory (directory-file-name home)))
         (above (if (equal (file-name-nondirectory (directory-file-name parent)) name)
                    (file-name-directory (directory-file-name parent))
                  parent)))
    (format "%s (%s)" name (or (and above (file-name-nondirectory (directory-file-name above)))
                               home))))

(defun rsr/agent-sessions--canonical-target (target)
  "TARGET, an Org link, with a `file:' path in its one canonical spelling.
The path is expanded (`~' too) and made a true name, with a trailing slash
for a directory, keeping any `::' search part; a remote path is left as
given, since resolving it would connect to its host.  Other links are
returned unchanged.  Two spellings of one path give one attachment."
  (if (not (string-prefix-p "file:" target))
      target
    (let* ((split (string-search "::" target 5))
           (path (substring target 5 split))
           (search (and split (substring target split)))
           (expanded (expand-file-name path)))
      (if (file-remote-p expanded)
          target
        (let ((true (file-truename expanded)))
          (concat "file:"
                  (if (or (directory-name-p expanded) (file-directory-p true))
                      (file-name-as-directory true)
                    true)
                  search))))))

(defun rsr/agent-sessions--checkout-kind (dir)
  "`codebase' when DIR is a main checkout's root, `worktree' when a linked
worktree's, else nil.  Read from `.git', like `rsr/agent-sessions--checkout'."
  (when-let* ((dir (and dir (rsr/agent-sessions--canonical-path dir)))
              (checkout (and (file-directory-p dir) (rsr/agent-sessions--checkout dir))))
    (when (equal dir (rsr/agent-sessions--canonical-path (nth 2 checkout)))
      (if (equal (rsr/agent-sessions--canonical-path (nth 2 checkout))
                 (rsr/agent-sessions--canonical-path (nth 3 checkout)))
          'codebase
        'worktree))))

(defun rsr/agent-session--repo-info (dir)
  "Return session repo/worktree info for the git repo containing DIR.
The plist has :repo NAME, :repo-root ROOT (the main worktree's directory),
:worktree LABEL, :worktree-name NAME, :branch BRANCH, and :worktree-path DIR."
  (let* ((default-directory dir)
         (toplevel (ignore-errors (magit-toplevel))))
    (if (not toplevel)
        (list :repo nil :repo-root nil :worktree nil :worktree-name nil
              :branch nil :worktree-path nil)
      (let* ((common-dir (ignore-errors
                            (let ((default-directory toplevel))
                              (magit-git-string "rev-parse" "--path-format=absolute"
                                                 "--git-common-dir"))))
             (main-root (if common-dir
                            (file-name-as-directory (expand-file-name ".." common-dir))
                          toplevel))
             (repo-name (rsr/agent-sessions--repo-name main-root))
             (branch (ignore-errors (let ((default-directory toplevel))
                                       (magit-get-current-branch))))
             (worktree-label (rsr/agent-sessions--worktree-label toplevel branch)))
        (list :repo repo-name
              :repo-root (file-name-as-directory main-root)
              :worktree worktree-label
              :worktree-name (file-name-nondirectory
                              (directory-file-name toplevel))
              :branch branch
              :worktree-path (file-name-as-directory toplevel))))))

(defun rsr/agent-sessions--compute-worktrees (root)
  "Return (:label L :path P) for every non-bare worktree of the repo at ROOT.
Runs git; use `rsr/agent-sessions--all-worktrees' for the cached version."
  (ignore-errors
    (let ((default-directory root))
      (delq nil
            (mapcar
             (lambda (wt)
               ;; (PATH COMMIT BRANCH BARE DETACHED LOCKED PRUNABLE)
               (unless (nth 3 wt)
                 (let* ((path (car wt))
                        (branch (nth 2 wt))
                        (label (rsr/agent-sessions--worktree-label path branch)))
                   (list :label label :path (file-name-as-directory path)
                         :branch branch))))
             (magit-list-worktrees))))))

(defvar rsr/agent-sessions--worktrees-cache (make-hash-table :test 'equal)
  "Cache of repo ROOT -> git worktree list, to keep refreshes cheap.
`magit-list-worktrees' spawns a git subprocess per repo, which made
re-rendering (e.g. on every hook event) slow.  Invalidated by
`rsr/agent-sessions-refresh' (\\`g'), which re-reads git.")

(defun rsr/agent-sessions--all-worktrees (root)
  "Return the cached git worktree list for the repo at ROOT.
Populates the cache on first use; `rsr/agent-sessions-refresh' clears it."
  (let ((cached (gethash root rsr/agent-sessions--worktrees-cache 'miss)))
    (if (eq cached 'miss)
        (puthash root (rsr/agent-sessions--compute-worktrees root)
                 rsr/agent-sessions--worktrees-cache)
      cached)))

(defvar-local rsr/agent-session--previous-id nil
  "The terminal id a previous Emacs gave this session, when it was reattached.
Its agent still carries that id in `EMACS_AGENT_SESSION_ID', so hooks and
`emacs-share' keep resolving through it.
See `rsr/agent-keel--register'.")

(defvar-local rsr/agent-session-title nil
  "Terminal title most recently set by this vterm's process (OSC escape), if any.
Agents typically set this to something like the current task/session summary.")

(defvar-local rsr/agent-session-title-override nil
  "A user-chosen title for this session, set via the dashboard's `SPC' command.
When non-nil it takes precedence over `rsr/agent-session-title' everywhere the
session is labelled, so the agent's OSC title updates don't clobber it.")

(defvar-local rsr/agent-session--branched-from nil
  "When non-nil, a cons (PARENT-SID . LABEL) recording the session this one was
branched/forked from.  Set on a freshly branched terminal (by the `b' command
or `rsr/agent-sessions-mark-parent') so its agent session records the parentage
once its first hook fires, and preserved across subsequent hook events.")

(defvar-local rsr/agent-session--parent-detached-p nil
  "Non-nil when this session was explicitly detached from its fork parent.
This prevents fork auto-detection from restoring a relationship removed with
`rsr/agent-sessions-detach-parent'.")

(defvar-local rsr/agent-sessions--ending nil
  "Non-nil while this terminal buffer is being ended (`rsr/agent-sessions--end-buffer').
The owner's report of the kill that caused it must not end it a second time.")

(defvar-local rsr/agent-sessions--records-job nil
  "The job in front of this terminal when its program last sent a report.
A process group, `shell' when none was (the report was a dead program's late
output), or nil when the platform could not say or nothing was noted yet.
The records that describe a job hold only while it holds the terminal
\(`rsr/agent-sessions--holding-records').")

(defvar-local rsr/agent-session--turn-reported nil
  "Non-nil once this terminal's program has reported on the current turn.
Set by a root OSC 7501 report (not by OSC 9;4 progress, which ghostel puts on
the root record too but which speaks for no turn), cleared by a hook that
opens a turn, starts a new agent, or reports a teammate idle while no record
holds (between turns).  While no record holds, it settles the turn
\(`rsr/agent-sessions--source-status'): the program either said its turn was
over and the user typed past it, or went away in the middle of it (its job
left the terminal, the terminal ended).  Either way the row is `stopped', not
whatever the hooks of that turn said or say late: a `Stop' seen early, a
`StopFailure', a `PermissionRequest' answered in the program.  Kept on the
buffer, apart from the hooks' registry entry, whose status mail delivery and
the log still read.")

(defvar-local rsr/agent-session--marked-unread nil
  "When non-nil, the user marked this session as needing attention (`u').
Kept on the buffer rather than in `rsr/agent-sessions' so it works for a plain
terminal that has no registry entry yet, and so a later hook event's status
computation (which honours the *previous* status) can't be skewed by it.  The
flag only overrides the status at display time, and is cleared the same way a
real needs-attention is: by looking at the session.")

(defcustom rsr/agent-session-terminal-notifier
  "/Applications/terminal-notifier.app/Contents/MacOS/terminal-notifier"
  "The `terminal-notifier' binary used for clickable macOS notifications.
It must live inside an app bundle in /Applications or ~/Applications: macOS
grants notification permission only to apps in those locations, so Homebrew's
copy under /opt/homebrew/Cellar is refused.  When missing, `osascript' is used."
  :type 'file)

(defvar-local rsr/agent-sessions--repo-info-cache nil
  "Cons of (DIRECTORY . REPO-INFO-PLIST) cached per terminal buffer.
Computing repo info shells out to git, so cache it per buffer and only
recompute when the buffer's `default-directory' changes (e.g. after a `cd').")

(defun rsr/agent-sessions--parent-home (buf)
  "The live session BUF was opened under, when it is placed in a repo, or nil.
BUF's recorded parent (`rsr/agent-session--branched-from') is looked up by
its agent session id, so a parent whose terminal is gone does not count."
  (when-let* ((parent-sid (car (buffer-local-value
                                'rsr/agent-session--branched-from buf)))
              (parent (rsr/agent-sessions--session-for-agent-id parent-sid))
              ((plist-get parent :repo-root)))
    parent))

(defun rsr/agent-sessions--buffer-repo-info (buf)
  "Return `rsr/agent-session--repo-info' for BUF, cached on its directory.
A keel pane outside any git repository takes its place from elsewhere.  A
child (a review in its Plans folder, say) belongs with its parent, so it
carries the parent's repo and worktree: that is where its folder is, and the
only group it can nest under the parent in.  Any other such pane is grouped
by its keel group: the group's name stands in for the repo name and the
pane's own directory for the repo root.  Either way the group's name is the
worktree label (which the session log keeps, so a resume knows the session)
and the pane's own directory the worktree path (which the log keeps as the
place to resume in)."
  (with-current-buffer buf
    (let* ((dir default-directory)
           (info (if (and rsr/agent-sessions--repo-info-cache
                          (equal (car rsr/agent-sessions--repo-info-cache) dir))
                     (cdr rsr/agent-sessions--repo-info-cache)
                   (cdr (setq rsr/agent-sessions--repo-info-cache
                              (cons dir (rsr/agent-session--repo-info dir)))))))
      (if (and (null (plist-get info :repo))
               (rsr/agent-keel-pane-p buf))
          (let ((session rsr/agent-keel--group)
                (parent (rsr/agent-sessions--parent-home buf)))
            (if parent
                (list :repo (plist-get parent :repo)
                      :repo-root (plist-get parent :repo-root)
                      :worktree session
                      :worktree-name (rsr/agent-sessions--session-worktree-name
                                      parent)
                      :branch (rsr/agent-sessions--session-branch parent)
                      :worktree-path (rsr/agent-sessions--canonical-path dir))
              (list :repo session
                    :repo-root (rsr/agent-sessions--canonical-path dir)
                    :worktree session
                    :worktree-name session
                    :branch nil
                    :worktree-path (rsr/agent-sessions--canonical-path dir))))
        info))))

(defvar-local rsr/agent-sessions--foreground-cache nil
  "Cache for `rsr/agent-sessions--foreground-command': (TPGID . NAME).")

(defun rsr/agent-sessions--session-for-agent-id (agent-session-id)
  "Return the live session whose durable id is AGENT-SESSION-ID.
Unlike a terminal id, this identity belongs to the Claude or Codex session and
therefore remains trustworthy when a shared agent daemon has retained an older
terminal's environment."
  (catch 'found
    (maphash
     (lambda (_id session)
       (when (and (equal agent-session-id
                         (plist-get session :agent-session-id))
                  (buffer-live-p (plist-get session :buffer)))
         (throw 'found session)))
     rsr/agent-sessions)
    nil))

(defcustom rsr/agent-session-auto-detect-branches t
  "When non-nil, auto-detect that a Claude session was forked from another.
A fork (`claude --resume … --fork-session', or Claude's own fork feature)
copies the parent's transcript verbatim, so the child's message uuids include
the parent's, sharing the same root uuid.  On the child's first hook we scan
tracked sessions and record the best-matching parent as `:branched-from', the
same field the `b' command and `rsr/agent-sessions-mark-parent' set by hand."
  :type 'boolean)

(defvar rsr/agent-sessions--uuid-cache (make-hash-table :test 'equal)
  "Transcript PATH -> (MTIME ROOT-UUID . UUID-HASHSET).
Caches the message uuids of a JSONL transcript, keyed on file mtime so a
grown transcript is re-read but an unchanged one is not.")

(defcustom rsr/agent-sessions-on-screen-glyph "▸"
  "Drawn at the left edge of the row whose terminal is on screen.
It takes the place of the row's first indent column, so nothing shifts."
  :type 'string
  :group 'rsr/agent-sessions)

(defvar-local rsr/agent-sessions--row-status nil
  "Alist of (LINE-POS . STATUS) for the rows as last rendered, in buffer order.
Filled by the render path and consumed by `N'/`P'.  It exists because the
status a row *shows* is not the one in the registry — `rsr/agent-sessions--
row-session' overlays the `u' mark onto a copy at display time — so a
navigation command that re-derives status from the registry silently skips
every manually marked row.  Record what was drawn; don't derive it twice.")

(defvar-local rsr/agent-sessions--mode-line-counts nil
  "The dashboard's rows counted by kind (` !1 ?1 ✓1 ●2'), for its mode line.
Set by each render from the rows it drew, so the mode line needs no lookup;
shown after the mode's name.")
(put 'rsr/agent-sessions--mode-line-counts 'risky-local-variable t)

(defvar-local rsr/agent-sessions--row-buffers nil
  "Alist of (LINE-POS . BUFFER) for the session rows as last rendered.
Filled beside `rsr/agent-sessions--row-status', for the same reason: the
on-screen mark (`rsr/agent-sessions--mark-on-screen') moves between renders
and must find the rows that were drawn, not look them up again.")

(defconst rsr/agent-sessions--icon-specs
  '((workspace nerd-icons-octicon "nf-oct-repo" rsr/agent-session-workspace)
    (worktree nerd-icons-octicon "nf-oct-file_directory" font-lock-function-name-face)
    (folder nerd-icons-mdicon "nf-md-folder_star" font-lock-function-name-face)
    (terminal nerd-icons-codicon "nf-cod-terminal" rsr/agent-session-agent)
    (note nerd-icons-mdicon "nf-md-note_text_outline" rsr/agent-session-note)
    (link nerd-icons-octicon "nf-oct-link_external" rsr/agent-session-link-kind)
    ("claude" nerd-icons-codicon "nf-cod-claude" font-lock-constant-face)
    ("pi" nerd-icons-mdicon "nf-md-pi_box" font-lock-type-face)
    ("codex" nerd-icons-mdicon "nf-md-code_braces" font-lock-string-face)
    ("agy" nerd-icons-mdicon "nf-md-google" font-lock-keyword-face)
    (agent nerd-icons-mdicon "nf-md-robot_outline" rsr/agent-session-agent))
  "(KIND FUNCTION NAME FACE) for each line icon.
KIND is a line kind, or an agent type string for a session row (`agent' for an
agent not listed); FACE colors the icon.")

(defconst rsr/agent-sessions--highlight-faces
  '(rsr/agent-session-needs-attention rsr/agent-session-done rsr/agent-session-error
    rsr/agent-session-file-unvisited rsr/agent-session-link-unvisited)
  "Line faces that must keep their color over the parts' own faces.")

(defun rsr/agent-sessions--session-buffer-name (session)
  (let ((buf (plist-get session :buffer)))
    (or (and (buffer-live-p buf) (buffer-name buf)) "")))

(defvar rsr/agent-sessions--db nil
  "Open SQLite handle, or nil before the database is first used.")

(defvar rsr/agent-sessions--db-data-version nil
  "Cons (HANDLE . VERSION) of the last `PRAGMA data_version' seen on HANDLE.
Keyed by handle identity (`eq') so reopening the database or reloading starts
fresh.")

(defvar rsr/agent-sessions--heartbeat-timer nil
  "Timer stamping `meta.last_seen'; see `rsr/agent-sessions--db-heartbeat'.")

;;; Manual order ------------------------------------------------------------
;;
;; `M-n' / `M-p' nudge the thing at point within its group, overriding the
;; automatic order of `--build-tree' for that group only.

(defun rsr/agent-sessions--attention-p (status)
  "Non-nil when STATUS claims the user's attention."
  (memq status '(needs-attention error)))

(defvar rsr/agent-sessions--order nil
  "Hash table SCOPE -> ordered list of item keys, or nil before first load.
One scope per group that can be reordered: the workspace list, each
workspace's folders, and each folder's sessions.  A scope is a list —
(\"folders\" WORKSPACE-KEY) and friends — rather than a joined string, so
no separator character can ever appear inside a path component and blur two
scopes together.

Item keys are stable identities rather than display labels, which change with
a branch checkout: a workspace id, and — for a session — its buffer name or
keel owner key.  Backed by the `order_entries' table.")

(defconst rsr/agent-sessions--workspaces-scope '("workspaces"))

(defun rsr/agent-sessions--workspace-key (workspace)
  "Manual-order key for WORKSPACE: its integer id as a string."
  (format "%s" (or (plist-get workspace :id) "?")))

;;; Notes -------------------------------------------------------------------
;;
;; `e' attaches a free-form, multi-line note to the repo, worktree, or session
;; at point; it renders under that thing's heading.  Persisted for the same
;; reason as the manual order: it is something the user wrote, not session
;; state, so it has to outlive both the session and Emacs.

(defvar rsr/agent-sessions--states nil
  "Hash of (KIND KEY) -> workflow state string, or nil before first use.
Loaded from `session_states' once and written through on change, like the
notes table: the render path reads it on every row and must run no per-row
or per-group database queries.")

(defvar rsr/agent-sessions--notes nil
  "Hash table KEY -> note string, or nil before the notes are first read.
A KEY is (\"repo\" REPO-KEY), (\"worktree\" WORKTREE-KEY) or (\"session\" ID),
reusing the stable identities of the manual order.  The type tag is not
decoration: a repo's *main* worktree has the same canonical path as the repo
itself, so an untagged key would make those two share one note.

For a session, ID is the agent's own session id when it has one — that
survives renaming the terminal buffer — and the terminal id otherwise, which is
all a plain terminal has to be identified by.  See
`rsr/agent-sessions--session-note-keys'.")

;;; Folders -----------------------------------------------------------------
;; Folder names and durable session assignments are user choices.  A plain
;; terminal keeps its choice on the buffer until an agent supplies an id.

(defvar rsr/agent-sessions--folders-loaded-p nil)
(defvar rsr/agent-sessions--folders-cache-version nil
  "Schema version used to populate the in-memory folder cache.")
(defvar rsr/agent-sessions--folders nil
  "List of (:id ID :repo ROOT :name NAME) folders, loaded once from SQLite.")
(defvar rsr/agent-sessions--folder-assignments nil
  "Hash of agent session id to folder id, loaded with the folder list.")
(defvar rsr/agent-sessions--workspace-assignments nil
  "Hash of member key to workspace id, loaded with the folder list.")
(defvar rsr/agent-sessions--members-by-workspace nil
  "During a render, hash of workspace id to cached member plists; else nil.")

(defcustom rsr/agent-sessions-states
  '("TODO" "PLANNING" "PLAN-REVIEW" "IMPLEMENTING" "IMPL-REVIEW" "PR-OPEN"
    "AUTOFIX" "REVIEW" "DONE" "BLOCKED" "LEARN")
  "Workflow states a session can be in, in the order `t' cycles them.
`t' moves a session to the next one and off the end back to no state, so the
order is the only thing that decides how many presses a given state costs.  No
state is a state — a session nobody has triaged should not have to claim to be
anything.

PLANNING through DONE follow the phases of the issue-workflow skill, in its
order, so an agent running it can report where it is with `emacs-share
state'.  The *-REVIEW states and PR-OPEN are its gates: the agent has stopped
and the next move is the user's."
  :type '(repeat string))

(defvar rsr/agent-sessions-note-minibuffer-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map minibuffer-local-map)
    (define-key map (kbd "C-j") #'rsr/agent-sessions-note-newline)
    map)
  "Keymap used while reading a note with `rsr/agent-sessions-edit-note'.
Notes are multi-line, but `minibuffer-local-map' binds \\`C-j' to
`exit-minibuffer' just like \\`RET', so it has to be rebound here; \\`RET'
still accepts the note.")

;;; Shared files ------------------------------------------------------------
;;
;; An agent that wants the user to read something runs `emacs-share file FILE
;; ["why"]' (`bin/emacs-share-file' remains a compatibility symlink); the
;; file then hangs under that agent's row in the dashboard, highlighted until
;; the user opens it.  It exists because a terminal is a bad inbox: "look at
;; /tmp/plan.md" scrolls away, and is only seen at all if you are already in
;; that buffer.
;;
;; This is persisted for the same reason notes and the manual order are — it is
;; something someone *chose* to put there, not observed session state — and it
;; obeys the same rules: loaded into a hash table once, written on change, and
;; never queried per row or per group from the render path.
;;
;; Two design points worth keeping:
;;
;; - **A file is attached to the session's most durable identity, not to its
;;   terminal.**  It reuses `rsr/agent-sessions--session-note-keys' verbatim: the
;;   agent's own session id when it has one, the terminal id otherwise, reading
;;   both and collapsing onto the first once the agent id is known.  So renaming a terminal keeps
;;   its files, a file shared into a bare shell survives `claude' starting in
;;   it, and a session brought back with `R' comes back with its files.  The
;;   caller passes the *terminal* id (that is what the shell env has), and this
;;   layer resolves it — the same split the hook path makes.
;;
;; - **Re-sharing a path means "I changed it, look again", not "add it twice".**
;;   The row's `visited_at' is cleared so it lights up exactly as it did the
;;   first time, but its `shared_at' — and therefore its position — is left
;;   alone.  That follows the ordering rule the dashboard already lives by: a
;;   row may move when something meaningful changes, and a re-share is not that;
;;   a row jumping to the bottom of the list is the thing the user is trying to
;;   aim at moving out from under them.
;;
;; - **Every share snapshots the file before returning to the agent.**  The
;;   cache retains the two most recently submitted contents for that session
;;   and path, independent of Git.  This is deliberately done in the share
;;   path rather than when `D' is pressed: by then the live file may have been
;;   edited again, and would no longer be the version the agent handed over.

(defcustom rsr/agent-sessions-file-snapshot-directory
  (expand-file-name ".cache/agent-sessions-file-snapshots/"
                    user-emacs-directory)
  "Directory containing the latest two submitted versions of shared files."
  :type 'directory)

(defvar rsr/agent-sessions--shared-files nil
  "Hash table KEY -> list of shared-file plists, or nil before first load.
A KEY is (\"session\" ID), exactly as in `rsr/agent-sessions--notes'.  Each
plist is (:path P :label L :shared-at TS :updated-at TS :visited-at TS-or-nil);
`:visited-at' nil is what makes a row render highlighted.  Backed by the
`shared_files' table.")

(defvar rsr/agent-sessions--shared-paths nil
  "Hash set of `file-truename's of every shared file, or nil when it is stale.
Consulted by the focus hook on every buffer switch, so it has to be a set
lookup rather than a scan; `rsr/agent-sessions--shared-paths-invalidate' drops
it whenever the file table changes.")

;;; Shared links ------------------------------------------------------------

(defconst rsr/agent-sessions--link-kind-labels
  '(("linear" . "Linear")
    ("pr" . "PR"))
  "Supported external link kinds and their dashboard labels.")

;;;; Registered folders (`emacs-share folder plans|code PATH')

(defvar rsr/agent-sessions--registered-folders nil
  "Hash table (KEY . FOLDER-KIND) -> list of paths, or nil before first load.
KEY is the durable session identity used by notes and links; FOLDER-KIND is
\"plans\" or \"code\".  Backed by the `registered_folders' table.")

(defconst rsr/agent-sessions--folder-kinds '("plans" "code")
  "Folder kinds a session can register.")

(defcustom rsr/agent-sessions-linear-org-file
  (expand-file-name "output/linear.org" (rsr/agent-sessions--config-default "NOTES_DIR"))
  "Org file of pulled Linear issues, one heading per issue with ID-LINEAR.
RET on a Linear link row jumps to the issue's heading here.  nil, or a
missing file, sends every Linear link to `rsr/agent-sessions-linear-app'."
  :type '(choice file (const :tag "None" nil)))

(defcustom rsr/agent-sessions-linear-app "/Applications/Linear.app"
  "Linear desktop app that opens Linear links not found in Org.
nil, or an app that is not installed, opens them with `browse-url'."
  :type '(choice directory (const :tag "Browser" nil)))

(defvar-local rsr/agent-sessions--overview-level nil
  "Current Shift+TAB level, from 0 (repos only) to the deepest open level.")

(defun rsr/agent-sessions--dashboard-buffers ()
  "Return the open dashboard buffers: the full one and the working view."
  (delq nil (mapcar #'get-buffer
                    (list rsr/agent-sessions-buffer-name
                          rsr/agent-sessions-working-view-buffer-name))))

(defvar rsr/agent-sessions--hook-refresh-timer nil
  "Pending `rsr/agent-sessions--schedule-hook-refresh' timer, if any.")

(defun rsr/agent-sessions--hook-refresh-pending-p ()
  "Return non-nil when a deferred hook redraw timer is currently live."
  (and (timerp rsr/agent-sessions--hook-refresh-timer)
       (memq rsr/agent-sessions--hook-refresh-timer timer-list)))

(defun rsr/agent-sessions--cancel-hook-refresh ()
  "Cancel any pending hook-driven dashboard redraw.
Return non-nil if a live timer was cancelled."
  (let ((pending (rsr/agent-sessions--hook-refresh-pending-p)))
    (when pending
      (cancel-timer rsr/agent-sessions--hook-refresh-timer))
    (setq rsr/agent-sessions--hook-refresh-timer nil)
    pending))

(defun rsr/agent-sessions--reload-hook-refresh ()
  "Preserve a pending hook redraw across a module reload.
Cancels any live timer from the previous code and reschedules it
when `rsr/agent-sessions--schedule-hook-refresh' is available."
  (when (and (rsr/agent-sessions--cancel-hook-refresh)
             (fboundp 'rsr/agent-sessions--schedule-hook-refresh))
    (rsr/agent-sessions--schedule-hook-refresh)))

;; A reload must drop any pending timer from the previous code without
;; losing the redraw it was waiting to run.
(rsr/agent-sessions--reload-hook-refresh)

(defvar-local rsr/agent-sessions--dirty nil
  "Non-nil in a dashboard buffer whose text is older than the data.
Set when a redraw is skipped because no window shows the buffer; cleared by
the next `rsr/agent-sessions--refresh'.  Showing a dirty buffer redraws it
first (`rsr/agent-sessions--redraw-dirty'), and a reader of its rows made
while it is hidden redraws it (`rsr/agent-sessions--ensure-fresh').")

(defvar-local rsr/agent-sessions--pending-goto nil
  "Session id point should move to when this dirty buffer is next drawn.
Left by `rsr/agent-sessions--goto-terminal-row' for a buffer it did not draw.")

(declare-function rsr/agent-sessions--refresh "agent-sessions-render")

(defun rsr/agent-sessions--ensure-fresh ()
  "Redraw the current dashboard buffer when it is stale (dirty), else do nothing.
For a reader of the rendered rows that may run while the buffer is hidden."
  (when rsr/agent-sessions--dirty
    (rsr/agent-sessions--refresh)))

(defun rsr/agent-sessions--redraw-dirty (&rest _)
  "Redraw each dirty dashboard buffer that now has a window.
For `window-buffer-change-functions' and `window-configuration-change-hook',
which run at every buffer switch and window change: the check is a buffer
lookup and one flag read per dashboard, and nothing is drawn unless a stale
dashboard has just been shown, however that happened (`switch-to-buffer',
`C-x b', `winner-undo', a window configuration restored)."
  (dolist (buf (rsr/agent-sessions--dashboard-buffers))
    (when (and (buffer-local-value 'rsr/agent-sessions--dirty buf)
               (get-buffer-window buf t))
      ;; Plain `condition-case': this runs in redisplay, where the debugger
      ;; must not be entered and a signal would remove the hook.
      (condition-case err
          (with-current-buffer buf
            (rsr/agent-sessions--refresh))
        (error
         (message "agent-sessions: redraw failed in %s: %s"
                  (buffer-name buf) (error-message-string err)))))))

(defun rsr/agent-sessions--refresh-if-visible (&optional skip)
  "Refresh every open dashboard buffer other than SKIP that a window shows.
A buffer no window shows is marked dirty instead and drawn when it is next
shown (`rsr/agent-sessions--redraw-dirty').  Cancels any pending deferred hook
redraw.  When `debug-on-error' is nil, a failure in one buffer is reported via
`message' so the other dashboard buffer still redraws."
  (rsr/agent-sessions--cancel-hook-refresh)
  (dolist (buf (rsr/agent-sessions--dashboard-buffers))
    (unless (eq buf skip)
      (if (not (get-buffer-window buf t))
          (with-current-buffer buf
            (setq rsr/agent-sessions--dirty t))
        (condition-case-unless-debug err
            (with-current-buffer buf
              (rsr/agent-sessions--refresh))
          (error
           (message "agent-sessions: redraw failed in %s: %s"
                    (buffer-name buf) (error-message-string err))))))))

(defun rsr/agent-sessions--refresh-all ()
  "Refresh the current dashboard buffer; mark any other one that is hidden dirty.
For a command that changes what both dashboard buffers show: the other one is
drawn now when a window shows it, else when it is next shown."
  (rsr/agent-sessions--cancel-hook-refresh)
  (rsr/agent-sessions--with-file-memo
    (rsr/agent-sessions--refresh)
    (rsr/agent-sessions--refresh-if-visible (current-buffer))))

(defvar rsr/agent-sessions--on-screen-timer nil
  "The pending `rsr/agent-sessions--mark-on-screen-soon' update, if any.")

(defun rsr/agent-sessions--enclosing-section (type)
  "Return the innermost section of TYPE at or above point, or nil."
  (let ((section (magit-current-section)))
    (while (and section (not (eq (oref section type) type)))
      (setq section (oref section parent)))
    section))

(defcustom rsr/agent-session-resume-commands
  '((claude . "claude --resume %s")
    (codex  . "codex resume %s")
    (pi     . "pi --session %s")
    (agy    . "agy --conversation %s"))
  "Alist mapping AGENT-TYPE symbol to a shell command that resumes a session.
The %s is replaced with the agent's own session id."
  :type '(alist :key-type symbol :value-type string))

(defcustom rsr/agent-session-branch-commands
  '((claude . "claude --resume %s --fork-session")
    (codex  . "codex fork %s")
    (pi     . "pi --fork %s"))
  "Alist mapping AGENT-TYPE symbol to a shell command that branches a session.
Branching forks the conversation into a new session that shares the parent's
history but gets its own session id (`claude --fork-session' / `codex fork').
The %s is replaced with the parent's own session id."
  :type '(alist :key-type symbol :value-type string))

(defvar rsr/agent-sessions--restore-prompt nil
  "When non-nil, the first prompt `rsr/agent-sessions--restore-row' resumes with.")

;;; The `R' picker

(defvar rsr/agent-sessions--restore-filter-requested nil
  "Non-nil when the `R' picker was left to change its repo filter.")

(defvar rsr/agent-sessions-restore-minibuffer-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-r") #'rsr/agent-sessions-restore-filter-repo)
    map)
  "Keys added to the minibuffer while `rsr/agent-sessions-restore' is reading.
Layered over whatever map the completion UI installs, so it works under the
default minibuffer and under Vertico alike.")


;;; Orchestration ------------------------------------------------------------
;;
;; An agent spawning other agents and talking to them.  Everything here is
;; reached from `bin/emacs-agent' over emacsclient, so every entry point
;; *returns* its failures as a string: emacsclient's printed value is the
;; agent's only channel back, exactly as for `rsr/agent-sessions-share-file'.
;;
;; What this deliberately is not: there are no task rows, no dependency graph
;; and no scheduler.  The orchestrator is an agent with a context window; that
;; context *is* the plan, and duplicating it in a table would mean keeping two
;; plans honest.  What Emacs owns is the part an agent cannot do for itself —
;; starting a terminal, addressing another live one, and blocking until it
;; answers.

(defcustom rsr/agent-orchestration-launch-commands
  '((claude . "claude %m \"$(cat %b)\"")
    (codex  . "codex %m \"$(cat %b)\"")
    (pi     . "pi %m \"$(cat %b)\"")
    (agy    . "agy %m -i \"$(cat %b)\""))
  "Shell command per agent type that starts a worker on a task brief.
Rendered with `format-spec':

  %b  path of the brief file `rsr/agent-orchestration-spawn' wrote, quoted
  %m  the model flag for this spawn, or nothing when it named no model
      (spelled by `rsr/agent-orchestration-model-flags')

The brief is read by the shell instead of being passed as a literal argument
because it is a two-kilobyte multi-line prompt, and typing that into a terminal
as one quoted argument is exactly the sort of line a TUI mangles.  `cat' keeps
the typed line short whichever agent is launched, and passing the task at
launch avoids the race that sending it afterwards would have: a TUI that is
still starting silently drops input.

A template written before `%m' existed — one bare `%s' for the brief — still
launches; it just has nowhere to put a model, so a spawn that names one against
that type is refused rather than quietly run on the default model."
  :type '(alist :key-type symbol :value-type string))

(defcustom rsr/agent-orchestration-model-flags
  '((claude . "--model %s")
    (codex  . "--model %s")
    (pi     . "--model %s")
    (agy    . "--model %s"))
  "How each agent type spells \"run on this model\", with %s for the model name.
This is what `%m' in `rsr/agent-orchestration-launch-commands' expands to when a
spawn names a model.  A type with no entry here takes no model, and a spawn
naming one for it is refused: guessing a flag for a CLI we know nothing about
would produce a worker that dies on its own usage message, which reaches the
orchestrator as a worker that simply never reports.

Model *names* are passed through unchecked — they are the agent CLI\='s
vocabulary, not ours, and a list here would be wrong within a release."
  :type '(alist :key-type symbol :value-type string))

(defcustom rsr/agent-orchestration-effort-flags
  '((claude . "--effort %s")
    (codex  . "-c model_reasoning_effort=%s")
    (pi     . "--thinking %s")
    (agy    . "--effort %s"))
  "How each agent type spells \"run at this effort\", with %s for the level.
It goes into `%m' after the model flag.  As with
`rsr/agent-orchestration-model-flags', a type with no entry takes no effort and
a spawn naming one for it is refused."
  :type '(alist :key-type symbol :value-type string))

(defcustom rsr/agent-orchestration-push-when-idle t
  "When non-nil, automatically hand queued mail to a recipient agent.
Codex mail uses its native session queue, whether the conversation is running
or resting, so it never shares the human's terminal composer.  Claude mail uses
Claude Code's queue-submit action only when its composer is known to be safe.
Mail that arrives while the human is drafting stays unread until the human
submits that prompt, then queues behind it.  Claude's composer safety decides
delivery regardless of message type or stale hook status; Codex retains its
native-queue steering policy.  `emacs-agent wait' remains the explicit way for
an agent to collect its own mail."
  :type 'boolean)

(defcustom rsr/agent-orchestration-claude-queue-submit-key "\C-x\r"
  "Terminal bytes bound to Claude Code's `chat:queueSubmit' action.
The default is Claude Code's default Ctrl+X Enter chord.  Keep this synchronized
with `~/.claude/keybindings.json' if that action is rebound."
  :type 'string)

(defconst rsr/agent-orchestration--submit-delay 0.5
  "Seconds between pasting a message into a TUI and pressing Enter.
The pasted block only becomes the TUI's composed input after it has processed
it; submitting in the same breath submits an empty prompt.")

(defconst rsr/agent-orchestration--native-queue-timeout 5
  "Seconds to wait for an agent's native queue command to acknowledge mail.")

(defcustom rsr/agent-orchestration-codex-empty-prompt-regexp
  "^›[[:blank:]]+Ask Codex to do anything[[:blank:]]*$"
  "Regexp matching Codex's empty idle composer.
This is the one terminal state where delivering mail through the composer is
safe even when the last hook still says the session is running.  In
particular, Codex does not emit a Stop hook when a turn is interrupted, and
its native queue deliberately leaves messages pending while the thread has
that internal state."
  :type 'regexp)

(defvar rsr/agent-orchestration--brief-dir
  (expand-file-name "emacs-agent-briefs/" temporary-file-directory)
  "Where task briefs are written.  Kept after the worker starts, on purpose:
it is the only record of what a worker was actually told, and it is what makes
a launch reproducible by hand (`claude \"$(cat …)\"').")

;;;; Entry points (called from `bin/emacs-agent')

(defcustom rsr/agent-orchestration-trust-new-worktrees t
  "When non-nil, register a spawn's directory as trusted with the agent first.
Both agent CLIs stop at an interactive trust prompt the first time they run in
a directory they have not seen (\"Do you trust the contents of this
directory?\"), and a worker stopped there never reads its brief — so an
orchestrator spawning into a worktree it just created would sit waiting for a
report that cannot come.  Registering the directory up front is what makes an
unattended spawn possible.

The cost is real and worth stating: any directory an orchestrator spawns into
becomes trusted for that agent from then on.  Set this to nil to leave both
configs alone and approve each new directory by hand instead — `spawn' then
says which worker is waiting on you."
  :type 'boolean)

(defcustom rsr/agent-orchestration-claude-config-file
  (expand-file-name "~/.claude.json")
  "Claude Code's own config, where per-directory trust is recorded."
  :type 'file)

(defcustom rsr/agent-orchestration-codex-config-file
  (expand-file-name "~/.codex/config.toml")
  "Codex's config, where per-directory trust is recorded."
  :type 'file)

(defcustom rsr/agent-orchestration-codex-skills-dir
  (expand-file-name "~/.codex/skills/")
  "Where Codex looks for skills, in the same `<name>/SKILL.md' layout Claude uses."
  :type 'directory)

(defcustom rsr/agent-orchestration-codex-prompts-dir
  (expand-file-name "~/.codex/prompts/")
  "Where Codex looks for custom prompts, each usable as `/<name>'."
  :type 'directory)

(defconst rsr/agent-orchestration--skill-name "orca"
  "Name the skill is invoked by: `/orca', or `/orca --main' to coordinate.")

;;; Creating worktrees ------------------------------------------------------
;;
;; `Z' (Magit's worktree key) makes a worktree for a branch inside a plain folder named after the
;; repo, next to the main checkout: REPO/<branch>/ beside REPO/<main's branch>/.
;; A repo not yet laid out so is offered a migration first.  The repo's name
;; is recorded in its git config, because its main checkout's folder is now
;; a branch name (see `rsr/agent-sessions--recorded-repo-name').

(defcustom rsr/agent-sessions-worktree-agent nil
  "Optional command override for `Z', including any command-line flags.
When nil, use `rsr/agent-sessions-default-agent'.  A prefix argument ignores
this override and launches the alternate of the configured default agent."
  :type '(choice (const :tag "Use default agent" nil) string))

(defcustom rsr/agent-sessions-symlink-directories
  '(("~" . 1) ("~/.claude" . 4) ("~/.codex" . 4) ("~/.pi" . 4) ("~/.agents" . 4)
    ("~/.config" . 4) ("~/.emacs.d" . 2) ("~/.local/bin" . 1))
  "(DIRECTORY . DEPTH) searched for symlinks into a repo about to be migrated.
A migration moves the repo's files, which breaks every link into them."
  :type '(alist :key-type directory :value-type integer))

(defcustom rsr/agent-sessions-history-directories
  '(("~/.claude/projects" . claude) ("~/.pi/agent/sessions" . pi))
  "(DIRECTORY . AGENT) of agent session stores with one folder per path.
Claude keeps a project's sessions and memory in a folder named after the
path it ran in, and pi its sessions; a migration offers to rename those
folders so the agents still find them at the repo's new path."
  :type '(alist :key-type directory :value-type symbol))

(provide 'agent-sessions-base)

;;; agent-sessions-base.el ends here
