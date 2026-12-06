;;; workspace-search-spike.el --- Probe workspace completion boundaries -*- lexical-binding: t; -*-

;; No store, visits or global bindings.  Load this file, then M-x
;; rsr/workspace-search-spike (C-u for the plain completing-read control).

(require 'cl-lib)
(require 'seq)

(declare-function consult--read "consult" (table &rest options))
(declare-function embark--targets "embark" ())
(declare-function vertico--candidate "vertico" (&optional hl))
(declare-function vertico--update "vertico" (&optional interruptible))
(declare-function vertico-exit "vertico" (&optional arg))
(declare-function vertico-insert "vertico" ())
(defvar embark-default-action-overrides)
(defvar embark-keymap-alist)
(defvar embark-transformer-alist)
(defvar orderless-matching-styles)
(defvar vertico--base)
(defvar vertico--index)
(defvar vertico--input)
(defvar vertico--total)

(defface rsr/workspace-search-spike-level '((t :foreground "DeepSkyBlue"))
  "Face for settled levels in the spike.")
(defface rsr/workspace-search-spike-chip '((t :foreground "orange"))
  "Face for settled filters in the spike.")

(defconst rsr/workspace-search-spike--levels
  '(("disasters-portal") ("field-notes")
    ("disasters-portal" "Event Handler")
    ("disasters-portal" "feat/workspace-search")
    ("disasters-portal" "Event Handler" "734")))

(defconst rsr/workspace-search-spike--rows
  '((:id masthead :kind file :label "Review masthead" :hidden " 734"
     :owner ("disasters-portal" "Event Handler" "734"))
    (:id rollout :kind plan :label "Rollout review"
     :owner ("disasters-portal" "Event Handler"))
    (:id branch :kind file :label "Branch notes"
     :owner ("disasters-portal" "feat/workspace-search"))
    (:id checklist :kind file :label "Checklist" :owner ("field-notes"))))

