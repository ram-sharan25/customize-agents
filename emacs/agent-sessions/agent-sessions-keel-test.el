;;; agent-sessions-keel-test.el --- Tests for the keel backend  -*- lexical-binding: t; -*-

;; The owner is faked: a local socket server in this Emacs speaks the keel
;; protocol (JSON lines, then framed bytes after `attach'), so nothing here
;; touches a real owner.

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'agent-sessions)
(require 'agent-sessions-keel)

;; Defined by a later task; special here so the macro's `let' binds it dynamically.
(defvar rsr/agent-sessions-spool-directory)
(defvar rsr/agent-keel--detach-only)

(defvar rsr/agent-keel-test--terminals nil
  "Terminals the fake lists, each an alist with the TerminalInfo keys.")
(defvar rsr/agent-keel-test--requests nil
  "Every request alist received, oldest first.")
(defvar rsr/agent-keel-test--inputs nil
  "(ID . BYTES) for each `write' request and `i' frame, oldest first.")
(defvar rsr/agent-keel-test--sizes nil
  "(ID COLS ROWS) for each `resize' request and `s' frame.")
(defvar rsr/agent-keel-test--replay nil
  "Alist ID -> list of (TYPE . PAYLOAD) frames sent before `r' on attach.")
(defvar rsr/agent-keel-test--instance "fake-1")
(defvar rsr/agent-keel-test--viewers nil
  "(ID . PROCESS) for each attached connection.")
(defvar rsr/agent-keel-test--counter 0)

(defun rsr/agent-keel-test--put (term key value)
  "TERM with KEY set to VALUE."
  (cons (cons key value) (assq-delete-all key (copy-sequence term))))

(defun rsr/agent-keel-test--term (id)
  "The fake's terminal ID, or nil."
  (seq-find (lambda (tm) (equal (alist-get 'id tm) id))
            rsr/agent-keel-test--terminals))

(defun rsr/agent-keel-test--update (id key value)
  "Set KEY to VALUE on the fake's terminal ID."
  (setq rsr/agent-keel-test--terminals
        (mapcar (lambda (tm)
                  (if (equal (alist-get 'id tm) id)
                      (rsr/agent-keel-test--put tm key value)
                    tm))
                rsr/agent-keel-test--terminals)))

(defun rsr/agent-keel-test--frame (type payload)
  "One wire frame: TYPE char, 4-byte big-endian length, PAYLOAD (unibyte)."
  (let ((n (length payload)))
    (concat (string-to-unibyte type)
            (unibyte-string (logand (ash n -24) 255) (logand (ash n -16) 255)
                            (logand (ash n -8) 255) (logand n 255))
            payload)))

(defun rsr/agent-keel-test--send (proc obj)
  "Send OBJ to PROC as one JSON line."
  (process-send-string
   proc (concat (encode-coding-string (json-encode obj) 'utf-8) "\n")))

(defun rsr/agent-keel-test--ok (&rest extra)
  "An ok reply alist carrying EXTRA pairs."
  (append '((ok . t)) extra))

(defun rsr/agent-keel-test--err (msg)
  "An error reply alist carrying MSG."
  `((ok . :json-false) (error . ,msg)))

(defun rsr/agent-keel-test--push (id type payload)
  "Send a TYPE frame carrying PAYLOAD to every viewer of ID."
  (let ((bytes (if (multibyte-string-p payload)
                   (encode-coding-string payload 'utf-8)
                 payload)))
    (dolist (v rsr/agent-keel-test--viewers)
      (when (and (equal (car v) id) (process-live-p (cdr v)))
        (process-send-string (cdr v) (rsr/agent-keel-test--frame type bytes))))))

(defun rsr/agent-keel-test--wait (predicate &optional seconds)
  "Run `accept-process-output' until PREDICATE is non-nil or SECONDS pass."
  (let ((deadline (+ (float-time) (or seconds 3)))
        (value (funcall predicate)))
    (while (and (not value) (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (setq value (funcall predicate)))
    value))

(defun rsr/agent-keel-test--attach (proc req)
  "Handle an `attach' REQ on PROC: reply, then size, replay, `r' and title."
  (let* ((id (alist-get 'id req))
         (tm (rsr/agent-keel-test--term id)))
    (if (not tm)
        (rsr/agent-keel-test--send proc (rsr/agent-keel-test--err "no such terminal"))
      (rsr/agent-keel-test--send
       proc (rsr/agent-keel-test--ok (cons 'terminal tm)
                                     (cons 'instance rsr/agent-keel-test--instance)))
      (process-put proc :keel-viewer id)
      (push (cons id proc) rsr/agent-keel-test--viewers)
      (process-send-string
       proc (rsr/agent-keel-test--frame
             ?s (format "%d,%d" (alist-get 'cols tm) (alist-get 'rows tm))))
      (dolist (f (alist-get id rsr/agent-keel-test--replay nil nil #'equal))
        (process-send-string
         proc (rsr/agent-keel-test--frame (car f) (cdr f))))
      (process-send-string proc (rsr/agent-keel-test--frame ?r ""))
      (when (alist-get 'title tm)
        (process-send-string
         proc (rsr/agent-keel-test--frame
               ?t (encode-coding-string (alist-get 'title tm) 'utf-8)))))))

(defun rsr/agent-keel-test--handle (proc req)
  "Answer request REQ on PROC."
  (setq rsr/agent-keel-test--requests
        (append rsr/agent-keel-test--requests (list req)))
  (let* ((op (alist-get 'op req))
         (id (alist-get 'id req))
         (tm (and id (rsr/agent-keel-test--term id))))
    (pcase op
      ("start"
       (cl-incf rsr/agent-keel-test--counter)
       (let* ((n rsr/agent-keel-test--counter)
              (id (or id (format "k-fake-%d" n))))
         (setq rsr/agent-keel-test--terminals
               (append rsr/agent-keel-test--terminals
                       (list `((id . ,id) (pid . ,(+ 4242 n)) (alive . t)
                               (cwd . ,(alist-get 'cwd req))
                               (start_dir . ,(alist-get 'cwd req))
                               (cmd . ,(alist-get 'cmd req))
                               (cols . ,(alist-get 'cols req))
                               (rows . ,(alist-get 'rows req))
                               (viewers . 0) (title . nil) (fullscreen . nil)
                               (kept_bytes . 0)
                               (file . ,(format "/fake/%s.raw" id))))))
         (rsr/agent-keel-test--send proc (rsr/agent-keel-test--ok (cons 'id id)))))
      ("list"
       (rsr/agent-keel-test--send
        proc (rsr/agent-keel-test--ok
              (cons 'terminals (or rsr/agent-keel-test--terminals []))
              (cons 'instance rsr/agent-keel-test--instance))))
      ("write"
       (if (not tm)
           (rsr/agent-keel-test--send proc (rsr/agent-keel-test--err "no such terminal"))
         (setq rsr/agent-keel-test--inputs
               (append rsr/agent-keel-test--inputs
                       (list (cons id (base64-decode-string
                                       (or (alist-get 'b64 req) ""))))))
         (rsr/agent-keel-test--send proc (rsr/agent-keel-test--ok))))
      ("resize"
       (if (not tm)
           (rsr/agent-keel-test--send proc (rsr/agent-keel-test--err "no such terminal"))
         (rsr/agent-keel-test--update id 'cols (alist-get 'cols req))
         (rsr/agent-keel-test--update id 'rows (alist-get 'rows req))
         (setq rsr/agent-keel-test--sizes
               (append rsr/agent-keel-test--sizes
                       (list (list id (alist-get 'cols req) (alist-get 'rows req)))))
         (rsr/agent-keel-test--send proc (rsr/agent-keel-test--ok))))
      ("kill"
       (cond
        ((not tm)
         (rsr/agent-keel-test--send proc (rsr/agent-keel-test--err "no such terminal")))
        (t
         (if (eq (alist-get 'forget req) t)
             (setq rsr/agent-keel-test--terminals
                   (seq-remove (lambda (x) (equal (alist-get 'id x) id))
                               rsr/agent-keel-test--terminals))
           (rsr/agent-keel-test--update id 'alive nil)
           (rsr/agent-keel-test--update id 'exit 129))
         (rsr/agent-keel-test--send proc (rsr/agent-keel-test--ok)))))
      ("attach" (rsr/agent-keel-test--attach proc req))
      (_ (rsr/agent-keel-test--send
          proc (rsr/agent-keel-test--err (format "unknown op %s" op)))))))

(defun rsr/agent-keel-test--parse-frames (proc)
  "Consume complete `i' and `s' frames buffered on PROC."
  (let ((buf (or (process-get proc :keel-buf) ""))
        (id (process-get proc :keel-viewer))
        (more t))
    (while (and more (>= (length buf) 5))
      (let ((n (+ (ash (aref buf 1) 24) (ash (aref buf 2) 16)
                  (ash (aref buf 3) 8) (aref buf 4))))
        (if (< (length buf) (+ 5 n))
            (setq more nil)
          (let ((payload (substring buf 5 (+ 5 n))))
            (pcase (aref buf 0)
              (?i (setq rsr/agent-keel-test--inputs
                        (append rsr/agent-keel-test--inputs
                                (list (cons id payload)))))
              (?s (when (string-match "\\([0-9]+\\),\\([0-9]+\\)" payload)
                    (let ((c (string-to-number (match-string 1 payload)))
                          (r (string-to-number (match-string 2 payload))))
                      (rsr/agent-keel-test--update id 'cols c)
                      (rsr/agent-keel-test--update id 'rows r)
                      (setq rsr/agent-keel-test--sizes
                            (append rsr/agent-keel-test--sizes
                                    (list (list id c r))))))))
            (setq buf (substring buf (+ 5 n)))))))
    (process-put proc :keel-buf buf)))

(defun rsr/agent-keel-test--filter (proc chunk)
  "Process filter for a fake-owner connection PROC given CHUNK."
  (let ((buf (concat (or (process-get proc :keel-buf) "") chunk)))
    (process-put proc :keel-buf buf)
    (if (process-get proc :keel-viewer)
        (rsr/agent-keel-test--parse-frames proc)
      (while (string-match "\n" buf)
        (let ((line (substring buf 0 (match-beginning 0))))
          (setq buf (substring buf (match-end 0)))
          (process-put proc :keel-buf buf)
          (rsr/agent-keel-test--handle
           proc (json-parse-string (decode-coding-string line 'utf-8)
                                   :object-type 'alist :array-type 'list
                                   :null-object nil :false-object nil))
          ;; An attach turns the rest of the stream into frames.
          (when (process-get proc :keel-viewer)
            (setq buf (process-get proc :keel-buf))
            (rsr/agent-keel-test--parse-frames proc)
            (setq buf ""))))
      (unless (process-get proc :keel-viewer)
        (process-put proc :keel-buf buf)))))

(defun rsr/agent-keel-test--sentinel (proc _event)
  "Drop PROC from the viewers when it closes."
  (unless (process-live-p proc)
    (setq rsr/agent-keel-test--viewers
          (seq-remove (lambda (v) (eq (cdr v) proc))
                      rsr/agent-keel-test--viewers))))

(defmacro rsr/agent-keel-test--with-fake-owner (&rest body)
  "Run BODY against a fake keel owner on a throwaway socket.
Also binds a throwaway database and spool directory, selects the `keel'
backend, and tears everything down (panes, server, directory, database)."
  (declare (indent 0) (debug t))
  `(let* ((dir (make-temp-file "keel-test-" t))
          (rsr/agent-keel-socket (expand-file-name "k.sock" dir))
          (db-file (expand-file-name "agent-sessions.db" dir))
          (rsr/agent-sessions-db-file db-file)
          (rsr/agent-sessions--db nil)
          (rsr/agent-sessions-spool-directory (expand-file-name "spool" dir))
          (rsr/agent-sessions-terminal 'keel)
          (rsr/agent-keel--instance nil)
          (rsr/agent-keel-test--terminals nil)
          (rsr/agent-keel-test--requests nil)
          (rsr/agent-keel-test--inputs nil)
          (rsr/agent-keel-test--sizes nil)
          (rsr/agent-keel-test--replay nil)
          (rsr/agent-keel-test--instance "fake-1")
          (rsr/agent-keel-test--viewers nil)
          (rsr/agent-keel-test--counter 0)
          (server (make-network-process
                   :name "keel-fake-owner" :server t :family 'local
                   :service rsr/agent-keel-socket :noquery t
                   :coding 'binary :filter #'rsr/agent-keel-test--filter
                   :sentinel #'rsr/agent-keel-test--sentinel)))
     (make-directory rsr/agent-sessions-spool-directory t)
     (unwind-protect
         (progn ,@body)
       (let ((rsr/agent-keel--detach-only t)
             (kill-buffer-query-functions nil))
         (dolist (b (buffer-list))
           (when (and (buffer-live-p b)
                      (string-prefix-p "*keel" (buffer-name b)))
             (kill-buffer b))))
       (dolist (v rsr/agent-keel-test--viewers)
         (when (process-live-p (cdr v)) (delete-process (cdr v))))
       (delete-process server)
       (when (sqlitep rsr/agent-sessions--db) (sqlite-close rsr/agent-sessions--db))
       (delete-directory dir t))))

(defun rsr/agent-keel-test--add-terminal (id)
  "Add a plain terminal ID to the fake."
  (setq rsr/agent-keel-test--terminals
        (append rsr/agent-keel-test--terminals
                (list `((id . ,id) (pid . 4242) (alive . t) (cwd . "/tmp")
                        (start_dir . "/tmp") (cmd . nil) (cols . 80) (rows . 24)
                        (viewers . 0) (title . nil) (fullscreen . nil)
                        (kept_bytes . 0) (file . ,(format "/fake/%s.raw" id)))))))

;;; Socket client

(ert-deftest rsr/agent-keel-call-list-round-trip ()
  (rsr/agent-keel-test--with-fake-owner
    (rsr/agent-keel-test--add-terminal "k-1")
    (let ((terms (rsr/agent-keel-list)))
      (should (= (length terms) 1))
      (should (equal (alist-get 'id (car terms)) "k-1"))
      (should (= (alist-get 'pid (car terms)) 4242))
      (should (equal rsr/agent-keel--instance "fake-1")))))

(ert-deftest rsr/agent-keel-call-unreachable-is-nil ()
  (let ((rsr/agent-keel-socket "/nonexistent-keel-dir/none.sock"))
    (should-not (rsr/agent-keel--call '((op . "list"))))
    (should-not (rsr/agent-keel-reachable-p))))

(ert-deftest rsr/agent-keel-call-owner-error-signals ()
  (rsr/agent-keel-test--with-fake-owner
    (let ((err (should-error
                (rsr/agent-keel--call '((op . "write") (id . "nope") (b64 . "")))
                :type 'rsr/agent-keel-error)))
      (should (equal (cadr err) "no such terminal")))))

(ert-deftest rsr/agent-keel-backend-is-a-choice ()
  (should (member '(const :tag "keel" keel)
                  (cdr (get 'rsr/agent-sessions-terminal 'custom-type)))))

(provide 'agent-sessions-keel-test)
;;; agent-sessions-keel-test.el ends here
