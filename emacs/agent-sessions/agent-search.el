;;; agent-search.el --- Search workspace attachments in one minibuffer -*- lexical-binding: t; -*-

(require 'agent-sessions)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)

(defcustom rsr/agent-attachments-fuzzy t
  "Add flex matching to the user's styles inside workspace search."
  :type 'boolean :group 'rsr/agent-sessions)

(defface rsr/agent-search-level '((t :inherit font-lock-function-name-face))
  "A settled workspace, folder, agent or shell in the search line.")
(defface rsr/agent-search-chip '((t :inherit warning))
  "A settled filter in the search line.")

(defconst rsr/agent-search--filters
  (append (mapcar (lambda (k) (cons (plist-get k :kind) (plist-get k :key)))
                  rsr/agent-attachments-kinds)
          '((inbox . "b") (unread . "u") (here . "."))))

(defun rsr/agent-search--filter (word)
  "Resolve WORD without its @, giving one-letter keys precedence."
  (car (if (= (length word) 1) (rassoc word rsr/agent-search--filters)
         (assq (intern-soft word) rsr/agent-search--filters))))

(cl-defstruct (rsr/agent-search--input (:conc-name rsr/agent-search--))
  path filters field base pieces)

(defun rsr/agent-search--parse (line)
  "Split LINE into a path, canonical filters and the remaining field.
PIECES are (TYPE START END), offsets used by the structural editor."
  (save-match-data
    (let ((pos 0) path filters pieces filter)
      (while (and (string-match "\\([^›\n]+?\\) › " line pos)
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
  (types (make-hash-table :test #'equal)) (scopes (make-hash-table :test #'equal)))
(defvar rsr/agent-search--tree nil)

(defun rsr/agent-search--build-tree ()
  "Snapshot live levels, disambiguating like-named siblings once."
  (let* ((tree (make-rsr/agent-search--tree)) (kids (rsr/agent-search--tree-children tree))
         (below (rsr/agent-search--tree-below tree))
         (roots (mapcar (lambda (w) (rsr/agent-attachments--owner 'workspace (plist-get w :id)))
                        (rsr/agent-workspace--live))))
    (puthash nil roots kids)
    (dolist (root roots)
      (let ((owners (rsr/agent-attachments--below root)))
        (puthash root owners below)
        (dolist (o (cdr owners)) (push o (gethash (rsr/agent-attachments--up o) kids)))))
    (cl-labels ((walk (parent prefix)
                  (let* ((children (gethash parent kids))
                         (choices
                          (cl-loop for child in children
                                   for (type . title) = (rsr/agent-attachments--owner-label child)
                                   ;; Reserve the grammar's separator and root name.
                                   for name = (replace-regexp-in-string "[›\n]" " " title)
                                   do (puthash child type (rsr/agent-search--tree-types tree))
                                   collect (cons (if (and (null parent) (equal name "all"))
                                                     "all (workspace)" name) child))))
                    (dolist (pair (cdr (rsr/agent-sessions--picker-index choices #'identity)))
                      (let ((path (append prefix (list (car pair)))) (o (cdr pair)))
                        (puthash path o (rsr/agent-search--tree-owners tree))
                        (puthash o path (rsr/agent-search--tree-paths tree))
                        (unless (gethash o below) (puthash o (cons o (gethash o kids)) below))
                        (walk o path))))))
      (walk nil nil))
    tree))

(defun rsr/agent-search--line (owner &optional filters)
  "Build the starting search line for OWNER and FILTERS (kind/flag symbols)."
  (let ((tree (or rsr/agent-search--tree (rsr/agent-search--build-tree))))
    (rsr/agent-search--format
     (and owner (or (gethash owner (rsr/agent-search--tree-paths tree))
                    (user-error "Not a live search level: %S" owner))) filters "")))

(cl-defstruct (rsr/agent-search--scope (:conc-name rsr/agent-search--scope-))
  owner candidates index)

(defun rsr/agent-search--build-scope (owner)
  "Collect and index one level. At all, deduplicate derived rows per workspace."
  (let* ((tree rsr/agent-search--tree) (paths (rsr/agent-search--tree-paths tree))
         (children (gethash owner (rsr/agent-search--tree-children tree)))
         (rows (cl-loop for root in (if owner (list owner) children)
                        append (rsr/agent-attachments--collect
                                (gethash root (rsr/agent-search--tree-below tree)))))
         (counts (make-hash-table :test #'equal)) choices)
    (dolist (row rows)
      (let ((path (gethash (rsr/agent-attachments--row-owner row) paths)))
        (while path (cl-incf (gethash path counts 0)) (setq path (butlast path)))))
    (dolist (child children)
      (let* ((path (gethash child paths)) (name (car (last path)))
             (type (gethash child (rsr/agent-search--tree-types tree)))
             (entry (and (eq (car child) 'session) (rsr/agent-attachments--session-entry (cdr child))))
             (jump (and entry (rsr/agent-attachments--session-thing
                               (plist-get entry :session) (plist-get entry :title))))
             (value (list :level child :path path :jump jump :type type :count (gethash path counts 0))))
        (push (cons name value) choices)))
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
    (pcase-let ((`(,index . ,entries) (rsr/agent-sessions--picker-index (nreverse choices) #'identity)))
      (dolist (entry entries)
        (let ((s (car entry)) (v (cdr entry)))
          (put-text-property 0 (length s) 'rsr/agent-search-value v s)
          (when (plist-get v :target) (put-text-property 0 (length s) 'rsr/agent-attachment-row v s))))
      (make-rsr/agent-search--scope :owner owner :index index :candidates (mapcar #'car entries)))))

(defun rsr/agent-search--scope (path)
  "The cached scope for PATH, or nil for an invalid edited breadcrumb."
  (let* ((tree rsr/agent-search--tree) (cache (rsr/agent-search--tree-scopes tree))
         (owner (gethash path (rsr/agent-search--tree-owners tree))))
    (when (or owner (not path))
      (or (gethash owner cache) (puthash owner (rsr/agent-search--build-scope owner) cache)))))

(defun rsr/agent-search--matches (row filters owner)
  (let ((kinds (seq-remove (lambda (f) (memq f '(here unread inbox))) filters)))
    (and (or (null kinds) (memq (plist-get row :kind) kinds))
         (or (not (memq 'here filters)) (equal owner (rsr/agent-attachments--row-owner row)))
         (or (not (memq 'inbox filters)) (rsr/agent-attachments--inbox-p row))
         (or (not (memq 'unread filters)) (rsr/agent-attachments--unread-p row)))))

(defconst rsr/agent-search--chips
  (mapcar (pcase-lambda (`(,filter . ,key))
            (propertize (concat "@" (symbol-name filter) (propertize (concat " @" key) 'invisible t))
                        'rsr/agent-search-value (list :chip filter))) rsr/agent-search--filters))

(defun rsr/agent-search--value (s) (and (not (string-empty-p s)) (get-text-property 0 'rsr/agent-search-value s)))

(defun rsr/agent-search--source (input field)
  (if (string-prefix-p "@" field)
      (if-let ((key (and (= (length field) 2) (rsr/agent-search--filter (substring field 1)))))
          (seq-filter (lambda (s) (eq key (plist-get (rsr/agent-search--value s) :chip))) rsr/agent-search--chips)
        rsr/agent-search--chips)
    (when-let ((scope (rsr/agent-search--scope (rsr/agent-search--path input))))
      (let ((filters (rsr/agent-search--filters input)))
        (if (not filters) (rsr/agent-search--scope-candidates scope)
          (seq-filter (lambda (s)
                        (let ((v (rsr/agent-search--value s)))
                          (or (plist-get v :level)
                              (rsr/agent-search--matches v filters (rsr/agent-search--scope-owner scope)))))
                      (rsr/agent-search--scope-candidates scope)))))))

(defvar-local rsr/agent-search--active nil)

(defun rsr/agent-search--table (string pred action)
  "Synchronous programmed completion for a settled prefix plus one field."
  (pcase action
    ('metadata '(metadata (category . agent-attachment) (group-function . rsr/agent-search--group)
                          (affixation-function . rsr/agent-search--affix-all)
                          (display-sort-function . identity) (cycle-sort-function . identity)))
    (`(boundaries . ,suffix) `(boundaries ,(rsr/agent-search--base (rsr/agent-search--parse string)) . ,(length suffix)))
    (_ (let* ((input (rsr/agent-search--parse string)) (field (rsr/agent-search--field input))
              (prefix (substring string 0 (rsr/agent-search--base input)))
              ;; Orderless sends just PREFIX; its matcher filters the results.
              (actual (if (and (eq action t) rsr/agent-search--active (string-empty-p field))
                          (string-remove-prefix prefix (minibuffer-contents-no-properties)) field))
              (source (rsr/agent-search--source input actual))
              (result (complete-with-action action source
                                            (if (and (eq action t) (= (length field) 2)
                                                     (string-prefix-p "@" field)
                                                     (rsr/agent-search--filter (substring field 1))) "" field)
                                            pred)))
         (if (and (null action) (stringp result)) (concat prefix result) result)))))

(defun rsr/agent-search--lookup (candidate &optional _ input &rest _ignored)
  "Resolve even property-free prefixed CANDIDATE against its scope's index."
  (let* ((parsed (rsr/agent-search--parse (or input candidate)))
         (field (substring candidate (min (length candidate) (rsr/agent-search--base parsed))))
         (scope (rsr/agent-search--scope (rsr/agent-search--path parsed))))
    (or (and scope (cdr (gethash field (rsr/agent-search--scope-index scope))))
        (when-let ((chip (car (member field rsr/agent-search--chips)))) (rsr/agent-search--value chip))
        'no-row)))

(defun rsr/agent-search--group (s transform)
  (if transform s
    (let ((v (rsr/agent-search--value s)))
      (cond ((plist-get v :level) "Go to") ((plist-get v :chip) "Filters")
            (t (rsr/agent-attachments--group-title (rsr/agent-attachments--group-kind v)))))))

(defvar rsr/agent-search--affixes nil)
(defun rsr/agent-search--affix (s)
  (let* ((v (rsr/agent-search--value s))
         (affix (or (gethash v rsr/agent-search--affixes)
                    (puthash v (cond ((plist-get v :level)
                                      (list "→ " (propertize (format "  %s · %d" (plist-get v :type)
                                                                      (plist-get v :count)) 'face 'shadow)))
                                     ((plist-get v :chip) '("" ""))
                                     (t (cdr (rsr/agent-attachments--affix s v))))
                             rsr/agent-search--affixes))))
    (cons s affix)))

(defun rsr/agent-search--affix-all (strings) (mapcar #'rsr/agent-search--affix strings))

(provide 'agent-search)
;;; agent-search.el ends here
