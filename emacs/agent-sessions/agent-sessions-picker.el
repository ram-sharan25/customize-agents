;;; agent-sessions-picker.el --- Completion shared by workspace pickers -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'seq)

(declare-function consult--read "consult" (table &rest options))
(declare-function consult--temporary-files "consult" ())
(defvar consult-preview-key)

(defvar rsr/agent-sessions--previewing nil
  "Non-nil while a picker preview is displayed or being restored.")

(defcustom rsr/agent-sessions-picker-preview t
  "What to preview in pickers when Consult is loaded.
`t' previews saved workspace screens and attachment targets; `attachments-only'
previews only attachments; nil disables previews."
  :type '(choice (const :tag "Workspaces and attachments" t)
                 (const :tag "Attachments only" attachments-only)
                 (const :tag "Off" nil))
  :group 'rsr/agent-sessions)

(defun rsr/agent-sessions--picker-consult-p ()
  (featurep 'consult))

(cl-defun rsr/agent-sessions--pick (prompt candidates category
                                   &key group affix narrow preview default order (require-match t))
  "Read one of CANDIDATES, with PROMPT and completion CATEGORY.
GROUP is a completion group function.  AFFIX maps one candidate to the
(candidate prefix suffix) triple.  Optional ORDER is a stable sort predicate;
otherwise preserve the supplied order.  DEFAULT and REQUIRE-MATCH are as in
`completing-read'.  NARROW and PREVIEW are Consult narrowing and state options."
  (when order
    (setq candidates (seq-sort order candidates)))
  (if (rsr/agent-sessions--picker-consult-p)
      (let* ((rsr/agent-sessions--previewing rsr/agent-sessions--previewing)
             (returned nil)
             (state (and preview (lambda (action candidate)
                                   (when (eq action 'return) (setq returned t))
                                   (funcall preview action candidate)))))
        (unwind-protect
            (apply #'consult--read candidates :prompt prompt :category category
                   :require-match require-match :default default :group group :annotate affix
                   :sort nil :narrow narrow :state state
                   ;; Honor explicit keys/delays.  Debounce the eager default.
                   (when (and preview (bound-and-true-p consult-preview-key)
                              (eq consult-preview-key 'any))
                     '(:preview-key (:debounce 0.15 any))))
          (when (and preview (not returned)) (funcall preview 'return nil))))
    (let ((metadata `(metadata (category . ,category)
                               ,@(when group `((group-function . ,group)))
                               ,@(when affix `((affixation-function . ,(apply-partially #'mapcar affix))))
                               (display-sort-function . identity)
                               (cycle-sort-function . identity))))
      (completing-read prompt
                       (lambda (input pred action)
                         (if (eq action 'metadata) metadata
                           (complete-with-action action candidates input pred)))
                       nil require-match nil nil default))))

(defun rsr/agent-sessions--picker-window-preview (display)
  "Make a Consult state calling DISPLAY with candidate, frame and file opener.
Reset the minibuffer's underlying layout between previews and on exit.  Restore
pre-prompt windows, selection and buffer history before the real action."
  (let* ((frame (selected-frame))
         (origin (current-window-configuration frame))
         (point (set-marker (make-marker) (window-point) (window-buffer)))
         (buffers (copy-sequence (frame-parameter frame 'buffer-list)))
         (buried (copy-sequence (frame-parameter frame 'buried-buffer-list)))
         (open (and (fboundp 'consult--temporary-files) (consult--temporary-files)))
         parameters baseline dirty previewed)
    ;; `window-state-put' edits parameters on surviving windows;
    ;; window configurations retain only parameters marked persistent.
    (walk-window-tree (lambda (window) (push (cons window (window-parameters window)) parameters))
                      frame t 'nomini)
    (cl-labels ((reset (configuration)
                  (when (and configuration (frame-live-p frame))
                    (let ((buffer-list-update-hook nil))
                      ;; Don't replace the minibuffer's buffer while it's in use.
                      (set-window-configuration configuration t t))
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
                  (when (and open (not (file-remote-p file)) (file-readable-p file))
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
                     (let ((buffer-list-update-hook nil))
                       (funcall display candidate frame #'file-buffer))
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
           (setq rsr/agent-sessions--previewing nil)))))))

(provide 'agent-sessions-picker)
;;; agent-sessions-picker.el ends here
