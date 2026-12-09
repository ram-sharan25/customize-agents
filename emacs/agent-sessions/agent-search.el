;;; agent-search.el --- Search workspace attachments in one minibuffer -*- lexical-binding: t; -*-

(require 'agent-sessions)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defcustom rsr/agent-attachments-fuzzy t
  "Add flex matching to the user's styles inside workspace search."
  :type 'boolean :group 'rsr/agent-sessions)

(defcustom rsr/agent-search-key-hints t
  "Whether each workspace search session starts with key hints visible.
`C-c ?' can show or hide them for the current session."
  :type 'boolean :group 'rsr/agent-sessions)

(defface rsr/agent-search-level '((t :inherit rsr/agent-session-workspace :foreground "DeepSkyBlue"))
  "A settled workspace, folder, agent or shell in the search line.")
(defface rsr/agent-search-chip '((t :inherit warning :foreground "DarkGoldenrod2"))
  "A settled filter in the search line.")
(defface rsr/agent-search-hint-key '((t :inherit bold))
  "Keys in the workspace search hint line.")
(defface rsr/agent-search-hint-chip '((t :inherit (bold rsr/agent-search-chip)))
  "Active filter chips in the `C-c k' hint legend.")

(defconst rsr/agent-search--filter-keys
  (append (mapcar (lambda (k) (cons (plist-get k :kind) (plist-get k :key)))
                  rsr/agent-attachments-kinds)
          '((inbox . "b") (unread . "u") (here . ".") (workspace . "s") (project . "j")
            (ended . "h") (view . "v"))))

(defconst rsr/agent-search--filter-descriptions
  '((worktree . "worktrees")
    (agent . "agents")
    (terminal . "shells")
    (plan . "plans")
    (codebase . "codebases")
    (issue . "issues")
    (pr . "pull requests")
    (note . "notes")
    (agenda . "agenda items")
    (file . "files")
    (other . "other")
    (inbox . "items agents sent you")
    (unread . "unread inbox items")
    (here . "only this level, not inside it")
    (workspace . "live workspaces")
    (project . "known projects")
    (ended . "attachments from ended workspaces")
    (view . "working-view agents and shells"))
  "Short descriptions shown beside filter chips in `@' completion.")

(defun rsr/agent-search--filter (word)
  "Resolve WORD without its @, giving one-letter keys precedence."
  (car (if (= (length word) 1) (rassoc word rsr/agent-search--filter-keys)
         (assq (intern-soft word) rsr/agent-search--filter-keys))))

(cl-defstruct (rsr/agent-search--input (:conc-name rsr/agent-search--))
  path filters field base pieces)

