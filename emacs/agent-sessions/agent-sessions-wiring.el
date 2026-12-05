;;; agent-sessions-wiring.el --- Hook wiring and install for agent-sessions

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'agent-sessions-base)

;;; Wiring our hooks into Claude Code / Codex ------------------------------
;;
;; Both agents read a `{"hooks": {EVENT: [GROUP ...]}}' JSON config; each GROUP
;; is `{"hooks": [{"type":"command","command":SCRIPT,...}], ["matcher":M]}'.  We
;; own exactly the groups whose command runs one of our forwarder scripts (by
;; filename), so we can add/remove them idempotently while leaving every other
;; hook (orca's, the user's) untouched.

(defcustom rsr/agent-sessions-claude-settings-file
  (expand-file-name "~/.claude/settings.json")
  "Claude Code user settings file that `rsr/agent-sessions-install' wires."
  :type 'file)

(defcustom rsr/agent-sessions-codex-hooks-file
  (expand-file-name "~/.codex/hooks.json")
  "Codex hooks file that `rsr/agent-sessions-install' wires."
  :type 'file)

(defcustom rsr/agent-sessions-agy-hooks-file
  (expand-file-name "~/.gemini/config/hooks.json")
  "Antigravity CLI (agy) hooks file that `rsr/agent-sessions-install' wires."
  :type 'file)

(defcustom rsr/agent-sessions-pi-extension-file
  (expand-file-name "~/.pi/agent/extensions/agent-sessions-pi-hook.ts")
  "Where `rsr/agent-sessions-install' installs the Pi event forwarder.
Pi has no hooks.json — extensions are plain files in this directory — so
installation is a copy, and uninstallation a delete."
  :type 'file)

(defcustom rsr/agent-sessions-claude-hook-events
  '("SessionStart" "SessionEnd" "UserPromptSubmit" "Stop" "StopFailure"
    "SubagentStop" "TeammateIdle"
    ("PreToolUse" . "*") ("PostToolUse" . "*") ("PermissionRequest" . "*"))
  "Claude hook events to forward to the dashboard.
Each item is either an event name, or (EVENT . MATCHER) for tool-scoped events.
`SessionEnd' earns its place by closing the session's log row the moment the
agent exits, so `R' can offer it back while its terminal is still sitting
there at a shell prompt.  Codex has no equivalent event; there the end is
noticed when the terminal dies or another session starts in it."
  :type '(repeat (choice string (cons string string))))

(defcustom rsr/agent-sessions-codex-hook-events
  '("SessionStart" "UserPromptSubmit" "PreToolUse" "PostToolUse"
    "PermissionRequest" "Stop")
  "Codex hook events to forward to the dashboard."
  :type '(repeat (choice string (cons string string))))

(defconst rsr/agent-sessions--claude-hook-script "agent-sessions-claude-hook.sh")
(defconst rsr/agent-sessions--codex-hook-script "agent-sessions-codex-hook.sh")
(defconst rsr/agent-sessions--pi-hook-script "agent-sessions-pi-hook.ts")
(defconst rsr/agent-sessions--agy-hook-script "agent-sessions-agy-hook.sh")

(defcustom rsr/agent-sessions-agy-hook-events
  '("SessionStart" "PreInvocation" ("PostToolUse" . "*") "Stop")
  "agy hook events to forward to the dashboard.
Each item is an event name, or (EVENT . MATCHER) for tool-scoped events."
  :type '(repeat (choice string (cons string string))))

(defconst rsr/agent-sessions--agy-hook-name "agent-sessions"
  "Our named hook in agy's hooks.json, beside other tools' (orca's).")

(defun rsr/agent-sessions--read-json (file)
  "Parse FILE as JSON into hash-tables + lists, or an empty object if absent.
Signals a `user-error' (rather than clobbering) if FILE holds invalid JSON."
  (if (file-exists-p file)
      (condition-case err
          (with-temp-buffer
            (insert-file-contents file)
            (goto-char (point-min))
            ;; Arrays as vectors (not lists): native `json-serialize' treats a
            ;; Lisp list as an alist/plist object, so JSON arrays must round-trip
            ;; as vectors to come back out as arrays.
            (json-parse-buffer :object-type 'hash-table :array-type 'array
                               :null-object :null :false-object :false))
        (error (user-error "agent-sessions: %s is not valid JSON (%s); left untouched"
                           file (error-message-string err))))
    (make-hash-table :test 'equal)))

(defun rsr/agent-sessions--write-json (file obj)
  "Write OBJ to FILE as pretty-printed JSON, backing up any existing FILE.
`json-serialize' returns a *unibyte* string of UTF-8 bytes.  Inserted as-is,
every non-ASCII character becomes a run of raw bytes, and `json-pretty-print-
buffer' then re-encodes each of those as literal `\\302\\267' escape text —
so a round-trip silently rewrites `·' as four visible characters, and does it
to every em dash and accent in the file.  Decoding first is what makes the
round-trip lossless."
  (make-directory (file-name-directory file) t)
  (when (file-exists-p file)
    (copy-file file (concat file ".bak") t))
  (let ((coding-system-for-write 'utf-8))
    (with-temp-file file
      (insert (decode-coding-string
               (json-serialize obj :null-object :null :false-object :false)
               'utf-8))
      (json-pretty-print-buffer))))

(defun rsr/agent-sessions--our-group-p (group script)
  "Non-nil if hook GROUP runs our SCRIPT (matched by basename)."
  (let ((cmds (and (hash-table-p group) (gethash "hooks" group)))
        (name (regexp-quote (file-name-nondirectory script))))
    (and (vectorp cmds)
         (seq-some (lambda (h)
                     (let ((c (and (hash-table-p h) (gethash "command" h))))
                       (and (stringp c) (string-match-p name c))))
                   cmds))))

(defun rsr/agent-sessions--make-group (script matcher)
  "Build a hook GROUP hash-table running SCRIPT, with optional MATCHER."
  (let ((cmd (make-hash-table :test 'equal))
        (grp (make-hash-table :test 'equal)))
    (puthash "type" "command" cmd)
    (puthash "command" script cmd)
    (puthash "timeout" 10 cmd)
    (when matcher (puthash "matcher" matcher grp))
    (puthash "hooks" (vector cmd) grp)
    grp))

(defun rsr/agent-sessions--strip-hooks (events-map script)
  "Remove our SCRIPT groups from EVENTS-MAP, dropping events left empty.
Returns t when anything was removed."
  (let (changed drop)
    (maphash
     (lambda (event groups)
       (let* ((orig (if (vectorp groups) (append groups nil) nil))
              (kept (seq-remove (lambda (g) (rsr/agent-sessions--our-group-p g script))
                                orig)))
         (unless (= (length kept) (length orig)) (setq changed t))
         (if kept (puthash event (vconcat kept) events-map)
           (push event drop))))
     events-map)
    (dolist (event drop) (remhash event events-map))
    changed))

(defun rsr/agent-sessions--claude-hook-command (script)
  "SCRIPT as Claude runs it: through the checkout link when that leads here.
install.sh links ~/.customize-agents/repo to this checkout; naming
SCRIPT through it as `\"$HOME/...\"' (Claude runs a hook command in a
shell) keeps a home path out of a settings.json that is a tracked file, and
keeps the hook valid when the checkout moves.  The double quotes keep a
home with a space in it one word.  Otherwise SCRIPT itself, shell-quoted."
  (let* ((link "~/.customize-agents/repo/")
         (root (and (file-directory-p link) (file-truename link)))
         (true (file-truename script)))
    (if (and root (string-prefix-p root true))
        (concat "\"$HOME/.customize-agents/repo/"
                (substring true (length root)) "\"")
      (shell-quote-argument script))))

(defun rsr/agent-sessions--wire (file events script)
  "Add SCRIPT hook groups for EVENTS into FILE's `hooks' map, idempotently.
Strips any stale groups of ours first (so re-running after moving the package
or editing the event list self-heals), then appends fresh ones."
  (let* ((root (rsr/agent-sessions--read-json file))
         (hooks (let ((h (gethash "hooks" root)))
                  (if (hash-table-p h) h (make-hash-table :test 'equal)))))
    (rsr/agent-sessions--strip-hooks hooks script)
    (dolist (ev events)
      (let* ((event (if (consp ev) (car ev) ev))
             (matcher (and (consp ev) (cdr ev)))
             (existing (gethash event hooks))
             (base (if (vectorp existing) existing [])))
        (puthash event
                 (vconcat base (vector (rsr/agent-sessions--make-group script matcher)))
                 hooks)))
    (puthash "hooks" hooks root)
    (rsr/agent-sessions--write-json file root)))

(defun rsr/agent-sessions--unwire (file script)
  "Remove our SCRIPT hook groups from FILE, leaving other hooks intact.
Returns t if FILE was changed."
  (when (file-exists-p file)
    (let* ((root (rsr/agent-sessions--read-json file))
           (hooks (gethash "hooks" root)))
      (when (and (hash-table-p hooks)
                 (rsr/agent-sessions--strip-hooks hooks script))
        (if (zerop (hash-table-count hooks))
            (remhash "hooks" root)
          (puthash "hooks" hooks root))
        (rsr/agent-sessions--write-json file root)
        t))))

(defun rsr/agent-sessions--wire-pi (script)
  "Install the Pi extension SCRIPT into `rsr/agent-sessions-pi-extension-file'.
Pi has no hooks config to edit; extensions are whole files in
`~/.pi/agent/extensions/', so wiring is a fresh copy — re-running after
editing the source self-heals."
  (make-directory (file-name-directory rsr/agent-sessions-pi-extension-file) t)
  (copy-file script rsr/agent-sessions-pi-extension-file t))

(defun rsr/agent-sessions--wire-agy (script)
  "Set our named hook in `rsr/agent-sessions-agy-hooks-file' to run SCRIPT.
agy's hooks.json maps hook names to their events, so ours is one entry,
replaced whole on every run; an event's handlers are listed directly, and a
tool event's are wrapped in a matcher group.  SCRIPT gets the event name as
its argument because agy's payload does not carry it."
  (let ((root (rsr/agent-sessions--read-json rsr/agent-sessions-agy-hooks-file))
        (spec (make-hash-table :test 'equal)))
    (dolist (ev rsr/agent-sessions-agy-hook-events)
      (let* ((event (if (consp ev) (car ev) ev))
             (handler (make-hash-table :test 'equal)))
        (puthash "type" "command" handler)
        (puthash "command" (format "%s %s" (shell-quote-argument script) event) handler)
        (puthash "timeout" 10 handler)
        (puthash event
                 (if (consp ev)
                     (let ((group (make-hash-table :test 'equal)))
                       (puthash "matcher" (cdr ev) group)
                       (puthash "hooks" (vector handler) group)
                       (vector group))
                   (vector handler))
                 spec)))
    (puthash rsr/agent-sessions--agy-hook-name spec root)
    (rsr/agent-sessions--write-json rsr/agent-sessions-agy-hooks-file root)))

(defun rsr/agent-sessions--unwire-agy ()
  "Remove our named hook from agy's hooks.json.  Returns t if it was there."
  (let ((file rsr/agent-sessions-agy-hooks-file))
    (when (file-exists-p file)
      (let ((root (rsr/agent-sessions--read-json file)))
        (when (gethash rsr/agent-sessions--agy-hook-name root)
          (remhash rsr/agent-sessions--agy-hook-name root)
          (rsr/agent-sessions--write-json file root)
          t)))))

(defun rsr/agent-sessions--unwire-pi ()
  "Remove the installed Pi extension.  Returns t if anything was removed."
  (let ((file rsr/agent-sessions-pi-extension-file))
    (when (file-exists-p file)
      (delete-file file)
      t)))

;;;###autoload
(defun rsr/agent-sessions-install (&optional force)
  "Wire this package's hooks into Claude Code, Codex, Pi and agy.
So a `claude'/`codex'/`pi'/`agy' run in any Emacs terminal reports to the dashboard,
without depending on any external tool (e.g. orca).  Idempotent — re-run any
time: after installing a second agent, moving this package, changing the hook
event lists, or removing orca.  Only touches hook entries pointing at this
package's own forwarder scripts; other hooks are left as-is.

Wires Claude when `~/.claude' exists, Codex when `~/.codex' exists, Pi
when `~/.pi' exists, and agy when `~/.gemini' exists; with a prefix arg (FORCE)
wires all regardless,
creating the config as needed.  Also starts the Emacs server, which the
hooks need to reach us."
  (interactive "P")
  (let ((claude-script (expand-file-name rsr/agent-sessions--claude-hook-script
                                         rsr/agent-sessions--dir))
        (codex-script (expand-file-name rsr/agent-sessions--codex-hook-script
                                        rsr/agent-sessions--dir))
        (pi-script (expand-file-name rsr/agent-sessions--pi-hook-script
                                     rsr/agent-sessions--dir))
        (agy-script (expand-file-name rsr/agent-sessions--agy-hook-script
                                      rsr/agent-sessions--dir))
        done)
    (dolist (s (list claude-script codex-script pi-script agy-script))
      (if (file-exists-p s)
          (set-file-modes s #o755)
        (error "agent-sessions: missing hook script %s" s)))
    (when (or force (file-directory-p
                     (file-name-directory rsr/agent-sessions-claude-settings-file)))
      (rsr/agent-sessions--wire rsr/agent-sessions-claude-settings-file
                               rsr/agent-sessions-claude-hook-events
                               (rsr/agent-sessions--claude-hook-command claude-script))
      (push "Claude" done))
    (when (or force (file-directory-p
                     (file-name-directory rsr/agent-sessions-codex-hooks-file)))
      (rsr/agent-sessions--wire rsr/agent-sessions-codex-hooks-file
                               rsr/agent-sessions-codex-hook-events
                               (shell-quote-argument codex-script))
      (push "Codex" done))
    (when (or force (file-directory-p "~/.pi"))
      (rsr/agent-sessions--wire-pi pi-script)
      (push "Pi" done))
    (when (or force (file-directory-p "~/.gemini"))
      (rsr/agent-sessions--wire-agy agy-script)
      (push "agy" done))
    (unless (server-running-p) (server-start))
    (if done
        (message "agent-sessions: wired %s (server running)"
                 (string-join (nreverse done) " + "))
      (message "agent-sessions: none of ~/.claude, ~/.codex, ~/.pi, ~/.gemini found; use `C-u M-x rsr/agent-sessions-install' to force"))))

;;;###autoload
(defun rsr/agent-sessions-uninstall ()
  "Remove this package's hooks from Claude Code, Codex, Pi and agy config.
Leaves every other hook (orca's, yours) intact, and leaves the forwarder
scripts on disk.  Safe to run whether or not `rsr/agent-sessions-install' ran."
  (interactive)
  (let ((changed (delq nil
                       (list (and (rsr/agent-sessions--unwire
                                   rsr/agent-sessions-claude-settings-file
                                   rsr/agent-sessions--claude-hook-script)
                                  "Claude")
                             (and (rsr/agent-sessions--unwire
                                   rsr/agent-sessions-codex-hooks-file
                                   rsr/agent-sessions--codex-hook-script)
                                  "Codex")
                             (and (rsr/agent-sessions--unwire-pi)
                                  "Pi")
                             (and (rsr/agent-sessions--unwire-agy)
                                  "agy")))))
    (message (if changed
                 (format "agent-sessions: unhooked from %s" (string-join changed " + "))
               "agent-sessions: nothing to remove"))))

(provide 'agent-sessions-wiring)

;;; agent-sessions-wiring.el ends here
