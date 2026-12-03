;;; agent-sessions-spool.el --- Hook events held while Emacs is down  -*- lexical-binding: t; -*-

;; The hook scripts move their payload into <spool>/hooks/ when emacsclient
;; cannot reach Emacs; mail waits in <spool>/mail/.  At startup the files are
;; replayed in the order they were written.

(require 'subr-x)
(require 'seq)

(declare-function rsr/agent-hook-notify "agent-sessions")
(declare-function rsr/agent-orchestration-send "agent-sessions")

(defcustom rsr/agent-sessions-spool-directory
  (or (getenv "EMACS_AGENT_SPOOL")
      (expand-file-name "agent-sessions-spool" user-emacs-directory))
  "Where mail and hook events wait while Emacs is down."
  :type 'directory
  :group 'agent-sessions)

(defun rsr/agent-sessions-spool--files (sub)
  "The regular files in the spool's SUB directory, oldest first."
  (let ((dir (expand-file-name sub rsr/agent-sessions-spool-directory)))
    (when (file-directory-p dir)
      (mapcar #'car
              (sort (mapcar (lambda (f)
                              (cons f (file-attribute-modification-time
                                       (file-attributes f))))
                            (directory-files dir t "\\`[^.]" t))
                    (lambda (a b)
                      (let ((ta (cdr a)) (tb (cdr b)))
                        (if (time-equal-p ta tb)
                            (string< (car a) (car b))
                          (time-less-p ta tb)))))))))

(defun rsr/agent-sessions-spool--fail (file)
  "Move FILE into <spool>/failed/."
  (let ((dir (expand-file-name "failed" rsr/agent-sessions-spool-directory)))
    (make-directory dir t)
    (rename-file file (expand-file-name (file-name-nondirectory file) dir) t)))

(defun rsr/agent-sessions-spool--deliver-mail (file)
  "Deliver the mail in FILE: seven base64 lines, from to type subject body files report.
A result starting with \"Sent\" deletes FILE; anything else moves it to failed/."
  (let* ((lines (with-temp-buffer
                  (insert-file-contents file)
                  (split-string (buffer-string) "\n")))
         (fields (and (>= (length lines) 7)
                      (mapcar #'base64-decode-string (seq-take lines 7)))))
    (unless fields (error "Not a spooled mail file"))
    (let ((result (apply #'rsr/agent-orchestration-send
                         (mapcar (lambda (f) (decode-coding-string f 'utf-8))
                                 fields))))
      (if (string-prefix-p "Sent" result)
          (delete-file file)
        (message "agent-sessions-spool: mail %s not delivered: %s"
                 (file-name-nondirectory file) result)
        (rsr/agent-sessions-spool--fail file)))))

(defun rsr/agent-sessions-spool--each (sub handler)
  "Call HANDLER on each file in SUB; a failure moves the file to failed/.
Return how many files were handled without an error."
  (let ((n 0))
    (dolist (file (rsr/agent-sessions-spool--files sub))
      (condition-case err
          (progn (funcall handler file) (setq n (1+ n)))
        (error
         (message "agent-sessions-spool: %s failed: %s"
                  (file-name-nondirectory file) (error-message-string err))
         (ignore-errors (rsr/agent-sessions-spool--fail file)))))
    n))

(defun rsr/agent-sessions-spool--replay-hook (file)
  "Replay the hook event in FILE, named <ID>.<AGENT>.<suffix>."
  (if (string-match "\\`\\([^.]+\\)\\.\\([^.]+\\)\\." (file-name-nondirectory file))
      (rsr/agent-hook-notify (match-string 1 (file-name-nondirectory file))
                             (match-string 2 (file-name-nondirectory file))
                             file)
    (error "Not a spooled hook name")))

;;;###autoload
(defun rsr/agent-sessions-spool-replay ()
  "Replay the held hook events, then the held mail, oldest first.
Return (HOOKS . MAIL), the counts handled."
  (interactive)
  (let* ((hooks (rsr/agent-sessions-spool--each
                 "hooks" #'rsr/agent-sessions-spool--replay-hook))
         (mail (rsr/agent-sessions-spool--each
                "mail" #'rsr/agent-sessions-spool--deliver-mail)))
    (when (called-interactively-p 'interactive)
      (message "Spool: replayed %d hook events and %d mail" hooks mail))
    (cons hooks mail)))

(provide 'agent-sessions-spool)
;;; agent-sessions-spool.el ends here
