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
(require 'agent-sessions-shared)

(defface rsr/agent-session-needs-attention
  '((t :inherit warning :weight bold :extend t
       :background "#4a3b00" :foreground "#ffd75f"))
  "Face for a session row that needs attention (spans the full row).")

(defface rsr/agent-session-error
  '((t :inherit error :weight bold :extend t
       :background "#4a1010" :foreground "#ff8f8f"))
  "Face for a session row in the error state (spans the full row).")

(defface rsr/agent-session-on-screen
  '((((background dark)) :background "#1f2f3a" :extend t)
    (t :background "#e3edf3" :extend t))
  "Background of the row whose terminal is on screen.
Left off a row that needs attention or has failed, whose own background says
more.")

(defface rsr/agent-session-on-screen-glyph
  '((t :inherit font-lock-function-name-face :weight bold))
  "Face for `rsr/agent-sessions-on-screen-glyph'.")

(defun rsr/agent-sessions--face-for (status)
  (pcase status
    ('needs-attention 'rsr/agent-session-needs-attention)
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

(defun rsr/agent-sessions--session-at-label (session)
  "The `@' label of SESSION's worktree; see `rsr/agent-sessions--at-label'."
  (rsr/agent-sessions--at-label (plist-get session :worktree-path)
                                (rsr/agent-sessions--session-worktree-name session)
                                (rsr/agent-sessions--session-branch session)))

;;;; Line icons and part faces
;;
;; Every kind of line gets an icon, and the parts of a line their own face, so
;; a repo, a directory group, a session, a file and a link read differently at
;; a glance.  The faces inherit theme faces, so they follow light and dark
;; themes; customize any of them by name.

(defface rsr/agent-session-repo
  '((t :inherit (font-lock-keyword-face bold)))
  "Face for a repo heading.")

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

(defface rsr/agent-session-file-name
  '((t :inherit font-lock-function-name-face))
  "Face for the name of a shared file.")

(defface rsr/agent-session-file-label
  '((t :inherit shadow))
  "Face for the label after a shared file's name.")

(defface rsr/agent-session-link-kind
  '((t :inherit font-lock-builtin-face))
  "Face for the kind label of a shared link.")

(declare-function nerd-icons-icon-for-file "nerd-icons")

(defun rsr/agent-sessions--icon (kind &optional file)
  "The icon for line KIND and a space, or \"\" with icons off or unavailable.
With FILE, the icon is the one `nerd-icons' gives that file's type.  The
icon's font goes on `font-lock-face': these buffers run font-lock, which
strips a plain `face', and without its font the glyph does not render."
  (if (not (and rsr/agent-sessions-icons (require 'nerd-icons nil t)))
      ""
    (let* ((spec (and (not file)
                      (or (assoc kind rsr/agent-sessions--icon-specs)
                          (assq 'agent rsr/agent-sessions--icon-specs))))
           (icon (if file
                     (nerd-icons-icon-for-file file)
                   (funcall (nth 1 spec) (nth 2 spec))))
           (font (get-text-property 0 'face icon)))
      (concat (propertize (substring-no-properties icon) 'font-lock-face
                          (if spec (list font (nth 3 spec)) font))
              " "))))

(defun rsr/agent-sessions--dress (string face)
  "STRING with FACE as the `font-lock-face' of every part, layered with its own.
A plain `propertize' would replace an icon's font and the parts' colors.  A
part's own face wins, except under a highlight face (attention, error, an
unopened file or link), whose color must hold across the whole line."
  (let ((s (copy-sequence string))
        (pos 0)
        (len (length string)))
    (while (< pos len)
      (let ((end (next-single-property-change pos 'font-lock-face s len))
            (own (get-text-property pos 'font-lock-face s)))
        (put-text-property pos end 'font-lock-face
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

(defun rsr/agent-sessions--status-glyph (status)
  "The glyph that stands for STATUS at the start of a session row.
A glyph rather than the status word keeps the row narrow enough for a side
window; the needs-attention and error row faces still span the whole line."
  (pcase status
    ('running "●")
    ('idle "◐")
    ('stopped "○")
    ('needs-attention "●")
    ('error "✖")
    ('not-running "◌")
    (_ " ")))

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

(defun rsr/agent-sessions--insert-session (entry &optional depth suppress-parent-note)
  "Insert a session row for ENTRY.
DEPTH indents the row (children of a branched-from parent are rendered one
level deeper).  When SUPPRESS-PARENT-NOTE is non-nil the `↳ from …' suffix is
omitted — used when the row is already nested under its parent, where the
indentation conveys the relationship."
  (let* ((id (plist-get entry :id))
         (session (plist-get entry :session))
         (status (plist-get session :status))
         (face (rsr/agent-sessions--face-for status))
         (marker (propertize (concat (rsr/agent-sessions--status-glyph status) " ")
                             'font-lock-face (rsr/agent-sessions--status-face status)))
         (title (let ((title (rsr/agent-sessions--row-title (plist-get entry :title))))
                  (if (eq status 'not-running)
                      (propertize title 'font-lock-face 'shadow)
                    title)))
         (branched-from (plist-get session :branched-from))
         (indent (make-string (* 2 (or depth 0)) ?\s))
         ;; A child row draws `└' in its last indent step, so the tie to the
         ;; parent above shows even where the indent alone is easy to miss.
         (connector (if (and depth (> depth 0))
                        (concat (make-string (* 2 (1- depth)) ?\s)
                                (propertize "└ " 'font-lock-face
                                            'rsr/agent-session-detail))
                      ""))
         (base "    "))
    ;; Record what this row *shows*, for `N'/`P' (see the variable's docstring).
    (push (cons (line-beginning-position) status) rsr/agent-sessions--row-status)
    (push (cons (line-beginning-position) (plist-get session :buffer))
          rsr/agent-sessions--row-buffers)
    (magit-insert-section (rsr/agent-session-row id)
      ;; A heading rather than a plain insert so the row's note becomes its
      ;; collapsible body; with no note the body is empty and magit shows no
      ;; fold indicator.
      (magit-insert-heading
        (rsr/agent-sessions--row-text
         (concat base connector marker title
                 (rsr/agent-orchestration--row-badge id)
                 ;; Only when it differs from the one its heading names.
                 (if-let ((label (plist-get entry :at-label)))
                     (propertize (concat "  " label)
                                 'font-lock-face 'rsr/agent-session-worktree-name)
                   "")
                 (rsr/agent-sessions--detail
                  (if (and branched-from (not suppress-parent-note))
                      (format "  ↳ from %s" (cdr branched-from))
                    ""))
                 (rsr/agent-sessions--detail
                  ;; The `@' column already names the branch unless it is set
                  ;; to show folders.
                  (if-let ((branch (and (eq rsr/agent-sessions-worktree-label 'folder)
                                       (rsr/agent-sessions--session-branch session))))
                      (format "  (%s)" branch)
                    ""))
                 ;; The agent goes last: the title is what tells rows apart.
                 (if-let ((agent (plist-get session :agent-type)))
                     (concat "  " (rsr/agent-sessions--icon agent)
                             (propertize (format "%s" agent)
                                         'font-lock-face 'rsr/agent-session-agent))
                   ""))
         (rsr/agent-sessions--session-state session)
         "\n"
         face))
      (rsr/agent-sessions--insert-note
       (rsr/agent-sessions--session-note-keys session)
       (concat base indent "    "))
      (let ((rsr/agent-sessions--attachment-width
             (rsr/agent-sessions--attachment-name-width session)))
        (rsr/agent-sessions--insert-links session (concat base indent "    "))
        (rsr/agent-sessions--insert-files session (concat base indent "    "))))))

(defun rsr/agent-sessions--insert-entries (entries)
  "Insert ENTRIES, nesting any branched session under its parent when present.
A session whose `:branched-from' parent id matches another entry in ENTRIES is
rendered indented directly beneath that parent (one extra level per hop);
entries whose parent isn't in this list render at the top level.

The parent/child graph is built and walked by unique entry `:id' (never by
the shared agent session id) and a session is never made its own parent, so
duplicate session ids and reference cycles cannot cause infinite recursion; a
visited set and a final safety-net pass guarantee each entry renders exactly
once."
  (let ((by-sid (make-hash-table :test 'equal))    ; agent-session-id -> entries
        (children (make-hash-table :test 'equal))  ; parent entry :id -> child entries
        (parent-of (make-hash-table :test 'equal)) ; entry :id -> t when it has a parent
        (roots nil))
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
                      (rsr/agent-sessions--insert-session e depth nested)
                      (dolist (c (reverse (gethash (plist-get e :id) children)))
                        (emit c (1+ depth) t)))))
        (dolist (r roots) (emit r 0 nil))
        ;; Safety net: any entry not reached from a root (e.g. a mutual cycle)
        ;; still renders, at top level.
        (dolist (e entries) (emit e 0 nil))))))

(defun rsr/agent-sessions--entry-time (entry)
  "The :updated-at time of ENTRY's session, or nil."
  (plist-get (plist-get entry :session) :updated-at))

(defun rsr/agent-sessions--entries-time (entries)
  "The most recent :updated-at among ENTRIES, or nil when none have one."
  (let (best)
    (dolist (e entries best)
      (let ((tm (rsr/agent-sessions--entry-time e)))
        (when (and tm (or (null best) (time-less-p best tm)))
          (setq best tm))))))

(defun rsr/agent-sessions--by-recency (time-fn items)
  "Return ITEMS sorted most-recent-first by (TIME-FN item).
Items whose TIME-FN returns nil (no activity, e.g. empty worktrees) sort last."
  (sort (copy-sequence items)
        (lambda (a b)
          (let ((ta (funcall time-fn a))
                (tb (funcall time-fn b)))
            (cond ((and ta tb) (time-less-p tb ta))
                  (ta t)
                  (t nil))))))

(defun rsr/agent-sessions--entry-rank (entry)
  (or (alist-get (plist-get (plist-get entry :session) :status)
                 rsr/agent-sessions--status-rank)
      (length rsr/agent-sessions--status-rank)))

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
  "Sort ENTRIES by attention bucket, then oldest-first, then buffer name.
The attention bucket is skipped when `rsr/agent-sessions-sort-by-attention'
is nil, leaving creation order alone.
Every key is stable under ordinary activity: unlike `:updated-at', none of
them changes when a session merely runs a tool, so two busy sessions keep
their positions instead of trading places on each hook event.  The buffer name
is the final tie-break so the order never depends on hash-table iteration
order (e.g. for buffers with no creation stamp)."
  (sort (copy-sequence entries)
        (lambda (a b)
          (let ((ra (if rsr/agent-sessions-sort-by-attention
                        (rsr/agent-sessions--entry-rank a)
                      0))
                (rb (if rsr/agent-sessions-sort-by-attention
                        (rsr/agent-sessions--entry-rank b)
                      0)))
            (if (/= ra rb)
                (< ra rb)
              (let ((ca (rsr/agent-sessions--entry-created a))
                    (cb (rsr/agent-sessions--entry-created b)))
                (cond ((and ca cb (not (time-equal-p ca cb))) (time-less-p ca cb))
                      ;; Unstamped buffers sort after stamped ones.
                      ((and ca (not cb)) t)
                      ((and cb (not ca)) nil)
                      (t (string< (rsr/agent-sessions--entry-buffer-name a)
                                  (rsr/agent-sessions--entry-buffer-name b))))))))))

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

(defun rsr/agent-sessions--link-kind-label (link)
  "The label naming LINK's kind on its row, e.g. `Linear'."
  (let ((kind (plist-get link :kind)))
    (or (cdr (assoc kind rsr/agent-sessions--link-kind-labels)) kind)))

(defun rsr/agent-sessions--attachment-name-width (session)
  "Width of the name column for SESSION's file and link rows.
Fits the longest name among them, so a short `Linear' or `brief.md' does not
push its URL or label off a narrow window."
  (apply #'max 1
         (append
          (mapcar (lambda (link)
                    (string-width (or (rsr/agent-sessions--link-kind-label link) "")))
                  (rsr/agent-sessions--session-links session))
          (mapcar (lambda (file)
                    (string-width (file-name-nondirectory
                                   (directory-file-name (plist-get file :path)))))
                  (rsr/agent-sessions--session-files session)))))

(defun rsr/agent-sessions--insert-link (link indent)
  "Insert a row for shared external LINK, indented by INDENT."
  (let* ((url (plist-get link :url))
         (unvisited (null (plist-get link :visited-at)))
         (kind-label (rsr/agent-sessions--link-kind-label link)))
    (push (cons (line-beginning-position)
                (if unvisited 'needs-attention 'idle))
          rsr/agent-sessions--row-status)
    (magit-insert-section (rsr/agent-session-link url t)
      (magit-insert-heading
       (rsr/agent-sessions--dress
        (concat indent (if unvisited "● " "  ")
                (rsr/agent-sessions--icon 'link)
                (propertize (format (format "%%-%ds " rsr/agent-sessions--attachment-width)
                                    kind-label)
                            'font-lock-face 'rsr/agent-session-link-kind)
                (propertize (or (plist-get link :label) url)
                            'font-lock-face 'rsr/agent-session-link)
                "\n")
        (if unvisited 'rsr/agent-session-link-unvisited 'default)))
      (rsr/agent-sessions--insert-note
       (list (rsr/agent-sessions--link-note-key url))
       (concat indent "    ")))))

(defun rsr/agent-sessions--insert-links (session indent)
  "Insert every external link shared with SESSION, indented by INDENT."
  (dolist (link (rsr/agent-sessions--session-links session))
    (rsr/agent-sessions--insert-link link indent)))

(defun rsr/agent-sessions--insert-file (file indent)
  "Insert a row for shared FILE, indented by INDENT.
INDENT puts the row at the same depth as the session's note — one level in
from the session row — so it reads as hanging off that session rather than as
another row beside it.  Its section value is the path:
stable across renders, unique within a session, and disambiguated from the
same path under another session by magit's parent chain."
  (let* ((path (plist-get file :path))
         (unvisited (null (plist-get file :visited-at)))
         ;; One stat per file per render.  Affordable at the scale this holds
         ;; (a handful of paths, all local) and worth it: a file an agent
         ;; wrote to /tmp and the reaper has since removed should say so
         ;; rather than fail on RET.
         (missing (not (file-exists-p path))))
    ;; Record what this row *shows*, for `N'/`P' — see the docstring of
    ;; `rsr/agent-sessions--row-status'.  An unopened file is reachable by the
    ;; attention keys for the same reason it is highlighted like one.
    (push (cons (line-beginning-position)
                (if unvisited 'needs-attention 'idle))
          rsr/agent-sessions--row-status)
    (magit-insert-section (rsr/agent-session-file path t)
      (magit-insert-heading
       (rsr/agent-sessions--dress
        (concat indent (if unvisited "● " "  ")
                (rsr/agent-sessions--icon 'file path)
                (propertize (format (format "%%-%ds " rsr/agent-sessions--attachment-width)
                                    (file-name-nondirectory (directory-file-name path)))
                            'font-lock-face 'rsr/agent-session-file-name)
                (propertize (or (plist-get file :label)
                                (abbreviate-file-name path))
                            'font-lock-face 'rsr/agent-session-file-label)
                (if missing "  (missing)" "")
                "\n")
        (if unvisited
                            'rsr/agent-session-file-unvisited
                          'rsr/agent-session-file)))
      (rsr/agent-sessions--insert-note
       (list (rsr/agent-sessions--file-note-key path))
       (concat indent "    ")))))

(defun rsr/agent-sessions--insert-files (session indent)
  "Insert a row for every file shared with SESSION, indented by INDENT."
  (dolist (file (rsr/agent-sessions--session-files session))
    (rsr/agent-sessions--insert-file file indent)))

(defun rsr/agent-sessions--repo-heading-name (entries)
  "The name the heading of the repo ENTRIES belong to shows.
The repo's own name, which for a keel pane outside git is its group."
  (or (plist-get (plist-get (car entries) :session) :repo) "?"))

(defun rsr/agent-sessions--shared-at-label (entries)
  "The `@' label most of ENTRIES share, or nil when ENTRIES is empty.
A folder heading shows it, so its rows need repeat only a different one."
  (let (counts)
    (dolist (e entries)
      (let ((label (rsr/agent-sessions--session-at-label (plist-get e :session))))
        (setf (alist-get label counts 0 nil #'equal)
              (1+ (alist-get label counts 0 nil #'equal)))))
    (car (car (sort (nreverse counts) (lambda (a b) (> (cdr a) (cdr b))))))))

(defun rsr/agent-sessions--label-entries (entries)
  "ENTRIES, each carrying the `@' label its row shows as `:at-label'.
A row shows its label only when it differs from the one its heading shows:
its folder's, or for a row in no folder, its repo's."
  (let ((shared (mapcar (lambda (group)
                          (cons (car group)
                                (rsr/agent-sessions--shared-at-label
                                 (cdr group))))
                        (seq-group-by (lambda (e)
                                        (rsr/agent-sessions--folder-for-session
                                         (plist-get e :session)))
                                      entries))))
    (mapcar (lambda (e)
              (let* ((session (plist-get e :session))
                     (label (rsr/agent-sessions--session-at-label session))
                     (folder-label
                      (cdr (assoc (rsr/agent-sessions--folder-for-session session)
                                  shared))))
                (append (list :at-label (unless (equal label folder-label) label))
                        e)))
            entries)))

(defun rsr/agent-sessions--build-tree (entries)
  "Group live ENTRIES into repos, each named by `--repo-heading-name'.
The repo's name is the heading; an agent outside any git repository is grouped
by its keel group, or with its parent (`rsr/agent-sessions--buffer-repo-info')."
  (let* ((repos
          (mapcar
           (lambda (rentries)
             (let ((session (plist-get (car rentries) :session)))
               (list :name (rsr/agent-sessions--repo-heading-name rentries)
                     :root (rsr/agent-sessions--session-repo session)
                     :entries (rsr/agent-sessions--label-entries rentries))))
           (mapcar #'cdr
                   (seq-group-by
                    (lambda (e)
                      (rsr/agent-sessions--session-repo (plist-get e :session)))
                    entries))))
         (sorted
          (mapcar
           (lambda (repo)
             (let ((items (plist-get repo :entries)))
               (plist-put repo :entries
                          (if rsr/agent-sessions-sort-by-activity
                              (rsr/agent-sessions--by-recency
                               #'rsr/agent-sessions--entry-time items)
                            (rsr/agent-sessions--apply-manual-order
                             (rsr/agent-sessions--sessions-scope
                              (rsr/agent-sessions--repo-key repo) "")
                             #'rsr/agent-sessions--entry-order-key
                             (rsr/agent-sessions--sort-entries items))))))
           repos)))
    (if rsr/agent-sessions-sort-by-activity
        (rsr/agent-sessions--by-recency
         (lambda (repo) (rsr/agent-sessions--entries-time
                         (plist-get repo :entries))) sorted)
      (rsr/agent-sessions--apply-manual-order
       rsr/agent-sessions--repos-scope #'rsr/agent-sessions--repo-key
       (sort sorted (lambda (a b) (string< (plist-get a :name)
                                          (plist-get b :name))))))))

(defun rsr/agent-sessions--insert-repo (repo)
  (magit-insert-section (rsr/agent-session-repo
                         (list :name (plist-get repo :name)
                               :root (plist-get repo :root)))
    (magit-insert-heading
      (rsr/agent-sessions--icon 'repo)
      (propertize (plist-get repo :name) 'font-lock-face 'rsr/agent-session-repo)
      ;; The worktree of the rows in no folder, which have no heading of
      ;; their own to name it.
      (if-let ((label (rsr/agent-sessions--shared-at-label
                       (rsr/agent-sessions--folder-entries
                        (list :id nil) (plist-get repo :entries)))))
          (propertize (concat "  " label)
                      'font-lock-face 'rsr/agent-session-worktree-name)
        ""))
    (rsr/agent-sessions--insert-note
     (list (rsr/agent-sessions--repo-note-key repo))
     "  ")
    ;; Sessions in no folder sit directly under the repo, before the folders:
    ;; after them they would read as the last folder's rows.
    (rsr/agent-sessions--insert-folder (list :id nil) (plist-get repo :entries))
    (dolist (folder (rsr/agent-sessions--apply-manual-order
                     (rsr/agent-sessions--folders-scope
                      (rsr/agent-sessions--repo-key repo))
                     #'rsr/agent-sessions--folder-key
                     (sort (copy-sequence
                            (rsr/agent-sessions--folders-for-repo
                             (rsr/agent-sessions--repo-key repo)))
                           (lambda (a b)
                             (string-lessp (plist-get a :name)
                                           (plist-get b :name))))))
      (rsr/agent-sessions--insert-folder folder (plist-get repo :entries)))
    (insert "\n")))

(defun rsr/agent-sessions--folder-entries (folder entries)
  "Return live ENTRIES assigned to FOLDER, including No folder."
  (seq-filter (lambda (entry)
                (equal (plist-get folder :id)
                       (rsr/agent-sessions--folder-for-session
                        (plist-get entry :session))))
              entries))

(defun rsr/agent-sessions--insert-folder (folder entries)
  "Render FOLDER containing live ENTRIES within its repo.
A folder no live session is in is skipped: it stays saved, offered by the
`+' and `F' pickers, and shows again once a session joins it.  The nil folder
(sessions in no folder) gets no heading; its section is kept so `+' and
reordering still find the group."
  (let* ((id (plist-get folder :id))
         (members (rsr/agent-sessions--folder-entries folder entries))
         (repo-key (rsr/agent-sessions--session-repo
                    (plist-get (car entries) :session))))
    (when members
      (magit-insert-section (rsr/agent-session-folder id)
        (when id
          (magit-insert-heading
            "  "
            (rsr/agent-sessions--icon 'folder)
            ;; A not-running row is listed but not counted.
            (propertize (format "%s (%d)" (plist-get folder :name)
                                (length (seq-remove (lambda (e) (plist-get e :lost))
                                                    members)))
                        'font-lock-face 'magit-section-heading)
            (if-let ((label (rsr/agent-sessions--shared-at-label members)))
                (propertize (concat "  " label)
                            'font-lock-face 'rsr/agent-session-worktree-name)
              "")))
        (rsr/agent-sessions--insert-entries
         (if rsr/agent-sessions-sort-by-activity
             members
           (rsr/agent-sessions--apply-manual-order
            (rsr/agent-sessions--folder-sessions-scope repo-key id)
            #'rsr/agent-sessions--entry-order-key members)))))))

(defun rsr/agent-sessions--refresh ()
  (interactive)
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
      (let ((entries (rsr/agent-sessions--live-entries)))
        (let ((repos (rsr/agent-sessions--build-tree entries)))
          (if (null repos)
              (insert "No active sessions.\n")
            (dolist (repo repos)
              (rsr/agent-sessions--insert-repo repo))))))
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
    (when win
      (set-window-point win (point))
      (when wstart
        (set-window-start win (min wstart (point-max)) t)))
    (rsr/agent-sessions--mark-on-screen (current-buffer))))

(defun rsr/agent-sessions--overview-depth (section parent-depth)
  "Return SECTION's hierarchy depth, inheriting it for auxiliary sections."
  (pcase (oref section type)
    ('rsr/agent-session-repo 0)
    ;; The headingless group of sessions in no folder has no line to fold to,
    ;; so it takes its repo's depth and its rows fold with the repo's other
    ;; children.
    ('rsr/agent-session-folder (if (oref section value) 1 parent-depth))
    ('rsr/agent-session-row 2)
    ((or 'rsr/agent-session-file 'rsr/agent-session-link) 3)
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
Unlike the internal re-render used by hooks and the sort toggle, this
invalidates the worktree cache and re-reads each session's repo/branch info."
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
  "Move the dashboard's on-screen mark shortly, once for a burst of changes.
For `window-buffer-change-functions', which runs at every buffer switch in
any window, and `window-configuration-change-hook', the one that also runs
when a window is closed: nothing is scheduled unless the dashboard is on screen, and the
update reads the windows when it runs, so one serves the whole burst."
  (let ((dashboard (get-buffer rsr/agent-sessions-buffer-name)))
    (when (and dashboard
               (not rsr/agent-sessions--on-screen-timer)
               (get-buffer-window dashboard 'visible))
      ;; DASHBOARD goes to the timer as an argument: this file is dynamically
      ;; bound, so a lambda would no longer see it when the timer fires.
      (setq rsr/agent-sessions--on-screen-timer
            (run-at-time 0.1 nil #'rsr/agent-sessions--mark-on-screen-now
                         dashboard)))))

(defun rsr/agent-sessions--mark-on-screen-now (dashboard)
  "The update `rsr/agent-sessions--mark-on-screen-soon' schedules."
  (setq rsr/agent-sessions--on-screen-timer nil)
  (when (buffer-live-p dashboard)
    (rsr/agent-sessions--mark-on-screen dashboard)))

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