(defconst rsr/workspace-search-spike--filters '("@file" "@plan" "@here"))

(defvar-local rsr/workspace-search-spike--active nil)
(defvar-local rsr/workspace-search-spike--previewed nil)
(defvar rsr/workspace-search-spike--consult nil)

(defun rsr/workspace-search-spike--parts (text)
  "Return settled pieces of TEXT, each (KIND START END VALUE)."
  (save-match-data
    (let ((pos 0) pieces)
      (while (and (< pos (length text))
                  (string-match "\\([^@› ][^›]*?\\) › " text pos)
                  (= pos (match-beginning 0)))
        (push (list 'level pos (match-end 0) (match-string 1 text)) pieces)
        (setq pos (match-end 0)))
      (while (and (< pos (length text))
                  (string-match "\\(@[[:alpha:].]+\\) " text pos)
                  (= pos (match-beginning 0)))
        (push (list 'chip pos (match-end 0) (match-string 1 text)) pieces)
        (setq pos (match-end 0)))
      (nreverse pieces))))

(defun rsr/workspace-search-spike--end (parts)
  "Return the offset after settled PARTS."
  (or (nth 2 (car (last parts))) 0))

(defun rsr/workspace-search-spike--within-p (path owner)
  "Whether PATH is a prefix of OWNER."
  (and (<= (length path) (length owner)) (equal path (seq-take owner (length path)))))

(defun rsr/workspace-search-spike--row-candidate (row)
  "Build a candidate for ROW with optional hidden searchable text."
  (propertize (concat (plist-get row :label)
                      (when-let ((hidden (plist-get row :hidden)))
                        (propertize hidden 'invisible t)))
              'rsr/agent-attachment-row row))

(defun rsr/workspace-search-spike--candidates (parts filter-field)
  "Get source for settled PARTS and current FILTER-FIELD mode."
  (if filter-field
      (mapcar (lambda (chip) (propertize (concat chip " ")
                                       'rsr/workspace-search-spike-kind 'chip))
              rsr/workspace-search-spike--filters)
    (let* ((path (delq nil (mapcar (lambda (p) (and (eq (car p) 'level) (nth 3 p))) parts)))
           (path (if (equal (car path) "all") (cdr path) path))
           (chips (delq nil (mapcar (lambda (p) (and (eq (car p) 'chip) (nth 3 p))) parts)))
           (kinds (remove "@here" chips)))
      (append
       (cl-loop for level in rsr/workspace-search-spike--levels
                when (and (= (length level) (1+ (length path)))
                          (rsr/workspace-search-spike--within-p path level))
                collect (propertize (concat (car (last level)) " › ")
                                    'rsr/workspace-search-spike-kind 'level))
       (cl-loop for row in rsr/workspace-search-spike--rows
                for owner = (plist-get row :owner)
                when (and (if (member "@here" chips) (equal path owner)
                            (rsr/workspace-search-spike--within-p path owner))
                          (or (not kinds) (member (format "@%s" (plist-get row :kind)) kinds)))
                collect (rsr/workspace-search-spike--row-candidate row))))))

(defun rsr/workspace-search-spike--group (candidate transform)
  "Return CANDIDATE's group, or the unchanged CANDIDATE for TRANSFORM."
  (if transform candidate
    (pcase (get-text-property 0 'rsr/workspace-search-spike-kind candidate)
      ('level "Go to")
      ('chip "Filters")
      (_ (if (eq (plist-get (get-text-property 0 'rsr/agent-attachment-row candidate) :kind) 'plan)
             "Plans" "Files")))))

(defun rsr/workspace-search-spike--affix (candidate)
  "Affix CANDIDATE without changing its lookup identity."
  (let* ((row (get-text-property 0 'rsr/agent-attachment-row candidate))
         (annotation (if row (string-join (plist-get row :owner) " › ")
                       (symbol-name (get-text-property 0 'rsr/workspace-search-spike-kind candidate)))))
    (list candidate (if row "• " "→ ")
          (propertize (concat "  " annotation) 'face 'completions-annotations))))

(defun rsr/workspace-search-spike--table (input pred action)
  "Complete INPUT using PRED and the programmed completion ACTION."
  (pcase action
    ('metadata
     `(metadata (category . agent-attachment)
                ,@(unless rsr/workspace-search-spike--consult
                    '((group-function . rsr/workspace-search-spike--group)
                      (affixation-function . rsr/workspace-search-spike--affix-all)
                      (display-sort-function . identity) (cycle-sort-function . identity)))))
    (`(boundaries . ,suffix)
     `(boundaries ,(rsr/workspace-search-spike--end (rsr/workspace-search-spike--parts input))
                  . ,(length suffix)))
    (_
     (let* ((parts (rsr/workspace-search-spike--parts input))
            (start (rsr/workspace-search-spike--end parts))
            (field (substring input start))
            ;; Orderless calls `all-completions' with just the settled prefix
            ;; and its matching predicate.  Read the actual field for mode.
            (filter-field
             (or (string-prefix-p "@" field)
                 (and (eq action t) rsr/workspace-search-spike--active
                      (string-prefix-p (concat (substring input 0 start) "@")
                                       (minibuffer-contents-no-properties)))))
            (source (rsr/workspace-search-spike--candidates parts filter-field))
            (result (complete-with-action action source field pred)))
       (if (and (null action) (stringp result))
           (concat (substring input 0 start) result)
         result)))))

(defun rsr/workspace-search-spike--affix-all (candidates)
  "Affix all CANDIDATES for plain completion metadata."
  (mapcar #'rsr/workspace-search-spike--affix candidates))

(defun rsr/workspace-search-spike--lookup (candidate &rest _)
  "Resolve CANDIDATE, including its base, even after properties were stripped."
  (let* ((parts (rsr/workspace-search-spike--parts candidate))
         (field (substring candidate (rsr/workspace-search-spike--end parts)))
         (match (car (member field (rsr/workspace-search-spike--candidates parts nil)))))
    (or (and match (get-text-property 0 'rsr/agent-attachment-row match))
        ;; Consult skips :state preview when :lookup returns nil.  Pass a
        ;; sentinel so highlighting a level/chip can clear an old preview.
        'rsr/workspace-search-spike--no-row)))

(defun rsr/workspace-search-spike--state (action row)
  "Log preview ACTION and fake ROW without visiting anything."
  (let ((inhibit-message t))
    (message "Workspace spike state %s: %S" action (and (consp row) (plist-get row :id)))))

(defun rsr/workspace-search-spike--plain-preview ()
  "Log preview with the current Vertico candidate, without Consult."
  (when vertico--input
    (vertico--update)
    (let ((row (and (>= vertico--index 0)
                    (rsr/workspace-search-spike--lookup (vertico--candidate)))))
      (unless (equal row rsr/workspace-search-spike--previewed)
        (setq rsr/workspace-search-spike--previewed row)
        (rsr/workspace-search-spike--state 'preview row)))))

(defun rsr/workspace-search-spike--embark-target (category candidate)
  "Move CANDIDATE's row property to offset zero for Embark actions."
  (let* ((start (rsr/workspace-search-spike--end (rsr/workspace-search-spike--parts candidate)))
         (row (or (get-text-property 0 'rsr/agent-attachment-row candidate)
                  (get-text-property start 'rsr/agent-attachment-row candidate))))
    ;; Embark's bulk collector gives unprefixed candidates, so check 0 too.
    (cons category (if row (propertize candidate 'rsr/agent-attachment-row row) candidate))))

(defun rsr/workspace-search-spike--probe-embark ()
  "Inspect the real Embark target without running an attachment action."
  (interactive)
  (let* ((target (car (embark--targets)))
         (raw (plist-get target :orig-target))
         (cooked (plist-get target :target))
         (row (and (stringp cooked) (get-text-property 0 'rsr/agent-attachment-row cooked)))
         (start (and (stringp raw)
                     (rsr/workspace-search-spike--end (rsr/workspace-search-spike--parts raw)))))
    (message "Workspace spike Embark %S %S (property offset %S)"
             (plist-get target :type) (plist-get row :id)
             (and start (get-text-property start 'rsr/agent-attachment-row raw) start))))

(defun rsr/workspace-search-spike--show-target (candidate)
  "Embark action for the fake CANDIDATE; report only its fake row ID."
  (message "Workspace spike action %S (no visit)"
           (plist-get (get-text-property 0 'rsr/agent-attachment-row candidate) :id)))

(defvar-keymap rsr/workspace-search-spike--embark-actions
  "x" #'rsr/workspace-search-spike--show-target)

(defun rsr/workspace-search-spike--paint (&rest _)
  "Repaint settled pieces after an edit without altering the text."
  (let ((base (minibuffer-prompt-end)))
    (remove-overlays base (point-max) 'rsr/workspace-search-spike-face t)
    (pcase-dolist (`(,kind ,start ,end ,_) (rsr/workspace-search-spike--parts (minibuffer-contents)))
      (let ((ov (make-overlay (+ base start) (+ base end))))
        (overlay-put ov 'rsr/workspace-search-spike-face t)
        (overlay-put ov 'face (if (eq kind 'level) 'rsr/workspace-search-spike-level
                               'rsr/workspace-search-spike-chip))))))

(defun rsr/workspace-search-spike--delete-piece (word)
  "Delete the piece before point; WORD also permits point inside a piece."
  (let* ((base (minibuffer-prompt-end))
         (pos (- (point) base))
         (piece (seq-find (lambda (p)
                            (if word (< (nth 1 p) pos (1+ (nth 2 p)))
                              (= pos (nth 2 p))))
                          (rsr/workspace-search-spike--parts (minibuffer-contents)))))
    (cond (piece (delete-region (+ base (nth 1 piece)) (+ base (nth 2 piece))))
          (word (backward-kill-word 1))
          (t (backward-delete-char-untabify 1)))))

(defun rsr/workspace-search-spike--del ()
  "Delete a whole settled piece at its end, or one character."
  (interactive)
  (rsr/workspace-search-spike--delete-piece nil))

(defun rsr/workspace-search-spike--m-del ()
  "Delete a settled piece or a search word."
  (interactive)
  (rsr/workspace-search-spike--delete-piece t))

(defun rsr/workspace-search-spike--selected-kind ()
  "Return the navigation kind of the current Vertico candidate, if any."
  (and (>= vertico--index 0)
       (get-text-property (length vertico--base) 'rsr/workspace-search-spike-kind
                          (vertico--candidate))))

(defun rsr/workspace-search-spike--insert ()
  "Insert via Vertico, moving a new level before any already settled chips."
  (interactive)
  (vertico--update)
  (let* ((text (minibuffer-contents-no-properties))
         (parts (rsr/workspace-search-spike--parts text))
         (chip (assq 'chip parts))
         (start (length vertico--base))
         (chips (and chip (= start (rsr/workspace-search-spike--end parts))
                     (> vertico--total 0)
                     (let ((vertico--index (max 0 vertico--index)))
                       (eq (rsr/workspace-search-spike--selected-kind) 'level))
                     (substring text (nth 1 chip) start))))
    (vertico-insert)
    (when chips
      (let ((base (minibuffer-prompt-end)))
        (delete-region (+ base (nth 1 chip)) (+ base start))
        (insert chips)))))

(defun rsr/workspace-search-spike--ret ()
  "Enter a level/chip or return an attachment."
  (interactive)
  (vertico--update)
  (if (rsr/workspace-search-spike--selected-kind)
      (rsr/workspace-search-spike--insert)
    (vertico-exit)))

(defun rsr/workspace-search-spike--setup ()
  "Set up just this minibuffer."
  (let ((map (make-sparse-keymap)))
    (keymap-set map "DEL" #'rsr/workspace-search-spike--del)
    (keymap-set map "<backspace>" #'rsr/workspace-search-spike--del)
    (keymap-set map "M-DEL" #'rsr/workspace-search-spike--m-del)
    (keymap-set map "M-<backspace>" #'rsr/workspace-search-spike--m-del)
    (keymap-set map "TAB" #'rsr/workspace-search-spike--insert)
    (keymap-set map "<tab>" #'rsr/workspace-search-spike--insert)
    (keymap-set map "RET" #'rsr/workspace-search-spike--ret)
    (keymap-set map "C-c ?" #'rsr/workspace-search-spike--probe-embark)
    (use-local-map (make-composed-keymap map (current-local-map))))
  (setq-local rsr/workspace-search-spike--active t
              ;; Same category for Posframe, but never offer real store actions.
              embark-keymap-alist '((agent-attachment . rsr/workspace-search-spike--embark-actions))
              embark-default-action-overrides '((agent-attachment . rsr/workspace-search-spike--show-target))
              embark-transformer-alist '((agent-attachment . rsr/workspace-search-spike--embark-target)))
  (add-hook 'after-change-functions #'rsr/workspace-search-spike--paint nil t)
  (rsr/workspace-search-spike--paint)
  (unless rsr/workspace-search-spike--consult
    (rsr/workspace-search-spike--state 'setup nil)
    (add-hook 'post-command-hook #'rsr/workspace-search-spike--plain-preview 90 t)
    (add-hook 'minibuffer-exit-hook
              (lambda () (rsr/workspace-search-spike--state 'exit nil)) nil t)))

;;;###autoload
(defun rsr/workspace-search-spike (&optional plain)
  "Try Consult workspace completion; with prefix PLAIN use completing-read."
  (interactive "P")
  (require 'vertico)
  (unless (bound-and-true-p vertico-mode) (user-error "Enable Vertico first"))
  (require 'orderless)
  (require 'embark)
  (unless plain (require 'consult))
  (let* ((rsr/workspace-search-spike--consult (not plain))
         (completion-styles '(orderless basic))
         (orderless-matching-styles '(orderless-literal orderless-regexp orderless-flex))
         (initial "all › ")
         (row
          (minibuffer-with-setup-hook (:append #'rsr/workspace-search-spike--setup)
            (if plain
                (rsr/workspace-search-spike--lookup
                 (completing-read "Workspace spike (plain): " #'rsr/workspace-search-spike--table
                                  nil t initial))
              (consult--read #'rsr/workspace-search-spike--table
                             :prompt "Workspace spike (Consult): " :initial initial
                             :category 'agent-attachment :require-match t :sort nil
                             :group #'rsr/workspace-search-spike--group
                             :annotate #'rsr/workspace-search-spike--affix
                             :lookup #'rsr/workspace-search-spike--lookup
                             :preview-key 'any :state #'rsr/workspace-search-spike--state)))))
    (when plain (rsr/workspace-search-spike--state 'return row))
    (message "Workspace spike selected %S (no visit)" (and (consp row) (plist-get row :id)))
    row))

(provide 'rsr/workspace-search-spike)
;;; workspace-search-spike.el ends here
