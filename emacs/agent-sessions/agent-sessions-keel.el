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
(require 'ghostel nil t)

(declare-function ghostel-make-terminal "ghostel")
(declare-function ghostel-write-output "ghostel")
(declare-function ghostel-set-size "ghostel")
(declare-function ghostel-end-terminal "ghostel")
(declare-function ghostel-fit-window "ghostel")
(declare-function ghostel--commit-frame "ghostel")
(declare-function rsr/agent-sessions--refresh-if-visible "agent-sessions")
(defvar ghostel--pty-out-function)
(defvar ghostel-notification-functions)
(defvar ghostel-bell-functions)
(defvar ghostel-enable-osc52)
(defvar rsr/agent-session-title)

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

;;; The pane

;; A pane is a ghostel terminal with no process: its output arrives as
;; frames on an `attach' connection to the owner, and what is typed or
;; answered goes back as `i' frames.  Killing the buffer only detaches.

(defvar-local rsr/agent-keel--id nil "The owner's id of the terminal this pane shows.")
(defvar-local rsr/agent-keel--proc nil "This pane's attach connection.")
(defvar-local rsr/agent-keel--pid nil "The terminal's pid, from the attach reply.")
(defvar-local rsr/agent-keel--group nil "The dashboard group this pane belongs to.")
(defvar-local rsr/agent-keel--replaying nil
  "Non-nil until the owner's `r' frame: output is replay, its replies are dropped.")
(defvar-local rsr/agent-keel--pending nil
  "Unibyte bytes received that do not yet form a whole line or frame.")
(defvar-local rsr/agent-keel--exit nil "The program's exit status, once it has ended.")
(defvar-local rsr/agent-keel--detach-only nil
  "Non-nil when killing this pane must only detach, never end the terminal.")
(defvar-local rsr/agent-keel--last-typed-window nil
  "The window this pane was last typed into; its size wins.")
(defvar-local rsr/agent-keel--attached-at nil "`float-time' of the attach request.")
(defvar-local rsr/agent-keel--replayed-at nil "`float-time' of the `r' frame.")

(defvar rsr/agent-keel-pane-mode-map (make-sparse-keymap)
  "Keys of `rsr/agent-keel-pane-mode'.")

(define-minor-mode rsr/agent-keel-pane-mode
  "A pane on a keel terminal."
  :lighter " keel" :keymap rsr/agent-keel-pane-mode-map)

(defun rsr/agent-keel-pane-p (&optional buffer)
  "Non-nil when BUFFER (default current) is a pane on a keel terminal."
  (let ((buf (or buffer (current-buffer))))
    (and (buffer-live-p buf)
         (buffer-local-value 'rsr/agent-keel--id buf)
         t)))

(defconst rsr/agent-keel--input-commands
  '(ghostel--send-event ghostel--self-insert ghostel-send-next-key ghostel-yank
    ghostel-yank-pop ghostel-paste ghostel-xterm-paste ghostel-send-C-c
    ghostel-send-C-z ghostel-send-C-d ghostel-send-C-g ghostel-send-C-backslash)
  "Commands that mean the user typed into the pane.")

(defun rsr/agent-keel--note-typing ()
  "Remember the selected window when the last command typed into this pane.
Recorded from the command side: the send function also carries the
terminal's own replies, which are not typing."
  (when (and (memq this-command rsr/agent-keel--input-commands)
             (eq (window-buffer (selected-window)) (current-buffer)))
    (setq rsr/agent-keel--last-typed-window (selected-window))))

(defun rsr/agent-keel--window-size (window)
  "The size (COLS . ROWS) ghostel would compute for WINDOW alone."
  (funcall (default-value 'window-adjust-process-window-size-function)
           nil (list window)))

(defun rsr/agent-keel--resize (size)
  "Ask the owner for SIZE, or for the last-typed window's size when it shows us.
ghostel passes the size fitting the smallest window; the window typed
into last wins instead."
  (let ((win rsr/agent-keel--last-typed-window))
    (when (and (window-live-p win) (eq (window-buffer win) (current-buffer)))
      (setq size (rsr/agent-keel--window-size win))))
  (rsr/agent-keel--frame rsr/agent-keel--proc ?s
                         (json-encode (list (car size) (cdr size)))))

(defun rsr/agent-keel--frame (proc type payload)
  "Send PROC one frame of TYPE, a character, holding unibyte PAYLOAD."
  (when (process-live-p proc)
    (let ((n (length payload)))
      (process-send-string
       proc (concat (unibyte-string type (logand (ash n -24) 255)
                                    (logand (ash n -16) 255)
                                    (logand (ash n -8) 255) (logand n 255))
                    payload)))))

(defvar rsr/agent-keel-mode-line-format
  '("%e " mode-line-front-space (:eval (rsr/agent-keel--mode-line)) "  "
    mode-line-misc-info)
  "The mode line of a pane.")

(defun rsr/agent-keel--mode-line ()
  "Group, directory and title of this pane, for its mode line."
  (format " %s · %s · %s" (or rsr/agent-keel--group "")
          (abbreviate-file-name default-directory)
          (or rsr/agent-session-title "")))

(defun rsr/agent-keel-attach (owner-id &optional size buffer-name)
  "Attach a new pane to the owner's terminal OWNER-ID and return its buffer.
The buffer is not displayed.  SIZE, (COLS . ROWS), is the size until the
replay's size frame; BUFFER-NAME defaults to \"*keel:OWNER-ID*\".  Returns
nil when the owner cannot be reached."
  (let ((buf (generate-new-buffer (or buffer-name (format "*keel:%s*" owner-id))))
        (proc nil))
    (ghostel-make-terminal
     buf :size (or size '(80 . 24))
     :send (lambda (bytes) (rsr/agent-keel--frame rsr/agent-keel--proc ?i bytes))
     :resize #'rsr/agent-keel--resize)
    (setq proc (condition-case nil
                   (make-network-process
                    :name (format "keel:%s" owner-id) :family 'local
                    :service rsr/agent-keel-socket :coding 'binary :noquery t
                    :filter #'rsr/agent-keel--filter
                    :sentinel #'rsr/agent-keel--sentinel)
                 (error nil)))
    (if (not proc)
        (progn (let ((kill-buffer-query-functions nil)) (kill-buffer buf)) nil)
      (process-put proc 'pane buf)
      (with-current-buffer buf
        ;; After `ghostel-make-terminal': its major mode would clear these.
        (rsr/agent-keel-pane-mode 1)
        (setq rsr/agent-keel--id owner-id
              rsr/agent-keel--proc proc
              rsr/agent-keel--pending ""
              rsr/agent-keel--replaying t
              rsr/agent-keel--attached-at (float-time))
        ;; Old notifications, bells and clipboard writes must not replay.
        (setq-local ghostel-notification-functions nil)
        (setq-local ghostel-bell-functions nil)
        (setq-local ghostel-enable-osc52 nil)
        (setq-local mode-line-format rsr/agent-keel-mode-line-format)
        (add-hook 'post-command-hook #'rsr/agent-keel--note-typing nil t)
        (add-hook 'kill-buffer-hook #'rsr/agent-keel--on-detach nil t))
      (process-send-string
       proc (concat (json-encode `((op . "attach") (id . ,owner-id))) "\n"))
      buf)))

(defun rsr/agent-keel--reply (line)
  "Read the attach reply LINE into the current pane."
  (let ((reply (ignore-errors
                 (json-parse-string (decode-coding-string line 'utf-8)
                                    :object-type 'alist :array-type 'list
                                    :null-object nil :false-object nil))))
    (if (not (eq (alist-get 'ok reply) t))
        (message "keel: cannot attach %s: %s" rsr/agent-keel--id
                 (or (alist-get 'error reply) "bad reply"))
      (setq rsr/agent-keel--pid (alist-get 'pid reply))
      (when-let* ((title (alist-get 'title reply)))
        (setq-local rsr/agent-session-title title))
      (when-let* ((cwd (alist-get 'cwd reply))
                  ((file-directory-p cwd)))
        (setq default-directory (file-name-as-directory cwd))))))

(defun rsr/agent-keel--handle (buf type payload)
  "Act on one frame of TYPE carrying PAYLOAD in pane BUF."
  (pcase type
    (?o (ghostel-write-output payload rsr/agent-keel--replaying))
    (?s (pcase (ignore-errors (json-parse-string payload :array-type 'list))
          (`(,cols ,rows) (ghostel-set-size (cons cols rows)))))
    (?t (setq-local rsr/agent-session-title (decode-coding-string payload 'utf-8))
        (rsr/agent-sessions--refresh-if-visible))
    (?r (setq rsr/agent-keel--replaying nil
              rsr/agent-keel--replayed-at (float-time))
        (setq-local ghostel-bell-functions (default-value 'ghostel-bell-functions))
        (setq-local ghostel-enable-osc52 (default-value 'ghostel-enable-osc52))
        ;; Now say how big this pane really is.
        (when-let* ((win (get-buffer-window buf t)))
          (ghostel-fit-window win)))
    (?x (setq rsr/agent-keel--exit (string-to-number payload))
        (when ghostel--pty-out-function (ghostel-end-terminal))
        (rsr/agent-sessions--refresh-if-visible))))

(defun rsr/agent-keel--filter (proc chunk)
  "Read the owner's reply line, then its frames, from CHUNK for PROC's pane."
  (let ((buf (process-get proc 'pane)))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (let ((data (concat rsr/agent-keel--pending chunk))
              (pos 0)
              (more t))
          (unless (process-get proc 'header)
            (if-let* ((nl (string-search "\n" data)))
                (progn (process-put proc 'header t)
                       (rsr/agent-keel--reply (substring data 0 nl))
                       (setq pos (1+ nl)))
              (setq more nil)))
          (while (and more (>= (- (length data) pos) 5))
            (let ((type (aref data pos))
                  (n (logior (ash (aref data (+ pos 1)) 24)
                             (ash (aref data (+ pos 2)) 16)
                             (ash (aref data (+ pos 3)) 8)
                             (aref data (+ pos 4)))))
              (if (< (- (length data) pos 5) n)
                  (setq more nil)
                (let ((payload (substring data (+ pos 5) (+ pos 5 n))))
                  (setq pos (+ pos 5 n))
                  (rsr/agent-keel--handle buf type payload)))))
          (when (buffer-live-p buf)
            (setq rsr/agent-keel--pending (substring data pos))))))))

(defun rsr/agent-keel--sentinel (proc _event)
  "End PROC's pane when the connection to the owner is gone."
  (let ((buf (process-get proc 'pane)))
    (when (and (not (process-live-p proc)) (buffer-live-p buf))
      (with-current-buffer buf
        (when ghostel--pty-out-function (ghostel-end-terminal))))))

(defun rsr/agent-keel-sync-screen (buf)
  "Draw pane BUF's screen into its text now; nil when BUF is not a pane."
  (when (rsr/agent-keel-pane-p buf)
    (with-current-buffer buf (ghostel--commit-frame buf) t)))

(defun rsr/agent-keel--on-detach ()
  "Close this pane's connection; the terminal keeps running."
  (when (process-live-p rsr/agent-keel--proc)
    (delete-process rsr/agent-keel--proc)))

(provide 'agent-sessions-keel)
;;; agent-sessions-keel.el ends here
