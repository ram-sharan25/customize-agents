;;; agent-sessions-picker.el --- Completion shared by the pickers -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'seq)

(declare-function consult--read "consult" (table &rest options))
(declare-function consult--temporary-files "consult" ())
(defvar consult--narrow)

(defvar-local rsr/agent-sessions--picker-lookup nil
  "Look up a displayed candidate's value in the active picker.")

(defvar rsr/agent-sessions--previewing nil
  "Non-nil while a picker preview is on screen.")

(defun rsr/agent-sessions--previewing-p ()
  "Non-nil while a picker preview is on screen."
  rsr/agent-sessions--previewing)

(defvar rsr/agent-sessions--preview-file-fn nil
  "Dynamic opener for temporary preview files while a picker preview runs.")

(defcustom rsr/agent-sessions-picker-preview t
  "Non-nil to enable live previews in pickers when Consult is loaded."
  :type 'boolean
  :group 'rsr/agent-sessions)

(defun rsr/agent-sessions--picker-consult-p ()
  "Non-nil when Consult is loaded for enhanced picking and preview."
  (featurep 'consult))

(defun rsr/agent-sessions--preview-file (file)
  "Open local readable FILE as a temporary preview buffer, or return nil."
  (when (and rsr/agent-sessions--preview-file-fn
             file
             (not (file-remote-p file))
             (file-readable-p file))
    (funcall rsr/agent-sessions--preview-file-fn file)))

(defun rsr/agent-sessions--preview-state (display)
  "Build a Consult :state function calling DISPLAY with one candidate.
Resets the layout beneath the minibuffer between previews and on exit,
and restores pre-prompt windows, parameters, point and buffer lists on return."
  (let* ((frame (selected-frame))
         (origin (current-window-configuration frame))
         (point (set-marker (make-marker) (window-point) (window-buffer)))
         (buffers (copy-sequence (frame-parameter frame 'buffer-list)))
         (buried (copy-sequence (frame-parameter frame 'buried-buffer-list)))
         open parameters baseline dirty previewed)
    ;; `window-state-put' edits parameters on surviving windows;
    ;; window configurations retain only parameters marked persistent.
    (walk-window-tree (lambda (window) (push (cons window (window-parameters window)) parameters))
                      frame t 'nomini)
    (cl-labels ((reset (configuration)
                  (when (and configuration (frame-live-p frame))
                    (let* ((buffer-list-update-hook nil)
                           (mini (active-minibuffer-window))
                           (vscroll (and mini (window-vscroll mini t))))
                      ;; Don't replace the active minibuffer's buffer. Consult
                      ;; previews run after Vertico-posframe hides it; restoring
                      ;; the earlier layout must not restore its old vscroll.
                      (set-window-configuration configuration t t)
                      (when (and mini (eq mini (active-minibuffer-window))
                                 (/= vscroll (window-vscroll mini t)))
                        (set-window-vscroll mini vscroll t)))
                    (dolist (entry parameters)
                      (let ((window (car entry)) (saved (cdr entry)))
                        (when (window-valid-p window)
                          (dolist (parameter (window-parameters window))
                            (unless (assq (car parameter) saved)
                              (set-window-parameter window (car parameter) nil)))
                          (dolist (parameter saved)
                            (set-window-parameter window (car parameter) (cdr parameter))))))
                    (when (eq (marker-buffer point) (window-buffer (frame-selected-window frame)))
                      (set-window-point (frame-selected-window frame) point))))
                (file-buffer (file)
                  (when (or open (and (fboundp 'consult--temporary-files)
                                      (setq open (consult--temporary-files))))
                    (funcall open file))))
      (lambda (action candidate)
        (pcase action
          ('setup (setq baseline (current-window-configuration frame)))
          ('preview
           (when dirty
             (reset baseline)
             (setq dirty nil))
           (if (and candidate baseline (frame-live-p frame))
               (progn
                 (setq dirty t previewed t rsr/agent-sessions--previewing t)
                 (condition-case err
                     (let ((rsr/agent-sessions--preview-file-fn #'file-buffer)
                           (buffer-list-update-hook nil))
                       (funcall display candidate))
                   (error (reset baseline)
                          (setq dirty nil rsr/agent-sessions--previewing nil)
                          (message "Cannot preview: %s" (error-message-string err)))))
             (setq rsr/agent-sessions--previewing nil)))
          ('exit
           (when dirty (reset baseline) (setq dirty nil))
           (setq rsr/agent-sessions--previewing nil))
          ('return
           (when previewed
             (setq previewed nil dirty nil baseline nil)
             (reset origin)
             (when open (funcall open))
             (when (frame-live-p frame)
               (set-frame-parameter frame 'buffer-list buffers)
               (set-frame-parameter frame 'buried-buffer-list buried)))
           (set-marker point nil)
           (setq rsr/agent-sessions--previewing nil)))))))

(defun rsr/agent-sessions--picker-index (choices key &optional suffix)
  "Index CHOICES by KEY of their labels, adding suffixes to duplicates.
SUFFIX, if given, formats the suffix for each ordinal starting at 2.
Return (INDEX . ENTRIES), where each entry is (unique-label . value)."
  (let ((index (make-hash-table :test #'equal))
        (reserved (make-hash-table :test #'equal))
        (entries (mapcar (lambda (choice) (if (consp choice) choice (cons choice choice))) choices)))
    (dolist (entry entries)
      (puthash (funcall key (car entry)) t reserved))
    (cons index
          (mapcar (lambda (entry)
                    (let* ((base (car entry)) (label base) (n 1))
                      (while (or (gethash (funcall key label) index)
                                 (and (> n 1) (gethash (funcall key label) reserved)))
                        (cl-incf n)
                        (setq label (concat base (if suffix (funcall suffix n) (format " (%d)" n)))))
                      (puthash (funcall key label) (cons label (cdr entry)) index)))
                  entries))))

(cl-defun rsr/agent-sessions--pick (prompt choices category
                                   &key group affix narrow preview default order
                                   ignore-case (require-match t))
  "Read with PROMPT and completion CATEGORY and return the chosen value.
CHOICES are (label . value) pairs or strings used as both.  Duplicate labels
get numeric suffixes; IGNORE-CASE folds case for lookup and disambiguation.
GROUP maps a value to a group title.  AFFIX takes a label and value, and
returns a (label prefix suffix) triple.  ORDER compares values stably
within each group (or overall without GROUP).
DEFAULT is a value to list first.
NARROW takes :keys and a :predicate called with the key and value.
PREVIEW is (MODE . FN) with MODE `auto' or `on-demand' and FN taking the
value to preview.  With REQUIRE-MATCH nil, unmatched input is returned as text."
  (let* ((key (if ignore-case #'downcase #'identity))
         (indexed (rsr/agent-sessions--picker-index choices key))
         (index (car indexed))
         (entries (if (not order) (cdr indexed)
                    (let ((groups (and group (make-hash-table :test #'equal)))
                          (next -1))
                      (mapcar #'cdr
                              (seq-sort
                               (lambda (a b)
                                 (if (/= (car a) (car b))
                                     (< (car a) (car b))
                                   (funcall order (cddr a) (cddr b))))
                               (mapcar (lambda (entry)
                                         (let* ((title (and groups (funcall group (cdr entry))))
                                                (pos (if groups
                                                         (or (gethash title groups)
                                                             (puthash title (cl-incf next) groups))
                                                       0)))
                                           (cons pos entry)))
                                       (cdr indexed)))))))
         (first (and default (rassoc default entries)))
         (entries (if first (cons first (remq first entries)) entries))
         (candidates (mapcar #'car entries))
         (default (or (car first) (and (null entries) "")))
         (entry (lambda (label) (gethash (funcall key label) index)))
         (value (lambda (label) (cdr (funcall entry label))))
         (lookup (lambda (label &rest _)
                   (if-let ((match (funcall entry label))) (cdr match)
                     (unless require-match label))))
         (group (when group (lambda (label transform)
                              (if transform label (funcall group (funcall value label))))))
         (affix (when affix (lambda (label) (funcall affix label (funcall value label)))))
         (predicate (plist-get narrow :predicate))
         (narrow (if predicate
                     (plist-put (copy-sequence narrow) :predicate
                                (lambda (label) (funcall predicate consult--narrow (funcall value label))))
                   narrow)))
    (minibuffer-with-setup-hook
        (lambda () (setq-local rsr/agent-sessions--picker-lookup value))
      (if (rsr/agent-sessions--picker-consult-p)
          (let* ((active (and rsr/agent-sessions-picker-preview preview))
                 (mode (car active))
                 (fn (cdr active))
                 (rsr/agent-sessions--previewing rsr/agent-sessions--previewing))
            (when active
              (unless (and (memq mode '(auto on-demand)) (functionp fn))
                (error "Invalid preview spec (expected (auto|on-demand . FN)): %S" preview)))
            (apply #'consult--read candidates :prompt prompt :category category :lookup lookup
                   :require-match require-match :default default :group group :annotate affix
                   :sort nil :narrow narrow :state (and active (rsr/agent-sessions--preview-state fn))
                   (when (and active (eq mode 'on-demand)) '(:preview-key "M-."))))
        (let ((metadata `(metadata (category . ,category)
                                   ,@(when group `((group-function . ,group)))
                                   ,@(when affix `((affixation-function . ,(apply-partially #'mapcar affix))))
                                   (display-sort-function . identity)
                                   (cycle-sort-function . identity))))
          (funcall lookup
                   (completing-read
                    prompt (lambda (input pred action)
                             (if (eq action 'metadata) metadata
                               (complete-with-action action candidates input pred)))
                    nil require-match nil nil default)))))))

(provide 'agent-sessions-picker)
;;; agent-sessions-picker.el ends here
