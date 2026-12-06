;;; agent-sessions-picker.el --- Completion shared by workspace pickers -*- lexical-binding: t; -*-

(require 'cl-lib)
(require 'seq)

(declare-function consult--read "consult" (table &rest options))
(declare-function consult--temporary-files "consult" ())

(defvar rsr/agent-sessions--previewing nil
  "Non-nil while a picker preview is displayed or being restored.")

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

(cl-defun rsr/agent-sessions--pick (prompt candidates category
                                   &key group affix narrow preview default order empty-first (require-match t))
  "Read one of CANDIDATES, with PROMPT and completion CATEGORY.
GROUP is a completion group function.  AFFIX maps one candidate to the
\(candidate prefix suffix) triple.  Optional ORDER is a stable sort predicate;
otherwise preserve the supplied order.  DEFAULT and REQUIRE-MATCH are as in
`completing-read'.  With EMPTY-FIRST, empty input selects the first candidate
without pinning a default.  NARROW is a Consult narrowing spec.  PREVIEW, when
non-nil, is (MODE . FN) where MODE is `auto' or `on-demand' and FN takes
one candidate to display it temporarily."
  (when order
    (setq candidates (seq-sort order candidates)))
  (if (rsr/agent-sessions--picker-consult-p)
      (let* ((active (and rsr/agent-sessions-picker-preview preview))
             (mode (car active))
             (fn (cdr active))
             (rsr/agent-sessions--previewing rsr/agent-sessions--previewing))
        (when active
          (unless (and (memq mode '(auto on-demand)) (functionp fn))
            (error "Invalid preview spec (expected (auto|on-demand . FN)): %S" preview)))
        (apply #'consult--read candidates :prompt prompt :category category
               :require-match require-match :default default :group group :annotate affix
               :sort nil :narrow narrow
               :state (and active (rsr/agent-sessions--preview-state fn))
               (when (and active (eq mode 'on-demand))
                 '(:preview-key "M-."))))
    (let ((metadata `(metadata (category . ,category)
                               ,@(when group `((group-function . ,group)))
                               ,@(when affix `((affixation-function . ,(apply-partially #'mapcar affix))))
                               (display-sort-function . identity)
                               (cycle-sort-function . identity))))
      (let ((choice (completing-read prompt
                                     (lambda (input pred action)
                                       (if (eq action 'metadata) metadata
                                         (complete-with-action action candidates input pred)))
                                     nil require-match nil nil default)))
        (if (and empty-first candidates (equal choice "")) (car candidates) choice)))))

(provide 'agent-sessions-picker)
;;; agent-sessions-picker.el ends here
