;;; agent-sessions-render.el --- Row faces, icons, tree build and the render entry for agent-sessions

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'magit-section)
(require 'agent-sessions-base)
(require 'agent-sessions-wiring)
(require 'agent-sessions-db)
(require 'agent-sessions-terminals)
(require 'agent-sessions-store)
(require 'agent-workspace)
(require 'agent-attachments)
(require 'agent-sessions-shared)

(defvar rsr/agent-sessions--view-filter)
(defvar rsr/agent-sessions--dirty)
(defvar rsr/agent-sessions--pending-goto)
(declare-function rsr/agent-sessions--goto-session-id "agent-sessions-display")

(defface rsr/agent-session-needs-attention
  '((t :inherit warning :weight bold :extend t
       :background "#4a3b00" :foreground "#ffd75f"))
  "Face for a session row that needs attention (spans the full row).")

(defface rsr/agent-session-error
  '((t :inherit error :weight bold :extend t
       :background "#4a1010" :foreground "#ff8f8f"))
  "Face for a session row in the error state (spans the full row).")

(defface rsr/agent-session-done
  '((t :inherit success :weight bold :extend t
       :background "#123d24" :foreground "#8ee6a8"))
  "Face for a session row whose program reported its turn done (spans the full row).
Green beside the amber of a blocked row, so \"finished, look when you like\"
reads apart from \"stuck until you act\".")

(defface rsr/agent-session-on-screen
  '((((background dark)) :background "#1f2f3a" :extend t)
    (t :background "#e3edf3" :extend t))
  "Background of the row whose terminal is on screen.
Left off a row that needs attention or has failed, whose own background says
more.")

(defface rsr/agent-session-on-screen-glyph
  '((t :inherit font-lock-function-name-face :weight bold))
  "Face for `rsr/agent-sessions-on-screen-glyph'.")

(defun rsr/agent-sessions--face-for (status &optional record)
  "The face spanning a row with STATUS and its OSC 7501 RECORD, if any.
A band for each status that wants the user: green for a record that is done,
amber for any other attention, red for an error."
  (pcase status
    ('needs-attention (if (eq (plist-get record :state) 'done)
                          'rsr/agent-session-done
                        'rsr/agent-session-needs-attention))
    ('error 'rsr/agent-session-error)
    (_ 'default)))

(defun rsr/agent-sessions--session-worktree-name (session)
  "Return SESSION's worktree directory name, including older registry entries."
  (or (plist-get session :worktree-name)
      (let* ((label (plist-get session :worktree))
             (path (plist-get session :worktree-path))
             (name (and path (file-name-nondirectory
                              (directory-file-name path)))))
        (if (and name label (string-prefix-p (concat name " (") label)
                 (string-suffix-p ")" label))
            name
          (or label name "?")))))

(defun rsr/agent-sessions--session-branch (session)
  "Return SESSION's branch, including older registry entries."
  (or (plist-get session :branch)
      (let* ((label (plist-get session :worktree))
             (name (rsr/agent-sessions--session-worktree-name session))
             (prefix (concat name " (")))
        (and label (string-prefix-p prefix label)
             (string-suffix-p ")" label)
             (substring label (length prefix) -1)))))

(defun rsr/agent-sessions--session-at-label (session &optional home)
  "The `@' label of SESSION's worktree, relative to workspace HOME."
  (let* ((label (rsr/agent-sessions--at-label
                 (plist-get session :worktree-path)
                 (rsr/agent-sessions--session-worktree-name session)
                 (rsr/agent-sessions--session-branch session)))
         (home (and home (rsr/agent-sessions--canonical-path home)))
         (repo (rsr/agent-sessions--session-repo session)))
    (if (and home repo (not (equal repo home)))
        (concat "@" (rsr/agent-sessions--repo-name repo) ":" (substring label 1))
      label)))

;;;; Line icons and part faces
;;
;; Every kind of line gets an icon, and the parts of a line their own face, so
;; a repo, a directory group, a session, a file and a link read differently at
;; a glance.  The faces inherit theme faces, so they follow light and dark
;; themes; customize any of them by name.

(defface rsr/agent-session-workspace
  '((t :inherit (font-lock-keyword-face bold)))
  "Face for a workspace heading.")

(defface rsr/agent-session-agent
  '((t :inherit font-lock-keyword-face))
  "Face for the agent name on a session row.")

(defface rsr/agent-session-status-running
  '((t :inherit success))
  "Face for the `running' status glyph.")

(defface rsr/agent-session-status-idle
  '((t :inherit font-lock-constant-face))
  "Face for the `idle' status glyph.")

(defface rsr/agent-session-status-stopped
  '((t :inherit shadow))
  "Face for the `stopped' status glyph.")

(defface rsr/agent-session-status-not-running
  '((t :inherit shadow))
  "Face for the `not-running' status glyph.")

(defface rsr/agent-session-status
  '((t :inherit font-lock-type-face))
  "Face for any other status glyph.")

(defface rsr/agent-session-worktree-name
  '((t :inherit font-lock-string-face))
  "Face for the `@' worktree label on a folder heading and a session row.")

(defface rsr/agent-session-detail
  '((t :inherit shadow))
  "Face for a session row's trailing details: folder, `↳ from', branch.")

(defface rsr/agent-session-link-kind
  '((t :inherit font-lock-builtin-face))
  "Face for the kind label of a shared link.")

(declare-function nerd-icons-icon-for-file "nerd-icons")

(defun rsr/agent-sessions--icon (kind &optional file face-property)
  "The icon for line KIND and a space, or \"\" with icons off or unavailable.
With FILE, use the icon `nerd-icons' gives that file's type.  Dress it in
FACE-PROPERTY, defaulting to `font-lock-face' for font-locked dashboard rows."
  (if (not (and rsr/agent-sessions-icons (require 'nerd-icons nil t)))
      ""
    (let* ((spec (and (not file)
                      (or (assoc kind rsr/agent-sessions--icon-specs)
                          (assq 'agent rsr/agent-sessions--icon-specs))))
           (icon (if file
                     (nerd-icons-icon-for-file file)
                   (funcall (nth 1 spec) (nth 2 spec))))
           (font (get-text-property 0 'face icon)))
      (concat (propertize (substring-no-properties icon) (or face-property 'font-lock-face)
                          (if spec (list font (nth 3 spec)) font))
              " "))))

(defun rsr/agent-sessions--dress (string face &optional face-property)
  "Layer FACE over STRING's parts, using FACE-PROPERTY (default `font-lock-face').
A plain `propertize' would replace an icon's font and the parts' colors.  A
part's own face wins, except under a highlight face (attention, error, an
unopened file or link), whose color must hold across the whole line."
  (let ((s (copy-sequence string))
        (pos 0)
        (len (length string))
        (prop (or face-property 'font-lock-face)))
    (while (< pos len)
      (let ((end (next-single-property-change pos prop s len))
            (own (get-text-property pos prop s)))
        (put-text-property pos end prop
                           (cond ((null own) face)
                                 ((memq face rsr/agent-sessions--highlight-faces)
                                  (list face own))
                                 (t (list own face)))
                           s)
        (setq pos end)))
    s))

(defun rsr/agent-sessions--status-face (status)
  "The face for the STATUS glyph on a session row."
  (pcase status
    ('running 'rsr/agent-session-status-running)
    ('idle 'rsr/agent-session-status-idle)
    ('stopped 'rsr/agent-session-status-stopped)
    ('not-running 'rsr/agent-session-status-not-running)
    (_ 'rsr/agent-session-status)))

(defun rsr/agent-sessions--attention-face (status &optional record)
  "The color of attention STATUS with RECORD where no row band carries it.
The bands' colors in a single face: `success' for done, `error' for an
error, `warning' for the rest."
  (cond ((eq status 'error) 'error)
        ((eq (plist-get record :state) 'done) 'success)
        (t 'warning)))

(defun rsr/agent-sessions--attention-mark (status &optional record)
  "` !' after a picker row whose glyph does not say it wants the user, or nil.
A record's glyph names what it wants, and an error's is `✖'; but the hooks'
`needs-attention' and the `u' mark draw `●', as a running row does, and a
picker has no row band, so without this only color would tell them apart."
  (and (eq status 'needs-attention) (not record)
       (propertize " !" 'face 'warning)))

(defun rsr/agent-sessions--status-glyph (status &optional record)
  "The glyph that stands for STATUS at the start of a session row.
A glyph rather than the status word keeps the row narrow enough for a side
window; the attention and error row faces still span the whole line.  With
RECORD, the root OSC 7501 record STATUS came from, the glyph says what the
status cannot: how far a working program is, which kind of block it waits on
\(`!' a permission, `?' a question, `⚷' a login), or that it is done (`✓')."
  (pcase (plist-get record :state)
    ('working (rsr/agent-sessions--progress-glyph (plist-get record :progress)))
    ('blocked (pcase (plist-get record :kind)
                ('question "?")
                ('auth "⚷")
                (_ "!")))
    ('done "✓")
    ('error "✖")
    ('idle "○")
    (_ (pcase status
         ('running "●")
         ('idle "◐")
         ('stopped "○")
         ('needs-attention "●")
         ('error "✖")
         ('not-running "◌")
         (_ " ")))))

(defun rsr/agent-sessions--progress-glyph (progress)
  "`●' for a working program, filled as far as PROGRESS (0-100), if it says."
  (cond ((null progress) "●")
        ((< progress 38) "◔")
        ((< progress 63) "◑")
        ((< progress 88) "◕")
        (t "●")))

(defun rsr/agent-sessions--record-echo (record)
  "What the OSC 7501 RECORD says, for its row's tooltip and eldoc, or nil.
The row shows only its glyph and progress; the message goes here."
  (when record
    (let ((kind (plist-get record :kind))
          (progress (plist-get record :progress))
          (msg (plist-get record :msg)))
      (concat (symbol-name (plist-get record :state))
              (and kind (format " (%s)" kind))
              (and progress (format " %d%%" progress))
              (and msg (concat ": " msg))))))

(defun rsr/agent-sessions--detail (string)
  "STRING in `rsr/agent-session-detail', or \"\" for an empty one."
  (if (string-empty-p string) "" (propertize string 'font-lock-face 'rsr/agent-session-detail)))

(defun rsr/agent-sessions--row-text (prefix state suffix face)
  "Build a session row: PREFIX, then STATE (when non-nil) and SUFFIX.
STATE goes at the end of what the row says rather than in a column, so a row
with none spends no blank space before its title.
FACE dresses the whole row (it is what spans an attention highlight across it),
and the state's own face is *merged* on top rather than replacing it — merged,
because the state faces set a foreground and the row face sets a background, and
either replacing the row face or letting it win would lose one of the two."
  (let* ((column (if state (concat "  " state) ""))
         (start (+ (length prefix) (if state 2 0)))
         (row (rsr/agent-sessions--dress (concat prefix column suffix) face))
         (state-face (and state (rsr/agent-sessions--state-face state))))
    (when state-face
      ;; A *list* of faces on `font-lock-face', not `add-face-text-property':
      ;; that function merges into `face', which these rows do not use (magit
      ;; buffers run font-lock, which owns `face'), so the merge was silently
      ;; ignored.  Earlier faces in the list win per attribute, which is
      ;; exactly the split wanted here — the state's foreground over the row's
      ;; background.
      (put-text-property start
                         (+ start (length state))
                         'font-lock-face (list state-face face)
                         row))
    row))

(defun rsr/agent-sessions--row-title (title)
  "TITLE without the activity glyph an agent puts in front of it.
Claude Code prefixes its terminal title with `✳' when idle and a braille
spinner frame while working; the row's own status glyph already says that."
  (replace-regexp-in-string "\\`[✳✻✽✶✢·⠀-⣿]+ *" "" (or title "")))

(defun rsr/agent-sessions--row-part-title (entry _ctx)
  "The session title for ENTRY, dimmed when the session is not running."
  (let* ((session (plist-get entry :session))
         (status (plist-get session :status))
         (title (rsr/agent-sessions--row-title (plist-get entry :title))))
    (if (eq status 'not-running)
        (propertize title 'font-lock-face 'shadow)
      title)))

(defun rsr/agent-sessions--row-part-unread (entry _ctx)
  "The unread inbox count (` ✉N') for ENTRY, or nil when none."
  (let* ((session (plist-get entry :session))
         (inbox-unread (if-let ((key (rsr/agent-workspace--session-key session)))
                           (rsr/agent-sessions--unread-of
                            (rsr/agent-attachments--owner 'session key))
                         0)))
    (when (> inbox-unread 0) (format " ✉%d" inbox-unread))))

(defun rsr/agent-sessions--row-part-badge (entry _ctx)
  "The orchestration unread-mail badge for ENTRY, or nil when none."
  (let ((badge (rsr/agent-orchestration--row-badge (plist-get entry :id))))
    (unless (string-empty-p badge) badge)))

(defun rsr/agent-sessions--row-part-at-label (entry _ctx)
  "The `@' worktree label for ENTRY, or nil.
Only present when it differs from the one its heading names."
  (when-let ((label (plist-get entry :at-label)))
    (propertize (concat "  " label)
                'font-lock-face 'rsr/agent-session-worktree-name)))

(defun rsr/agent-sessions--row-part-branched-from (entry ctx)
  "The `↳ from PARENT' note for ENTRY unless CTX suppresses it."
  (let ((branched-from (plist-get (plist-get entry :session) :branched-from))
        (suppress-parent-note (plist-get ctx :suppress-parent-note)))
    (when (and branched-from (not suppress-parent-note))
      (rsr/agent-sessions--detail (format "  ↳ from %s" (cdr branched-from))))))

(defun rsr/agent-sessions--row-part-branch (entry _ctx)
  "The branch name in parens for ENTRY when worktree labels show folders.
The `@' column already names the branch unless it is set to show folders."
  (when-let ((branch (and (eq rsr/agent-sessions-worktree-label 'folder)
                          (rsr/agent-sessions--session-branch
                           (plist-get entry :session)))))
    (rsr/agent-sessions--detail (format "  (%s)" branch))))

(defun rsr/agent-sessions--short-local-path (path limit)
  "Shorten the absolute or `~' PATH to LIMIT columns with `…'.
Keeps the root and as many trailing components as fit, always at least the
last one; a last component that alone overflows keeps only its end."
  (if (<= (length path) limit)
      path
    (let* ((home-rel (string-prefix-p "~" path))
           (root (if home-rel "~/" "/"))
           (parts (split-string path "/" t))
           (tail-parts (if home-rel (cdr parts) parts))
           (last-part (car (last tail-parts)))
           (many (cdr tail-parts))
           ;; Room for the last component after the root (and `…/' if elided).
           (room (- limit (length root) (if many 2 0))))
      (when (> (length last-part) (max room 2))
        (setq last-part (concat "…" (substring last-part
                                               (- (length last-part)
                                                  (max (1- room) 1))))))
      (if (null many)
          (concat root last-part)
        (let ((acc last-part)
              (rest (nreverse (butlast tail-parts)))
              (done nil))
          (while (and rest (not done))
            (let ((candidate (concat (car rest) "/" acc)))
              (if (<= (+ (length root) 2 (length candidate)) limit)
                  (setq acc candidate
                        rest (cdr rest))
                (setq done t))))
          (concat root (if rest "…/" "") acc))))))

(defun rsr/agent-sessions--short-path (dir &optional max-len)
  "Abbreviate DIR (`~/' for home) and shorten long paths with `…'.
Keeps the root (`~' or `/') and as many trailing components as fit within
MAX-LEN (default 36), always keeping at least the last component.  A remote
DIR keeps its TRAMP prefix (`/ssh:host:') and is not abbreviated, so no
connection is opened."
  (let ((limit (or max-len 36))
        (remote (file-remote-p dir)))
    (if remote
        (let ((local (directory-file-name (or (file-local-name dir) "/"))))
          (concat remote
                  (rsr/agent-sessions--short-local-path
                   (if (string-empty-p local) "/" local)
                   (max 8 (- limit (length remote))))))
      (rsr/agent-sessions--short-local-path
       (directory-file-name (abbreviate-file-name dir)) limit))))

(defun rsr/agent-sessions--terminal-cwd (buf)
  "Current directory of plain terminal BUF, or nil.
Reads BUF's `default-directory' only: no owner call, so a render never waits.
A keel pane's is kept current by the minute `rsr/agent-keel--sync'."
  (when (buffer-live-p buf)
    (let ((dir (buffer-local-value 'default-directory buf)))
      (and (stringp dir) (not (string-empty-p dir)) dir))))

(defun rsr/agent-sessions--row-part-path (entry _ctx)
  "Abbreviated current directory for a plain terminal ENTRY, or nil."
  (let* ((session (plist-get entry :session))
         (buf (plist-get session :buffer)))
    (when (and (plist-get session :synthetic-terminal)
               (buffer-live-p buf))
      (when-let* ((dir (rsr/agent-sessions--terminal-cwd buf)))
        (rsr/agent-sessions--detail
         (concat "  " (rsr/agent-sessions--short-path dir)))))))

(defun rsr/agent-sessions--row-part-agent (entry _ctx)
  "The agent for ENTRY: its own icon alone, else the icon and its name.
The agent goes last: the title is what tells rows apart.  An agent with an
icon of its own (`rsr/agent-sessions--icon-specs') needs no name beside it,
which leaves the width to the progress bar.  Anything else keeps its name: a
command in a plain terminal or the backend at its prompt, whose generic icon
would not say what runs, and every agent when icons are off."
  (when-let ((agent (plist-get (plist-get entry :session) :agent-type)))
    (let ((icon (rsr/agent-sessions--icon agent)))
      (if (and (stringp agent)
               (assoc agent rsr/agent-sessions--icon-specs)
               (not (string-empty-p icon)))
          (concat "  " (string-trim-right icon))
        (concat "  " icon
                (propertize (format "%s" agent)
                            'font-lock-face 'rsr/agent-session-agent))))))

(defface rsr/agent-session-progress
  '((t :inherit font-lock-constant-face))
  "Face for the progress bar a working program reports on its row.")

(defun rsr/agent-sessions--row-part-progress (entry _ctx)
  "`▰▰▰▱▱ 60%' for the progress ENTRY's working program reports, or nil."
  (let* ((record (plist-get (plist-get entry :session) :program-status))
         (progress (and (eq (plist-get record :state) 'working)
                        (plist-get record :progress))))
    (when progress
      (let ((filled (floor (+ progress 10) 20)))
        (propertize (format "  %s%s %d%%"
                            (make-string filled ?▰) (make-string (- 5 filled) ?▱)
                            progress)
                    'font-lock-face 'rsr/agent-session-progress)))))

(defun rsr/agent-sessions--row-part-subagents (entry _ctx)
  "`↳N' for the N child records (subagents) of ENTRY's program, or nil.
The count is the row session's `:subagents' (`rsr/agent-sessions--row-session')."
  (let ((count (plist-get (plist-get entry :session) :subagents)))
    (when (and count (> count 0)) (format "  ↳%d" count))))

(defcustom rsr/agent-sessions-row-parts
  '(rsr/agent-sessions--row-part-title
    rsr/agent-sessions--row-part-unread
    rsr/agent-sessions--row-part-badge
    rsr/agent-sessions--row-part-at-label
    rsr/agent-sessions--row-part-branched-from
    rsr/agent-sessions--row-part-branch
    rsr/agent-sessions--row-part-path
    rsr/agent-sessions--row-part-agent
    rsr/agent-sessions--row-part-subagents
    rsr/agent-sessions--row-part-progress)
  "Ordered list of functions that build the body of a dashboard session row.
Each function is called with (ENTRY CONTEXT), where ENTRY is the session
entry plist and CONTEXT is a plist (including `:suppress-parent-note'), and
returns a string or nil.  The row body is the concatenation of all non-nil
return values.  A function that signals contributes nothing to the row."
  :type '(repeat function)
  :group 'rsr/agent-sessions)

(defconst rsr/agent-sessions--past-row-parts
  '((rsr/agent-sessions--row-part-title rsr/agent-sessions--row-part-unread
     rsr/agent-sessions--row-part-badge rsr/agent-sessions--row-part-at-label
     rsr/agent-sessions--row-part-branched-from rsr/agent-sessions--row-part-branch
     rsr/agent-sessions--row-part-agent)
    (rsr/agent-sessions--row-part-title rsr/agent-sessions--row-part-unread
     rsr/agent-sessions--row-part-badge rsr/agent-sessions--row-part-at-label
     rsr/agent-sessions--row-part-branched-from rsr/agent-sessions--row-part-branch
     rsr/agent-sessions--row-part-path rsr/agent-sessions--row-part-agent)
    (rsr/agent-sessions--row-part-title rsr/agent-sessions--row-part-unread
     rsr/agent-sessions--row-part-badge rsr/agent-sessions--row-part-at-label
     rsr/agent-sessions--row-part-branched-from rsr/agent-sessions--row-part-branch
     rsr/agent-sessions--row-part-path rsr/agent-sessions--row-part-agent
     rsr/agent-sessions--row-part-children))
  "The defaults `rsr/agent-sessions-row-parts' had in earlier releases.")

(defun rsr/agent-sessions--migrate-row-parts ()
  "Bring a value of `rsr/agent-sessions-row-parts' from an earlier release up to date.
A reload keeps the value the earlier defcustom set, so one still an earlier
default takes today's.  A list the user wrote is theirs, order and all; the
part it may name from before, `rsr/agent-sessions--row-part-children', is an
alias of the one that replaced it."
  (when (member rsr/agent-sessions-row-parts rsr/agent-sessions--past-row-parts)
    (setq rsr/agent-sessions-row-parts
          (eval (car (get 'rsr/agent-sessions-row-parts 'standard-value)) t))))

(define-obsolete-function-alias 'rsr/agent-sessions--row-part-children
  #'rsr/agent-sessions--row-part-subagents "2026-12-09")

(rsr/agent-sessions--migrate-row-parts)

(defvar rsr/agent-sessions--failed-row-parts nil
  "Row parts that already signalled, so each is reported once, not per redraw.")

(defun rsr/agent-sessions--call-row-part (fn entry ctx)
  "Call row part FN with ENTRY and CTX; a signal yields nil, logged once."
  (condition-case err
      (funcall fn entry ctx)
    (error
     (unless (memq fn rsr/agent-sessions--failed-row-parts)
       (push fn rsr/agent-sessions--failed-row-parts)
       (message "agent-sessions: row part %S failed: %s"
                fn (error-message-string err)))
     nil)))

(defun rsr/agent-sessions--render-row-parts (entry ctx)
  "Concatenate the non-nil strings from `rsr/agent-sessions-row-parts' for ENTRY and CTX."
  (mapconcat (lambda (fn)
               (let ((part (rsr/agent-sessions--call-row-part fn entry ctx)))
                 (if (stringp part) part "")))
             rsr/agent-sessions-row-parts
             ""))

(defun rsr/agent-sessions--insert-session (entry &optional depth suppress-parent-note)
  "Insert a session row for ENTRY.
DEPTH indents the row (children of a branched-from parent are rendered one
level deeper).  When SUPPRESS-PARENT-NOTE is non-nil the `↳ from …' suffix is
omitted — used when the row is already nested under its parent, where the
indentation conveys the relationship."
  (let* ((id (plist-get entry :id))
         (session (plist-get entry :session))
         (status (plist-get session :status))
         (record (plist-get session :program-status))
         (face (rsr/agent-sessions--face-for status record))
         (marker (propertize (concat (rsr/agent-sessions--status-glyph status record) " ")
                             'font-lock-face (rsr/agent-sessions--status-face status)))
         (indent (make-string (* 2 (or depth 0)) ?\s))
         ;; A child row draws `└' in its last indent step, so the tie to the
         ;; parent above shows even where the indent alone is easy to miss.
         (connector (if (and depth (> depth 0))
                        (concat (make-string (* 2 (1- depth)) ?\s)
                                (propertize "└ " 'font-lock-face
                                            'rsr/agent-session-detail))
                      ""))
         (base "    ")
         (ctx (list :depth depth :suppress-parent-note suppress-parent-note)))
    ;; Record what this row *shows*, for `N'/`P' (see the variable's docstring).
    (push (cons (line-beginning-position) status) rsr/agent-sessions--row-status)
    (push (cons (line-beginning-position) (plist-get session :buffer))
          rsr/agent-sessions--row-buffers)
    (magit-insert-section (rsr/agent-session-row id)
      ;; A heading rather than a plain insert so the row's note becomes its
      ;; collapsible body; with no note the body is empty and magit shows no
      ;; fold indicator.
      (magit-insert-heading
        (let ((row (rsr/agent-sessions--row-text
                    (concat base connector marker
                            (rsr/agent-sessions--render-row-parts entry ctx))
                    (rsr/agent-sessions--session-state session)
                    "\n"
                    face))
              (echo (rsr/agent-sessions--record-echo record)))
          (if echo (propertize row 'help-echo echo) row)))
      (rsr/agent-sessions--insert-note
       (rsr/agent-sessions--session-note-keys session)
       (concat base indent "    ")))))

(defun rsr/agent-sessions--nest-entries (entries)
  "Return ENTRIES in drawn order as a list of (ENTRY DEPTH NESTED).
A session whose `:branched-from' parent id matches another entry in ENTRIES is
placed directly beneath that parent (one extra level per hop); entries whose
parent isn't in this list sit at the top level.  NESTED is non-nil for a row
placed under its parent.

The parent/child graph is built and walked by unique entry `:id' (never by
the shared agent session id) and a session is never made its own parent, so
duplicate session ids and reference cycles cannot cause infinite recursion; a
visited set and a final safety-net pass guarantee each entry appears exactly
once.  This is the one copy of the rule: `rsr/agent-sessions--insert-entries'
draws from it and `rsr/agent-sessions--display-order' reads the same order."
  (let ((by-sid (make-hash-table :test 'equal))    ; agent-session-id -> entries
        (children (make-hash-table :test 'equal))  ; parent entry :id -> child entries
        (parent-of (make-hash-table :test 'equal)) ; entry :id -> t when it has a parent
        (roots nil)
        (out nil))
    ;; Index sid -> list of entries (a session id can appear in more than one
    ;; terminal — notably a just-forked child briefly shares its parent's id
    ;; until the fork mints a new one).
    (dolist (e entries)
      (let ((sid (plist-get (plist-get e :session) :agent-session-id)))
        (when sid (push e (gethash sid by-sid)))))
    (maphash (lambda (sid es) (puthash sid (nreverse es) by-sid)) by-sid)
    ;; Resolve each entry's parent from its recorded parent session id.  Match a
    ;; *different* entry carrying that id: a fork can transiently share its
    ;; parent's session id, so `sid = psid' is fine as long as it's another
    ;; terminal.  The visited set below is what actually prevents cycles.
    (dolist (e entries)
      (let* ((psid (car (plist-get (plist-get e :session) :branched-from)))
             (parent (and psid
                          (seq-find (lambda (c) (not (eq c e)))
                                    (gethash psid by-sid)))))
        (when parent
          (puthash (plist-get e :id) t parent-of)
          (push e (gethash (plist-get parent :id) children)))))
    (dolist (e entries)
      (unless (gethash (plist-get e :id) parent-of)
        (push e roots)))
    (setq roots (nreverse roots))
    (let ((visited (make-hash-table :test 'equal)))
      (cl-labels ((emit (e depth nested)
                    (unless (gethash (plist-get e :id) visited)
                      (puthash (plist-get e :id) t visited)
                      (push (list e depth nested) out)
                      (dolist (c (reverse (gethash (plist-get e :id) children)))
                        (emit c (1+ depth) t)))))
        (dolist (r roots) (emit r 0 nil))
        ;; Safety net: any entry not reached from a root (e.g. a mutual cycle)
        ;; still appears, at top level.
        (dolist (e entries) (emit e 0 nil))))
    (nreverse out)))

(defun rsr/agent-sessions--insert-entries (entries)
  "Insert ENTRIES, nesting any branched session under its parent when present.
The order and depths are `rsr/agent-sessions--nest-entries'."
  (pcase-dolist (`(,e ,depth ,nested) (rsr/agent-sessions--nest-entries entries))
    (rsr/agent-sessions--insert-session e depth nested)))

(defun rsr/agent-sessions--entry-created (entry)
  "ENTRY's buffer creation time, or nil for a buffer registered before the
`rsr/agent-session--created-at' stamp existed."
  (let ((buf (plist-get (plist-get entry :session) :buffer)))
    (and (buffer-live-p buf)
         (buffer-local-value 'rsr/agent-session--created-at buf))))

(defun rsr/agent-sessions--entry-buffer-name (entry)
  (rsr/agent-sessions--session-buffer-name (plist-get entry :session)))

(defun rsr/agent-sessions--session-order-key (session)
  "SESSION's manual-order key: its buffer name.
A not-running row has no buffer, so it uses `rsr/agent-keel--owner-key',
the name layouts use; `rsr/agent-sessions--take-lost-place' hands that slot
to the restarted terminal's buffer."
  (if (plist-get session :lost)
      (or (rsr/agent-keel--owner-key (plist-get session :owner-id)) "")
    (rsr/agent-sessions--session-buffer-name session)))

(defun rsr/agent-sessions--entry-order-key (entry)
  (rsr/agent-sessions--session-order-key (plist-get entry :session)))

(defun rsr/agent-sessions--sort-entries (entries)
  "Sort ENTRIES oldest-first by buffer creation time, then buffer name.
Every key is stable under ordinary activity: none of them changes when a
session runs a tool or changes status, so two busy sessions keep their
positions instead of trading places on hook events.  The buffer name is the
final tie-break so the order never depends on hash-table iteration order (e.g.
for buffers with no creation stamp)."
  (sort (copy-sequence entries)
        (lambda (a b)
          (let ((ca (rsr/agent-sessions--entry-created a))
                (cb (rsr/agent-sessions--entry-created b)))
            (cond ((and ca cb (not (time-equal-p ca cb))) (time-less-p ca cb))
                  ;; Unstamped buffers sort after stamped ones.
                  ((and ca (not cb)) t)
                  ((and cb (not ca)) nil)
                  (t (string< (rsr/agent-sessions--entry-buffer-name a)
                              (rsr/agent-sessions--entry-buffer-name b))))))))

(defface rsr/agent-session-note
  '((t :inherit font-lock-comment-face))
  "Face for a note attached to a repo, worktree, or session row.")

(defun rsr/agent-sessions--insert-note (keys indent)
  "Insert the note for KEYS, if any, as a section indented by INDENT.
The note's first line is the section heading and the rest its body, so TAB
collapses a long note to one line and expands it again.  Fold state survives
the dashboard's re-render because magit caches it per section identity, and a
note's identity is its key — not its position or text."
  (when-let ((found (rsr/agent-sessions--note-find keys)))
    (let ((lines (split-string (cdr found) "\n")))
      (magit-insert-section (rsr/agent-session-note (car found))
        (magit-insert-heading
          (rsr/agent-sessions--dress
           (concat indent
                   (let ((icon (rsr/agent-sessions--icon 'note)))
                     (if (string-empty-p icon) "· " icon))
                   (car lines))
           'rsr/agent-session-note))
        (dolist (line (cdr lines))
          (insert (propertize (concat indent "  " line "\n")
                              'font-lock-face 'rsr/agent-session-note)))))))

(defun rsr/agent-sessions--shared-at-label (entries &optional home)
  "The `@' label most of ENTRIES share, or nil when ENTRIES is empty.
HOME is the workspace's home repository used as the reference root."
  (let (counts)
    (dolist (e entries)
      (let ((label (rsr/agent-sessions--session-at-label (plist-get e :session) home)))
        (setf (alist-get label counts 0 nil #'equal)
              (1+ (alist-get label counts 0 nil #'equal)))))
    (car (car (sort (nreverse counts) (lambda (a b) (> (cdr a) (cdr b))))))))

(defun rsr/agent-sessions--label-entries (entries &optional home)
  "ENTRIES, each carrying the `@' label its row shows as `:at-label'.
HOME is the workspace's home repository used as the reference root.
A row shows its label only when it differs from the one its heading shows:
its folder's, or for a row in no folder, its workspace's."
  (let ((shared (mapcar (lambda (group)
                          (cons (car group)
                                (rsr/agent-sessions--shared-at-label
                                 (cdr group) home)))
                        (seq-group-by (lambda (e)
                                        (rsr/agent-sessions--folder-for-session
                                         (plist-get e :session)))
                                      entries))))
    (mapcar (lambda (e)
              (let* ((session (plist-get e :session))
                     (label (rsr/agent-sessions--session-at-label session home))
                     (folder-label
                      (cdr (assoc (rsr/agent-sessions--folder-for-session session)
                                  shared))))
                (append (list :at-label (unless (equal label folder-label) label))
                        e)))
            entries)))

(defun rsr/agent-sessions--entry-workspace-id (entry)
  "Return ENTRY's workspace id from the in-memory member cache, or nil.
Rendering never writes a member row."
  (let ((session (plist-get entry :session)))
    (seq-some (lambda (key)
                (and (hash-table-p rsr/agent-sessions--workspace-assignments)
                     (gethash key rsr/agent-sessions--workspace-assignments)))
              (rsr/agent-sessions--member-keys session))))

(defun rsr/agent-sessions--entries-by-workspace (entries)
  "Index ENTRIES by workspace ID, in reverse input order."
  (rsr/agent-sessions--load-folders)
  (let ((by-ws (make-hash-table :test 'eql)))
    (dolist (e entries by-ws)
      (when-let ((ws-id (rsr/agent-sessions--entry-workspace-id e)))
        (push e (gethash ws-id by-ws))))))

(defun rsr/agent-sessions--build-tree (entries)
  "Build tree nodes for every live workspace, grouping ENTRIES into them.
Each node is (:workspace PLIST :entries ENTRIES :folders FOLDERS).
Workspaces are in manual order, else most recently used first (`used_at')."
  (let ((by-ws (rsr/agent-sessions--entries-by-workspace entries)))
    (let ((nodes
           (mapcar
            (lambda (ws)
              (let* ((id (plist-get ws :id))
                     (home (plist-get ws :home))
                     (raw (nreverse (gethash id by-ws)))
                     (labeled (rsr/agent-sessions--label-entries raw home))
                     (sorted
                      (rsr/agent-sessions--apply-manual-order
                       (rsr/agent-sessions--sessions-scope (format "%s" id) "")
                       #'rsr/agent-sessions--entry-order-key
                       (rsr/agent-sessions--sort-entries labeled)))
                     (folders
                      (rsr/agent-sessions--apply-manual-order
                       (rsr/agent-sessions--folders-scope id)
                       #'rsr/agent-sessions--folder-key
                       (sort (copy-sequence (rsr/agent-sessions--folders-for-workspace id))
                             (lambda (a b)
                               (string-lessp (plist-get a :name)
                                             (plist-get b :name)))))))
                (list :workspace ws :entries sorted :folders folders)))
            (rsr/agent-workspace--live))))
      (rsr/agent-sessions--apply-manual-order
       rsr/agent-sessions--workspaces-scope
       (lambda (node)
         (rsr/agent-sessions--workspace-key (plist-get node :workspace)))
       nodes))))

(defvar rsr/agent-sessions--unread-table nil
  "During a render, owner cons to unread inbox count, read in one query; else nil.")

(defvar rsr/agent-sessions--working-view-ids 'unread
  "Working-view workspace ids read once per render, or `unread' outside one.")

(defun rsr/agent-sessions--working-view-ids ()
  "Return working-view workspace ids, from the render's snapshot when bound."
  (if (eq rsr/agent-sessions--working-view-ids 'unread)
      (rsr/agent-workspace--working-view)
    rsr/agent-sessions--working-view-ids))

(defun rsr/agent-sessions--unread-of (owner)
  "Return the unread inbox count of OWNER, from the render's table when it has one."
  (if rsr/agent-sessions--unread-table
      (gethash owner rsr/agent-sessions--unread-table 0)
    (rsr/agent-attachments--unread-count owner)))

(defun rsr/agent-sessions--workspace-unread-count (id folders members entries)
  "Return unread inbox count over workspace ID, FOLDERS, MEMBERS and ENTRIES."
  (let ((keys (delete-dups
               (delq nil
                     (append (mapcar (lambda (m) (plist-get m :key)) members)
                             (mapcar (lambda (e)
                                       (rsr/agent-workspace--session-key
                                        (plist-get e :session)))
                                     entries))))))
    (+ (rsr/agent-sessions--unread-of
        (rsr/agent-attachments--owner 'workspace id))
       (cl-loop for f in folders
                sum (rsr/agent-sessions--unread-of
                     (rsr/agent-attachments--owner 'folder (plist-get f :id))))
       (cl-loop for k in keys
                sum (rsr/agent-sessions--unread-of
                     (rsr/agent-attachments--owner 'session k))))))

(defconst rsr/agent-sessions--count-signs '("!" "?" "⚷" "✓" "✖" "●")
  "The signs headings and the dashboard's mode line count rows under, in order.")

(defun rsr/agent-sessions--count-sign (status &optional record)
  "The sign a row with STATUS and its OSC 7501 RECORD counts under, or nil.
An attention row counts under its glyph, so a count says what its rows want.
The hooks' `needs-attention' knows no kind and its glyph `●' would read as
working, so it counts under `!', the sign for \"needs you\".  A running row
counts under `●' whatever its progress; any other row is not counted."
  (pcase status
    ('running "●")
    ('error "✖")
    ('needs-attention
     (if record (rsr/agent-sessions--status-glyph status record) "!"))))

(defun rsr/agent-sessions--status-counts (entries &optional attention-only)
  "ENTRIES' rows counted by sign, as ((SIGN . N) ...) in display order.
Signs and order are `rsr/agent-sessions--count-signs'; a sign no row has is
left out.  ATTENTION-ONLY leaves running rows uncounted."
  (let (counts)
    (dolist (e entries)
      (let* ((session (plist-get e :session))
             (sign (rsr/agent-sessions--count-sign
                    (plist-get session :status)
                    (plist-get session :program-status))))
        (when (and sign (not (and attention-only (equal sign "●"))))
          (cl-incf (alist-get sign counts 0 nil #'equal)))))
    (delq nil (mapcar (lambda (sign) (assoc sign counts))
                      rsr/agent-sessions--count-signs))))

(defun rsr/agent-sessions--format-counts (counts face-property)
  "COUNTS as ` !1 ?1 ✓1', each colored as its rows are, by FACE-PROPERTY."
  (mapconcat (lambda (count)
               (propertize (format " %s%d" (car count) (cdr count))
                           face-property
                           (pcase (car count)
                             ("✓" 'success)
                             ("✖" 'error)
                             ("●" 'rsr/agent-session-status-running)
                             (_ 'warning))))
             counts ""))

(defun rsr/agent-sessions--workspace-summary (id folders entries working-ids)
  "Compute workspace ID's markers and member count for dashboard and pickers.
`:attention' counts its rows that want the user, by kind
\(`rsr/agent-sessions--status-counts')."
  (let ((members (rsr/agent-sessions--workspace-members-cached id)))
    (list :current (eql id rsr/agent-workspace-current)
          :in-view (memq id working-ids)
          :attention (rsr/agent-sessions--status-counts entries t)
          :member-count (length members)
          :unread (rsr/agent-sessions--workspace-unread-count id folders members entries))))

(defun rsr/agent-sessions--workspace-summaries (workspaces &optional live-entries)
  "Snapshot dashboard summaries for WORKSPACES, keyed by id.
When LIVE-ENTRIES is non-nil (or `none' for an empty snapshot), reuse it
instead of scanning live entries again."
  (when workspaces
    (rsr/agent-sessions--sync-db-caches)
    (let ((rsr/agent-sessions--unread-table (rsr/agent-attachments--unread-table))
          (rsr/agent-sessions--members-by-workspace
           (rsr/agent-sessions--members-by-workspace-table))
          (working-ids (rsr/agent-workspace--working-view))
          (entries (rsr/agent-sessions--entries-by-workspace
                    (if live-entries (unless (eq live-entries 'none) live-entries)
                      (rsr/agent-sessions--live-entries))))
          (summaries (make-hash-table :test #'eql)))
      (dolist (ws workspaces summaries)
        (let ((id (plist-get ws :id)))
          (puthash id (rsr/agent-sessions--workspace-summary
                       id (rsr/agent-sessions--folders-for-workspace id)
                       (gethash id entries) working-ids)
                   summaries))))))

(defun rsr/agent-sessions--workspace-markers (summary face-property)
  "Format SUMMARY as (CURRENT . STATUS), styling with FACE-PROPERTY."
  (let ((unread (plist-get summary :unread)))
    (cons (and (plist-get summary :current) "●")
          (concat (when (plist-get summary :in-view) (propertize " [view]" face-property 'shadow))
                  (rsr/agent-sessions--format-counts (plist-get summary :attention)
                                                     face-property)
                  (when (> unread 0) (propertize (format " ✉%d" unread) face-property 'warning))))))

(defun rsr/agent-sessions--insert-workspace (node)
  "Insert workspace tree NODE into the dashboard buffer."
  (let* ((ws (plist-get node :workspace))
         (id (plist-get ws :id))
         (name (plist-get ws :name))
         (home (plist-get ws :home))
         (entries (plist-get node :entries))
         (folders (plist-get node :folders))
         (summary (rsr/agent-sessions--workspace-summary id folders entries
                                                         (rsr/agent-sessions--working-view-ids)))
         (markers (rsr/agent-sessions--workspace-markers summary 'font-lock-face)))
    (magit-insert-section (rsr/agent-session-workspace (list :id id :name name))
      (magit-insert-heading
        (rsr/agent-sessions--icon 'workspace)
        (if (car markers) (concat (car markers) " ") "")
        (propertize name 'font-lock-face 'rsr/agent-session-workspace)
        (cdr markers)
        (if-let ((label (rsr/agent-sessions--shared-at-label
                         (rsr/agent-sessions--folder-entries
                          (list :id nil) entries)
                         home)))
            (propertize (concat "  " label)
                        'font-lock-face 'rsr/agent-session-worktree-name)
          ""))
      (rsr/agent-sessions--insert-note
       (list (rsr/agent-sessions--workspace-note-key ws))
       "  ")
      ;; Sessions in no folder sit directly under the workspace, before the folders:
      ;; after them they would read as the last folder's rows.
      (rsr/agent-sessions--insert-folder (list :id nil) entries id home)
      (dolist (folder folders)
        (rsr/agent-sessions--insert-folder folder entries id home))
      (insert "\n"))))

(defun rsr/agent-sessions--folder-entries (folder entries)
  "Return live ENTRIES assigned to FOLDER, including No folder."
  (seq-filter (lambda (entry)
                (equal (plist-get folder :id)
                       (rsr/agent-sessions--folder-for-session
                        (plist-get entry :session))))
              entries))

(defun rsr/agent-sessions--folder-unread-count (folder workspace-id)
  "Return the unread inbox count of FOLDER's own items and its members'."
  (+ (rsr/agent-sessions--unread-of
      (rsr/agent-attachments--owner 'folder (plist-get folder :id)))
     (cl-loop for m in (rsr/agent-sessions--workspace-members-cached workspace-id)
              when (eql (plist-get folder :id) (plist-get m :folder-id))
              sum (rsr/agent-sessions--unread-of
                   (rsr/agent-attachments--owner 'session (plist-get m :key))))))

(defun rsr/agent-sessions--ordered-folder-entries (folder entries workspace-id)
  "Return ENTRIES in FOLDER for WORKSPACE-ID in dashboard display order."
  (let ((members (rsr/agent-sessions--folder-entries folder entries)))
    (when members
      (rsr/agent-sessions--apply-manual-order
       (rsr/agent-sessions--folder-sessions-scope
        workspace-id (plist-get folder :id))
       #'rsr/agent-sessions--entry-order-key members))))

(defun rsr/agent-sessions--display-order ()
  "Return every live-workspace entry in the order the full dashboard draws it.
Computed from data, not read from a buffer, so it is right with no dashboard
buffer, or one that is hidden and stale: workspaces in `--build-tree' order, in
each the sessions in no folder, then each folder, each in
`--ordered-folder-entries' order with a branched session under its parent
(`--nest-entries').  Not-running rows are included; a terminal with no member
row is not drawn, so it is not here."
  (rsr/agent-sessions--with-file-memo
    (rsr/agent-sessions--sync-db-caches)
    (let (out)
      (dolist (node (rsr/agent-sessions--build-tree
                     (rsr/agent-sessions--live-entries))
                    (nreverse out))
        (let ((ws-id (plist-get (plist-get node :workspace) :id))
              (entries (plist-get node :entries)))
          (dolist (folder (cons (list :id nil) (plist-get node :folders)))
            (dolist (item (rsr/agent-sessions--nest-entries
                           (rsr/agent-sessions--ordered-folder-entries
                            folder entries ws-id)))
              (push (car item) out))))))))

(defun rsr/agent-sessions--insert-folder (folder entries &optional workspace-id home)
  "Render FOLDER containing live ENTRIES within its workspace.
Empty real folders are shown dimmed so `F' and reordering reach them.  The nil
folder (sessions in no folder) gets no heading and is skipped when empty."
  (let* ((id (plist-get folder :id))
         (members (rsr/agent-sessions--ordered-folder-entries
                   folder entries workspace-id)))
    (when (or id members)
      (magit-insert-section (rsr/agent-session-folder id)
        (when id
          (let ((count (length (seq-remove (lambda (e) (plist-get e :lost))
                                           members))))
            (magit-insert-heading
              "  "
              (rsr/agent-sessions--icon 'folder)
              ;; A not-running row is listed but not counted.
              (propertize (format "%s (%d)" (plist-get folder :name) count)
                          'font-lock-face (if members 'magit-section-heading 'shadow))
              (let ((unread (rsr/agent-sessions--folder-unread-count folder workspace-id)))
                (if (> unread 0)
                    (propertize (format " ✉%d" unread) 'font-lock-face 'warning)
                  ""))
              (if-let ((label (and members
                                   (rsr/agent-sessions--shared-at-label members home))))
                  (propertize (concat "  " label)
                              'font-lock-face 'rsr/agent-session-worktree-name)
                ""))))
        (when members
          (rsr/agent-sessions--insert-entries members))))))

(defun rsr/agent-sessions--visible-nodes (nodes &optional working-p)
  "Return NODES visible under WORKING-P (filtering to working-view workspaces)."
  (if (not working-p)
      nodes
    (let ((working-ids (rsr/agent-sessions--working-view-ids)))
      (seq-filter (lambda (node)
                    (memq (plist-get (plist-get node :workspace) :id)
                          working-ids))
                  nodes))))

(cl-defun rsr/agent-sessions--picker-entries
    (&optional working-p live-only (entries 'live))
  "Return session items in dashboard order, optionally from ENTRIES.
When WORKING-P is non-nil, limit to workspaces in the working view.
When LIVE-ONLY is non-nil, omit not-running (`:lost') entries.
Each item has an :entry, :workspace, :folder, :folder-id and :unread count."
  (rsr/agent-sessions--with-file-memo
    (rsr/agent-sessions--sync-db-caches)
    (let ((rsr/agent-sessions--unread-table (rsr/agent-attachments--unread-table))
          (raw (if (eq entries 'live) (rsr/agent-sessions--live-entries) entries))
          items)
      (when live-only
        (setq raw (seq-filter
                   (lambda (e)
                     (and (not (plist-get e :lost))
                          (buffer-live-p (plist-get (plist-get e :session) :buffer))))
                   raw)))
      (dolist (node (rsr/agent-sessions--visible-nodes
                     (rsr/agent-sessions--build-tree raw)
                     working-p)
                    (nreverse items))
        (let* ((ws (plist-get node :workspace))
               (ws-id (plist-get ws :id))
               (entries (plist-get node :entries)))
          (dolist (folder (cons (list :id nil) (plist-get node :folders)))
            (let ((fid (plist-get folder :id)))
              (dolist (entry (rsr/agent-sessions--ordered-folder-entries
                              folder entries ws-id))
                (let* ((key (rsr/agent-workspace--session-key
                             (plist-get entry :session)))
                       (unread (if key
                                   (rsr/agent-sessions--unread-of
                                    (rsr/agent-attachments--owner 'session key))
                                 0)))
                  (push (list :entry entry
                              :workspace ws
                              :folder (and fid (plist-get folder :name))
                              :folder-id fid
                              :unread unread)
                        items))))))))))

(cl-defun rsr/agent-sessions--working-view-entries (&optional (entries 'live))
  "Return working-view items in dashboard order, optionally from ENTRIES.
See `rsr/agent-sessions--picker-entries' for the item format."
  (rsr/agent-sessions--picker-entries t nil entries))

(defun rsr/agent-sessions--refresh ()
  (interactive)
  (setq rsr/agent-sessions--dirty nil)
  (rsr/agent-sessions--with-file-memo
    (rsr/agent-sessions--sync-db-caches)
    (rsr/agent-sessions--load-folders)
    (let* ((inhibit-read-only t)
           (win (get-buffer-window (current-buffer)))
           (saved-point (if win (window-point win) (point)))
           (section (save-excursion
                      (goto-char saved-point)
                      (magit-current-section)))
           ;; Remember the section at point by its stable identity, not by
           ;; absolute position: erase-buffer + rebuild (and sorting) shift and
           ;; reorder everything, so a char offset is meaningless.
           (ident (and section (magit-section-ident section)))
           ;; Keep point's position within that section as well.  Restoring only
           ;; IDENT puts point at the section's first column on every hook-driven
           ;; refresh, undoing ordinary horizontal motion such as `C-f'/`C-b'.
           (line-offset
            (and section
                 (save-excursion
                   (goto-char saved-point)
                   (count-lines (oref section start) (line-beginning-position)))))
           (column (save-excursion
                     (goto-char saved-point)
                     (current-column)))
           (wstart (and win (window-start win))))
      (erase-buffer)
      (setq rsr/agent-sessions--row-status nil
            rsr/agent-sessions--row-buffers nil)
      (magit-insert-section (rsr/agent-sessions-root)
        (let* ((rsr/agent-sessions--unread-table (rsr/agent-attachments--unread-table))
               (rsr/agent-sessions--working-view-ids (rsr/agent-workspace--working-view))
               (rsr/agent-sessions--members-by-workspace
                (rsr/agent-sessions--members-by-workspace-table))
               (entries (rsr/agent-sessions--live-entries))
               (nodes (rsr/agent-sessions--build-tree entries))
               (working-p (eq rsr/agent-sessions--view-filter 'working))
               (visible (rsr/agent-sessions--visible-nodes nodes working-p)))
          (cond
           ((null nodes)
            (insert "No active sessions.\n"))
           ((null visible)
            (insert "No workspace in the working view; W on a workspace adds it\n"))
           (t
            (dolist (node visible)
              (rsr/agent-sessions--insert-workspace node))))
          ;; The mode line counts the rows this buffer drew.
          (setq rsr/agent-sessions--mode-line-counts
                (rsr/agent-sessions--format-counts
                 (rsr/agent-sessions--status-counts
                  (mapcan (lambda (node) (copy-sequence (plist-get node :entries)))
                          visible))
                 'face))
          ;; A terminal with no member row in a live workspace is not drawn
          ;; (rendering never writes a member); say so rather than hide it.
          (unless working-p
            (let ((placed (mapcar (lambda (e) (plist-get e :id))
                                  (mapcan (lambda (node) (copy-sequence (plist-get node :entries)))
                                          nodes))))
              ;; One line each, carrying its id and buffer, so `k' on it ends
              ;; the terminal or forgets a not-running one.
              (dolist (e (seq-remove (lambda (e) (member (plist-get e :id) placed))
                                     entries))
                (insert (propertize
                         (format "no workspace: %s\n" (or (plist-get e :title) "terminal"))
                         'font-lock-face 'warning
                         'rsr/agent-sessions-stray
                         (cons (plist-get e :id)
                               (plist-get (plist-get e :session) :buffer)))))))))
      (setq rsr/agent-sessions--row-status (nreverse rsr/agent-sessions--row-status))
      ;; Freshly inserted sections carry the visibility magit cached for them
      ;; (e.g. a note folded with TAB) in their `hidden' slot, but nothing has
      ;; applied it to the new text yet; this pass does, exactly as
      ;; `magit-refresh-buffer' does after its own inserters run.  Rebind the
      ;; cache off so re-showing doesn't record the state it is restoring.
      (let ((magit-section-cache-visibility nil))
        (magit-section-show magit-root-section))
      ;; The Shift+TAB cycle caches its visibility choices, as does a manual
      ;; TAB on one session.  Reapplying the global level here would overwrite
      ;; that per-session choice on every hook-driven refresh.
      (when rsr/agent-sessions--overview-level
        (setq rsr/agent-sessions--overview-level
              (min rsr/agent-sessions--overview-level
                   (rsr/agent-sessions--overview-max-level))))
      (let ((target (and ident (magit-get-section ident))))
        (if (not target)
            (goto-char (point-min))
          (let ((start (oref target start))
                (end (oref target end)))
            (goto-char start)
            (forward-line line-offset)
            ;; The section may have become shorter during the refresh.  In that
            ;; case use its last line instead of wandering into the next section.
            (when (>= (point) end)
              (goto-char (max start (1- end)))
              (beginning-of-line))
            (move-to-column column))))
      ;; A `+' pressed in the other dashboard, while this one was hidden.
      (when-let ((id rsr/agent-sessions--pending-goto))
        (setq rsr/agent-sessions--pending-goto nil)
        (rsr/agent-sessions--goto-session-id id))
      (when win
        (set-window-point win (point))
        (when wstart
          (set-window-start win (min wstart (point-max)) t)))
      (rsr/agent-sessions--mark-on-screen (current-buffer)))))

(defun rsr/agent-sessions--overview-depth (section parent-depth)
  "Return SECTION's hierarchy depth, inheriting it for auxiliary sections."
  (pcase (oref section type)
    ('rsr/agent-session-workspace 0)
    ;; The headingless group of sessions in no folder has no line to fold to,
    ;; so it takes its workspace's depth and its rows fold with the workspace's
    ;; other children.
    ('rsr/agent-session-folder (if (oref section value) 1 parent-depth))
    ('rsr/agent-session-row 2)
    (_ parent-depth)))

(defun rsr/agent-sessions--overview-max-level ()
  "Return the deepest hierarchy level in this dashboard's section tree."
  (let ((maximum 0))
    (cl-labels ((visit (section parent-depth)
                  (let ((depth (rsr/agent-sessions--overview-depth
                                section parent-depth)))
                    (setq maximum (max maximum depth))
                    (dolist (child (oref section children))
                      (visit child depth)))))
      (visit magit-root-section -1))
    maximum))

(defun rsr/agent-sessions--show-overview-level (level)
  "Show dashboard hierarchy to LEVEL, opening everything at its maximum."
  (let ((maximum (rsr/agent-sessions--overview-max-level)))
    (cl-labels ((set-visibility (section parent-depth)
                (let ((depth (rsr/agent-sessions--overview-depth
                              section parent-depth)))
                  (unless (eq section magit-root-section)
                    (oset section hidden
                          (and (< level maximum) (<= level depth)))
                    (magit-section-maybe-cache-visibility section))
                  (dolist (child (oref section children))
                    (set-visibility child depth)))))
      (set-visibility magit-root-section -1)))
  (magit-section-show magit-root-section))

(defun rsr/agent-sessions--visible-overview-level ()
  "Return the current uniform hierarchy level, or -1 for a mixed view."
  (let ((maximum (rsr/agent-sessions--overview-max-level)))
    (cl-labels ((matches (section parent-depth level)
                  (let* ((depth (rsr/agent-sessions--overview-depth
                                 section parent-depth))
                         (expected-hidden
                          (and (< level maximum) (<= level depth))))
                    (and (or (eq section magit-root-section)
                             (eq (not (null (oref section hidden)))
                                 (not (null expected-hidden))))
                         (or (and (not (eq section magit-root-section))
                                  expected-hidden)
                             (cl-every (lambda (child)
                                         (matches child depth level))
                                       (oref section children)))))))
      (or (seq-find (lambda (level)
                      (matches magit-root-section -1 level))
                    (number-sequence 0 maximum))
          -1))))

(defun rsr/agent-sessions-toggle-overview ()
  "Cycle repos, groups, sessions, and attachments with Shift+TAB."
  (interactive)
  (unless magit-root-section
    (user-error "No dashboard sections to toggle"))
  (setq rsr/agent-sessions--overview-level
        (mod (1+ (or rsr/agent-sessions--overview-level
                     (rsr/agent-sessions--visible-overview-level)))
             (1+ (rsr/agent-sessions--overview-max-level))))
  (rsr/agent-sessions--show-overview-level
   rsr/agent-sessions--overview-level))

(defun rsr/agent-sessions--reread-repo-info ()
  "Re-read repo/branch info from disk for every live session buffer.
The per-buffer `rsr/agent-sessions--repo-info-cache' is keyed only on the
buffer's directory, so it never notices a branch checkout in the same
directory; and a real agent session's `:worktree' label is frozen at its first
hook.  Both go stale when the branch changes.  Clear the per-buffer caches and
refresh each registered session's repo/worktree fields so `g' reflects the
current branch."
  (dolist (buf (buffer-list))
    (when (buffer-local-value 'rsr/agent-sessions--repo-info-cache buf)
      (with-current-buffer buf
        (setq rsr/agent-sessions--repo-info-cache nil))))
  (maphash
   (lambda (id session)
     (let ((buf (plist-get session :buffer)))
       (when (buffer-live-p buf)
         (let ((info (rsr/agent-sessions--buffer-repo-info buf)))
           ;; Only overwrite when the buffer is still in a repo; a session that
           ;; has cd'd out keeps its last-known labels rather than going blank.
           (when (plist-get info :repo-root)
             (dolist (field '(:repo :repo-root :worktree :worktree-name
                              :branch :worktree-path))
               (plist-put session field (plist-get info field)))
             (puthash id session rsr/agent-sessions))))))
   rsr/agent-sessions))

(defun rsr/agent-sessions-refresh ()
  "Refresh the dashboard, re-reading git worktrees and branches from disk.
Unlike the internal re-render used by hooks, this invalidates the worktree
cache and re-reads each session's repo/branch info."
  (interactive)
  (clrhash rsr/agent-sessions--worktrees-cache)
  (rsr/agent-sessions--reread-repo-info)
  (rsr/agent-sessions--refresh))

(defun rsr/agent-sessions--on-screen-buffers ()
  "Buffers in a window of a visible frame."
  (delete-dups (mapcar #'window-buffer (window-list-1 nil 'nomini 'visible))))

(defun rsr/agent-sessions--mark-on-screen (dashboard)
  "Mark DASHBOARD's rows whose terminals are on screen, unmarking the rest.
Overlays over the rows the last render drew (`rsr/agent-sessions--row-buffers'),
so the mark moves without drawing the dashboard again.  The glyph replaces
the row's first indent column; the background covers the row's whole section,
its files, links and note included, and is left off a row whose status has a
background of its own."
  (with-current-buffer dashboard
    (remove-overlays (point-min) (point-max) 'rsr/agent-sessions-on-screen t)
    (when-let ((shown (and rsr/agent-sessions--row-buffers
                           (rsr/agent-sessions--on-screen-buffers))))
      (pcase-dolist (`(,pos . ,buf) rsr/agent-sessions--row-buffers)
        (when (and buf (memq buf shown) (eq (char-after pos) ?\s))
          (let ((glyph (make-overlay pos (1+ pos))))
            (overlay-put glyph 'rsr/agent-sessions-on-screen t)
            (overlay-put glyph 'display
                         (propertize rsr/agent-sessions-on-screen-glyph
                                     'face 'rsr/agent-session-on-screen-glyph)))
          (when (eq (rsr/agent-sessions--face-for
                     (cdr (assq pos rsr/agent-sessions--row-status)))
                    'default)
            ;; The whole section: its files, links and note belong to it.
            (let ((row (make-overlay pos (if-let ((section (get-text-property
                                                            pos 'magit-section)))
                                             (oref section end)
                                           (save-excursion
                                             (goto-char pos)
                                             (min (1+ (line-end-position))
                                                  (point-max)))))))
              (overlay-put row 'rsr/agent-sessions-on-screen t)
              (overlay-put row 'face 'rsr/agent-session-on-screen))))))))

(defun rsr/agent-sessions--mark-on-screen-soon (&rest _)
  "Move the dashboards' on-screen mark shortly, once for a burst of changes.
For `window-buffer-change-functions', which runs at every buffer switch in
any window, and `window-configuration-change-hook', the one that also runs
when a window is closed: nothing is scheduled unless a dashboard (the full
one or the working view) is on screen, and the update reads the windows when
it runs, so one serves the whole burst."
  (when (and (not rsr/agent-sessions--on-screen-timer)
             (seq-some (lambda (buf) (get-buffer-window buf 'visible))
                       (rsr/agent-sessions--dashboard-buffers)))
    (setq rsr/agent-sessions--on-screen-timer
          (run-at-time 0.1 nil #'rsr/agent-sessions--mark-on-screen-now))))

(defun rsr/agent-sessions--mark-on-screen-now ()
  "The update `rsr/agent-sessions--mark-on-screen-soon' schedules."
  (setq rsr/agent-sessions--on-screen-timer nil)
  ;; A hidden dashboard is marked when it is drawn or next shown: showing it
  ;; runs `--mark-on-screen-soon' again, and a dirty one draws first.
  (dolist (buf (rsr/agent-sessions--dashboard-buffers))
    (when (get-buffer-window buf t)
      (rsr/agent-sessions--mark-on-screen buf))))

(defun rsr/agent-sessions-describe-mode ()
  "Show the dashboard's help in the window beside it.
`describe-mode' uses `display-buffer''s default, which splits the window
beside the side-window dashboard; replace it instead, as opening a session
does.  `q' in the help puts the window's previous buffer back."
  (interactive)
  (let ((display-buffer-overriding-action rsr/agent-sessions-other-window-action))
    (describe-mode)))

(provide 'agent-sessions-render)

;;; agent-sessions-render.el ends here
