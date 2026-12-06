;;; agent-sessions-restore.el --- Log rows and the restore picker of agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'magit-section)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)
(require 'agent-sessions-terminals)
(require 'agent-sessions-store)
(require 'agent-sessions-shared)
(require 'agent-sessions-render)
(require 'agent-sessions-display)
(require 'agent-sessions-commands)

;;; Restoring sessions from the log -----------------------------------------

(defun rsr/agent-sessions--log-rows (where &optional args)
  "Return session-log rows matching WHERE as plists, newest ending first.
Deduplicated by agent session id, keeping each id's most recent row: the fork
transient can leave a second row carrying a parent's id, and one entry per
resumable session is what the caller wants either way.  Rows with no agent
session id are skipped — a bare terminal has nothing to resume, and `+' opens
one anyway."
  (mapcar
   (lambda (r)
     (pcase-let ((`(,sid ,type ,worktree ,repo ,label ,title ,closed ,reason) r))
       (list :agent-sid sid :agent-type type :worktree worktree :repo repo
             :label label :title title :closed-at closed :reason reason)))
   (sqlite-select
    (rsr/agent-sessions--db)
    (concat "SELECT agent_sid, agent_type, worktree, repo, label, title,
                    MAX(closed_at) AS closed_at, close_reason
               FROM sessions
              WHERE agent_sid IS NOT NULL AND agent_type IS NOT NULL AND "
            where
            " GROUP BY agent_sid ORDER BY closed_at DESC")
    args)))

(defface rsr/agent-session-restore-plans
  '((t :foreground "#e0af68"))
  "Face for a session's Plans folder in the `R' picker.")

(defface rsr/agent-session-restore-code
  '((t :foreground "#2ac3de"))
  "Face for a session's code folders in the `R' picker.")

(defun rsr/agent-sessions--log-row-session (row)
  "A stand-in session for session-log ROW, for the per-session lookups.
Notes, states and registered folders are keyed by `--session-note-keys', which
for a session with no buffer is its agent session id alone — the key those
were filed under while it ran."
  (list :agent-session-id (plist-get row :agent-sid)))

(defun rsr/agent-sessions--log-describe (row &optional label-width)
  "A one-line label for session-log ROW, for completion or confirmation.
LABEL-WIDTH pads the label column, default 28; see `--log-label-width'.
Ends with the start of the agent session id, which both names an untitled
session and keeps two sessions with the same label and title apart: the
picker looks a choice up by this string, so a duplicate would hide one."
  (let* ((sid (or (plist-get row :agent-sid) "?"))
         (state (rsr/agent-sessions--session-state
                 (rsr/agent-sessions--log-row-session row)))
         (title (plist-get row :title)))
    (concat (string-pad (or (plist-get row :label) "?") (or label-width 28))
            " "
            (format "%-7s " (or (plist-get row :agent-type) "?"))
            (string-pad (if state
                            (propertize state 'face
                                        (rsr/agent-sessions--state-face state))
                          "")
                        13)
            (or title (propertize "(no title)" 'face 'shadow))
            "  "
            (propertize (substring sid 0 (min 8 (length sid))) 'face 'shadow))))

(defun rsr/agent-sessions--log-label-width (rows)
  "The label column width that lines ROWS up: the longest label, at most 40."
  (min 40 (apply #'max 1 (mapcar (lambda (r) (length (or (plist-get r :label) "?")))
                                 rows))))

(defun rsr/agent-sessions--log-details (row)
  "What ROW's session was about: its Plans and code folders and its note.
Each folder is shown by its last path component, Plans and code in their own
faces; the note by its first line.  Empty when the session has none."
  (let* ((session (rsr/agent-sessions--log-row-session row))
         (name (lambda (path) (file-name-nondirectory (directory-file-name path))))
         (plans (rsr/agent-sessions--session-folder-paths session "plans"))
         (code (rsr/agent-sessions--session-folder-paths session "code"))
         (note (cdr (rsr/agent-sessions--note-find
                     (rsr/agent-sessions--session-note-keys session)))))
    (mapconcat
     #'identity
     (delq nil
           (list (and plans
                      (propertize (concat "plans:" (funcall name (car plans)))
                                  'face 'rsr/agent-session-restore-plans))
                 (and code
                      (propertize (concat "code:" (mapconcat name code ","))
                                  'face 'rsr/agent-session-restore-code))
                 (and note
                      (propertize (car (split-string note "\n"))
                                  'face 'rsr/agent-session-note))))
     "  ")))

