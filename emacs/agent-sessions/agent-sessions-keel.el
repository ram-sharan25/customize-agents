;;; agent-sessions-keel.el --- keel backend for agent-sessions -*- lexical-binding: t -*-

;;; Commentary:

;; Each terminal runs under the keel owner, a separate process that outlives
;; Emacs, and is shown in a ghostel pane.  Emacs talks to the owner over a
;; local socket in a plain JSON-line protocol.  Every owner call goes through
;; `rsr/agent-keel--call', and an owner that cannot be reached reads as
;; "unknown" (nil), never as an error, so hooks and dashboard rendering cannot
;; be broken by it.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'subr-x)

(defgroup rsr/agent-keel nil
  "The keel backend for agent-sessions."
  :group 'rsr/agent-sessions)

(defcustom rsr/agent-keel-socket
  (or (getenv "KEEL_SOCKET")
      (expand-file-name "~/Library/Application Support/keel/keel.sock"))
  "The owner's socket."
  :type 'file)

(defcustom rsr/agent-keel-term "xterm-256color"
  "The TERM value terminals started under the owner get."
  :type 'string)

(defcustom rsr/agent-keel-sync-interval 60
  "Seconds between checks of the owner's terminal list against the panes."
  :type 'integer)

(define-error 'rsr/agent-keel-error "keel")

(defvar rsr/agent-keel--instance nil
  "Instance id from the owner's last `list' reply.
A changed value means the owner restarted; nil means not yet seen.")

(defun rsr/agent-keel--call (request &optional timeout)
  "Send REQUEST, an alist, to the owner; return its reply as an alist.
Waits up to TIMEOUT (default 3) seconds for one reply line.  Returns nil when
the socket cannot be connected or no reply arrives.  Signals
`rsr/agent-keel-error' with the owner's message when the reply says not ok."
  (let* ((chunks nil)
         (proc (condition-case nil
                   (make-network-process
                    :name "keel-call" :family 'local
                    :service rsr/agent-keel-socket
                    :coding 'binary :noquery t
                    :filter (lambda (_p s) (push s chunks)))
                 (error nil)))
         (line nil))
    (when proc
      (unwind-protect
          (progn
            (process-send-string
             proc (concat (encode-coding-string (json-encode request) 'utf-8) "\n"))
            (let ((deadline (+ (float-time) (or timeout 3))))
              (while (and (not (setq line (rsr/agent-keel--line chunks)))
                          (process-live-p proc)
                          (< (float-time) deadline))
                (accept-process-output proc 0.05)))
            (unless line (setq line (rsr/agent-keel--line chunks))))
        (when (process-live-p proc) (delete-process proc))))
    (when line
      (let ((reply (json-parse-string (decode-coding-string line 'utf-8)
                                      :object-type 'alist :array-type 'list
                                      :null-object nil :false-object nil)))
        (unless (eq (alist-get 'ok reply) t)
          (signal 'rsr/agent-keel-error (list (alist-get 'error reply))))
        reply))))

(defun rsr/agent-keel--line (chunks)
  "The first complete line in CHUNKS (newest first), or nil."
  (let ((all (apply #'concat (reverse chunks))))
    (when-let* ((nl (string-search "\n" all)))
      (substring all 0 nl))))

(defun rsr/agent-keel-reachable-p ()
  "Non-nil when the owner answers a `list' call."
  (and (rsr/agent-keel--call '((op . "list"))) t))

(defun rsr/agent-keel-list ()
  "The owner's terminals as a list of alists, or nil when unreachable.
Also records the owner's instance id in `rsr/agent-keel--instance'."
  (when-let* ((reply (rsr/agent-keel--call '((op . "list")))))
    (setq rsr/agent-keel--instance (alist-get 'instance reply))
    (alist-get 'terminals reply)))

(provide 'agent-sessions-keel)
;;; agent-sessions-keel.el ends here