(defun rsr/agent-search--parse (line)
  "Split LINE into a path, canonical filters and the remaining field.
PIECES are (TYPE START END), offsets used by the structural editor."
  (save-match-data
    (let ((pos 0) path filters pieces filter)
      (while (and (string-match "\\([^@›\n][^›\n]*?\\) › " line pos)
                  (= pos (match-beginning 0)))
        (push (match-string 1 line) path)
        (push (list 'level pos (setq pos (match-end 0))) pieces))
      (while (and (string-match "@\\([[:alpha:].]+\\) " line pos)
                  (= pos (match-beginning 0))
                  (setq filter (rsr/agent-search--filter (match-string 1 line))))
        (push filter filters)
        (push (list 'chip pos (setq pos (match-end 0))) pieces))
      (setq path (nreverse path))
      (make-rsr/agent-search--input
       :path (if (equal (car path) "all") (cdr path) path)
       :filters (nreverse filters) :field (substring line pos) :base pos
       :pieces (nreverse pieces)))))

(defun rsr/agent-search--format (path filters field)
  (concat (mapconcat (lambda (name) (concat name " › ")) (or path '("all")) "")
          (mapconcat (lambda (f) (format "@%s " f)) filters "") field))

;; Paths and scope caches belong to one invocation, including Consult calls
;; made in the original window rather than the active minibuffer.
(cl-defstruct (rsr/agent-search--tree (:conc-name rsr/agent-search--tree-))
  (paths (make-hash-table :test #'equal)) (owners (make-hash-table :test #'equal))
  (children (make-hash-table :test #'equal)) (below (make-hash-table :test #'equal))
  (labels (make-hash-table :test #'equal)) (scopes (make-hash-table :test #'equal))
  workspace-homes view)
(defvar rsr/agent-search--tree nil)

(defun rsr/agent-search--build-tree ()
  "Snapshot live levels, disambiguating like-named siblings once."
  (rsr/agent-sessions--with-file-memo
    (let* ((tree (make-rsr/agent-search--tree)) (kids (rsr/agent-search--tree-children tree))
           (below (rsr/agent-search--tree-below tree))
           (live (rsr/agent-workspace--live))
           (roots (mapcar (lambda (w) (rsr/agent-attachments--owner 'workspace (plist-get w :id))) live)))
      (setf (rsr/agent-search--tree-workspace-homes tree)
            (delq nil (mapcar (lambda (w) (plist-get w :home)) live)))
      (puthash nil roots kids)
      (dolist (root roots)
        (let ((owners (rsr/agent-attachments--below root)))
          (puthash root owners below)
          (dolist (o (cdr owners)) (push o (gethash (rsr/agent-attachments--up o) kids)))))
      (cl-labels ((walk (parent prefix)
                    (let* ((children (if parent (puthash parent (nreverse (gethash parent kids)) kids)
                                       (gethash nil kids)))
                           (choices
                            (cl-loop for child in children
                                     for (type . title) = (rsr/agent-attachments--owner-label child)
                                     ;; Reserve the grammar's separator and root name.
                                     for name = (replace-regexp-in-string "[›\n]" " " title)
                                     for label = (cond ((and (null parent) (equal name "all")) "all (workspace)")
                                                       ((string-prefix-p "@" name) (format "'%s'" name))
                                                       (t name))
                                     do (puthash child (cons type label) (rsr/agent-search--tree-labels tree))
                                     collect (cons label child))))
                      (dolist (pair (cdr (rsr/agent-sessions--picker-index choices #'identity)))
                        (let ((path (append prefix (list (car pair)))) (o (cdr pair)))
                          (puthash path o (rsr/agent-search--tree-owners tree))
                          (puthash o path (rsr/agent-search--tree-paths tree))
                          (unless (gethash o below) (puthash o (cons o (copy-sequence (gethash o kids))) below))
                          (walk o path))))))
        (walk nil nil))
      tree)))

(defun rsr/agent-search--line (owner &optional filters)
  "Build the starting search line for OWNER and FILTERS (kind/flag symbols)."
  (let ((tree (or rsr/agent-search--tree (rsr/agent-search--build-tree))))
    (rsr/agent-search--format
     (and owner (or (gethash owner (rsr/agent-search--tree-paths tree))
                    (user-error "Not a live search level: %S" owner))) filters "")))

(cl-defstruct (rsr/agent-search--scope (:conc-name rsr/agent-search--scope-))
  owner candidates index workspaces workspace-index workspace-facts
  ended levels slash-match projects project-index
  (filter-counts (make-hash-table :test #'equal)))

(defvar rsr/agent-search--entries-snapshot nil
  "Non-nil when `rsr/agent-attachments--entries' already holds a fresh snapshot.")

(defun rsr/agent-search--workspace-mode-p (input)
  "Non-nil when INPUT is at `all ›' with the `@workspace' filter."
  (and (null (rsr/agent-search--path input))
       (memq 'workspace (rsr/agent-search--filters input))
       (not (memq 'ended (rsr/agent-search--filters input)))
       (not (memq 'view (rsr/agent-search--filters input)))))

(defun rsr/agent-search--candidate-suffix (ordinal)
  "Return an invisible suffix for duplicate candidate ORDINAL.
The characters survive property-free lookup without adding searchable digits."
  (propertize (make-string (1- ordinal) ?\u2063) 'invisible t))

(defun rsr/agent-search--workspace-candidates (paths facts)
  "Build ordered workspace candidates and index for the root scope."
  (let* ((live (rsr/agent-workspace--live))
         (summaries (rsr/agent-sessions--workspace-summaries
                     live (if rsr/agent-search--entries-snapshot
                              (or rsr/agent-attachments--entries 'none)
                            rsr/agent-attachments--entries)))
         (ordered (rsr/agent-workspace--ordered live summaries))
         choices)
    (dolist (ws ordered)
      (let* ((id (plist-get ws :id))
             (owner (rsr/agent-attachments--owner 'workspace id))
             (path (gethash owner paths))
             (home (plist-get ws :home))
             (name (replace-regexp-in-string "[›\n]" " " (plist-get ws :name)))
             (hidden (when home
                       (propertize (concat " " (replace-regexp-in-string
                                                "[›\n]" " " (abbreviate-file-name home)))
                                   'invisible t)))
             (value (list :workspace ws :summary (gethash id summaries) :path path
                          :search-unread-p (gethash owner facts))))
        (push (cons (concat name hidden) value) choices)))
    (pcase-let ((`(,index . ,entries)
                 (rsr/agent-sessions--picker-index (nreverse choices) #'downcase
                                                  #'rsr/agent-search--candidate-suffix)))
      (dolist (entry entries)
        (put-text-property 0 (length (car entry)) 'rsr/agent-search-value (cdr entry) (car entry)))
      (cons index (mapcar #'car entries)))))

;;;; Working view (`@view')

(defun rsr/agent-search--view-agent (session)
  "Return SESSION's provider, `agent' if unknown, or nil for a shell."
  (or (unless (plist-get session :synthetic-terminal) (plist-get session :agent-type))
      (and (plist-get session :agent-session-id) 'agent)))

(defun rsr/agent-search--view-item (value)
  "Return the dashboard item for working-view VALUE."
  (plist-get value :view-item))

(defun rsr/agent-search--view-display (s item buffers agent)
  "Format candidate S and its affixes for ITEM, with on-screen BUFFERS."
  (let* ((session (plist-get (plist-get item :entry) :session))
         (status (plist-get session :status))
         (record (plist-get session :program-status))
         (current (memq (plist-get session :buffer) buffers))
         (markers (rsr/agent-sessions--workspace-markers
                   (list :current current :attention (rsr/agent-sessions--attention-p status)
                         :unread (plist-get item :unread)) 'face))
         (face (rsr/agent-sessions--face-for status record))
         (row-face (if (eq face 'default) (and current 'rsr/agent-session-on-screen) face))
         (icon (rsr/agent-sessions--icon (or agent 'terminal) nil 'face))
         (prefix (concat (propertize (concat (rsr/agent-sessions--status-glyph status record) " ")
                                     'face (rsr/agent-sessions--status-face status))
                         (if (string-empty-p icon)
                             (concat (upcase (truncate-string-to-width (format "%s" (or agent "T")) 1)) " ")
                           (string-pad icon 2))))
         (suffix (concat (when agent (propertize (format "  %s" agent) 'face 'rsr/agent-session-agent))
                         (when (eq status 'not-running) (propertize "  stopped" 'face 'shadow))
                         (when (car markers)
                           (propertize (concat "  " (car markers)) 'face 'rsr/agent-session-on-screen-glyph))
                         (cdr markers))))
    (when row-face
      (setq s (rsr/agent-sessions--dress s row-face 'face)
            prefix (rsr/agent-sessions--dress prefix row-face 'face)
            suffix (rsr/agent-sessions--dress suffix row-face 'face)))
    ;; Leave a gutter for the selection face on highlighted rows.
    (list s (concat " " prefix) suffix)))

(defun rsr/agent-search--view-choice (item paths buffers folder-icon)
  "Build ITEM's candidate and value using PATHS and dashboard decoration."
  (let* ((ws (plist-get item :workspace))
         (name (plist-get ws :name))
         (folder (plist-get item :folder))
         (folder-id (plist-get item :folder-id))
         (parent (if folder-id (rsr/agent-attachments--owner 'folder folder-id)
                   (rsr/agent-attachments--owner 'workspace (plist-get ws :id))))
         (parent-path (gethash parent paths))
         (session (plist-get (plist-get item :entry) :session))
         (path (cl-loop for key in (rsr/agent-sessions--member-keys session)
                        for p = (gethash (rsr/agent-attachments--owner 'session key) paths)
                        when (and p (equal parent-path (butlast p))) return p))
         (agent (rsr/agent-search--view-agent session))
         (hidden (format "  %s  %s" (if folder (concat name " › " folder) name) (or agent "terminal")))
         (label (concat (rsr/agent-sessions--picker-item-title item) (propertize hidden 'invisible t))))
    (pcase-let ((`(,s ,prefix ,suffix) (rsr/agent-search--view-display label item buffers agent)))
      (cons s (list :view-item item :kind (if agent 'agent 'terminal)
                    :group (if folder (concat name " › " folder-icon folder) name)
                    :path path :parent-path parent-path :affix (list prefix suffix))))))

(defun rsr/agent-search--prepare-view ()
  "Populate this search's (INDEX . CANDIDATES) of working-view rows once."
  (unless (rsr/agent-search--tree-view rsr/agent-search--tree)
    (let* ((paths (rsr/agent-search--tree-paths rsr/agent-search--tree))
           (buffers (rsr/agent-sessions--on-screen-buffers))
           (folder-icon (rsr/agent-sessions--icon 'folder nil 'face))
           (items (if rsr/agent-search--entries-snapshot
                      (rsr/agent-sessions--working-view-entries rsr/agent-attachments--entries)
                    (rsr/agent-sessions--working-view-entries)))
           (choices (mapcar (lambda (item) (rsr/agent-search--view-choice item paths buffers folder-icon)) items)))
      (pcase-let ((`(,index . ,entries)
                   (rsr/agent-sessions--picker-index choices #'downcase #'rsr/agent-search--candidate-suffix)))
        (dolist (entry entries)
          (put-text-property 0 (length (car entry)) 'rsr/agent-search-value (cdr entry) (car entry)))
        (setf (rsr/agent-search--tree-view rsr/agent-search--tree) (cons index (mapcar #'car entries)))))))

(defun rsr/agent-search--view-filter (scope filters)
  "Return a predicate for working-view rows in SCOPE with FILTERS."
  (let* ((owner (rsr/agent-search--scope-owner scope))
         (path (gethash owner (rsr/agent-search--tree-paths rsr/agent-search--tree)))
         (kinds (rsr/agent-search--attachment-kinds filters)))
    (lambda (v)
      (let* ((parent (plist-get v :parent-path))
             (session (plist-get v :path)))
        (and (not (memq 'inbox filters))
             (or (not kinds) (memq (plist-get v :kind) kinds))
             (or (not (memq 'unread filters)) (> (plist-get (rsr/agent-search--view-item v) :unread) 0))
             (or (not (memq 'here filters)) (equal path parent) (equal path session))
             (or (not owner) (and path (equal path session))
                 (and path (equal path (seq-take parent (length path))))))))))

(defun rsr/agent-search--view-rows (scope filters)
  (let ((matches (rsr/agent-search--view-filter scope filters)))
    (seq-filter (lambda (s) (funcall matches (rsr/agent-search--value s)))
                (cdr (rsr/agent-search--tree-view rsr/agent-search--tree)))))

(defun rsr/agent-search--view-jump (item)
  "Show ITEM's pane alone, without restoring its workspace or split set."
  (let* ((entry (plist-get item :entry))
         (buf (plist-get (plist-get entry :session) :buffer)))
    (cond ((plist-get entry :lost) (message "Not running: R restarts it, k removes it"))
          ((buffer-live-p buf)
           (let ((display-buffer-overriding-action '(rsr/agent-sessions--display-buffer-here)))
             (rsr/agent-sessions--show-terminal buf nil t)))
          (t (message "No live terminal.")))))

(defun rsr/agent-search--view-live-p (value)
  (let ((entry (plist-get (rsr/agent-search--view-item value) :entry)))
    (and (not (plist-get entry :lost))
         (buffer-live-p (plist-get (plist-get entry :session) :buffer)))))

;;;; Attachment scopes

(defun rsr/agent-search--build-scope (owner)
  "Collect and index one level. At all, deduplicate derived rows per workspace."
  (rsr/agent-sessions--with-file-memo
    (let* ((tree rsr/agent-search--tree) (paths (rsr/agent-search--tree-paths tree))
           (children (gethash owner (rsr/agent-search--tree-children tree)))
           (rows (cl-loop for root in (if owner (list owner) children)
                          append (rsr/agent-attachments--collect
                                  (gethash root (rsr/agent-search--tree-below tree)))))
           (counts (make-hash-table :test #'equal))
           ;; Root workspace flags come from the same rows as chip counts;
           ;; leave display summaries lazy until the workspace picker is used.
           (facts (unless owner (make-hash-table :test #'equal))) choices levels)
      (when facts
        (dolist (root children) (puthash root nil facts)))
      (dolist (row rows)
        (let ((path (gethash (rsr/agent-attachments--row-owner row) paths)))
          (when (and facts path (rsr/agent-attachments--unread-p row))
            (puthash (gethash (list (car path)) (rsr/agent-search--tree-owners tree)) t facts))
          (while path (cl-incf (gethash path counts 0)) (setq path (butlast path)))))
      (dolist (child children)
        (let* ((path (gethash child paths))
               (label (gethash child (rsr/agent-search--tree-labels tree)))
               (type (car label))
               (entry (and (eq (car child) 'session) (rsr/agent-attachments--session-entry (cdr child))))
               (jump (and entry (rsr/agent-attachments--session-thing
                                 (plist-get entry :session) (plist-get entry :title))))
               (hidden (concat " " type " " (string-join path " ")
                               (when jump (concat " " (plist-get jump :target)))))
               (value (list :level child :path path :jump jump :type type :count (gethash path counts 0))))
          ;; Keep the editable breadcrumb unique, not the displayed title.
          (push (cons (car (last path)) value) levels)
          (push (cons (concat (cdr label) (propertize hidden 'invisible t)) value) choices)))
      (dolist (group rsr/agent-attachments--picker-groups)
        (dolist (row (seq-sort #'rsr/agent-attachments--picker-before-p
                               (seq-filter (lambda (r) (eq (rsr/agent-attachments--group-kind r)
                                                           (plist-get group :kind))) rows)))
          (let* ((path (gethash (rsr/agent-attachments--row-owner row) paths))
                 (hidden (format " %s %s %s" (plist-get row :target) (plist-get row :kind)
                                 (string-join path " ")))
                 (label (concat (rsr/agent-attachments--candidate-title row)
                                (propertize hidden 'invisible t))))
            (push (cons label row) choices))))
      (pcase-let ((`(,index . ,entries)
                   (rsr/agent-sessions--picker-index (nreverse choices) #'downcase
                                                    #'rsr/agent-search--candidate-suffix)))
        (dolist (entry entries)
          (let ((s (car entry)) (v (cdr entry)))
            (put-text-property 0 (length s) 'rsr/agent-search-value v s)
            (when (plist-get v :target) (put-text-property 0 (length s) 'rsr/agent-attachment-row v s))))
        (make-rsr/agent-search--scope
         :owner owner :index index :candidates (mapcar #'car entries)
         :workspace-facts facts :levels (nreverse levels))))))

(defun rsr/agent-search--workspace-scope (scope)
  "Populate workspace candidates and index on root SCOPE on first use."
  (when (and scope (null (rsr/agent-search--scope-owner scope))
             (null (rsr/agent-search--scope-workspace-index scope)))
    (rsr/agent-sessions--with-file-memo
      (pcase-let ((`(,index . ,cands)
                   (rsr/agent-search--workspace-candidates
                    (rsr/agent-search--tree-paths rsr/agent-search--tree)
                    (rsr/agent-search--scope-workspace-facts scope))))
        (setf (rsr/agent-search--scope-workspace-index scope) index
              (rsr/agent-search--scope-workspaces scope) cands))))
  scope)

;;;; Known project rows

(declare-function magit-list-repos "magit-repos" ())
(defvar magit-repository-directories)
(defvar projectile-known-projects)

(defun rsr/agent-search--project-mode-p (input)
  "Non-nil when INPUT is at `all ›' with the `@project' filter."
  (and (null (rsr/agent-search--path input))
       (memq 'project (rsr/agent-search--filters input))
       (not (memq 'ended (rsr/agent-search--filters input)))
       (not (memq 'view (rsr/agent-search--filters input)))))

(defun rsr/agent-search--known-projects ()
  "List Magit's configured local repositories, then Projectile's known projects.
Do not load Projectile or probe remote directories during listing."
  (append (when (require 'magit-repos nil t)
            (let ((magit-repository-directories
                   (seq-remove (lambda (entry) (file-remote-p (car entry)))
                               magit-repository-directories)))
              (magit-list-repos)))
          (bound-and-true-p projectile-known-projects)))

(defun rsr/agent-search--project-scope (scope)
  "Populate root SCOPE's project candidates once, without starting Git."
  (when (and scope (null (rsr/agent-search--scope-owner scope))
             (null (rsr/agent-search--scope-project-index scope)))
    (rsr/agent-sessions--with-file-memo
      (let ((seen (make-hash-table :test #'equal)) choices)
        (dolist (known (rsr/agent-search--known-projects))
          (let* ((dir (file-name-as-directory (expand-file-name known)))
                 (key (if (file-remote-p dir) dir
                        (let ((canonical (rsr/agent-sessions--canonical-path dir)))
                          (or (rsr/agent-sessions--canonical-path
                               (nth 3 (rsr/agent-sessions--checkout canonical)))
                              canonical)))))
            (unless (gethash key seen)
              (puthash key t seen)
              (let* ((label (directory-file-name (abbreviate-file-name dir)))
                     ;; Separate the project key from identical workspace names.
                     (candidate (concat (replace-regexp-in-string "[›\n]" " " label)
                                        (rsr/agent-search--candidate-suffix 2))))
                (push (cons candidate (list :project dir :project-label label :project-key key))
                      choices)))))
        (pcase-let ((`(,index . ,entries)
                     (rsr/agent-sessions--picker-index (nreverse choices) #'downcase
                                                      #'rsr/agent-search--candidate-suffix)))
          (dolist (entry entries)
            (put-text-property 0 (length (car entry)) 'rsr/agent-search-value (cdr entry) (car entry)))
          (setf (rsr/agent-search--scope-project-index scope) index
                (rsr/agent-search--scope-projects scope) (mapcar #'car entries)))))))

(defun rsr/agent-search--project-visible-p (value filters)
  "Non-nil when project row VALUE shows under FILTERS.
With `@workspace' also set, the workspace row stands for an open project."
  (not (and (memq 'workspace filters)
            (member (plist-get value :project-key)
                    (rsr/agent-search--tree-workspace-homes rsr/agent-search--tree)))))

(defun rsr/agent-search--project-matches-p (filters)
  (and (memq 'project filters) (not (memq 'inbox filters)) (not (memq 'unread filters))))

(defun rsr/agent-search--project-rows (input scope)
  (when (and (rsr/agent-search--project-mode-p input)
             (rsr/agent-search--project-matches-p (rsr/agent-search--filters input)))
    (rsr/agent-search--project-scope scope)
    (let ((filters (rsr/agent-search--filters input)))
      (seq-filter (lambda (s) (rsr/agent-search--project-visible-p
                               (rsr/agent-search--value s) filters))
                  (rsr/agent-search--scope-projects scope)))))

(defun rsr/agent-search--first-project (line)
  (when-let* (((stringp line))
              (input (rsr/agent-search--parse line))
              ((and (rsr/agent-search--project-mode-p input)
                    (string-empty-p (string-trim (rsr/agent-search--field input)))))
              (scope (rsr/agent-search--cached-scope nil))
              (row (car (rsr/agent-search--project-rows input scope))))
    (rsr/agent-search--value row)))

(defun rsr/agent-search--project-entry (input scope field)
  (when (and (rsr/agent-search--project-mode-p input)
             (rsr/agent-search--project-matches-p (rsr/agent-search--filters input)))
    (rsr/agent-search--project-scope scope)
    (let ((entry (gethash (downcase field) (rsr/agent-search--scope-project-index scope))))
      (and entry (rsr/agent-search--project-visible-p
                  (cdr entry) (rsr/agent-search--filters input))
           entry))))

(defun rsr/agent-search--project-row-count (scope filters &optional settled)
  "Count project rows FILTERS leave in root SCOPE, scanning if needed.
Without SETTLED, an unscanned list counts 0: typing `@' must not scan the disk."
  (if (rsr/agent-search--project-matches-p filters)
      (progn
        (when settled (rsr/agent-search--project-scope scope))
        (cl-count-if (lambda (s) (rsr/agent-search--project-visible-p
                                  (rsr/agent-search--value s) filters))
                     (rsr/agent-search--scope-projects scope)))
    0))

(defun rsr/agent-search--project-match-label (value query)
  "Use the project's basename unless QUERY looks like a path.
A fuzzy match on parent directories should not preempt Create workspace."
  (when-let ((label (plist-get value :project-label)))
    (if (string-search "/" query) label (file-name-nondirectory label))))

(defun rsr/agent-search--project-name-tier (value query)
  "Rank project VALUE for QUERY.
0 is a name containing it, 1 a name matching it fuzzily, 2 a path only."
  (let* ((name (downcase (file-name-nondirectory (or (plist-get value :project-label) ""))))
         (words (split-string (downcase query) " " t)))
    (cond ((null words) 0)
          ((cl-every (lambda (w) (string-search w name)) words) 0)
          ((cl-every (lambda (w) (let ((i 0))
                                   (and (cl-every (lambda (c) (setq i (cl-position c name :start i))
                                                    (and i (setq i (1+ i))))
                                                  w)
                                        t)))
                     words)
           1)
          (t 2))))

(defun rsr/agent-search--project-rank (rows query)
  "Stably order project ROWS so name matches for QUERY precede path-only ones.
A query containing `/' is a path and keeps ROWS as they are."
  (if (or (not (consp rows)) (string-search "/" query)
          (string-empty-p (string-trim query))
          (not (cl-some (lambda (s) (plist-get (rsr/agent-search--value s) :project)) rows)))
      rows
    (let ((tiers (mapcar (lambda (s)
                           (cons s (let ((v (rsr/agent-search--value s)))
                                     (if (plist-get v :project)
                                         (rsr/agent-search--project-name-tier v query)
                                       0))))
                         rows)))
      (mapcar #'car (sort tiers (lambda (a b) (< (cdr a) (cdr b))))))))

(defun rsr/agent-search--project-affix ()
  (list (list (rsr/agent-workspace--picker-icon 'folder "P ") "")))

(defun rsr/agent-search--project-hints (input scope)
  (cons (rsr/agent-search--hint-item "RET" "open project")
        (rsr/agent-search--common-hint-parts input scope)))

;;;; Ended workspace attachments

(defun rsr/agent-search--build-ended (owner)
  "Snapshot the name and indexed candidates in OWNER's history."
  (let* ((name (plist-get (rsr/agent-workspace--get (rsr/agent-attachments--owner-id owner)) :name))
         (rows (rsr/agent-attachments--history name))
         (dates (make-hash-table :test #'eql))
         (owners (make-hash-table :test #'equal)) choices)
    (dolist (ws (rsr/agent-workspace--history name))
      (puthash (plist-get ws :id) (rsr/agent-attachments--ended-date ws) dates))
    (dolist (group rsr/agent-attachments--picker-groups)
      ;; The store's newest-workspace-first order breaks ties in the stable sort.
      (dolist (row (seq-sort #'rsr/agent-attachments--picker-before-p
                             (seq-filter (lambda (r) (eq (rsr/agent-attachments--group-kind r)
                                                         (plist-get group :kind))) rows)))
        (let* ((former (rsr/agent-attachments--row-owner row))
               (label (or (gethash former owners)
                          (puthash former (rsr/agent-attachments--owner-name former) owners)))
               (date (gethash (plist-get row :workspace-id) dates))
               (hidden (format " %s %s %s %s %s" (plist-get row :target) (plist-get row :kind)
                               name label (or date "")))
               (candidate (concat (rsr/agent-attachments--candidate-title row)
                                  (propertize hidden 'invisible t))))
          (push (cons candidate (append row (list :ended t :ended-on date :former-owner label))) choices))))
    (pcase-let ((`(,index . ,entries)
                 (rsr/agent-sessions--picker-index (nreverse choices) #'downcase
                                                  #'rsr/agent-search--candidate-suffix)))
      (dolist (entry entries)
        (add-text-properties 0 (length (car entry))
                             (list 'rsr/agent-search-value (cdr entry) 'rsr/agent-attachment-row (cdr entry))
                             (car entry)))
      (list :name name :index index :candidates (mapcar #'car entries)))))

(defun rsr/agent-search--ended-entry (scope field)
  "Look up FIELD in the prepared history index of SCOPE."
  (when-let ((index (plist-get (rsr/agent-search--scope-ended scope) :index)))
    (gethash (downcase field) index)))

(defun rsr/agent-search--ended-candidates (scope filters)
  "History candidates in SCOPE matching FILTERS, without collecting rows."
  (let ((test (rsr/agent-search--ended-test filters)))
    (seq-filter (lambda (s) (funcall test (rsr/agent-search--value s)))
                (plist-get (rsr/agent-search--scope-ended scope) :candidates))))

(defun rsr/agent-search--ended-test (filters)
  (let ((test (rsr/agent-search--attachment-test (remq 'here filters) nil
                                                 (rsr/agent-search--attachment-kinds filters)))
        (here (memq 'here filters)))
    (lambda (row)
      (and (plist-get row :ended)
           (or (not here) (eq 'workspace (plist-get row :owner-kind)))
           (funcall test row)))))

(defun rsr/agent-search--history-name (input scope)
  "Return the exact workspace name if INPUT and SCOPE are showing history."
  (when (and scope (memq 'ended (rsr/agent-search--filters input)))
    (plist-get (rsr/agent-search--scope-ended scope) :name)))

(defun rsr/agent-search--clear-history ()
  "Leave search and ask whether to clear the scoped workspace's history."
  (interactive)
  (let* ((i (rsr/agent-search--input))
         (scope (rsr/agent-search--cached-scope (rsr/agent-search--path i)))
         (name (or (rsr/agent-search--history-name i scope)
                   (user-error "Choose a workspace and add @ended first"))))
    (throw 'rsr/agent-search--clear-history (list :clear-history name))))

(defun rsr/agent-search--prepare-ended (input &optional scope)
  "Return INPUT's SCOPE with history populated if needed."
  (when-let ((scope (or scope (rsr/agent-search--scope (rsr/agent-search--path input)))))
    (when (and (eq 'workspace (car (rsr/agent-search--scope-owner scope)))
               (not (rsr/agent-search--scope-ended scope))
               (or (memq 'ended (rsr/agent-search--filters input))
                   (string-prefix-p "@" (rsr/agent-search--field input))))
      (setf (rsr/agent-search--scope-ended scope)
            (rsr/agent-search--build-ended (rsr/agent-search--scope-owner scope))))
    scope))

;;;; Scope and completion

(defun rsr/agent-search--scope (path)
  "The cached scope for PATH, or nil for an invalid edited breadcrumb."
  (let* ((tree rsr/agent-search--tree) (cache (rsr/agent-search--tree-scopes tree))
         (owner (gethash path (rsr/agent-search--tree-owners tree))))
    (when (or owner (not path))
      (or (gethash owner cache) (puthash owner (rsr/agent-search--build-scope owner) cache)))))

(defun rsr/agent-search--cached-scope (path)
  "Read PATH's prepared scope. Completion and lookup never collect rows."
  (let ((owner (gethash path (rsr/agent-search--tree-owners rsr/agent-search--tree))))
    (when (or owner (not path)) (gethash owner (rsr/agent-search--tree-scopes rsr/agent-search--tree)))))

(defun rsr/agent-search--attachment-kinds (filters)
  (seq-remove (lambda (f) (memq f '(workspace project view here unread inbox ended))) filters))

(defun rsr/agent-search--workspace-matches-p (filters unread)
  (and (memq 'workspace filters) (not (memq 'inbox filters))
       (or unread (not (memq 'unread filters)))))

(defun rsr/agent-search--attachment-test (filters owner kinds)
  (let ((here (memq 'here filters)) (inbox (memq 'inbox filters)) (unread (memq 'unread filters)))
    (lambda (row)
      (and (or (not kinds) (memq (plist-get row :kind) kinds))
           (or (not here) (equal owner (rsr/agent-attachments--row-owner row)))
           (or (not inbox) (rsr/agent-attachments--inbox-p row))
           (or (not unread) (rsr/agent-attachments--unread-p row))))))

(defun rsr/agent-search--matches (row filters owner)
  (cond ((memq 'ended filters) (funcall (rsr/agent-search--ended-test filters) row))
        ((plist-get row :ended) nil)
        ((plist-get row :workspace)
         (rsr/agent-search--workspace-matches-p filters (plist-get row :search-unread-p)))
        ((plist-get row :project) (rsr/agent-search--project-matches-p filters))
        (t (funcall (rsr/agent-search--attachment-test filters owner (rsr/agent-search--attachment-kinds filters)) row))))

(defun rsr/agent-search--scope-filter (scope filters &optional navigation)
  "Return a candidate predicate for SCOPE and FILTERS.
NAVIGATION keeps Go to rows in ordinary search, but not in projections."
  (let* ((owner (rsr/agent-search--scope-owner scope))
         (projection (and (not owner) (or (memq 'workspace filters) (memq 'project filters))))
         (kinds (rsr/agent-search--attachment-kinds filters))
         (attachments (and (or kinds (not projection))
                           (rsr/agent-search--attachment-test filters owner kinds))))
    (when (or attachments (and navigation (not projection)))
      (lambda (s)
        (let ((value (rsr/agent-search--value s)))
          (if (plist-get value :level)
              (and navigation (not projection))
            (and attachments (funcall attachments value))))))))

(defconst rsr/agent-search--chips
  (mapcar (pcase-lambda (`(,filter . ,key))
            (propertize (concat "@" (symbol-name filter) (propertize (concat " @" key) 'invisible t))
                        'rsr/agent-search-value (list :chip filter))) rsr/agent-search--filter-keys))

(defun rsr/agent-search--filter-available-p (filter path)
  "Whether FILTER is offered at PATH."
  (pcase filter
    ((or 'workspace 'project) (null path))
    ('ended (and path (not (cdr path))))
    (_ t)))

(defun rsr/agent-search--chips (input)
  "Return filter chips offered at INPUT's level."
  (seq-filter (lambda (s) (rsr/agent-search--filter-available-p
                           (plist-get (rsr/agent-search--value s) :chip)
                           (rsr/agent-search--path input)))
              rsr/agent-search--chips))

(defun rsr/agent-search--value (s) (and (not (string-empty-p s)) (get-text-property 0 'rsr/agent-search-value s)))

(defun rsr/agent-search--source (input field)
  (if (string-prefix-p "@" field)
      (let ((chips (rsr/agent-search--chips input)))
        (if-let ((key (and (= (length field) 2) (rsr/agent-search--filter (substring field 1)))))
            (seq-filter (lambda (s) (eq key (plist-get (rsr/agent-search--value s) :chip))) chips)
          chips))
    (when-let ((scope (rsr/agent-search--cached-scope (rsr/agent-search--path input))))
      (let ((filters (rsr/agent-search--filters input))
            (rows (rsr/agent-search--scope-candidates scope)))
        (cond ((not filters) rows)
              ((memq 'ended filters) (rsr/agent-search--ended-candidates scope filters))
              ((memq 'view filters) (rsr/agent-search--view-rows scope filters))
              (t (append (when (rsr/agent-search--workspace-mode-p input)
                           (rsr/agent-search--workspace-scope scope)
                           (seq-filter (lambda (s) (rsr/agent-search--matches (rsr/agent-search--value s) filters nil))
                                       (rsr/agent-search--scope-workspaces scope)))
                         (rsr/agent-search--project-rows input scope)
                         (when-let ((pred (rsr/agent-search--scope-filter scope filters t)))
                           (seq-filter pred rows)))))))))

(defun rsr/agent-search--create-name (label)
  "Return the workspace name from `Create workspace “NAME”' LABEL, or nil."
  (when (string-match "\\`Create workspace “\\(.+\\)”\\'" label)
    (match-string 1 label)))

(defun rsr/agent-search--workspace-exact-p (scope name)
  "Non-nil when NAME equals a live workspace's name in SCOPE."
  (cl-some (lambda (s)
             (equal name (plist-get (plist-get (rsr/agent-search--value s) :workspace) :name)))
           (rsr/agent-search--scope-workspaces scope)))

(defun rsr/agent-search--create-candidate (input query)
  "Return the explicit `Create workspace “TEXT”' candidate, or nil."
  (when (and (rsr/agent-search--workspace-mode-p input)
             (stringp query)
             (not (string-prefix-p "@" query)))
    (let ((text (string-trim query)))
      (unless (or (string-empty-p text) (string-prefix-p "@" text))
        (when-let ((scope (rsr/agent-search--workspace-scope
                           (rsr/agent-search--cached-scope (rsr/agent-search--path input)))))
          (unless (rsr/agent-search--workspace-exact-p scope text)
            (propertize (format "Create workspace “%s”" text)
                        'rsr/agent-search-value (list :create-workspace text))))))))

(defun rsr/agent-search--workspace-name-match-p (query candidates)
  "Non-nil when QUERY matches a visible workspace or project name in CANDIDATES."
  (let ((text (string-trim query)))
    (when-let (((not (string-empty-p text)))
               (names (cl-loop for s in candidates
                               for v = (rsr/agent-search--value s)
                               for name = (or (plist-get (plist-get v :workspace) :name)
                                              (rsr/agent-search--project-match-label v text))
                               when name collect (replace-regexp-in-string "[›\n]" " " name))))
      (let ((completion-lazy-hilit nil)
            (completion-lazy-hilit-fn nil)
            (completion-ignore-case t))
        (and (completion-all-completions text names nil (length text)) t)))))

(defvar-local rsr/agent-search--active nil)
(defvar rsr/agent-search--query nil
  "Full query string during `rsr/agent-search--completions'.")

(defun rsr/agent-search--table (string pred action)
  "Synchronous programmed completion for a settled prefix plus one field."
  (pcase action
    ('metadata
     (let ((input (rsr/agent-search--parse string)))
       `(metadata (category . agent-attachment) (group-function . rsr/agent-search--group)
                  (affixation-function . ,(lambda (strings)
                                            (rsr/agent-search--affix-all strings input)))
                  (display-sort-function . identity) (cycle-sort-function . identity))))
    (`(boundaries . ,suffix)
     `(boundaries ,(rsr/agent-search--base (rsr/agent-search--parse string)) . ,(length suffix)))
    ('lambda
     (or (and (rsr/agent-search--resolve string string pred) t)
         (let ((i (rsr/agent-search--parse string)))
           (and (or (rsr/agent-search--workspace-mode-p i) (rsr/agent-search--project-mode-p i))
                (string-empty-p (string-trim (rsr/agent-search--field i)))))))
    (_ (let* ((input (rsr/agent-search--parse string)) (field (rsr/agent-search--field input))
              (prefix (substring string 0 (rsr/agent-search--base input)))
              (query (cond (rsr/agent-search--active (minibuffer-contents-no-properties))
                           (rsr/agent-search--query)))
              ;; Orderless/flex send just PREFIX; their matcher filters the results.
              (actual (if (and (eq action t) query (string-empty-p field))
                          (string-remove-prefix prefix query) field))
              (source (rsr/agent-search--source input actual))
              (create (and (eq action t) (rsr/agent-search--create-candidate input actual)))
              (match-arg (if (and (memq action '(nil t)) (= (length field) 2)
                                  (string-prefix-p "@" field)
                                  (rsr/agent-search--filter (substring field 1))) "" field))
              (result (complete-with-action action source match-arg pred)))
         (when (and (eq action t) (rsr/agent-search--project-mode-p input))
           (setq result (rsr/agent-search--project-rank result actual)))
         (when (and create (or (not pred) (funcall pred create)))
           (cond ((string-empty-p field)
                  (setq result (if (rsr/agent-search--workspace-name-match-p actual source)
                                   (append result (list create))
                                 (cons create result))))
                 ((or result (not (seq-some (lambda (s) (memq s '(flex orderless substring)))
                                            completion-styles)))
                  (setq result (if (rsr/agent-search--workspace-name-match-p actual result)
                                   (append result (list create))
                                 (cons create result))))))
         (if (and (null action) (stringp result)) (concat prefix result) result)))))

(defun rsr/agent-search--resolve (candidate line &optional pred)
  "Resolve prefixed CANDIDATE against LINE's scoped index, respecting PRED."
  (let ((parsed (rsr/agent-search--parse line)))
    ;; In plain completion the original query is not supplied. A label can
    ;; itself contain ` › ' or start with a filter word, so try successively
    ;; shorter settled prefixes against the same scoped index.
    (cl-loop for end in (append (mapcar (lambda (p) (nth 2 p)) (reverse (rsr/agent-search--pieces parsed))) '(0))
             for prefix = (substring line 0 end) when (string-prefix-p prefix candidate)
             thereis (let* ((field (substring candidate end)) (i (rsr/agent-search--parse prefix))
                            (scope (rsr/agent-search--cached-scope (rsr/agent-search--path i)))
                            (ws-mode (rsr/agent-search--workspace-mode-p i))
                            (filters (rsr/agent-search--filters i))
                            (entry (and scope
                                        (cond
                                         ((memq 'ended filters)
                                          (rsr/agent-search--ended-entry scope field))
                                         ((memq 'view filters)
                                          (when-let ((index (car (rsr/agent-search--tree-view rsr/agent-search--tree))))
                                            (gethash (downcase field) index)))
                                         (t
                                          (or (and ws-mode
                                                   (rsr/agent-search--workspace-scope scope)
                                                   (gethash (downcase field)
                                                            (rsr/agent-search--scope-workspace-index scope)))
                                              (rsr/agent-search--project-entry i scope field)
                                              (gethash (downcase field) (rsr/agent-search--scope-index scope)))))))
                            (chip (car (member field (rsr/agent-search--chips i))))
                            (create-name (and ws-mode scope (not entry) (not chip)
                                              (rsr/agent-search--create-name field)))
                            (create (and create-name (not (string-empty-p create-name))
                                         (not (string-prefix-p "@" create-name))
                                         (not (rsr/agent-search--workspace-exact-p scope create-name))
                                         (propertize field 'rsr/agent-search-value
                                                     (list :create-workspace create-name))))
                            (v (or (cdr entry)
                                   (and chip (rsr/agent-search--value chip))
                                   (and create (rsr/agent-search--value create)))))
                       (and v (or (not pred) (funcall pred (or (car entry) chip create)))
                            (or (plist-get v :chip) (plist-get v :level) (plist-get v :workspace)
                                (plist-get v :create-workspace)
                                (if (rsr/agent-search--view-item v)
                                    (funcall (rsr/agent-search--view-filter scope filters) v)
                                  (rsr/agent-search--matches v filters (rsr/agent-search--scope-owner scope)))) v)))))

(defun rsr/agent-search--lookup (candidate &optional _ input &rest _ignored)
  "Resolve a property-free Consult selection, or reset the preview."
  (or (rsr/agent-search--resolve candidate (or input candidate))
      (let* ((line (or input candidate))
             (parsed (and (stringp line) (rsr/agent-search--parse line))))
        (when (and parsed (rsr/agent-search--workspace-mode-p parsed)
                   (string-empty-p (string-trim (rsr/agent-search--field parsed))))
          (let ((filters (rsr/agent-search--filters parsed)))
            (when-let ((scope (rsr/agent-search--workspace-scope
                               (rsr/agent-search--cached-scope nil))))
              (cl-loop for s in (rsr/agent-search--scope-workspaces scope)
                       for v = (rsr/agent-search--value s)
                       when (and (plist-get v :workspace)
                                 (rsr/agent-search--matches v filters nil))
                       return v)))))
      (rsr/agent-search--first-project (or input candidate))
      'no-row))

(defun rsr/agent-search--group (s transform)
  (if transform s
    (let ((v (rsr/agent-search--value s)))
      (cond ((plist-get v :create-workspace) "New")
            ((plist-get v :workspace) "Live workspaces")
            ((plist-get v :project) "Projects")
            ((rsr/agent-search--view-item v) (plist-get v :group))
            ((plist-get v :level) "Go to")
            ((plist-get v :chip) "Filters")
            (t (rsr/agent-attachments--group-title (rsr/agent-attachments--group-kind v)))))))

(defvar rsr/agent-search--affixes nil
  "Per-search map of row to ((PREFIX SUFFIX) . CAPABILITIES).")
(defvar rsr/agent-search--affix-input nil
  "Input parsed by the completion table for non-Consult filter rows.")

(defun rsr/agent-search--project-count (scope filters &optional settled)
  "Count rows that FILTERS would leave in SCOPE.
SETTLED is non-nil when `project' is already a chosen filter."
  (cond
   ((memq 'ended filters)
    (length (rsr/agent-search--ended-candidates scope filters)))
   ((memq 'view filters)
    (length (rsr/agent-search--view-rows scope filters)))
   (t
    (+ (rsr/agent-search--project-row-count scope filters settled)
       (if-let ((pred (rsr/agent-search--scope-filter scope filters)))
           (cl-count-if pred (rsr/agent-search--scope-candidates scope)) 0)
       (if-let ((facts (and (memq 'workspace filters) (rsr/agent-search--scope-workspace-facts scope))))
           (cl-loop for unread being the hash-values of facts
                    count (rsr/agent-search--workspace-matches-p filters unread))
         0)))))

(defun rsr/agent-search--filter-counts (scope settled)
  "Return projected counts for each chip, cached by SCOPE and SETTLED set."
  (let* ((key (cl-loop for (filter . _) in rsr/agent-search--filter-keys
                       when (memq filter settled) collect filter))
         (cache (rsr/agent-search--scope-filter-counts scope))
         (path (gethash (rsr/agent-search--scope-owner scope)
                        (rsr/agent-search--tree-paths rsr/agent-search--tree))))
    (or (gethash key cache)
        (puthash key
                 (cl-loop for (filter . _) in rsr/agent-search--filter-keys
                          when (rsr/agent-search--filter-available-p filter path)
                          collect (cons filter (rsr/agent-search--project-count
                                                scope (cons filter key) (memq 'project key))))
                 cache))))

(defun rsr/agent-search--chip-affix (s filter input)
  "Return (S \"\" SUFFIX) for offering FILTER in INPUT."
  (let* ((key (cdr (assq filter rsr/agent-search--filter-keys)))
         (desc (cdr (assq filter rsr/agent-search--filter-descriptions)))
         (scope (and input rsr/agent-search--tree
                     (rsr/agent-search--cached-scope (rsr/agent-search--path input))))
         (count (or (and scope (alist-get filter (rsr/agent-search--filter-counts
                                                 scope (rsr/agent-search--filters input)))) 0))
         (name-len (1+ (length (symbol-name filter))))
         (pad (make-string (max 1 (- 12 name-len)) ?\s))
         (info (format "%s%s · %s" pad key desc))
         (gap (make-string (max 2 (- 48 (+ name-len (length info)))) ?\s))
         (count-str (format "%d" count))
         (suffix (if (zerop count)
                     (propertize (concat info gap count-str) 'face 'shadow)
                   (concat (propertize (concat info gap) 'face 'shadow) count-str))))
    (list s "" suffix)))

(defun rsr/agent-search--affix (s)
  (let ((v (rsr/agent-search--value s)))
    (if-let ((chip (plist-get v :chip)))
        (rsr/agent-search--chip-affix
         s chip (if rsr/agent-search--active (rsr/agent-search--input) rsr/agent-search--affix-input))
      (let ((cached
             (or (and rsr/agent-search--affixes (gethash v rsr/agent-search--affixes))
                 (let ((display
                        (cond ((plist-get v :create-workspace) '(("+ " "")))
                              ((plist-get v :workspace)
                               (list (cdr (rsr/agent-workspace--picker-affix
                                           s (plist-get v :workspace) (plist-get v :summary)))))
                              ((plist-get v :project) (rsr/agent-search--project-affix))
                              ((rsr/agent-search--view-item v) (list (plist-get v :affix)))
                              ((plist-get v :level)
                               (list (list "→ " (propertize (format "  %s · %d" (plist-get v :type)
                                                                    (plist-get v :count)) 'face 'shadow))))
                              (t (rsr/agent-search--attachment-display s v)))))
                   (if rsr/agent-search--affixes (puthash v display rsr/agent-search--affixes) display)))))
        (cons s (car cached))))))

(defun rsr/agent-search--affix-all (strings input)
  (let ((rsr/agent-search--affix-input input))
    (mapcar #'rsr/agent-search--affix strings)))

;;;; Editing the search line

(declare-function consult--read "consult" (table &rest options))
(declare-function rsr/agent-workflow--select-main-window "agent-workflow" ())
(declare-function vertico--goto "vertico" (index))
(declare-function vertico--update "vertico" (&optional interruptible))
(declare-function vertico--window-width "vertico" ())
(declare-function vertico-exit "vertico" (&optional arg))
(declare-function vertico-posframe-mode-workable-p "vertico-posframe" ())
(declare-function vertico-posframe-last-window "vertico-posframe" ())
(defvar consult-preview-key)
(defvar vertico--candidates-ov)
(defvar vertico-count)
(defvar vertico-posframe-size-function)
(defvar vertico--input)
(defvar vertico--index)
(defvar vertico--allow-prompt)
(defvar vertico-cycle)
(defvar vertico--candidates)
(defvar vertico--total)
(defvar vertico--metadata)
(defvar vertico-count-format)
(defvar vertico-sort-override-function)
(defvar orderless-matching-styles)
(defvar embark-candidate-collectors)
(defvar embark-default-action-overrides)
(defvar embark-transformer-alist)
(defvar embark--run-after-command-functions)
(defvar rsr/agent-search--attach nil)
(defvar-local rsr/agent-search--file-active nil)
(defvar-local rsr/agent-search--file-empty-p nil)
(defvar-local rsr/agent-search--hints-p nil)
(defvar-local rsr/agent-search--kind-key-active nil)
(defvar rsr/agent-search--hints-session :unset
  "Per-search-session visibility of key hints across `C-c f' transitions.")

(defun rsr/agent-search--input () (rsr/agent-search--parse (minibuffer-contents-no-properties)))

(defun rsr/agent-search--replace (path filters field)
  (combine-after-change-calls
    (delete-minibuffer-contents)
    (insert (rsr/agent-search--format path filters field))))

(defun rsr/agent-search--delete (word)
  (let* ((input (rsr/agent-search--input)) (base (minibuffer-prompt-end))
         (pos (- (point) base)) (pieces (rsr/agent-search--pieces input))
         (piece (seq-find (pcase-lambda (`(,_ ,start ,end))
                            (if word (< start pos (1+ end)) (= end pos))) pieces)))
    (cond (piece
           ;; Removing an ancestor also removes the now-orphaned descendants.
           ;; It never deletes the following chips or search text.
           (let ((end (if (eq (car piece) 'level)
                          (nth 2 (car (last (seq-take-while (lambda (p) (eq (car p) 'level)) pieces))))
                        (nth 2 piece))))
             (delete-region (+ base (nth 1 piece)) (+ base end))
             (when (and (eq (car piece) 'level) (= (point) base)) (insert "all › "))))
          ((zerop pos) nil)
          (word (let ((end (point)) (limit (+ base (rsr/agent-search--base input))))
                  (skip-chars-backward " \t" limit)
                  (skip-chars-backward "^ \t" limit)
                  (delete-region (point) end)))
          (t (delete-char -1)))))

(defun rsr/agent-search--del () (interactive) (rsr/agent-search--delete nil))
(defun rsr/agent-search--m-del () (interactive) (rsr/agent-search--delete t))

(defun rsr/agent-search--up ()
  (interactive)
  (let ((i (rsr/agent-search--input)))
    (unless (rsr/agent-search--path i) (user-error "Already at all workspaces"))
    (rsr/agent-search--replace (butlast (rsr/agent-search--path i)) (rsr/agent-search--filters i)
                               (rsr/agent-search--field i))))

(defun rsr/agent-search--toggle (filter)
  "Toggle FILTER, or clear all chips when nil. Keep the current search."
  (let* ((i (rsr/agent-search--input)) (chips (rsr/agent-search--filters i)))
    (rsr/agent-search--replace (rsr/agent-search--path i)
                               (cond ((null filter) nil) ((memq filter chips) (remq filter chips))
                                     (t (append chips (list filter)))) (rsr/agent-search--field i))))

(defun rsr/agent-search--enter (v)
  "Settle the selected level or chip V in its grammatical position."
  (let* ((i (rsr/agent-search--input)) (chips (rsr/agent-search--filters i))
         (path (plist-get v :path)))
    (rsr/agent-search--replace (or path (rsr/agent-search--path i))
                               (cond ((plist-get v :chip)
                                      (append (remq (plist-get v :chip) chips) (list (plist-get v :chip))))
                                     (path (remq 'project (remq 'workspace chips)))
                                     (t chips))
                               "")))

(defun rsr/agent-search--completions (line table)
  ;; Drop Emacs's dotted base-size tail without modifying a shared list.
  (let ((rsr/agent-search--query line))
    (cl-loop for tail = (completion-all-completions line table nil (length line)) then (cdr tail)
             while (consp tail) collect (car tail))))

(defun rsr/agent-search--selected ()
  (if (bound-and-true-p vertico--input)
      (progn (vertico--update) (rsr/agent-search--value
                                (or (nth (max 0 vertico--index) vertico--candidates) "")))
    (let ((matches (rsr/agent-search--completions (minibuffer-contents-no-properties) #'rsr/agent-search--table)))
      (and (not (cdr matches)) (car matches) (rsr/agent-search--value (car matches))))))

(defun rsr/agent-search--tab ()
  (interactive)
  (let* ((input (rsr/agent-search--input))
         (v (rsr/agent-search--selected))
         (level (and (memq 'view (rsr/agent-search--filters input))
                     (not (string-prefix-p "@" (rsr/agent-search--field input)))
                     (rsr/agent-search--slash-target input v))))
    (cond (level (rsr/agent-search--enter level))
          ((or (plist-get v :level) (plist-get v :workspace) (plist-get v :chip)
               (and (rsr/agent-search--view-item v) (plist-get v :path)
                    (not (equal (plist-get v :path) (rsr/agent-search--path input)))))
           (rsr/agent-search--enter v))
          ;; Leave attachment queries intact; raw completion inserts hidden text.
          ((and (not v) (not (bound-and-true-p vertico--input))) (minibuffer-complete)))))

(defun rsr/agent-search--current-value ()
  "Return the selected candidate value without running `vertico--update'."
  (if (bound-and-true-p vertico--input)
      (and (>= vertico--index 0)
           (rsr/agent-search--value (or (nth vertico--index vertico--candidates) "")))
    (rsr/agent-search--selected)))

(defun rsr/agent-search--slash-target (input &optional selected)
  "Return the level or workspace value `/' would enter for INPUT, or nil."
  (let ((field (rsr/agent-search--field input)))
    (if (string-empty-p field)
        (let ((v (or selected (rsr/agent-search--selected))))
          (and (or (plist-get v :level) (plist-get v :workspace)
                   (and (rsr/agent-search--view-item v) (plist-get v :path)
                        (not (equal (plist-get v :path) (rsr/agent-search--path input))))) v))
      (when-let* ((scope (rsr/agent-search--cached-scope (rsr/agent-search--path input)))
                  (levels (rsr/agent-search--scope-levels scope)))
        (if (rsr/agent-search--workspace-mode-p input)
            (cdr (assoc-string field levels t))
          (or (cdr (assoc field levels))
              ;; One child-only completion per input, not per redisplay or move.
              (let ((key (list field completion-ignore-case completion-styles
                               completion-category-defaults completion-category-overrides
                               (bound-and-true-p orderless-matching-styles)))
                    (cached (rsr/agent-search--scope-slash-match scope)))
                (if (equal key (car cached)) (cdr cached)
                  (let* ((matches (rsr/agent-search--completions field (mapcar #'car levels)))
                         (match (and (not (cdr matches)) (cdr (assoc (car matches) levels)))))
                    (setf (rsr/agent-search--scope-slash-match scope) (cons key match))
                    match)))))))))

(defun rsr/agent-search--slash ()
  (interactive)
  (let ((i (rsr/agent-search--input)))
    (rsr/agent-search--scope (rsr/agent-search--path i))
    (if-let ((v (rsr/agent-search--slash-target i)))
        (rsr/agent-search--enter v)
      (insert "/"))))

(defun rsr/agent-search--ret ()
  (interactive)
  (let* ((i (rsr/agent-search--input))
         (field (rsr/agent-search--field i))
         (v (rsr/agent-search--selected)))
    (cond ((or (eq (car (plist-get v :level)) 'folder) (plist-get v :chip))
           (rsr/agent-search--enter v))
          ((and (or (rsr/agent-search--workspace-mode-p i) (rsr/agent-search--project-mode-p i))
                (not (bound-and-true-p vertico--input))
                (string-empty-p (string-trim field)))
           (exit-minibuffer))
          ((bound-and-true-p vertico--input) (vertico-exit))
          (t (minibuffer-complete-and-exit)))))

(defun rsr/agent-search--attach ()
  (interactive)
  (setq rsr/agent-search--attach
        (or (gethash (rsr/agent-search--path (rsr/agent-search--input))
                     (rsr/agent-search--tree-owners rsr/agent-search--tree))
            (user-error "Choose a workspace, folder or session first")))
  (exit-minibuffer))

;;;; Finding files in a folder attachment

(defconst rsr/agent-search--file-limit 20000
  "Maximum number of file candidates shown.")

(defvar rsr/agent-search--files-truncated nil
  "Non-nil when the most recent `--folder-files' listing exceeded the limit.")

(defun rsr/agent-search--walk-files (folder limit)
  "List up to LIMIT files below FOLDER, without descending symlinked dirs."
  (let* ((dirs (list folder)) (tail dirs) (count 0) files)
    (while (and dirs (< count limit))
      (let ((dir (pop dirs)))
        (unless dirs (setq tail nil))
        (cl-loop for path in (condition-case nil
                                 (directory-files dir t directory-files-no-dot-files-regexp)
                               (file-error nil))
               while (< count limit)
               unless (member (file-name-nondirectory path)
                              '(".git" ".hg" ".svn" "node_modules" ".venv" "__pycache__" ".cache"))
               do (cond ((file-directory-p path)
                         (unless (file-symlink-p path)
                           (let ((cell (list path)))
                             (if tail (setcdr tail cell) (setq dirs cell))
                             (setq tail cell))))
                        ((file-regular-p path)
                         (push (file-relative-name path folder) files)
                         (cl-incf count))))))
    (nreverse files)))

(defun rsr/agent-search--folder-files (folder)
  "List files relative to FOLDER, honoring Git ignores inside a checkout."
  (let* ((default-directory folder)
         (limit rsr/agent-search--file-limit)
         (probe (1+ limit))
         files)
    (when (locate-dominating-file folder ".git")
      (setq files
            (condition-case nil
                (with-temp-buffer
                  (let ((coding-system-for-read
                         (coding-system-change-eol-conversion
                          (or file-name-coding-system default-file-name-coding-system 'utf-8) 'unix)))
                    (when (eq 0 (process-file "git" nil '(t nil) nil
                                              "ls-files" "-z" "-co" "--exclude-standard" "--"))
                      (goto-char (point-min))
                      (let ((seen (make-hash-table :test 'equal)) (start (point)) result)
                        (while (and (< (hash-table-count seen) probe)
                                    (search-forward "\0" nil t))
                          (let ((name (buffer-substring-no-properties start (1- (point)))))
                            (setq start (point))
                            (when (and (not (gethash name seen))
                                       (file-regular-p (expand-file-name (concat "./" name) folder)))
                              (puthash name t seen)
                              (push name result))))
                        (nreverse result)))))
              (file-error nil))))
    (unless files (setq files (rsr/agent-search--walk-files folder probe)))
    (setq rsr/agent-search--files-truncated (> (length files) limit))
    (if rsr/agent-search--files-truncated
        (seq-take files limit)
      files)))

(defun rsr/agent-search--folder-path (row)
  "Return ROW's eligible local path for file search, if any."
  (when-let ((target (plist-get row :target))
             ((and (stringp target) (memq (plist-get row :kind) '(codebase worktree plan file))))
             (path (car (rsr/agent-attachments--file-parts target)))
             ((not (file-remote-p path))))
    path))

(defun rsr/agent-search--folder-directory (path)
  "Return PATH normalized as a directory if it is one."
  (when (and path (file-directory-p path))
    (file-name-as-directory (expand-file-name path))))

(defun rsr/agent-search--attachment-display (candidate row)
  "Affix CANDIDATE and cache the useful actions on ROW in the same pass."
  (let* ((missing (rsr/agent-attachments--missing-p row))
         (folder (and (not missing)
                      (rsr/agent-search--folder-directory (rsr/agent-search--folder-path row)))))
    (list (cdr (rsr/agent-attachments--affix candidate row missing))
          :open (not missing)
          ;; One entry is enough to rule out an empty directory; never walk
          ;; here. Uncertain folders can open a picker with no files to visit.
          :find-file (and folder (condition-case nil
                                     (and (directory-files folder nil directory-files-no-dot-files-regexp t 1) t)
                                   (file-error t))))))

(defun rsr/agent-search--find-file ()
  "Find a file inside the selected folder attachment."
  (interactive)
  (let* ((row (rsr/agent-search--selected))
         (path (rsr/agent-search--folder-path row))
         (folder (rsr/agent-search--folder-directory path))
         (rsr/agent-search--files-truncated nil)
         (files (and folder (rsr/agent-search--folder-files folder))))
    (unless row (user-error "Narrow to one row first"))
    (unless folder
      (if (and path (rsr/agent-attachments--missing-p row))
          (if (or (memq (plist-get row :kind) '(codebase worktree))
                  (string-suffix-p "/" path))
              (user-error "Folder is missing: %s" path)
            (user-error "Missing: %s" path))
        (user-error "This row is not a folder")))
    ;; Unwind the search reader and its preview before switching prompts.
    (throw 'rsr/agent-search--find-file
           (list :find-directory folder :files files :row row
                 :truncated rsr/agent-search--files-truncated
                 :line (minibuffer-contents-no-properties)
                 :point (- (point) (minibuffer-prompt-end))))))

(defun rsr/agent-search--file-path (folder candidate)
  ;; A literal name starting with `~' is still relative to the attachment.
  (expand-file-name (concat "./" (substring-no-properties candidate)) folder))

(defun rsr/agent-search--embark-file (folder _category candidate)
  (cons 'file (rsr/agent-search--file-path folder candidate)))

(defun rsr/agent-search--file-del ()
  (interactive)
  (if (string-empty-p (minibuffer-contents-no-properties))
      (abort-recursive-edit)
    (call-interactively #'backward-delete-char-untabify)))

(defvar-keymap rsr/agent-search--file-map
  "DEL" #'rsr/agent-search--file-del "<backspace>" #'rsr/agent-search--file-del
  "C-c ?" #'rsr/agent-search--toggle-hints)

(defun rsr/agent-search--init-hints ()
  "Initialize buffer-local hint visibility for this prompt."
  (setq-local rsr/agent-search--kind-key-active nil
              rsr/agent-search--hints-p
              (if (eq rsr/agent-search--hints-session :unset)
                  rsr/agent-search-key-hints
                rsr/agent-search--hints-session)))

(defun rsr/agent-search--toggle-hints ()
  "Toggle key hints for the current search session."
  (interactive)
  (setq-local rsr/agent-search--hints-p (not rsr/agent-search--hints-p))
  (unless (eq rsr/agent-search--hints-session :unset)
    (setq rsr/agent-search--hints-session rsr/agent-search--hints-p)))

(defun rsr/agent-search--file-setup (folder &optional empty)
  (setq-local rsr/agent-search--file-active t rsr/agent-search--file-empty-p empty
              completion-ignore-case t)
  (rsr/agent-search--init-hints)
  (rsr/agent-search--styles 'agent-attachment-file)
  (use-local-map (make-composed-keymap rsr/agent-search--file-map (current-local-map)))
  (when (require 'embark nil t)
    (setq-local embark-transformer-alist
                (cons (cons 'agent-attachment-file (apply-partially #'rsr/agent-search--embark-file folder))
                      embark-transformer-alist))
    (setq-local embark-default-action-overrides
                (cons '(file . find-file) embark-default-action-overrides))))

(defun rsr/agent-search--read-file (folder files &optional truncated)
  "Choose a file in FOLDER from relative FILES, returning its absolute path.
When TRUNCATED (or `rsr/agent-search--files-truncated') is non-nil, mark the
prompt as showing only the first `rsr/agent-search--file-limit' entries."
  (let* ((name (file-name-nondirectory (directory-file-name folder)))
         (label (if (string-empty-p name) folder name))
         (prompt (cond ((not files) (format "%s › no files: " label))
                       ((or truncated rsr/agent-search--files-truncated)
                        (format "%s › find file (first %d): " label rsr/agent-search--file-limit))
                       (t (format "%s › find file: " label))))
         (candidate
          (minibuffer-with-setup-hook (:append (lambda () (rsr/agent-search--file-setup folder (not files))))
            (rsr/agent-sessions--pick
             prompt files 'agent-attachment-file
             :preview (cons 'auto (lambda (candidate)
                                    (let ((path (rsr/agent-search--file-path folder candidate)))
                                      (when (and (not (file-remote-p path)) (file-regular-p path))
                                        (rsr/agent-attachments--preview-path path)))))))))
    (when candidate (rsr/agent-search--file-path folder candidate))))

(defun rsr/agent-search--visit-file (file)
  "Visit FILE without stamping the folder attachment."
  (if (file-regular-p file)
      (progn
        (rsr/agent-workspace--before-jump)
        (require 'agent-workflow)
        (rsr/agent-workflow--select-main-window)
        (find-file file))
    (message "Not a regular file: %s" file)))

(defun rsr/agent-search--kind-key ()
  "Show the filter key legend and toggle the next filter key pressed."
  (interactive)
  (let* ((path (rsr/agent-search--path (rsr/agent-search--input)))
         (map (make-sparse-keymap)))
    (pcase-dolist (`(,filter . ,key) rsr/agent-search--filter-keys)
      (when (rsr/agent-search--filter-available-p filter path)
        (let ((f filter))
          (keymap-set map key (lambda () (interactive) (rsr/agent-search--toggle f))))))
    (keymap-set map "C-g" (lambda () (interactive) nil))
    (setq-local rsr/agent-search--kind-key-active t)
    (when (bound-and-true-p vertico--input)
      (pcase-let* ((`(,width . ,budget) (rsr/agent-search--popup-size))
                   (filters (rsr/agent-search--filters (rsr/agent-search--input)))
                   (lines (rsr/agent-search--kind-key-lines filters path width)))
        (when (or (not lines) (and budget (< budget (length lines))))
          (message "%s" (string-join (rsr/agent-search--kind-key-lines filters path 200) " ")))))
    (let ((buf (current-buffer)))
      (set-transient-map map nil
                         (lambda ()
                           (when (buffer-live-p buf)
                             (with-current-buffer buf
                               (setq-local rsr/agent-search--kind-key-active nil))))))))

(defvar-keymap rsr/agent-search--map
  "DEL" #'rsr/agent-search--del "<backspace>" #'rsr/agent-search--del
  "M-DEL" #'rsr/agent-search--m-del "M-<backspace>" #'rsr/agent-search--m-del
  "TAB" #'rsr/agent-search--tab "<tab>" #'rsr/agent-search--tab
  "/" #'rsr/agent-search--slash "RET" #'rsr/agent-search--ret
  "C-c ^" #'rsr/agent-search--up "C-c +" #'rsr/agent-search--attach
  "C-c ." (lambda () (interactive) (rsr/agent-search--toggle 'here))
  "C-c DEL" (lambda () (interactive) (rsr/agent-search--toggle nil))
  "C-c f" #'rsr/agent-search--find-file
  "C-c D" #'rsr/agent-search--clear-history
  "C-c k" #'rsr/agent-search--kind-key
  "C-c ?" #'rsr/agent-search--toggle-hints)
;; Clear any old `C-c k' prefix submap when reloading over an earlier version.
(keymap-set rsr/agent-search--map "C-c k" #'rsr/agent-search--kind-key)
(keymap-set rsr/agent-search--map "C-c ?" #'rsr/agent-search--toggle-hints)
(keymap-set rsr/agent-search--map "C-c D" #'rsr/agent-search--clear-history)

;;;; Reader and actions

(defun rsr/agent-search--embark (category candidate)
  ;; The single target includes the base; the bulk collector omits it.
  (let* ((pos (text-property-not-all 0 (length candidate) 'rsr/agent-attachment-row nil candidate))
         (row (or (and pos (get-text-property pos 'rsr/agent-attachment-row candidate))
                  (when rsr/agent-search--active
                    (let ((v (rsr/agent-search--lookup candidate nil (minibuffer-contents-no-properties))))
                      (and (consp v) (plist-get v :target) v))))))
    (if row (cons (if (plist-get row :ended) 'agent-attachment-history category)
                  (propertize candidate 'rsr/agent-attachment-row row))
      (cons 'agent-search-navigation candidate))))

(defun rsr/agent-search--embark-collector (collectors)
  "Keep only live or only historical attachments in the current batch."
  (let* ((embark-candidate-collectors collectors)
         (result (run-hook-with-args-until-success 'embark-candidate-collectors))
         (type (if (and rsr/agent-search--active
                        (memq 'ended (rsr/agent-search--filters (rsr/agent-search--input))))
                   'agent-attachment-history 'agent-attachment)))
    (if (not (eq (car result) 'agent-attachment)) result
      (cons (car result)
            (seq-filter (lambda (item)
                          (let ((s (if (consp item) (car item) item)))
                            (and (stringp s) (eq type (car (rsr/agent-search--embark (car result) s))))))
                        (cdr result))))))

(defun rsr/agent-search--prepare-scope (input)
  "Collect the scope and any working-view rows needed for INPUT."
  (let ((scope (rsr/agent-search--prepare-ended input)))
    (when (and scope (or (memq 'view (rsr/agent-search--filters input))
                        (string-prefix-p "@" (rsr/agent-search--field input))))
      (rsr/agent-search--prepare-view))
    scope))

(defun rsr/agent-search--paint (&rest _)
  (let ((base (minibuffer-prompt-end)) (input (rsr/agent-search--input)))
    ;; Scope transitions (including pasted breadcrumbs), not matchers or
    ;; previews, are the only time we need to visit the store.
    (rsr/agent-search--prepare-scope input)
    (remove-overlays base (point-max) 'rsr/agent-search-face t)
    (pcase-dolist (`(,kind ,start ,end) (rsr/agent-search--pieces input))
      (let ((ov (make-overlay (+ base start) (+ base end))))
        (overlay-put ov 'rsr/agent-search-face t)
        (overlay-put ov 'face (if (eq kind 'level) 'rsr/agent-search-level 'rsr/agent-search-chip))))))

(defvar-local rsr/agent-search--count-overlay nil)
(defun rsr/agent-search--count ()
  (let* ((i (rsr/agent-search--input)) (scope (rsr/agent-search--scope (rsr/agent-search--path i)))
         (total (cond ((string-prefix-p "@" (rsr/agent-search--field i))
                       (length (rsr/agent-search--chips i)))
                      ((not scope) 0)
                      ((memq 'ended (rsr/agent-search--filters i))
                       (length (plist-get (rsr/agent-search--scope-ended scope) :candidates)))
                      ((memq 'view (rsr/agent-search--filters i))
                       (length (rsr/agent-search--view-rows scope nil)))
                      ((or (rsr/agent-search--workspace-mode-p i) (rsr/agent-search--project-mode-p i))
                       (let* ((workspaces (rsr/agent-search--workspace-mode-p i))
                              (filters (rsr/agent-search--filters i))
                              (extra (rsr/agent-search--attachment-kinds filters)))
                         (+ (if workspaces
                                (length (rsr/agent-search--scope-workspaces (rsr/agent-search--workspace-scope scope)))
                              0)
                            (length (rsr/agent-search--project-rows i scope))
                            (if (rsr/agent-search--create-candidate i (rsr/agent-search--field i)) 1 0)
                            (if extra
                                (cl-count-if (lambda (s) (not (plist-get (rsr/agent-search--value s) :level)))
                                             (rsr/agent-search--scope-candidates scope))
                              0))))
                      (t (length (rsr/agent-search--scope-candidates scope)))))
         (matches (if (bound-and-true-p vertico--input) (progn (vertico--update) vertico--total)
                    (length (rsr/agent-search--completions (minibuffer-contents-no-properties)
                                                           #'rsr/agent-search--table)))))
    (overlay-put rsr/agent-search--count-overlay 'before-string (format "%d/%d " matches total))))

(defun rsr/agent-search--styles (&optional category)
  (when rsr/agent-attachments-fuzzy
    (if (memq 'orderless (completion--styles `(metadata (category . ,(or category 'agent-attachment)))))
        (progn (require 'orderless)
               (unless (memq 'orderless-flex orderless-matching-styles)
                 (setq-local orderless-matching-styles (append orderless-matching-styles '(orderless-flex)))))
      (unless (memq 'flex completion-styles)
        (setq-local completion-styles (append completion-styles '(flex)))))))

(defun rsr/agent-search--sort (candidates)
  "Sort CANDIDATES via metadata, keeping `Create workspace' first or last."
  (let* ((dsf (and (bound-and-true-p vertico--metadata)
                   (completion-metadata-get vertico--metadata 'display-sort-function)))
         (sorted (if dsf (funcall dsf candidates) candidates))
         ;; The flex style orders by score over the whole path; names come first.
         (sorted (rsr/agent-search--project-rank
                  sorted (rsr/agent-search--field (rsr/agent-search--input))))
         (create (cl-find-if (lambda (s) (plist-get (rsr/agent-search--value s) :create-workspace))
                             sorted)))
    (if (not create)
        sorted
      (let* ((rest (remq create sorted))
             (query (rsr/agent-search--field (rsr/agent-search--input))))
        (if (rsr/agent-search--workspace-name-match-p query rest)
            (append rest (list create))
          (cons create rest))))))

(defconst rsr/agent-search--kind-key-order
  '(plan codebase worktree agent terminal agenda note issue pr file other inbox unread here
    workspace project ended view)
  "Display order of the `C-c k' legend.")

(defun rsr/agent-search--hint-item (key desc)
  "Format one KEY + DESC hint segment."
  (concat (propertize key 'face 'rsr/agent-search-hint-key)
          (propertize (concat " " desc) 'face 'shadow)))

(defun rsr/agent-search--hint-alt (key1 key2 desc)
  "Format a `KEY1 or KEY2 DESC' hint segment."
  (concat (propertize key1 'face 'rsr/agent-search-hint-key)
          (propertize " or " 'face 'shadow)
          (propertize key2 'face 'rsr/agent-search-hint-key)
          (propertize (concat " " desc) 'face 'shadow)))

(defun rsr/agent-search--truncate-hint (line width)
  "Truncate hint LINE to WIDTH columns with a dim ellipsis."
  (if (<= (string-width line) width)
      line
    (truncate-string-to-width line (max 1 width) 0 nil (propertize "…" 'face 'shadow))))

(defun rsr/agent-search--popup-size ()
  "Return (WIDTH . ROWS) for hints, excluding the prompt from ROWS.
ROWS is nil in the normal resizing minibuffer."
  (cond
   ((and (fboundp 'vertico-posframe-mode-workable-p)
         (vertico-posframe-mode-workable-p))
    (let* ((buf (current-buffer))
           (size-fn vertico-posframe-size-function)
           ;; Resolve the same sizing function in the same window as --show,
           ;; including when there is no child frame on the first exhibit.
           (win (vertico-posframe-last-window))
           (frame (window-frame win))
           (size (with-selected-window win (funcall size-fn buf)))
           (child (cl-find-if (lambda (w) (eq (frame-parent (window-frame w)) frame))
                              (get-buffer-window-list buf nil t)))
           (width (max (or (plist-get size :min-width) 1)
                       (or (plist-get size :width) (and child (window-body-width child)) 1)))
           (height (and (plist-get size :height)
                        (max (plist-get size :height) (or (plist-get size :min-height) 1)))))
      (cons (max 1 (1- (min width (or (plist-get size :max-width) (frame-width frame))
                           (frame-width frame))))
            (max 0 (min vertico-count
                        (1- (min (or height (frame-height frame))
                                 (or (plist-get size :max-height) (frame-height frame))
                                 (frame-height frame))))))))
   ((when-let ((win (and (bound-and-true-p vertico--candidates-ov)
                         (overlay-get vertico--candidates-ov 'window))))
      (when (window-live-p win)
        (cons (max 1 (1- (window-body-width win)))
              (max 0 (min vertico-count (1- (window-body-height win))))))))
   (t (cons (max 1 (1- (or (and (fboundp 'vertico--window-width) (vertico--window-width))
                           (window-body-width (minibuffer-window))))) nil))))

(defun rsr/agent-search--pack-legend (entries width sep &optional prefix)
  "Pack ENTRIES with SEP and optional PREFIX into at most two WIDTH lines."
  (let ((line (or prefix "")) rows)
    (dolist (entry entries)
      (let ((joined (concat line (unless (or (string-empty-p line) (eq line prefix)) sep) entry)))
        (if (<= (string-width joined) width)
            (setq line joined)
          (push line rows)
          (setq line entry))))
    (when (and (not (cdr rows)) (<= (string-width line) width)
               (or (not rows) (<= (string-width (car rows)) width)))
      (nreverse (cons line rows)))))

(defun rsr/agent-search--kind-key-lines (filters path width)
  "Fit each `C-c k' key at PATH in WIDTH columns, marking active FILTERS."
  (let ((entries (seq-filter (lambda (f) (rsr/agent-search--filter-available-p f path))
                             rsr/agent-search--kind-key-order)))
    (cl-labels ((format-keys (labels marks)
                  (append
                   (mapcar
                    (lambda (filter)
                      (let* ((label (symbol-name filter))
                             (key (cdr (assq filter rsr/agent-search--filter-keys)))
                             (active (memq filter filters))
                             (text (if labels (rsr/agent-search--hint-item key label) key)))
                        (if active
                            (propertize (concat text (when marks (if labels " ✓" "✓")))
                                        'face 'rsr/agent-search-hint-chip)
                          (if labels text (propertize key 'face 'rsr/agent-search-hint-key)))))
                    entries)
                   (list (if labels (rsr/agent-search--hint-item "C-g" "cancel") "C-g")))))
      (or (rsr/agent-search--pack-legend (format-keys t t) width "  "
                                        (propertize "toggle: " 'face 'shadow))
          (rsr/agent-search--pack-legend (format-keys nil t) width " ")
          ;; In very narrow windows use adjacent letters and face-only marks.
          (rsr/agent-search--pack-legend (format-keys nil nil) width "")))))

(defun rsr/agent-search--common-hint-parts (input scope)
  "Return the filter/navigation/attach/hide tail for INPUT and SCOPE."
  (let ((path (rsr/agent-search--path input))
        (filters (rsr/agent-search--filters input))
        (field (rsr/agent-search--field input))
        parts)
    ;; A typed `@ended' parses anywhere, so say why nothing shows elsewhere.
    (when (and (memq 'ended filters)
               (not (rsr/agent-search--filter-available-p 'ended path)))
      (push (rsr/agent-search--hint-item "@ended" "searches a workspace breadcrumb") parts))
    (when (and scope (string-empty-p field))
      (push (rsr/agent-search--hint-item "@" "filter") parts))
    (when scope
      (push (rsr/agent-search--hint-item "C-c k" "kind") parts))
    (when path
      (push (if (and (null filters) (string-empty-p field))
                (rsr/agent-search--hint-item "DEL" "up")
              (rsr/agent-search--hint-item "C-c ^" "up"))
            parts))
    (when filters
      (push (if (and (string-empty-p field) (null (cdr filters)))
                (rsr/agent-search--hint-item "DEL" "clear filter")
              (rsr/agent-search--hint-item "C-c DEL" "clear filters"))
            parts))
    (when (and path scope)
      (push (rsr/agent-search--hint-item "C-c +" "attach") parts))
    (push (rsr/agent-search--hint-item "C-c ?" "hide") parts)
    (nreverse parts)))

(defun rsr/agent-search--entry-hint (input row)
  "Advertise slash only if it enters the same path as TAB on ROW."
  (if (equal (plist-get row :path) (plist-get (rsr/agent-search--slash-target input row) :path))
      (rsr/agent-search--hint-alt "TAB" "/" "go in")
    (rsr/agent-search--hint-item "TAB" "go in")))

(defun rsr/agent-search--workspace-neighbor-key ()
  "Return a motion key that will select a workspace or project next to Create."
  (when (and (bound-and-true-p vertico--input) (>= vertico--index 0))
    (cl-loop for (key cmd step) in '(("C-n" vertico-next 1) ("C-p" vertico-previous -1))
             for index = (+ vertico--index step)
             ;; If cycling includes the prompt, a move across either end
             ;; cannot reach a workspace from there.
             for destination = (cond ((<= 0 index (1- vertico--total)) index)
                                     ((and vertico-cycle (not vertico--allow-prompt))
                                      (mod index vertico--total)))
             when (and destination (eq cmd (key-binding (kbd key)))
                       (let ((value (rsr/agent-search--value (nth destination vertico--candidates))))
                         (or (plist-get value :workspace) (plist-get value :project))))
             return key)))

(defun rsr/agent-search--embark-key-p ()
  (eq (key-binding (kbd "C-.")) 'embark-act))

(defun rsr/agent-search--pending-filter-hints (input row)
  "Describe what typing, TAB and deletion do to an unfinished filter."
  (let ((at-end (= (point) (point-max)))
        (bare (equal (rsr/agent-search--field input) "@"))
        ;; Search's TAB uses the first candidate when the prompt is selected.
        (chip (plist-get (or row (and (bound-and-true-p vertico--input)
                                     (car vertico--candidates)
                                     (rsr/agent-search--value (car vertico--candidates)))) :chip)))
    (delq nil (list (when (and bare at-end) (rsr/agent-search--hint-item "letter" "narrow"))
                    (when chip (rsr/agent-search--hint-item "TAB" "set filter"))
                    (when at-end (rsr/agent-search--hint-item "DEL" (if bare "cancel" "delete char")))
                    (when (rsr/agent-search--filters input) (rsr/agent-search--hint-item "C-c DEL" "clear chips"))
                    (rsr/agent-search--hint-item "@p @f" "kinds = any")))))

(defun rsr/agent-search--hint-parts ()
  "Return the list of formatted hint segments for the active prompt."
  (if rsr/agent-search--file-active
      (let ((has-sel (and (not rsr/agent-search--file-empty-p)
                          (or (not (bound-and-true-p vertico--input))
                              (and (>= vertico--index 0) (> vertico--total 0)))))
            parts)
        (when has-sel
          (push (rsr/agent-search--hint-item "RET" "visit") parts)
          (when (rsr/agent-search--embark-key-p)
            (push (rsr/agent-search--hint-item "C-." "act on file") parts)))
        (push (rsr/agent-search--hint-item "DEL" "on empty: back to search") parts)
        (push (rsr/agent-search--hint-item "C-g" "back") parts)
        (push (rsr/agent-search--hint-item "C-c ?" "hide") parts)
        (nreverse parts))
    (let* ((input (rsr/agent-search--input))
           (path (rsr/agent-search--path input))
           (filters (rsr/agent-search--filters input))
           (field (rsr/agent-search--field input))
           (scope (rsr/agent-search--cached-scope path))
           (row (rsr/agent-search--current-value))
           (clear (when (rsr/agent-search--history-name input scope)
                    (rsr/agent-search--hint-item "C-c D" "clear history"))))
      (cond
       ((string-prefix-p "@" field)
        (rsr/agent-search--pending-filter-hints input row))
       ((plist-get row :create-workspace)
        (delq nil
              (list (rsr/agent-search--hint-item "RET" "create")
                    (when-let ((key (rsr/agent-search--workspace-neighbor-key)))
                      (rsr/agent-search--hint-item key (if (rsr/agent-search--project-mode-p input)
                                                          "pick a match" "pick an existing one")))
                    (rsr/agent-search--hint-item "C-c DEL" "all search")
                    (rsr/agent-search--hint-item "C-c ?" "hide"))))
       ((plist-get row :workspace)
        (delq nil
              (list (rsr/agent-search--hint-item "RET" "switch")
                    (rsr/agent-search--entry-hint input row)
                    (when (and rsr/agent-sessions-picker-preview (featurep 'consult))
                      (rsr/agent-search--hint-item "M-." "preview"))
                    (when (string-empty-p field)
                      (rsr/agent-search--hint-item "@" "filter"))
                    (rsr/agent-search--hint-item "C-c k" "kind")
                    (if (and (string-empty-p field) (equal filters '(workspace)))
                        (rsr/agent-search--hint-item "DEL" "all search")
                      (rsr/agent-search--hint-item "C-c DEL" "all search"))
                    (rsr/agent-search--hint-item "C-c ?" "hide"))))
       ((plist-get row :project) (rsr/agent-search--project-hints input scope))
       ((plist-get row :level)
        (append
         (delq nil
               (list (rsr/agent-search--entry-hint input row)
                     (pcase (car (plist-get row :level))
                       ('folder (rsr/agent-search--hint-item "RET" "go in"))
                       ('workspace (rsr/agent-search--hint-item "RET" "switch"))
                       ('session (when (plist-get row :jump)
                                   (rsr/agent-search--hint-item "RET" "open"))))))
         (rsr/agent-search--common-hint-parts input scope)))
       ((rsr/agent-search--view-item row)
        (append
         (delq nil
               (list (when (rsr/agent-search--view-live-p row)
                       (rsr/agent-search--hint-item "RET" "jump"))
                     (when (and (rsr/agent-search--view-live-p row)
                                rsr/agent-sessions-picker-preview (featurep 'consult))
                       (rsr/agent-search--hint-item "M-." "preview"))
                     (when (and (string-empty-p field) (rsr/agent-search--slash-target input row))
                       (rsr/agent-search--hint-alt "TAB" "/" "go in"))))
         (rsr/agent-search--common-hint-parts input scope)))
       ((plist-get row :target)
        (let ((caps (and rsr/agent-search--affixes (cdr (gethash row rsr/agent-search--affixes)))))
          (append
           (delq nil
                 (list (when (plist-get caps :open) (rsr/agent-search--hint-item "RET" "open"))
                       (when (plist-get caps :find-file) (rsr/agent-search--hint-item "C-c f" "find file"))
                       (when (rsr/agent-search--embark-key-p)
                         (rsr/agent-search--hint-item "C-." (if (plist-get row :ended) "act on history" "act")))
                       clear))
           (rsr/agent-search--common-hint-parts input scope))))
       (t (append (when clear (list clear)) (rsr/agent-search--common-hint-parts input scope)))))))

(defun rsr/agent-search--legend-p ()
  (and rsr/agent-search--active rsr/agent-search--kind-key-active))

(defun rsr/agent-search--hints-visible-p ()
  (or (rsr/agent-search--legend-p)
      (and rsr/agent-search--hints-p
           (or rsr/agent-search--active rsr/agent-search--file-active))))

(defun rsr/agent-search--legend-lines (width)
  (let ((i (rsr/agent-search--input)))
    (rsr/agent-search--kind-key-lines (rsr/agent-search--filters i)
                                     (rsr/agent-search--path i) width)))

(defun rsr/agent-search--hint-display-lines (&optional width)
  "Return the hint lines for the active prompt, fitted to WIDTH."
  (when (rsr/agent-search--hints-visible-p)
    (let ((width (or width (car (rsr/agent-search--popup-size)))))
      (if (rsr/agent-search--legend-p)
          (rsr/agent-search--legend-lines width)
        (list (rsr/agent-search--truncate-hint
               (mapconcat #'identity (rsr/agent-search--hint-parts) "  ") width))))))

(defun rsr/agent-search--arrange-with-hints (arrange)
  "Reserve hint rows (including their separator) in fixed displays."
  (let ((size (and (rsr/agent-search--hints-visible-p) (rsr/agent-search--popup-size))))
    (if-let ((budget (cdr size)))
        ;; Vertico computes the candidate page and updates its scroll position
        ;; here.  Its actual count, selection and other prompts are unchanged.
        (let* ((legend (and (rsr/agent-search--legend-p)
                            (rsr/agent-search--legend-lines (car size))))
               (vertico-count (max 0 (- budget 1 (max 1 (length legend))))))
          (funcall arrange))
      (funcall arrange))))

(defun rsr/agent-search--display-hints (args)
  "Append key hint lines to Vertico's `vertico--candidates-ov' display list."
  (if (rsr/agent-search--hints-visible-p)
      (pcase-let* ((`(,width . ,budget) (rsr/agent-search--popup-size))
                   (lines (car args))
                   (hints (rsr/agent-search--hint-display-lines width))
                   ;; Extremely small fixed displays use the message from C-c k.
                   (hints (if (and (rsr/agent-search--legend-p)
                                   (or (not hints) (and budget (< budget (length hints)))))
                              (and (not (eq budget 0))
                                   (list (rsr/agent-search--truncate-hint "See *Messages*" width)))
                            (unless (eq budget 0) hints))))
        (list (append lines
                      (when (and hints (or (not budget) (> (- budget (length lines)) (length hints))))
                        '("\n"))
                      (mapcar (lambda (s) (concat s "\n")) hints))))
    args))

(defun agent-search-unload-function ()
  "Detach search's Vertico advice before unloading."
  (advice-remove 'vertico--arrange-candidates #'rsr/agent-search--arrange-with-hints)
  (advice-remove 'vertico--display-candidates #'rsr/agent-search--display-hints)
  nil)

(defun rsr/agent-search--setup ()
  (setq-local rsr/agent-search--active t completion-ignore-case t vertico-count-format nil
              vertico-sort-override-function #'rsr/agent-search--sort)
  (rsr/agent-search--init-hints)
  (rsr/agent-search--styles)
  (use-local-map (make-composed-keymap rsr/agent-search--map (current-local-map)))
  (when (require 'embark nil t)
    (setq-local embark-transformer-alist
                (cons '(agent-attachment . rsr/agent-search--embark) embark-transformer-alist)
                embark-candidate-collectors
                (list (apply-partially #'rsr/agent-search--embark-collector embark-candidate-collectors))))
  (add-hook 'after-change-functions #'rsr/agent-search--paint nil t)
  (rsr/agent-search--paint)
  (setq-local rsr/agent-search--count-overlay (make-overlay (point-min) (point-min)))
  (add-hook 'post-command-hook #'rsr/agent-search--count 95 t)
  (add-hook 'minibuffer-exit-hook
            (lambda () (delete-overlay rsr/agent-search--count-overlay)
              (remove-overlays (point-min) (point-max) 'rsr/agent-search-face t)) nil t))

(defun rsr/agent-search--preview-state ()
  (let* ((screens (make-hash-table :test #'eql))
         (state (rsr/agent-sessions--preview-state
                 (lambda (target)
                   (cond ((rsr/agent-search--view-item target)
                          (rsr/agent-sessions--picker-item-preview (rsr/agent-search--view-item target)))
                         ((plist-get target :workspace)
                          (rsr/agent-workspace--preview (plist-get target :workspace) screens))
                         (t (rsr/agent-attachments--preview target)))))))
    (lambda (action value)
      ;; `no-row' is non-nil to Consult (so it resets a previous preview).
      (funcall state action
               (and (listp value)
                    (or (and (or (plist-get value :workspace) (rsr/agent-search--view-live-p value)) value)
                        (plist-get value :jump)
                        (and (plist-get value :target) value)))))))

(defun rsr/agent-search--restore (resume)
  (goto-char (min (point-max) (+ (minibuffer-prompt-end) (plist-get resume :point))))
  (when (bound-and-true-p vertico--input)
    (vertico--update)
    (when-let ((index (seq-position vertico--candidates (plist-get resume :row)
                                    (lambda (candidate row) (eq (rsr/agent-search--value candidate) row)))))
      (vertico--goto index))))

(defun rsr/agent-search--read-prompt (line resume)
  (rsr/agent-search--prepare-scope (rsr/agent-search--parse line))
  (catch 'rsr/agent-search--find-file
    (minibuffer-with-setup-hook
        (:append (lambda () (rsr/agent-search--setup) (when resume (rsr/agent-search--restore resume))))
      (if (require 'consult nil t)
          (consult--read #'rsr/agent-search--table :prompt "Search: " :category 'agent-attachment
                         :initial line :lookup #'rsr/agent-search--lookup :require-match t :sort nil
                         :annotate #'rsr/agent-search--affix :group #'rsr/agent-search--group
                         :preview-key (and rsr/agent-sessions-picker-preview
                                           (list :keys (cons "M-." (ensure-list
                                                                    (bound-and-true-p consult-preview-key)))
                                                 :predicate (lambda (cand)
                                                              (cond ((and (consp cand) (or (plist-get cand :workspace)
                                                                                           (rsr/agent-search--view-item cand)))
                                                                     "M-.")
                                                                    ;; Clear a previous preview, but display nothing.
                                                                    ((and (consp cand) (plist-get cand :project)) 'any)
                                                                    (t (bound-and-true-p consult-preview-key))))))
                         :state (and rsr/agent-sessions-picker-preview (rsr/agent-search--preview-state)))
        (rsr/agent-search--lookup (completing-read "Search: " #'rsr/agent-search--table nil t line))))))

(defun rsr/agent-search--read (line)
  (let* ((rsr/agent-search--hints-session rsr/agent-search-key-hints)
         (value (rsr/agent-search--read-prompt line nil)))
    (while (and (consp value) (plist-get value :find-directory))
      (setq value (if-let ((file (condition-case err
                                     (let ((rsr/agent-search--files-truncated
                                            (plist-get value :truncated)))
                                       (rsr/agent-search--read-file
                                        (plist-get value :find-directory)
                                        (plist-get value :files)))
                                   (quit
                                    (when (bound-and-true-p embark--run-after-command-functions)
                                      (signal (car err) (cdr err)))
                                    nil))))
                      (list :file file)
                    (rsr/agent-search--read-prompt (plist-get value :line) value))))
    value))

(defun rsr/agent-search--snapshot (&optional start filters open-sole)
  "Build the initial search snapshot for START, FILTERS, and OPEN-SOLE."
  (rsr/agent-sessions--with-file-memo
    (let* ((rsr/agent-attachments--entries (rsr/agent-sessions--live-entries))
           (rsr/agent-search--entries-snapshot t)
           (rsr/agent-search--tree (rsr/agent-search--build-tree))
           (line-given (stringp start))
           (owner (if line-given nil (or start (rsr/agent-attachments--level))))
           (line (if line-given start (rsr/agent-search--line owner filters)))
           (scope (rsr/agent-search--prepare-scope (rsr/agent-search--parse line)))
           (sole (when (and open-sole filters (not (memq 'inbox filters)) scope)
                   (let ((matches (cl-loop for s in (rsr/agent-search--scope-candidates scope)
                                           for v = (rsr/agent-search--value s)
                                           when (and (plist-get v :target)
                                                     (not (eq (plist-get v :category) 'inbox))
                                                     (rsr/agent-search--matches v filters owner))
                                           collect v)))
                     (and matches (not (cdr matches)) (car matches))))))
      (list :entries rsr/agent-attachments--entries
            :tree rsr/agent-search--tree
            :line line
            :sole sole))))

;;;###autoload
(cl-defun rsr/agent-search (&optional start filters &key open-sole)
  "Search attachments at START (an owner or line string), with FILTERS.
Interactively, start at the level at point.  With OPEN-SOLE non-nil, a sole
attachment matching FILTERS at START and below opens directly; inbox items do
not count.  TAB enters a child level or settles a filter; RET opens.
C-c f finds a file in the selected folder attachment."
  (interactive)
  (let* ((snap (rsr/agent-search--snapshot start filters open-sole))
         (rsr/agent-attachments--entries (plist-get snap :entries))
         (rsr/agent-search--entries-snapshot t)
         (rsr/agent-search--tree (plist-get snap :tree))
         (rsr/agent-search--affixes (make-hash-table :test #'equal))
         (rsr/agent-search--attach nil)
         (rsr/agent-sessions--previewing rsr/agent-sessions--previewing)
         (line (plist-get snap :line))
         (sole (plist-get snap :sole)))
    (if sole
        (rsr/agent-attachments-visit sole)
      (let* ((v (catch 'rsr/agent-search--clear-history (rsr/agent-search--read line)))
             (chosen (and (consp v) (plist-get v :level))))
        (cond (rsr/agent-search--attach (rsr/agent-attachments-attach-here rsr/agent-search--attach))
              ((not (consp v)) nil)
              ((plist-get v :clear-history) (rsr/agent-attachments-history-clear (plist-get v :clear-history)))
              ((plist-get v :file) (rsr/agent-search--visit-file (plist-get v :file)))
              ((rsr/agent-search--view-item v) (rsr/agent-search--view-jump (rsr/agent-search--view-item v)))
              ((plist-get v :workspace)
               (rsr/agent-workspace--switch-to (plist-get (plist-get v :workspace) :id)))
              ((plist-get v :create-workspace)
               (rsr/agent-workspace-switch (plist-get v :create-workspace)))
              ((plist-get v :project) (rsr/agent-workspace-from-repo (plist-get v :project)))
              ((eq (car chosen) 'workspace)
               (rsr/agent-workspace--switch-to (rsr/agent-attachments--owner-id chosen)))
              ((eq (car chosen) 'session)
               (rsr/agent-attachments-visit (or (plist-get v :jump) (user-error "No terminal to open"))))
              ((plist-get v :target) (rsr/agent-attachments-visit v)))))))

(provide 'agent-search)

(with-eval-after-load 'vertico
  (when (featurep 'agent-search)
    (advice-add 'vertico--arrange-candidates :around #'rsr/agent-search--arrange-with-hints)
    (advice-add 'vertico--display-candidates :filter-args #'rsr/agent-search--display-hints)))

;;; agent-search.el ends here