(defun rsr/agent-sessions--log-annotate (row)
  "The trailing annotation for session-log ROW: when it ended, and how."
  (let ((at (plist-get row :closed-at)))
    (format "  %s, %s"
            (if at
                (format-time-string "%b %e %H:%M" (seconds-to-time at))
              "?")
            (pcase (plist-get row :reason)
              ("killed" "you closed it")
              ("agent-exit" "agent exited")
              ("superseded" "replaced in its terminal")
              ("emacs-exit" "Emacs quit")
              ("crash" "Emacs died")
              (other (or other "?"))))))

(defun rsr/agent-sessions--restore-title (buf row)
  "Restore session-log ROW's saved title as a user override on BUF.
The log records the title that labelled the old terminal.  Making it an
override preserves that label when the resumed agent emits fresh OSC titles."
  (when (buffer-live-p buf)
    (when-let ((title (plist-get row :title)))
      (with-current-buffer buf
        (setq-local rsr/agent-session-title-override title))
      (rsr/agent-sessions--refresh-if-visible)))
  buf)

(defun rsr/agent-sessions--never-saved-p (row)
  "Non-nil when ROW is a Claude or pi session with no saved conversation.
Both report a session id when the TUI opens but write the session file only
with the first prompt, so a session that was opened and never used is logged
yet cannot be resumed: `claude --resume' just fails with \"No conversation
found\".  Pi is only judged when its sessions directory exists, so a pi that
keeps its sessions somewhere else is never mistaken for an unused one.  Codex
is left alone: it reports its id on the first prompt, by which time its
rollout file exists."
  (let ((sid (plist-get row :agent-sid)))
    (pcase (plist-get row :agent-type)
      ("claude"
       (null (file-expand-wildcards
              (expand-file-name (format "projects/*/%s.jsonl" sid)
                                (or (getenv "CLAUDE_CONFIG_DIR") "~/.claude")))))
      ("pi"
       (let ((dir (expand-file-name "sessions"
                                    (or (getenv "PI_CODING_AGENT_DIR")
                                        "~/.pi/agent"))))
         (and (file-directory-p dir)
              (null (file-expand-wildcards
                     (expand-file-name (format "*/*_%s.jsonl" sid) dir)))))))))

(defun rsr/agent-sessions--restore-row (row)
  "Resume the session described by ROW, or jump to it if it is already open.
A resumed session is given `rsr/agent-sessions--restore-prompt' when set."
  (let* ((wt (plist-get row :worktree))
         (sid (plist-get row :agent-sid))
         (type (intern (plist-get row :agent-type)))
         (live (rsr/agent-sessions--buffer-for-agent-session sid)))
    (cond
     (live
      (rsr/agent-sessions--restore-title live row)
      (rsr/agent-sessions--show-terminal live)
      (message "That session is already open."))
     ((rsr/agent-sessions--never-saved-p row)
      (message "Nothing to resume: that %s session was never used."
               (plist-get row :agent-type)))
     (t
      (let* ((res (rsr/agent-sessions--resolve-resume-dir
                   wt sid (plist-get row :repo) (plist-get row :title)))
             (dir (plist-get res :dir)))
        (cond
         ((plist-get res :missing)
          (message "Worktree is gone and no main checkout found: %s" wt)
          nil)
         ((plist-get res :declined) nil)
         (t
          (rsr/agent-sessions--restore-title
           (rsr/agent-session-start dir type sid rsr/agent-sessions--restore-prompt)
           row))))))))

(defun rsr/agent-sessions-restore-filter-repo ()
  "Leave the `R' picker to narrow it to one repo, or to widen it again."
  (interactive)
  (setq rsr/agent-sessions--restore-filter-requested t)
  (exit-minibuffer))

(defun rsr/agent-sessions--log-row-repo (row)
  "The repo name ROW is filed under in the `R' picker's repo filter.
The repo root's name when the log has one; otherwise the label, which for a
keel terminal outside git is its group's name."
  (let ((repo (plist-get row :repo)))
    (if repo
        (rsr/agent-sessions--repo-name repo)
      (or (plist-get row :label) "?"))))

(defun rsr/agent-sessions--restore-candidate (row &optional label-width)
  "The `R' picker's line for ROW: dimmed when there is nothing to resume.
A never-used session stays listed rather than hidden, so the list still
accounts for every session the log knows; choosing one says why it is empty."
  (let ((line (rsr/agent-sessions--log-describe row label-width)))
    (if (rsr/agent-sessions--never-saved-p row)
        (propertize (substring-no-properties line) 'face 'shadow
                    'rsr/agent-sessions-never-used t)
      line)))

(defun rsr/agent-sessions--restore-annotation (row never-used)
  "The `R' picker's annotation for ROW: what it was about, then its ending."
  (let ((details (rsr/agent-sessions--log-details row)))
    (concat (if (string-empty-p details) "" (concat "  " details))
            (rsr/agent-sessions--log-annotate row)
            (if never-used (propertize ", never used" 'face 'shadow) ""))))

(defun rsr/agent-sessions--restore-read (rows repo)
  "Read one of ROWS in the minibuffer; REPO names an active filter, or nil.
Returns the chosen row, the symbol `filter' when the user asked to change the
repo filter, or nil.  Candidates keep the log's newest-first order: the table
declares an identity sort, or a completion UI that sorts by history or length
would scatter them."
  (let* ((width (rsr/agent-sessions--log-label-width rows))
         (table (mapcar (lambda (r)
                          (cons (rsr/agent-sessions--restore-candidate r width) r))
                        rows))
         (collection
          (lambda (string pred action)
            (if (eq action 'metadata)
                `(metadata
                  (display-sort-function . identity)
                  (cycle-sort-function . identity)
                  (annotation-function
                   . ,(lambda (k)
                        (when-let ((cell (assoc k table)))
                          (rsr/agent-sessions--restore-annotation
                           (cdr cell)
                           (get-text-property 0 'rsr/agent-sessions-never-used
                                              (car cell)))))))
              (complete-with-action action table string pred))))
         (filter-key (substitute-command-keys
                      "\\<rsr/agent-sessions-restore-minibuffer-map>\\[rsr/agent-sessions-restore-filter-repo]"))
         (prompt (if repo
                     (format "Restore session in %s (%s: all repos): " repo filter-key)
                   (format "Restore session (%s: one repo): " filter-key)))
         (choice
          (progn
            (setq rsr/agent-sessions--restore-filter-requested nil)
            (minibuffer-with-setup-hook
                (lambda ()
                  (use-local-map (make-composed-keymap
                                  rsr/agent-sessions-restore-minibuffer-map
                                  (current-local-map))))
              (completing-read prompt collection nil t)))))
    (if rsr/agent-sessions--restore-filter-requested
        'filter
      (cdr (assoc choice table)))))

;;; Restarting not-running rows

(defun rsr/agent-sessions--lost-rows-under (section)
  "The lost entries of the rows under SECTION, in row order."
  (let (losts)
    (cl-labels ((walk (s)
                  (if (eq (oref s type) 'rsr/agent-session-row)
                      (when-let* ((lost (rsr/agent-keel-lost-p (oref s value))))
                        (push lost losts))
                    (mapc #'walk (oref s children)))))
      (walk section))
    (nreverse losts)))

(defun rsr/agent-sessions--restart-lost-rows (losts)
  "Restart the lost terminals LOSTS, two seconds apart, then say how it went.
One already being restarted is left alone, so nothing starts twice."
  (let ((todo (seq-remove (lambda (l) (member (plist-get l :owner-id)
                                              rsr/agent-keel--restarting))
                          losts)))
    (if (null todo)
        (message "Already restarting %s"
                 (mapconcat (lambda (l) (plist-get l :title)) losts ", "))
      (let ((batch (list :left (length todo) :done 0 :failures nil))
            (i 0))
        (dolist (lost todo)
          (push (plist-get lost :owner-id) rsr/agent-keel--restarting)
          (run-at-time (* 2 i) nil #'rsr/agent-sessions--restart-lost-step lost batch)
          (cl-incf i))))))

(defun rsr/agent-sessions--restart-lost-step (lost batch)
  "Restart LOST, one of BATCH; the last of the batch says how it went.
BATCH is the plist (:left :done :failures) its steps share."
  (let ((owner-id (plist-get lost :owner-id))
        result)
    (unwind-protect
        (setq result (if (not (rsr/agent-keel--lost-for-owner owner-id))
                         ;; `k' took the row while this step waited.
                         (cons nil "removed")
                       (condition-case err
                           (rsr/agent-keel-restart-lost lost)
                         (error (cons nil (error-message-string err))))))
      (setq rsr/agent-keel--restarting (delete owner-id rsr/agent-keel--restarting))
      (if (car result)
          (cl-incf (plist-get batch :done))
        (push (format "%s: %s" (plist-get lost :title)
                      (or (cdr result) "interrupted"))
              (plist-get batch :failures)))
      (when (zerop (cl-decf (plist-get batch :left)))
        (let ((failures (reverse (plist-get batch :failures))))
          (if failures
              (message "Restarted %d; could not restart: %s"
                       (plist-get batch :done) (string-join failures "; "))
            (message "Restarted %d terminal(s)" (plist-get batch :done)))))
      (rsr/agent-sessions--refresh-if-visible))))

(defun rsr/agent-sessions--take-lost-place (buf lost &optional title)
  "Give BUF, restarted from LOST, what LOST's not-running row showed.
TITLE, the one its session log kept, becomes an override as for a resumed
agent; without it, LOST's title labels BUF until its program sets one.  The
note, workflow state, links and files kept under the old terminal id move
to BUF's: the member row, attachments, note and state of a shell were under
the lost terminal's owner (\"keel:ID\"), or once its old terminal id."
  (with-current-buffer buf
    (if title
        (setq-local rsr/agent-session-title-override title)
      (unless rsr/agent-session-title
        (setq-local rsr/agent-session-title (plist-get lost :title)))))
  (let* ((new-id (buffer-local-value 'rsr/agent-session-id buf))
         (old-id (plist-get lost :id))
         (session (or (and new-id (gethash new-id rsr/agent-sessions)) (list :buffer buf)))
         (old-keys (delq nil (list (and (plist-get lost :owner-id)
                                        (rsr/agent-keel--owner-key (plist-get lost :owner-id)))
                                   old-id)))
         ;; BUF's own keys, its most durable first, then the lost row's: a
         ;; shell's note and state are under its owner's key, the terminal
         ;; ids are where older ones were kept.  Writing under the first
         ;; drops the rest.
         (keys (seq-uniq (append (rsr/agent-sessions--session-note-keys session)
                                 (mapcar (lambda (key) (list "session" key)) old-keys)))))
    (when (and new-id old-id (not (equal new-id old-id)))
      (let ((new-key (rsr/agent-workspace--session-key session)))
        (dolist (old-key old-keys)
          (rsr/agent-sessions--rekey-session old-key new-key)))
      (rsr/agent-sessions--shared-paths-invalidate)
      (let ((note (cdr (rsr/agent-sessions--note-find keys)))
            (state (seq-some (lambda (k) (gethash k (rsr/agent-sessions--states-table)))
                             keys)))
        (when note (rsr/agent-sessions--note-set keys note))
        (when state (rsr/agent-sessions--state-set keys state)))))
  ;; The row's manual-order slot, too.
  (when-let* ((owner-id (plist-get lost :owner-id)))
    (rsr/agent-sessions--order-rename-member (rsr/agent-keel--owner-key owner-id)
                                             (buffer-name buf)))
  (rsr/agent-sessions--refresh-if-visible))

(defun rsr/agent-sessions--restore-picked (row)
  "Resume the picker's ROW: in place of its not-running row when it has one."
  (if-let* ((lost (rsr/agent-keel-lost-for-agent (plist-get row :agent-sid))))
      (rsr/agent-sessions--restart-lost-rows (list lost))
    (rsr/agent-sessions--restore-row row)))

(defun rsr/agent-sessions--section-name (section)
  "The name a repo or folder SECTION shows."
  (pcase (oref section type)
    ('rsr/agent-session-workspace (plist-get (oref section value) :name))
    (_ (or (plist-get (rsr/agent-sessions--folder (oref section value)) :name)
           "this folder"))))

;;;###autoload
(defun rsr/agent-sessions-restore ()
  "Restart what is not running, or resume a session that has ended.
On a not-running row, restart its terminal in place of the row.  On a workspace
or folder heading, restart every not-running row under it, two seconds
apart.  Anywhere else, pick a session from the log to resume.

The picker lists every session the log knows the end of, most recently
ended first.  Each line shows the session's workflow state, title and the
start of its agent session id; the annotation adds its Plans and code
folders, its note, and when and how it ended.  Sessions with nothing to
resume are dimmed.

\\<rsr/agent-sessions-restore-minibuffer-map>\\[rsr/agent-sessions-restore-filter-repo] \
narrows the list to one repo, and pressed again lists every
repo; the list starts unfiltered.  A session whose terminal is
somehow still open is switched to rather than resumed twice, and one whose
worktree has since been deleted says so instead of failing in a shell."
  (interactive)
  (let* ((section (and (derived-mode-p 'rsr/agent-sessions-mode)
                       (magit-current-section)))
         (type (and section (oref section type)))
         (lost (and (eq type 'rsr/agent-session-row)
                    (rsr/agent-keel-lost-p (oref section value)))))
    (cond
     (lost (rsr/agent-sessions--restart-lost-rows (list lost)))
     ((memq type '(rsr/agent-session-workspace rsr/agent-session-folder))
      (if-let* ((losts (rsr/agent-sessions--lost-rows-under section)))
          (rsr/agent-sessions--restart-lost-rows losts)
        (message "Nothing to restart under %s"
                 (rsr/agent-sessions--section-name section))))
     (t (rsr/agent-sessions--restore-pick)))))

(defun rsr/agent-sessions--restore-pick ()
  "Resume a session that has ended, picked from the log."
  (let ((rows (rsr/agent-sessions--log-rows "closed_at IS NOT NULL"))
        repo choice)
    (if (null rows)
        (message "No ended sessions in the log yet.")
      (while (eq 'filter
                 (setq choice
                       (rsr/agent-sessions--restore-read
                        (if repo
                            (seq-filter (lambda (r)
                                          (equal repo (rsr/agent-sessions--log-row-repo r)))
                                        rows)
                          rows)
                        repo)))
        (setq repo
              (unless repo
                (completing-read
                 "Only sessions from repo: "
                 (seq-uniq (mapcar #'rsr/agent-sessions--log-row-repo rows))
                 nil t))))
      (when choice
        (rsr/agent-sessions--restore-picked choice)))))

;;;###autoload
(defun rsr/agent-sessions-restore-previous ()
  "Reopen the sessions that were running when Emacs last stopped.
Covers both an Emacs that crashed and one that was quit while sessions were
still going — from here those are the same thing, and each closes its batch of
rows with a single timestamp, which is how the last batch is identified.

Deliberately not bound to a key: it is a recovery command, wanted rarely and
never by accident.  Sessions already open are skipped, as are worktrees that
no longer exist, and what is left is shown for confirmation before anything
is spawned.  Under keel it only says so: the lost terminals are already
not-running rows, and `R' restarts them."
  (interactive)
  (if (eq rsr/agent-sessions-terminal 'keel)
      ;; Under keel the lost terminals are already rows; R restarts them.
      (message "The terminals are on the dashboard; R restarts a not-running row, a folder or a repository")
    (let* ((rows (rsr/agent-sessions--log-rows
                  "close_reason IN ('crash', 'emacs-exit')
                   AND closed_at = (SELECT MAX(closed_at) FROM sessions
                                     WHERE close_reason IN ('crash', 'emacs-exit'))"))
           (live (seq-filter (lambda (r)
                               (rsr/agent-sessions--buffer-for-agent-session
                                (plist-get r :agent-sid)))
                             rows))
           (gone (seq-filter (lambda (r)
                               (not (file-directory-p (plist-get r :worktree))))
                             rows))
           (unused (seq-filter #'rsr/agent-sessions--never-saved-p
                               (seq-difference rows (append live gone))))
           (todo (seq-difference rows (append live gone unused))))
      (cond
       ((null rows) (message "No sessions were lost — nothing to restore."))
       ((null todo)
        (message "Nothing to restore: %d already open, %d worktree(s) gone, %d never used."
                 (length live) (length gone) (length unused)))
       (t
        (with-output-to-temp-buffer "*Agent Sessions Restore*"
          (princ (format "Sessions from the last Emacs (%s):\n\n"
                         (rsr/agent-sessions--log-annotate (car todo))))
          (let ((width (rsr/agent-sessions--log-label-width todo)))
            (dolist (r todo)
              (princ (concat "  " (rsr/agent-sessions--log-describe r width) "\n"))))
          (when live
            (princ (format "\nAlready open, will be skipped: %d\n" (length live))))
          (dolist (r gone)
            (princ (format "\nWorktree gone, cannot restore: %s\n"
                           (plist-get r :worktree))))
          (when unused
            (princ (format "\nNever used, nothing to resume: %d\n" (length unused)))))
        (when (y-or-n-p (format "Restore %d session(s)? " (length todo)))
          ;; Staggered: each spawns a terminal and types into it, and firing them
          ;; all in one go leaves the shells racing their own startup.
          (let ((n 0))
            (dolist (row todo)
              (run-at-time (* n 1.0) nil
                           (lambda (r)
                             (condition-case err
                                 (save-window-excursion
                                   (rsr/agent-sessions--restore-row r))
                               (error (message "agent-sessions: %s"
                                               (error-message-string err)))))
                           row)
              (setq n (1+ n))))
          (message "Restoring %d session(s)…" (length todo))))))))

(provide 'agent-sessions-restore)

;;; agent-sessions-restore.el ends here
