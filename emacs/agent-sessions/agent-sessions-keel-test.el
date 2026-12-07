;;; agent-sessions-keel-test.el --- Tests for the keel backend  -*- lexical-binding: t; -*-

;; The owner is faked: a local socket server in this Emacs speaks the keel
;; protocol of keel's docs/PROTOCOL.md (JSON lines, then framed bytes after
;; `attach'), so nothing here touches a real owner.

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'agent-sessions)
(require 'agent-sessions-keel)
(require 'server)

(defvar rsr/agent-keel-test--terminals nil
  "Terminals the fake lists, each an alist with the TerminalInfo keys.")
(defvar rsr/agent-keel-test--requests nil
  "Every request alist received, oldest first.")
(defvar rsr/agent-keel-test--inputs nil
  "(ID . BYTES) for each `write' request and `i' frame, oldest first.")
(defvar rsr/agent-keel-test--sizes nil
  "(ID COLS ROWS) for each `resize' request and `s' frame received.")
(defvar rsr/agent-keel-test--replay nil
  "Alist ID -> list of (TYPE . PAYLOAD) frames: the kept output of `attach'.")
(defvar rsr/agent-keel-test--instance "fake-1")
(defvar rsr/agent-keel-test--viewers nil
  "(ID . PROCESS) for each attached connection.")
(defvar rsr/agent-keel-test--typists nil
  "(ID . PROCESS): the viewer of each terminal that typed last.")
(defvar rsr/agent-keel-test--counter 0)

(defconst rsr/agent-keel-test--keys
  '(("start" op cmd cwd cols rows id env file history)
    ("list" op)
    ("write" op id b64)
    ("attach" op id)
    ("resize" op id cols rows)
    ("kill" op id forget))
  "The keys each verb accepts; any other key is a bad request.")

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

(defun rsr/agent-keel-test--info (tm)
  "TM as the owner reports it, with its live viewer count."
  (rsr/agent-keel-test--put
   tm 'viewers (length (rsr/agent-keel-test--viewers-of (alist-get 'id tm)))))

(defun rsr/agent-keel-test--viewers-of (id)
  "The live viewer processes of terminal ID."
  (delq nil (mapcar (lambda (v)
                      (and (equal (car v) id) (process-live-p (cdr v)) (cdr v)))
                    rsr/agent-keel-test--viewers)))

(defun rsr/agent-keel-test--frame (type payload)
  "One wire frame: TYPE char, 4-byte big-endian length, PAYLOAD (unibyte)."
  (let ((n (length payload)))
    (concat (string-to-unibyte (string type))
            (unibyte-string (logand (ash n -24) 255) (logand (ash n -16) 255)
                            (logand (ash n -8) 255) (logand n 255))
            payload)))

(defun rsr/agent-keel-test--size-payload (cols rows)
  "The payload of an `s' frame: JSON [COLS,ROWS]."
  (format "[%d,%d]" cols rows))

(defun rsr/agent-keel-test--write (proc string)
  "Write STRING to PROC unless its client has already closed its end.
A request can wait unread in the listen queue while the pane that sent it is
killed; read the EOF first, or the write raises SIGPIPE and ends the batch
run (the real owner gets EPIPE)."
  (accept-process-output proc 0 nil t)
  (when (process-live-p proc)
    (process-send-string proc string)))

(defun rsr/agent-keel-test--send (proc obj)
  "Send OBJ to PROC as one JSON line."
  (rsr/agent-keel-test--write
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
    (dolist (p (rsr/agent-keel-test--viewers-of id))
      (rsr/agent-keel-test--write p (rsr/agent-keel-test--frame type bytes)))))

(defun rsr/agent-keel-test--wait (predicate &optional seconds)
  "Run `accept-process-output' until PREDICATE is non-nil or SECONDS pass."
  (let ((deadline (+ (float-time) (or seconds 3)))
        (value (funcall predicate)))
    (while (and (not value) (< (float-time) deadline))
      (accept-process-output nil 0.02)
      (setq value (funcall predicate)))
    value))

(defun rsr/agent-keel-test--set-size (id cols rows)
  "Give terminal ID the size COLS x ROWS and tell its viewers, as the owner does.
Nothing happens when it is ended or the size is the same."
  (let ((tm (rsr/agent-keel-test--term id)))
    (unless (or (alist-get 'exit tm)
                (and (eql (alist-get 'cols tm) cols) (eql (alist-get 'rows tm) rows)))
      (rsr/agent-keel-test--update id 'cols cols)
      (rsr/agent-keel-test--update id 'rows rows)
      (rsr/agent-keel-test--push id ?s (rsr/agent-keel-test--size-payload cols rows)))))

(defun rsr/agent-keel-test--end (id status)
  "End terminal ID with exit STATUS and send its viewers `x'."
  (let ((tm (rsr/agent-keel-test--term id)))
    (unless (alist-get 'exit tm)
      (rsr/agent-keel-test--update id 'alive :json-false)
      (rsr/agent-keel-test--update id 'exit status)
      (rsr/agent-keel-test--push id ?x (number-to-string status)))))

(defun rsr/agent-keel-test--attach (proc req)
  "Handle an `attach' REQ on PROC: the reply, then `s', the replay, `r', `x'."
  (let* ((id (alist-get 'id req))
         (tm (rsr/agent-keel-test--term id)))
    (if (not tm)
        (progn (rsr/agent-keel-test--send proc (rsr/agent-keel-test--err "no such terminal"))
               (delete-process proc))
      ;; The reply is list's facts plus ok; its viewers does not count this one.
      (rsr/agent-keel-test--send
       proc (cons '(ok . t) (rsr/agent-keel-test--info tm)))
      (process-put proc :keel-viewer id)
      (push (cons id proc) rsr/agent-keel-test--viewers)
      (rsr/agent-keel-test--write
       proc (rsr/agent-keel-test--frame
             ?s (rsr/agent-keel-test--size-payload (alist-get 'cols tm)
                                                   (alist-get 'rows tm))))
      (dolist (f (alist-get id rsr/agent-keel-test--replay nil nil #'equal))
        (rsr/agent-keel-test--write
         proc (rsr/agent-keel-test--frame (car f) (cdr f))))
      (rsr/agent-keel-test--write proc (rsr/agent-keel-test--frame ?r ""))
      (when-let* ((status (alist-get 'exit tm)))
        (rsr/agent-keel-test--write
         proc (rsr/agent-keel-test--frame ?x (number-to-string status)))))))

(defun rsr/agent-keel-test--bad-keys (op req)
  "The keys of REQ that verb OP does not accept."
  (let ((allowed (cdr (assoc op rsr/agent-keel-test--keys))))
    (seq-remove (lambda (k) (memq k allowed)) (mapcar #'car req))))

(defun rsr/agent-keel-test--handle (proc req)
  "Answer request REQ on PROC.  Every verb but a good `attach' closes after."
  (setq rsr/agent-keel-test--requests
        (append rsr/agent-keel-test--requests (list req)))
  (let* ((op (alist-get 'op req))
         (id (alist-get 'id req))
         (tm (and id (rsr/agent-keel-test--term id)))
         (bad (and (assoc op rsr/agent-keel-test--keys)
                   (rsr/agent-keel-test--bad-keys op req))))
    (cond
     ((not (assoc op rsr/agent-keel-test--keys))
      (rsr/agent-keel-test--send proc (rsr/agent-keel-test--err "unknown op")))
     (bad
      (rsr/agent-keel-test--send
       proc (rsr/agent-keel-test--err (format "bad request: unknown field %s" (car bad)))))
     ((equal op "attach") (rsr/agent-keel-test--attach proc req))
     (t
      (pcase op
        ("start"
         (cl-incf rsr/agent-keel-test--counter)
         (let* ((n rsr/agent-keel-test--counter)
                (id (or id (format "k-fake-%d" n))))
           (if tm
               (rsr/agent-keel-test--send proc (rsr/agent-keel-test--err "id in use"))
             (setq rsr/agent-keel-test--terminals
                   (append rsr/agent-keel-test--terminals
                           (list `((id . ,id) (alive . t) (exit . nil)
                                   (cmd . ,(vconcat (alist-get 'cmd req)))
                                   (start_dir . ,(alist-get 'cwd req))
                                   (cwd . ,(alist-get 'cwd req))
                                   (pid . ,(+ 4242 n))
                                   (cols . ,(alist-get 'cols req))
                                   (rows . ,(alist-get 'rows req))
                                   (viewers . 0) (title . nil)
                                   (fullscreen . :json-false) (kept_bytes . 0)
                                   (file . ,(format "/fake/%s.raw" id))))))
             (rsr/agent-keel-test--send proc (rsr/agent-keel-test--ok (cons 'id id))))))
        ("list"
         (rsr/agent-keel-test--send
          proc (rsr/agent-keel-test--ok
                (cons 'instance rsr/agent-keel-test--instance)
                (cons 'terminals (or (mapcar #'rsr/agent-keel-test--info
                                             rsr/agent-keel-test--terminals)
                                     [])))))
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
           (setq rsr/agent-keel-test--sizes
                 (append rsr/agent-keel-test--sizes
                         (list (list id (alist-get 'cols req) (alist-get 'rows req)))))
           (rsr/agent-keel-test--set-size id (alist-get 'cols req) (alist-get 'rows req))
           (rsr/agent-keel-test--send proc (rsr/agent-keel-test--ok))))
        ("kill"
         (if (not tm)
             (rsr/agent-keel-test--send proc (rsr/agent-keel-test--err "no such terminal"))
           ;; The owner says so, as keel does, of a program it ended itself.
           (unless (alist-get 'exit tm) (rsr/agent-keel-test--update id 'killed t))
           ;; SIGHUP ends the program: 128 + 1.
           (rsr/agent-keel-test--end id 129)
           (when (eq (alist-get 'forget req) t)
             (setq rsr/agent-keel-test--terminals
                   (seq-remove (lambda (x) (equal (alist-get 'id x) id))
                               rsr/agent-keel-test--terminals)))
           (rsr/agent-keel-test--send proc (rsr/agent-keel-test--ok)))))))
    (unless (process-get proc :keel-viewer)
      (delete-process proc))))

(defun rsr/agent-keel-test--viewer-frame (proc type payload)
  "Act on a frame of TYPE with PAYLOAD from viewer PROC, as the owner does."
  (let ((id (process-get proc :keel-viewer)))
    (pcase type
      (?i (setq rsr/agent-keel-test--inputs
                (append rsr/agent-keel-test--inputs (list (cons id payload))))
          (setf (alist-get id rsr/agent-keel-test--typists nil nil #'equal) proc)
          (when-let* ((wanted (process-get proc :keel-wanted)))
            (process-put proc :keel-wanted nil)
            (rsr/agent-keel-test--set-size id (car wanted) (cadr wanted))))
      (?s (pcase (ignore-errors (json-parse-string payload :array-type 'list))
            (`(,c ,r)
             (setq rsr/agent-keel-test--sizes
                   (append rsr/agent-keel-test--sizes (list (list id c r))))
             ;; The size rule: the viewer that typed last wins.
             (let ((typist (alist-get id rsr/agent-keel-test--typists nil nil #'equal)))
               (if (or (null typist) (eq typist proc)
                       (= 1 (length (rsr/agent-keel-test--viewers-of id))))
                   (progn (process-put proc :keel-wanted nil)
                          (rsr/agent-keel-test--set-size id c r))
                 (process-put proc :keel-wanted (list c r))))))))))

(defun rsr/agent-keel-test--parse-frames (proc)
  "Consume complete frames buffered on viewer PROC."
  (let ((buf (or (process-get proc :keel-buf) ""))
        (more t))
    (while (and more (>= (length buf) 5))
      (let ((n (+ (ash (aref buf 1) 24) (ash (aref buf 2) 16)
                  (ash (aref buf 3) 8) (aref buf 4))))
        (if (< (length buf) (+ 5 n))
            (setq more nil)
          (let ((type (aref buf 0))
                (payload (substring buf 5 (+ 5 n))))
            (setq buf (substring buf (+ 5 n)))
            (process-put proc :keel-buf buf)
            (rsr/agent-keel-test--viewer-frame proc type payload)))))
    (process-put proc :keel-buf buf)))

(defun rsr/agent-keel-test--filter (proc chunk)
  "Process filter for a fake-owner connection PROC given CHUNK."
  (process-put proc :keel-buf (concat (or (process-get proc :keel-buf) "") chunk))
  (if (process-get proc :keel-viewer)
      (rsr/agent-keel-test--parse-frames proc)
    (let ((buf (process-get proc :keel-buf)))
      ;; One request per connection; frames may follow an attach at once.
      (when-let* ((nl (string-search "\n" buf)))
        (process-put proc :keel-buf (substring buf (1+ nl)))
        (rsr/agent-keel-test--handle
         proc (json-parse-string (decode-coding-string (substring buf 0 nl) 'utf-8)
                                 :object-type 'alist :array-type 'list
                                 :null-object nil :false-object nil))
        (when (process-get proc :keel-viewer)
          (rsr/agent-keel-test--parse-frames proc))))))

(defun rsr/agent-keel-test--sentinel (proc _event)
  "Detach PROC when it closes: forget it, its wanted size, its claim to typing."
  (unless (process-live-p proc)
    (setq rsr/agent-keel-test--viewers
          (seq-remove (lambda (v) (eq (cdr v) proc)) rsr/agent-keel-test--viewers))
    (setq rsr/agent-keel-test--typists
          (seq-remove (lambda (v) (eq (cdr v) proc)) rsr/agent-keel-test--typists))))

(defun rsr/agent-keel-test--cancel-timers ()
  "Cancel the pending adoptions and reconnections of killed or dropped panes."
  (dolist (timer timer-list)
    (when (memq (timer--function timer)
                '(rsr/agent-keel--adopt rsr/agent-keel--reconnect-if-dropped
                  rsr/agent-sessions--restart-lost-step))
      (cancel-timer timer))))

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
          (rsr/agent-workspace-current nil)
          (rsr/agent-workspace--current-name nil)
          (rsr/agent-workspace--state-now nil)
          (rsr/agent-workspace--state-before nil)
          (rsr/agent-workspace--state-frame nil)
          (rsr/agent-workspace--state-workspace nil)
          (rsr/agent-workspace--arrival-selection nil)
          (rsr/agent-workspace--screen-timer nil)
          (rsr/agent-sessions--hook-refresh-timer nil)
          (rsr/agent-sessions-hook-refresh-delay 60)
          (rsr/agent-sessions--folders-loaded-p nil)
          (rsr/agent-sessions--folder-assignments nil)
          (rsr/agent-sessions--workspace-assignments nil)
          (rsr/agent-sessions-spool-directory (expand-file-name "spool" dir))
          (rsr/agent-sessions-terminal 'keel)
          (rsr/agent-keel--instance nil)
          (rsr/agent-keel--lost nil)
          (rsr/agent-keel--reconcile-pending nil)
          (rsr/agent-keel--restarting nil)
          (rsr/agent-keel-test--terminals nil)
          (rsr/agent-keel-test--requests nil)
          (rsr/agent-keel-test--inputs nil)
          (rsr/agent-keel-test--sizes nil)
          (rsr/agent-keel-test--replay nil)
          (rsr/agent-keel-test--instance "fake-1")
          (rsr/agent-keel-test--viewers nil)
          (rsr/agent-keel-test--typists nil)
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
                      (or (string-prefix-p "*keel" (buffer-name b))
                          (rsr/agent-keel-pane-p b)))
             (kill-buffer b))))
       ;; Killing the panes asked for their terminals to be taken up again.
       (rsr/agent-keel-test--cancel-timers)
       (rsr/agent-sessions--cancel-hook-refresh)
       (when rsr/agent-workspace--screen-timer
         (cancel-timer rsr/agent-workspace--screen-timer))
       (dolist (v rsr/agent-keel-test--viewers)
         (when (process-live-p (cdr v)) (delete-process (cdr v))))
       ;; Its accepted connections too: one still unread would answer, in
       ;; the next test, a client long gone, and SIGPIPE kills the run.
       (dolist (p (process-list))
         (when (string-prefix-p "keel-fake-owner" (process-name p))
           (delete-process p)))
       (when (sqlitep rsr/agent-sessions--db) (sqlite-close rsr/agent-sessions--db))
       (delete-directory dir t))))

(defun rsr/agent-keel-test--add-terminal (id)
  "Add a plain running terminal ID to the fake."
  (setq rsr/agent-keel-test--terminals
        (append rsr/agent-keel-test--terminals
                (list `((id . ,id) (alive . t) (exit . nil) (cmd . ["/bin/zsh"])
                        (start_dir . "/tmp") (cwd . "/tmp") (pid . 4242)
                        (cols . 80) (rows . 24) (viewers . 0) (title . nil)
                        (fullscreen . :json-false) (kept_bytes . 0)
                        (file . ,(format "/fake/%s.raw" id)))))))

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

;;; The pane

(defmacro rsr/agent-keel-test--with-ghostel (&rest body)
  "Run BODY, or skip the test when ghostel's native module is missing."
  (declare (indent 0) (debug t))
  `(progn
     (unless (and (require 'ghostel nil t) (fboundp 'ghostel--new))
       (ert-skip "no ghostel module"))
     ,@body))

(defun rsr/agent-keel-test--attached (id replay)
  "Add terminal ID with REPLAY to the fake, attach a pane, return it replayed."
  (rsr/agent-keel-test--add-terminal id)
  (setf (alist-get id rsr/agent-keel-test--replay nil nil #'equal) replay)
  (let ((buf (rsr/agent-keel-attach id)))
    (should (buffer-live-p buf))
    (should (rsr/agent-keel-test--wait
             (lambda () (not (buffer-local-value 'rsr/agent-keel--replaying buf)))))
    buf))

(defun rsr/agent-keel-test--text (buf)
  "BUF's text after drawing its screen."
  (rsr/agent-keel-sync-screen buf)
  (with-current-buffer buf (buffer-string)))

(defun rsr/agent-keel-test--input-frames (id)
  "The input frames received for ID."
  (mapcar #'cdr (seq-filter (lambda (x) (equal (car x) id))
                            rsr/agent-keel-test--inputs)))

(ert-deftest rsr/agent-keel-attach-replays-then-lives ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let ((buf (rsr/agent-keel-test--attached
                  "t1" '((?s . "[40,10]") (?o . "hello\r\n")))))
        (with-current-buffer buf
          (should (derived-mode-p 'ghostel-mode))
          (should rsr/agent-keel-pane-mode)
          (should (rsr/agent-keel-pane-p))
          (should (equal (ghostel-terminal-size) '(40 . 10)))
          (should (= rsr/agent-keel--pid 4242))
          (should (equal default-directory (file-name-as-directory "/tmp"))))
        (should (string-search "hello" (rsr/agent-keel-test--text buf)))
        (rsr/agent-keel-test--push "t1" ?o "world\r\n")
        (should (rsr/agent-keel-test--wait
                 (lambda () (string-search "world" (rsr/agent-keel-test--text buf)))))))))

(ert-deftest rsr/agent-keel-attach-unreachable-is-nil ()
  (rsr/agent-keel-test--with-ghostel
    (let ((rsr/agent-keel-socket "/nonexistent-keel-dir/none.sock")
          (before (length (buffer-list))))
      (should-not (rsr/agent-keel-attach "t1"))
      (should (= before (length (buffer-list)))))))

(ert-deftest rsr/agent-keel-typing-becomes-input-frames ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let ((buf (rsr/agent-keel-test--attached "t1" '((?o . "\e[?2004h$ ")))))
        (with-current-buffer buf (ghostel-send-string "ls\r"))
        (should (rsr/agent-keel-test--wait
                 (lambda () (member '("t1" . "ls\r") rsr/agent-keel-test--inputs))))
        (with-current-buffer buf (ghostel-paste-string "a\nb"))
        (should (rsr/agent-keel-test--wait
                 (lambda () (= 2 (length (rsr/agent-keel-test--input-frames "t1"))))))
        (let ((paste (cadr (rsr/agent-keel-test--input-frames "t1"))))
          (should (string-prefix-p "\e[200~" paste))
          (should (string-search "a" paste))
          (should (string-search "b" paste)))))))

(ert-deftest rsr/agent-keel-replay-drops-replies-and-side-effects ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let ((buf (rsr/agent-keel-test--attached
                  "t1" '((?o . "\e[6n\e]777;notify;T;B\a\a")))))
        (accept-process-output nil 0.1)
        (should-not (rsr/agent-keel-test--input-frames "t1"))
        (with-current-buffer buf
          (should (local-variable-p 'ghostel-notification-functions))
          (should-not ghostel-notification-functions)
          (should (equal ghostel-bell-functions
                         (default-value 'ghostel-bell-functions))))
        (rsr/agent-keel-test--push "t1" ?o "\e[6n")
        (should (rsr/agent-keel-test--wait
                 (lambda () (rsr/agent-keel-test--input-frames "t1"))))
        (should (string-prefix-p "\e[" (car (rsr/agent-keel-test--input-frames "t1"))))))))

;; ghostel runs a clipboard write, a bell or a notification from a 0 s
;; timer, after the write that parsed it: by then the `r' frame may have
;; switched them back on.
(ert-deftest rsr/agent-keel-replay-never-writes-the-clipboard-or-rings ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((rang 0)
             (ghostel-enable-osc52 t)
             (ghostel-bell-functions (list (lambda (&rest _) (cl-incf rang))))
             (kill-ring (list "before"))
             (interprogram-cut-function nil)
             (buf (rsr/agent-keel-test--attached
                   "t1" `((?o . ,(format "\e]52;c;%s\a\a" (base64-encode-string "old")))))))
        (accept-process-output nil 0.2)
        (should (equal kill-ring '("before")))
        (should (= rang 0))
        (with-current-buffer buf (should ghostel-enable-osc52))
        ;; Live output still reaches them.
        (rsr/agent-keel-test--push "t1" ?o (format "\e]52;c;%s\a\a" (base64-encode-string "new")))
        (should (rsr/agent-keel-test--wait (lambda () (equal (car kill-ring) "new"))))
        (should (rsr/agent-keel-test--wait (lambda () (= rang 1))))))))

(ert-deftest rsr/agent-keel-title-and-exit-frames ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let ((buf (rsr/agent-keel-test--attached "t1" nil)))
        (rsr/agent-keel-test--push "t1" ?t "my title")
        (should (rsr/agent-keel-test--wait
                 (lambda () (equal (buffer-local-value 'rsr/agent-session-title buf)
                                   "my title"))))
        (rsr/agent-keel-test--push "t1" ?x "3")
        (should (rsr/agent-keel-test--wait
                 (lambda () (buffer-local-value 'rsr/agent-keel--exit buf))))
        (with-current-buffer buf
          (should (= rsr/agent-keel--exit 3))
          (should-not ghostel--pty-out-function))))))

(ert-deftest rsr/agent-keel-attach-to-ended-terminal-ends-pane ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (rsr/agent-keel-test--add-terminal "t0")
      (rsr/agent-keel-test--end "t0" 0)
      (let ((buf (rsr/agent-keel-test--attached "t0" '((?o . "bye\r\n")))))
        (should (rsr/agent-keel-test--wait
                 (lambda () (buffer-local-value 'rsr/agent-keel--exit buf))))
        (with-current-buffer buf (should-not ghostel--pty-out-function))
        (should (string-search "bye" (rsr/agent-keel-test--text buf)))))))

;; A program in a pane always believes it is focused.  A keel pane must not
;; tell it otherwise, on a window change or on a switch to another app.
(ert-deftest rsr/agent-keel-focus-reports-never-reach-the-program ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (save-window-excursion
        (delete-other-windows)
        (let* ((buf (rsr/agent-keel-test--attached "t1" '((?o . "\e[?1004h"))))
               (focus t))
          (cl-letf (((symbol-function 'frame-focus-state) (lambda (&rest _) focus)))
            ;; Shown and selected, then another window selected.
            (set-window-buffer (selected-window) buf)
            (ghostel--focus-change)
            (select-window (split-window-right))
            (ghostel--focus-change)
            ;; Back to the pane, then the user switches to another app.
            (select-window (get-buffer-window buf))
            (ghostel--focus-change)
            (setq focus nil)
            (ghostel--focus-change))
          ;; Typing still goes through.
          (with-current-buffer buf (ghostel-send-string "x"))
          (should (rsr/agent-keel-test--wait
                   (lambda () (member "x" (rsr/agent-keel-test--input-frames "t1")))))
          (should (equal (rsr/agent-keel-test--input-frames "t1") '("x"))))))))

(defun rsr/agent-keel-test--last-size (id)
  "The last (COLS . ROWS) the fake received for ID."
  (when-let* ((s (car (last (seq-filter (lambda (x) (equal (car x) id))
                                        rsr/agent-keel-test--sizes)))))
    (cons (nth 1 s) (nth 2 s))))

(ert-deftest rsr/agent-keel-last-typed-window-wins ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (save-window-excursion
        (delete-other-windows)
        (let* ((buf (rsr/agent-keel-test--attached "t1" nil))
               (wide (selected-window))
               (narrow (progn (set-window-buffer wide buf)
                              (split-window-right))))
          (window-resize narrow (- (/ (window-total-width narrow) 2)) t)
          (should (< (window-body-width narrow) (window-body-width wide)))
          (let ((wide-size (rsr/agent-keel--window-size wide))
                (smallest (with-current-buffer buf (ghostel-window-size))))
            (should-not (equal wide-size smallest))
            ;; Typed into the wide window: its size wins over the smallest.
            (select-window wide)
            (with-current-buffer buf
              (let ((this-command 'ghostel--self-insert))
                (rsr/agent-keel--note-typing)))
            (setq rsr/agent-keel-test--sizes nil)
            (ghostel-fit-window narrow)
            (should (rsr/agent-keel-test--wait
                     (lambda () (rsr/agent-keel-test--last-size "t1"))))
            (should (equal (rsr/agent-keel-test--last-size "t1") wide-size))
            ;; Nobody typed: what ghostel passed goes through.
            (with-current-buffer buf (setq rsr/agent-keel--last-typed-window nil))
            (setq rsr/agent-keel-test--sizes nil)
            (ghostel-fit-window wide)
            (should (rsr/agent-keel-test--wait
                     (lambda () (rsr/agent-keel-test--last-size "t1"))))
            (should (equal (rsr/agent-keel-test--last-size "t1") smallest))))))))

(ert-deftest rsr/agent-keel-picker-preview-does-not-resize-the-pty ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (save-window-excursion
        (delete-other-windows)
        (let* ((pane (rsr/agent-keel-test--attached "preview" nil))
               (right (split-window-right))
               (state (rsr/agent-sessions--preview-state
                       (lambda (buffer) (set-window-buffer right buffer))))
               (sized (lambda () (rsr/agent-keel-test--last-size "preview"))))
          (funcall state 'setup nil)
          (unwind-protect
              (progn
                (funcall state 'preview pane)
                (should (eq pane (window-buffer right)))
                (ghostel--adjust-displayed-sizes (selected-frame))
                (should-not (rsr/agent-keel-test--wait sized 0.15)))
            (funcall state 'exit nil)
            (funcall state 'return nil))
          (should-not (get-buffer-window pane))
          ;; The same size change after a real visit reaches the owner.
          (set-window-buffer right pane)
          (ghostel--adjust-displayed-sizes (selected-frame))
          (should (equal (rsr/agent-keel-test--wait sized)
                         (rsr/agent-keel--window-size right))))))))

(ert-deftest rsr/agent-keel-replies-do-not-mark-typing ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (save-window-excursion
        (delete-other-windows)
        (let* ((buf (rsr/agent-keel-test--attached "t1" nil))
               (other (split-window-right)))
          (set-window-buffer (selected-window) buf)
          (set-window-buffer other (get-buffer-create "*scratch*"))
          (select-window other)
          (rsr/agent-keel-test--push "t1" ?o "\e[6n")
          (should (rsr/agent-keel-test--wait
                   (lambda () (rsr/agent-keel-test--input-frames "t1"))))
          (should-not (buffer-local-value 'rsr/agent-keel--last-typed-window buf)))))))

(ert-deftest rsr/agent-keel-detach-on-kill-keeps-fake-terminal ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let ((buf (rsr/agent-keel-test--attached "t1" nil)))
        (should (rsr/agent-keel-test--viewers-of "t1"))
        (let ((kill-buffer-query-functions nil)) (kill-buffer buf))
        (should (rsr/agent-keel-test--wait
                 (lambda () (null (rsr/agent-keel-test--viewers-of "t1")))))
        (should-not (seq-find (lambda (r) (equal (alist-get 'op r) "kill"))
                              rsr/agent-keel-test--requests))
        (should (rsr/agent-keel-test--term "t1"))))))

(defun rsr/agent-keel-test--drop (id)
  "Close every viewer of ID from the owner's side, as a full queue does."
  (mapc #'delete-process (rsr/agent-keel-test--viewers-of id)))

(ert-deftest rsr/agent-keel-dropped-connection-reconnects ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((buf (rsr/agent-keel-test--attached "t1" '((?o . "kept\r\n"))))
             (old (buffer-local-value 'rsr/agent-keel--proc buf)))
        (rsr/agent-keel-test--drop "t1")
        (should (rsr/agent-keel-test--wait
                 (lambda () (and (rsr/agent-keel-test--viewers-of "t1")
                                 (not (buffer-local-value 'rsr/agent-keel--replaying buf))))))
        (with-current-buffer buf
          (should-not (eq rsr/agent-keel--proc old))
          (should (process-live-p rsr/agent-keel--proc))
          (should-not rsr/agent-keel--exit)
          (should ghostel--pty-out-function)
          (should rsr/agent-keel-pane-mode)
          (should (memq #'rsr/agent-keel--on-detach kill-buffer-hook))
          (should-not ghostel-notification-functions))
        ;; The replay went into a reset terminal, not after the old screen.
        (let ((text (rsr/agent-keel-test--text buf)))
          (should (= 2 (length (split-string text "kept")))))
        (with-current-buffer buf (ghostel-send-string "ls\r"))
        (should (rsr/agent-keel-test--wait
                 (lambda () (member '("t1" . "ls\r") rsr/agent-keel-test--inputs))))))))

(ert-deftest rsr/agent-keel-send-to-dropped-pane-is-never-lost ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
             (id (buffer-local-value 'rsr/agent-keel--id buf)))
        ;; The drop happens while the owner cannot be reached: no new connection.
        (let ((rsr/agent-keel-socket (expand-file-name "dead.sock" dir)))
          (rsr/agent-keel-test--drop id)
          (rsr/agent-keel-test--wait #'ignore 0.3)
          (should-not (process-live-p (buffer-local-value 'rsr/agent-keel--proc buf)))
          ;; A send that cannot reach the terminal says so.
          (should-error (rsr/agent-sessions--terminal-send buf "lost")
                        :type 'rsr/agent-keel-error))
        ;; Reachable again: a send reconnects first, and arrives.
        (rsr/agent-sessions--terminal-send buf "echo hi")
        (should (rsr/agent-keel-test--wait
                 (lambda () (member (cons id "echo hi") rsr/agent-keel-test--inputs))))
        (should-not (member (cons id "lost") rsr/agent-keel-test--inputs))
        ;; The sync reconnects a dropped pane too.
        (let ((rsr/agent-keel-socket (expand-file-name "dead.sock" dir)))
          (rsr/agent-keel-test--drop id)
          (rsr/agent-keel-test--wait #'ignore 0.3))
        (should-not (rsr/agent-keel-test--viewers-of id))
        (rsr/agent-keel--sync)
        (should (rsr/agent-keel-test--wait
                 (lambda () (rsr/agent-keel-test--viewers-of id))))
        (should (= 1 (length (seq-filter
                              (lambda (b) (equal (buffer-local-value 'rsr/agent-keel--id b) id))
                              (rsr/agent-keel--panes)))))))))

(ert-deftest rsr/agent-keel-fake-speaks-the-protocol ()
  (rsr/agent-keel-test--with-fake-owner
    (rsr/agent-keel-test--add-terminal "t1")
    ;; An unknown key is a bad request, not ignored.
    (should-error (rsr/agent-keel--call '((op . "list") (verbose . t)))
                  :type 'rsr/agent-keel-error)
    (should (rsr/agent-keel--call '((op . "kill") (id . "t1") (forget . t))))
    (should-not (rsr/agent-keel-list))))

;;; Claude's composer in a pane

(defun rsr/agent-keel-test--composer-receptive-p (composer &optional id)
  "Whether mail may enter a pane whose Claude composer draws COMPOSER.
COMPOSER is the bytes Claude writes after its `❯' prompt; ID names the
fake's terminal, \"t1\" by default."
  (let ((buf (rsr/agent-keel-test--attached
              (or id "t1") `((?s . "[40,10]")
                     (?o . ,(encode-coding-string
                             (concat "\e[H\e[2J" (make-string 30 ?─) "\r\n"
                                     "❯ " composer "\r\n"
                                     (make-string 30 ?─) "\r\n"
                                     " ctx:5%")
                             'utf-8))))))
    (rsr/agent-orchestration--claude-receptive-composer-p
     (list :agent-type "claude" :buffer buf))))

(ert-deftest rsr/agent-keel-composer-suggestion-only-is-empty ()
  ;; The bytes of a suggestion a real Claude (2.1.309) drew: SGR 2 on the
  ;; default colour, which ghostel turns into a blended :foreground.
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (should (rsr/agent-keel-test--composer-receptive-p
               "\e[2mAppend the word beta to notes.txt\e[22m")))))

(ert-deftest rsr/agent-keel-composer-suggestion-follows-the-theme ()
  ;; The blend is of `ghostel-default''s colours, whatever the theme sets.
  (rsr/agent-keel-test--with-ghostel
    (let ((fg (face-attribute 'ghostel-default :foreground))
          (bg (face-attribute 'ghostel-default :background)))
      (unwind-protect
          (progn
            (set-face-attribute 'ghostel-default nil
                                :foreground "#d0c0b0" :background "#102030")
            (rsr/agent-keel-test--with-fake-owner
              (should (rsr/agent-keel-test--composer-receptive-p
                       "\e[2mAppend the word beta to notes.txt\e[22m"))
              (should-not (rsr/agent-keel-test--composer-receptive-p
                           "run the \e[2mtests\e[22m" "t2"))))
        (set-face-attribute 'ghostel-default nil :foreground fg :background bg)))))

(ert-deftest rsr/agent-keel-composer-suggestion-over-two-lines-is-empty ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (should (rsr/agent-keel-test--composer-receptive-p
               "\e[2mAppend the word beta to notes.txt\r\n  and then read it back\e[22m")))))

(ert-deftest rsr/agent-keel-composer-empty-is-empty ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (should (rsr/agent-keel-test--composer-receptive-p "")))))

(ert-deftest rsr/agent-keel-composer-typed-text-is-a-draft ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (should-not (rsr/agent-keel-test--composer-receptive-p "run the tests")))))

(ert-deftest rsr/agent-keel-composer-typed-then-suggestion-is-a-draft ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (should-not (rsr/agent-keel-test--composer-receptive-p
                   "run the \e[2mtests\e[22m")))))

(ert-deftest rsr/agent-keel-composer-other-grey-is-a-draft ()
  ;; Only ghostel's own blend reads as faint: a grey drawn in a colour of its
  ;; own, or faint on a colour of its own, is not recognised and still holds.
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (should-not (rsr/agent-keel-test--composer-receptive-p
                   "\e[38;2;165;165;164mlooks almost faint\e[39m"))
      (should-not (rsr/agent-keel-test--composer-receptive-p
                   "\e[2;38;5;240mfaint on a colour\e[0m" "t2")))))

;;; Opening a terminal

(defun rsr/agent-keel-test--repo (parent)
  "Make a directory `myrepo' holding a `.git' directory in PARENT; return it."
  (let ((repo (file-name-as-directory (expand-file-name "myrepo" parent))))
    (make-directory (expand-file-name ".git" repo) t)
    repo))

(defun rsr/agent-keel-test--starts ()
  "The `start' requests the fake received, oldest first."
  (seq-filter (lambda (r) (equal (alist-get 'op r) "start"))
              rsr/agent-keel-test--requests))

(defun rsr/agent-keel-test--open (repo)
  "Open a terminal in REPO through the dashboard's entry; return it replayed."
  (let ((buf (save-window-excursion (rsr/agent-sessions--create-terminal repo))))
    (should (rsr/agent-keel-test--wait
             (lambda () (not (buffer-local-value 'rsr/agent-keel--replaying buf)))))
    buf))

(defun rsr/agent-keel-test--open-env (repo)
  "Open a terminal in REPO; return its start request's `env', string keys."
  (rsr/agent-keel-test--open repo)
  (mapcar (lambda (kv) (cons (symbol-name (car kv)) (cdr kv)))
          (alist-get 'env (car (last (rsr/agent-keel-test--starts))))))

(ert-deftest rsr/agent-keel-open-starts-registers-and-logs ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((repo (rsr/agent-keel-test--repo dir))
               (buf (save-window-excursion
                      (let ((b (rsr/agent-sessions--create-terminal repo)))
                        (should (get-buffer-window b t))
                        b)))
               (id (buffer-local-value 'rsr/agent-session-id buf))
               (starts (rsr/agent-keel-test--starts))
               (start (car starts)))
          (should (rsr/agent-keel-pane-p buf))
          (should (equal (buffer-name buf) "myrepo-keel"))
          (should (= 1 (length starts)))
          (should (equal (alist-get 'id start) id))
          (should (equal (file-name-as-directory (alist-get 'cwd start)) repo))
          (should (equal (alist-get 'cmd start)
                         (list (or (getenv "SHELL") "/bin/zsh") "-l")))
          (should (eq (gethash id rsr/agent-session-id->buffer) buf))
          (should (equal (sqlite-select (rsr/agent-sessions--db)
                                        "SELECT emacs_sid FROM sessions WHERE closed_at IS NULL")
                         (list (list id))))
          (should (equal (sqlite-select (rsr/agent-sessions--db)
                                        "SELECT owner_id, id, group_name FROM keel_terminals")
                         (list (list id id "myrepo"))))
          (let ((entry (seq-find (lambda (e) (equal (plist-get e :id) id))
                                 (rsr/agent-sessions--live-entries))))
            (should entry)
            (should (eq (plist-get (plist-get entry :session) :agent-type) 'keel))))))))

(ert-deftest rsr/agent-keel-open-environment ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((process-environment
              (append '("CLAUDECODE=1" "CLAUDE_CODE_CHILD_SESSION=1" "TMUX=/x,1,2"
                        "TMUX_PANE=%3" "EMACS_AGENT_ROLE=worker"
                        "EMACS_AGENT_COORDINATOR=9-9" "EXPLORE_SLUG=s" "LAUNCH_SKILL=k"
                        "EMACS_SOCKET_NAME=/nope" "HOME=/home/keel-test"
                        "PATH=/usr/bin:/bin")
                      process-environment))
             (server-socket-dir "/tmp/x")
             (server-name "s")
             (server-use-tcp nil)
             (rsr/agent-sessions--extra-terminal-env nil)
             (env (rsr/agent-keel-test--open-env (rsr/agent-keel-test--repo dir)))
             (id (alist-get 'id (car (rsr/agent-keel-test--starts)))))
        (should (equal (cdr (assoc "EMACS_AGENT_SESSION_ID" env)) id))
        (should (assoc "AGENT_DEFAULT" env))
        (should (string-prefix-p rsr/agent-sessions--bin-dir (cdr (assoc "PATH" env))))
        (should (equal (cdr (assoc "TERM" env)) "xterm-256color"))
        (should (equal (cdr (assoc "INSIDE_EMACS" env)) "ghostel"))
        (should (equal (cdr (assoc "EMACS_AGENT_SPOOL" env))
                       rsr/agent-sessions-spool-directory))
        (should (equal (cdr (assoc "HOME" env)) "/home/keel-test"))
        (dolist (name '("CLAUDECODE" "CLAUDE_CODE_CHILD_SESSION" "TMUX" "TMUX_PANE"
                        "EMACS_AGENT_ROLE" "EMACS_AGENT_COORDINATOR" "EXPLORE_SLUG"
                        "LAUNCH_SKILL"))
          (should-not (assoc name env)))
        (should (equal (cdr (assoc "EMACS_SOCKET_NAME" env)) "/tmp/x/s"))))))

(ert-deftest rsr/agent-keel-open-with-extra-env ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((rsr/agent-sessions--extra-terminal-env
              '("EMACS_AGENT_ROLE=worker" "EMACS_AGENT_COORDINATOR=1-1"))
             (env (rsr/agent-keel-test--open-env (rsr/agent-keel-test--repo dir))))
        (should (equal (cdr (assoc "EMACS_AGENT_ROLE" env)) "worker"))
        (should (equal (cdr (assoc "EMACS_AGENT_COORDINATOR" env)) "1-1"))))))

(ert-deftest rsr/agent-keel-send-and-paste-reach-the-owner ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
             (id (buffer-local-value 'rsr/agent-keel--id buf)))
        (rsr/agent-sessions--terminal-send buf "claude --resume x")
        (should (rsr/agent-keel-test--wait
                 (lambda () (= 2 (length (rsr/agent-keel-test--input-frames id))))))
        (should (equal (rsr/agent-keel-test--input-frames id)
                       '("claude --resume x" "\r")))
        ;; A shell turns bracketed paste on; without it ghostel sends \r for \n.
        (rsr/agent-keel-test--push id ?o "\e[?2004h")
        (rsr/agent-keel-test--wait #'ignore 0.2)
        (rsr/agent-sessions--terminal-paste buf "a\nb")
        (should (rsr/agent-keel-test--wait
                 (lambda () (= 3 (length (rsr/agent-keel-test--input-frames id))))))
        (should (string-search "a\nb" (nth 2 (rsr/agent-keel-test--input-frames id))))
        (rsr/agent-orchestration--terminal-input buf "\e[13;2u")
        (should (rsr/agent-keel-test--wait
                 (lambda () (= 4 (length (rsr/agent-keel-test--input-frames id))))))
        (should (equal (nth 3 (rsr/agent-keel-test--input-frames id)) "\e[13;2u"))))))

;; The owner writes what it is given to the pty at once.  Text and Enter
;; in one read look like a paste to a TUI such as Claude, which then takes
;; Enter as a newline, so the two are written apart.
(ert-deftest rsr/agent-keel-send-writes-enter-apart-from-the-text ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
             (sent nil)
             (orig (symbol-function 'rsr/agent-keel--frame)))
        (cl-letf (((symbol-function 'rsr/agent-keel--frame)
                   (lambda (proc type payload)
                     (when (eq type ?i) (push (cons (float-time) payload) sent))
                     (funcall orig proc type payload))))
          (rsr/agent-sessions--terminal-send buf "hello"))
        (setq sent (nreverse sent))
        (should (equal (mapcar #'cdr sent) '("hello" "\r")))
        (should (>= (- (car (nth 1 sent)) (car (nth 0 sent)))
                    rsr/agent-keel-enter-delay))))))

(ert-deftest rsr/agent-keel-open-unreachable-is-a-user-error ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((repo (rsr/agent-keel-test--repo dir))
             (rsr/agent-keel-socket (expand-file-name "dead.sock" dir))
             (before (buffer-list))
             (err (should-error
                   (save-window-excursion (rsr/agent-sessions--create-terminal repo))
                   :type 'user-error)))
        (should (string-search "not reachable" (cadr err)))
        (should-not (seq-difference (buffer-list) before))))))

(ert-deftest rsr/agent-keel-silent-open-does-not-show ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((rsr/agent-sessions--open-options '(:silent t))
             (buf (rsr/agent-sessions--create-terminal (rsr/agent-keel-test--repo dir))))
        (should (rsr/agent-keel-pane-p buf))
        (should-not (get-buffer-window-list buf nil t))))))

(ert-deftest rsr/agent-keel-foreground-uses-owner-pid ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir))))
        (with-current-buffer buf (setq rsr/agent-keel--pid (emacs-pid)))
        (let ((groups (rsr/agent-sessions--foreground-groups buf)))
          (should (consp groups))
          (should (cdr groups))
          (should (equal (cdr groups)
                         (alist-get 'pgrp (process-attributes (emacs-pid))))))))))

(ert-deftest rsr/agent-keel-migration-counts-panes ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((repo (rsr/agent-keel-test--repo dir))
             (buf (rsr/agent-keel-test--open repo))
             (terms (rsr/agent-sessions--migration-terminals repo)))
        (should (= 1 (length terms)))
        (should (eq (plist-get (car terms) :buffer) buf))
        (should (equal (file-name-as-directory (plist-get (car terms) :dir)) repo))
        (should (eq (plist-get (car terms) :backend) 'ghostel))))))

(ert-deftest rsr/agent-keel-open-never-reuses-a-known-id ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((rsr/agent-session-counter 0)
               (pid (emacs-pid))
               (stale (format "%d-1" pid))
               (live (format "%d-2" pid))
               (alias (format "%d-3" pid)))
          ;; An earlier Emacs with this pid left terminal 1 in the map and
          ;; terminal 2 running under the owner; 3 is another pane's alias.
          (sqlite-execute (rsr/agent-keel--db-ensure)
                          "INSERT INTO keel_terminals (owner_id, id, updated_at)
                           VALUES ('k-old', ?, 0)" (list stale))
          (rsr/agent-keel-test--add-terminal live)
          (puthash alias (get-buffer-create "*keel-alias*") rsr/agent-session-id->buffer)
          (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
                 (id (buffer-local-value 'rsr/agent-session-id buf)))
            (should-not (member id (list stale live alias)))
            (should (equal (buffer-local-value 'rsr/agent-keel--id buf) id))
            (should (equal (alist-get 'EMACS_AGENT_SESSION_ID
                                      (alist-get 'env (car (last (rsr/agent-keel-test--starts)))))
                           id))
            ;; An ended terminal's pid may be reused: it is no longer ours.
            (rsr/agent-keel-test--push id ?x "0")
            (should (rsr/agent-keel-test--wait
                     (lambda () (buffer-local-value 'rsr/agent-keel--exit buf))))
            (should-not (buffer-local-value 'rsr/agent-keel--pid buf)))
          (remhash alias rsr/agent-session-id->buffer))))))

(ert-deftest rsr/agent-keel-owner-id-map ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
             (id (buffer-local-value 'rsr/agent-session-id buf)))
        (should (equal (rsr/agent-keel--owner-id-for id) id))
        (should (equal (plist-get (rsr/agent-keel--recorded id) :id) id))
        (with-current-buffer buf (setq-local rsr/agent-session-id "new-1"))
        (rsr/agent-keel--record buf)
        (should (equal (rsr/agent-keel--owner-id-for "new-1") id))
        (should-not (rsr/agent-keel--owner-id-for id))
        (should (equal (sqlite-select (rsr/agent-sessions--db)
                                      "SELECT count(*) FROM keel_terminals")
                       '((1))))
        (remhash id rsr/agent-session-id->buffer)))))

(defun rsr/agent-keel-test--set-cwd (id cwd)
  "Make the fake report CWD as terminal ID's directory, as after a `cd'."
  (let ((tm (seq-find (lambda (tm) (equal (alist-get 'id tm) id))
                      rsr/agent-keel-test--terminals)))
    (setf (alist-get 'cwd tm) cwd)))

;; The sync learns a `cd' only once a minute; exit and a layout save ask.
(ert-deftest rsr/agent-keel-exit-and-layout-save-record-the-owners-cwd ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
             (id (buffer-local-value 'rsr/agent-keel--id buf))
             (there (make-temp-file "keel-cd-" t))
             (later (make-temp-file "keel-cd-" t)))
        (unwind-protect
            (progn
              (rsr/agent-keel-test--set-cwd id there)
              (rsr/agent-keel--record-all)
              (should (equal (file-name-as-directory
                              (plist-get (rsr/agent-keel--recorded id) :cwd))
                             (file-name-as-directory there)))
              (should (equal (buffer-local-value 'default-directory buf)
                             (file-name-as-directory there)))
              (rsr/agent-keel-test--set-cwd id later)
              (rsr/agent-keel--layout-save-now)
              (should (equal (file-name-as-directory
                              (plist-get (rsr/agent-keel--recorded id) :cwd))
                             (file-name-as-directory later))))
          (delete-directory there)
          (delete-directory later)
          (remhash (buffer-local-value 'rsr/agent-session-id buf)
                   rsr/agent-session-id->buffer))))))

;;; Kill, detach and the ended terminal

(defun rsr/agent-keel-test--kills ()
  "The `kill' requests the fake received, oldest first."
  (seq-filter (lambda (r) (equal (alist-get 'op r) "kill"))
              rsr/agent-keel-test--requests))

(defun rsr/agent-keel-test--closed (id)
  "The (closed_at close_reason) row of the session ID."
  (car (sqlite-select (rsr/agent-sessions--db)
                      "SELECT closed_at, close_reason FROM sessions WHERE emacs_sid = ?"
                      (list id))))

(ert-deftest rsr/agent-keel-kill-ends-and-forgets ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t)))
            (kill-buffer buf))
          (let ((kills (rsr/agent-keel-test--kills)))
            (should (= 1 (length kills)))
            (should (equal (alist-get 'id (car kills)) id))
            (should (eq (alist-get 'forget (car kills)) t)))
          (should (equal (cadr (rsr/agent-keel-test--closed id)) "killed"))
          (should-not (rsr/agent-workspace--member (rsr/agent-keel--owner-key id)))
          (should-not rsr/agent-workspace-current))))))

(ert-deftest rsr/agent-workspace-lifecycle-cancel-close-keeps-member ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
             (member (rsr/agent-workspace--buffer-member buf)))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (signal 'quit nil))))
          (should (eq 'cancelled (condition-case nil (kill-buffer buf) (quit 'cancelled)))))
        (should (buffer-live-p buf))
        (should (equal member (rsr/agent-workspace--buffer-member buf)))
        (should-not (rsr/agent-keel-test--kills))))))

(ert-deftest rsr/agent-keel-detach-keeps-terminal-and-identity ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (puthash id '(:status running :agent-session-id "sid-1") rsr/agent-sessions)
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
            (kill-buffer buf))
          (should-not (buffer-live-p buf))
          (should (null (rsr/agent-keel-test--kills)))
          (should (null (car (rsr/agent-keel-test--closed id))))
          (should (rsr/agent-workspace--member (rsr/agent-keel--owner-key id)))
          (should-not (gethash id rsr/agent-sessions))
          (should-not (eq (gethash id rsr/agent-session-id->buffer) buf))
          ;; The terminal is taken up again at once, as a hidden pane.
          (should (rsr/agent-keel-test--wait
                   (lambda () (rsr/agent-keel--buffer-for-owner-id id))))
          (let ((again (rsr/agent-keel--buffer-for-owner-id id)))
            (should-not (eq again buf))
            (should (equal (plist-get (rsr/agent-keel--recorded id) :id)
                           (buffer-local-value 'rsr/agent-session-id again)))))))))

(ert-deftest rsr/agent-keel-detach-leaves-one-open-row-and-no-alias ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf))
               (rsr/agent-sessions--last-focused-buffer buf))
          ;; Detached once already: it carries an earlier id as an alias.
          (with-current-buffer buf (setq-local rsr/agent-session--previous-id "old-1"))
          (puthash "old-1" buf rsr/agent-session-id->buffer)
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
            (kill-buffer buf))
          (should-not (gethash "old-1" rsr/agent-session-id->buffer))
          (should-not (eq rsr/agent-sessions--last-focused-buffer buf))
          (should (rsr/agent-keel-test--wait
                   (lambda () (rsr/agent-keel--buffer-for-owner-id id))))
          ;; One terminal, one open row in the log.
          (should (equal (sqlite-select (rsr/agent-sessions--db)
                                        "SELECT count(*) FROM sessions WHERE closed_at IS NULL")
                         '((1))))
          (should (equal (cadr (rsr/agent-keel-test--closed id)) "superseded")))))))

(defun rsr/agent-keel-test--hook (id event &optional sid)
  "Deliver hook EVENT of a Claude with session SID to terminal ID."
  (let ((file (make-temp-file "keel-hook-")))
    (with-temp-file file
      (insert (json-serialize
               (let ((payload (make-hash-table :test 'equal)))
                 (puthash "hook_event_name" event payload)
                 (puthash "session_id" (or sid "sid-1") payload)
                 payload))))
    (cl-letf (((symbol-function 'rsr/agent-sessions--detect-parent) #'ignore)
              ((symbol-function 'rsr/agent-orchestration-deliver) #'ignore)
              ((symbol-function 'rsr/agent-sessions--refresh-if-visible) #'ignore)
              ((symbol-function 'rsr/agent-sessions--schedule-hook-refresh) #'ignore))
      (rsr/agent-hook-notify id "claude" file))))

(ert-deftest rsr/agent-keel-hook-status-is-recorded-at-once ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (rsr/agent-keel-test--hook id "UserPromptSubmit")
          (should (equal (plist-get (rsr/agent-keel--recorded id) :status) "running"))
          (rsr/agent-keel-test--hook id "Stop")
          ;; What a crash right now would bring back.
          (let ((rec (rsr/agent-keel--recorded id)))
            (should (equal (plist-get rec :status)
                           (format "%s" (plist-get (gethash id rsr/agent-sessions) :status))))
            (should-not (equal (plist-get rec :status) "running"))
            (should (equal (plist-get rec :last-event) "Stop"))))))))

(ert-deftest rsr/agent-keel-hook-after-detach-reaches-the-adopted-pane ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (rsr/agent-keel-test--hook id "UserPromptSubmit")
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
            (kill-buffer buf))
          (should (rsr/agent-keel-test--wait
                   (lambda () (rsr/agent-keel--buffer-for-owner-id id))))
          (let* ((again (rsr/agent-keel--buffer-for-owner-id id))
                 (new-id (buffer-local-value 'rsr/agent-session-id again)))
            (should (eq (plist-get (gethash new-id rsr/agent-sessions) :status) 'running))
            ;; The agent finishes; its hook still carries the old id.
            (rsr/agent-keel-test--hook id "Stop")
            (should (equal (plist-get (gethash new-id rsr/agent-sessions) :last-event)
                           "Stop"))
            (should (equal (plist-get (rsr/agent-keel--recorded id) :last-event)
                           "Stop"))))))))

(ert-deftest rsr/agent-keel-programmatic-kill-ends ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (let ((kill-buffer-query-functions nil)) (kill-buffer buf))
          (let ((kills (rsr/agent-keel-test--kills)))
            (should (= 1 (length kills)))
            (should (eq (alist-get 'forget (car kills)) t)))
          (should (equal (cadr (rsr/agent-keel-test--closed id)) "killed")))))))

(ert-deftest rsr/agent-keel-ended-pane-forgets-on-kill ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (rsr/agent-keel-test--push id ?x "0")
          (should (rsr/agent-keel-test--wait
                   (lambda () (buffer-local-value 'rsr/agent-keel--exit buf))))
          (should (string-search "exited 0"
                                 (with-current-buffer buf (rsr/agent-keel--mode-line))))
          (cl-letf (((symbol-function 'y-or-n-p)
                     (lambda (&rest _) (error "asked"))))
            (kill-buffer buf))
          (let ((kills (rsr/agent-keel-test--kills)))
            (should (= 1 (length kills)))
            (should (eq (alist-get 'forget (car kills)) t))))))))

;;; Reattach, adopt, the sync timer and the instance id

(defun rsr/agent-keel-test--log-row (emacs-sid agent-sid worktree title)
  "Insert a closed `sessions' row as an earlier Emacs would have left it."
  (sqlite-execute (rsr/agent-sessions--db)
                  "INSERT INTO sessions (emacs_sid, agent_sid, agent_type, worktree,
                     label, title, opened_at, closed_at, close_reason)
                   VALUES (?, ?, 'claude', ?, 'wt', ?, ?, ?, 'emacs-exit')"
                  (list emacs-sid agent-sid worktree title
                        (rsr/agent-sessions--now) (rsr/agent-sessions--now))))

(defun rsr/agent-keel-test--add-terminal-in (id cwd)
  "Add a running terminal ID in CWD to the fake."
  (rsr/agent-keel-test--add-terminal id)
  (rsr/agent-keel-test--update id 'cwd cwd)
  (rsr/agent-keel-test--update id 'start_dir cwd))

(defun rsr/agent-keel-test--replayed (bufs)
  "Wait until every pane in BUFS has replayed; return BUFS."
  (should (rsr/agent-keel-test--wait
           (lambda () (seq-every-p (lambda (b) (not (buffer-local-value
                                                     'rsr/agent-keel--replaying b)))
                                   bufs))))
  bufs)

(defun rsr/agent-keel-test--first-reattach (wt)
  "The logged terminal 99999-7 in WT, reattached; return its pane."
  (rsr/agent-keel-test--log-row "99999-7" "sid-a" wt "planning")
  (sqlite-execute (rsr/agent-keel--db-ensure)
                  "INSERT INTO keel_terminals (owner_id, id, status, last_event, updated_at)
                   VALUES ('99999-7', '99999-7', 'needs-attention', 'Stop', 0)")
  (rsr/agent-keel-test--add-terminal-in "99999-7" wt)
  (let ((bufs (rsr/agent-keel-test--replayed (rsr/agent-keel-reattach))))
    (should (= 1 (length bufs)))
    (car bufs)))

(ert-deftest rsr/agent-keel-reattach-gives-logged-terminal-its-identity ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((wt (rsr/agent-keel-test--repo dir))
               (buf (rsr/agent-keel-test--first-reattach wt))
               (id (buffer-local-value 'rsr/agent-session-id buf))
               (entry (gethash id rsr/agent-sessions)))
          (should (string-match-p (format "\\`%d-[0-9]+\\'" (emacs-pid)) id))
          (should (eq (gethash "99999-7" rsr/agent-session-id->buffer) buf))
          (should (eq (gethash id rsr/agent-session-id->buffer) buf))
          (should (equal (plist-get entry :agent-session-id) "sid-a"))
          (should (equal (plist-get entry :agent-type) "claude"))
          (should (eq (plist-get entry :status) 'needs-attention))
          (should (equal (plist-get entry :last-event) "Stop"))
          (should (equal (buffer-local-value 'rsr/agent-session-title buf) "planning"))
          (should (sqlite-select (rsr/agent-sessions--db)
                                 "SELECT 1 FROM sessions WHERE emacs_sid = ?
                                     AND agent_sid = 'sid-a' AND closed_at IS NULL"
                                 (list id)))
          (should (equal (plist-get (rsr/agent-keel--recorded "99999-7") :id) id)))))))

(ert-deftest rsr/agent-keel-identity-survives-two-restarts ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((wt (rsr/agent-keel-test--repo dir))
               (buf (rsr/agent-keel-test--first-reattach wt))
               (id1 (buffer-local-value 'rsr/agent-session-id buf)))
          (with-current-buffer buf (setq-local rsr/agent-session-title "renamed"))
          (rsr/agent-sessions--log-update buf "claude" "sid-b")
          ;; The pane goes as it would with its Emacs: nothing takes it up.
          (with-current-buffer buf (setq rsr/agent-keel--detach-only t))
          (let ((kill-buffer-query-functions nil)) (kill-buffer buf))
          (rsr/agent-keel-test--cancel-timers)
          (clrhash rsr/agent-session-id->buffer)
          (clrhash rsr/agent-sessions)
          (let* ((bufs (rsr/agent-keel-test--replayed (rsr/agent-keel-reattach)))
                 (buf2 (car bufs))
                 (id2 (buffer-local-value 'rsr/agent-session-id buf2)))
            (should (= 1 (length bufs)))
            (should-not (equal id1 id2))
            (should (equal (plist-get (gethash id2 rsr/agent-sessions) :agent-session-id)
                           "sid-b"))
            (should (equal (buffer-local-value 'rsr/agent-session-title buf2) "renamed"))
            (should (eq (gethash id1 rsr/agent-session-id->buffer) buf2))
            (should (eq (gethash "99999-7" rsr/agent-session-id->buffer) buf2))
            (should (equal (plist-get (rsr/agent-keel--recorded "99999-7") :id) id2))))))))

(ert-deftest rsr/agent-keel-reattach-adopts-unknown-terminal ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let ((cwd (file-name-as-directory (make-temp-file "keel-cwd-" t))))
          (unwind-protect
              (progn
                (rsr/agent-keel-test--add-terminal-in "kfake-1" cwd)
                (rsr/agent-keel-test--replayed (rsr/agent-keel-reattach))
                (let* ((buf (rsr/agent-keel--buffer-for-owner-id "kfake-1"))
                       (id (buffer-local-value 'rsr/agent-session-id buf)))
                  (should buf)
                  (should (equal (buffer-local-value 'default-directory buf) cwd))
                  (should (string-match-p (format "\\`%d-[0-9]+\\'" (emacs-pid)) id))
                  (should (seq-find (lambda (e) (equal (plist-get e :id) id))
                                    (rsr/agent-sessions--live-entries)))
                  (should (equal (plist-get (rsr/agent-keel--recorded "kfake-1") :id) id))))
            (delete-directory cwd t)))))))

(ert-deftest rsr/agent-keel-reattach-empty-owner-is-not-unreachable ()
  (rsr/agent-keel-test--with-fake-owner
    (let ((said nil))
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) said))))
        (should-not (rsr/agent-keel-reattach))
        (should-not (seq-find (lambda (m) (string-search "not reachable" m)) said))
        (let ((rsr/agent-keel-socket "/nonexistent-keel-dir/none.sock"))
          (should-not (rsr/agent-keel-reattach)))
        (should (seq-find (lambda (m) (string-search "not reachable" m)) said))))))

(ert-deftest rsr/agent-keel-reattach-skips-live-emacs ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      ;; 88888 stands for a second Emacs that is still running.
      (cl-letf (((symbol-function 'process-attributes)
                 (lambda (pid) (and (= pid 88888) '((comm . "Emacs"))))))
        (let ((wt (rsr/agent-keel-test--repo dir)))
          (rsr/agent-keel-test--log-row "88888-5" "sid-c" wt "other")
          (rsr/agent-keel-test--add-terminal-in "88888-5" wt)
          (should-not (rsr/agent-keel-reattach))
          (should-not (rsr/agent-keel--buffer-for-owner-id "88888-5"))
          (let ((bufs (rsr/agent-keel-test--replayed (rsr/agent-keel-adopt-all))))
            (should (= 1 (length bufs)))
            (should (eq (rsr/agent-keel--buffer-for-owner-id "88888-5") (car bufs)))))))))

(ert-deftest rsr/agent-keel-sync-skips-live-emacs ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      ;; 88888 stands for a second Emacs that is still running.
      (cl-letf (((symbol-function 'process-attributes)
                 (lambda (pid) (and (= pid 88888) '((comm . "Emacs"))))))
        (let ((wt (rsr/agent-keel-test--repo dir)))
          (rsr/agent-keel-test--log-row "88888-5" "sid-c" wt "other")
          (sqlite-execute (rsr/agent-keel--db-ensure)
                          "INSERT INTO keel_terminals (owner_id, id, updated_at)
                           VALUES ('88888-5', '88888-5', 0)")
          (rsr/agent-keel-test--add-terminal-in "88888-5" wt)
          (should (rsr/agent-keel--sync))
          (should-not (rsr/agent-keel--buffer-for-owner-id "88888-5"))
          (should-not (rsr/agent-keel-test--viewers-of "88888-5"))
          (should (equal (plist-get (rsr/agent-keel--recorded "88888-5") :id) "88888-5")))))))

(ert-deftest rsr/agent-keel-sync-marks-restart-as-gone ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (rsr/agent-keel--sync)
          (should (equal rsr/agent-keel--instance "fake-1"))
          (setq rsr/agent-keel-test--instance "fake-2"
                rsr/agent-keel-test--terminals nil)
          (rsr/agent-keel--sync)
          (should (eq (buffer-local-value 'rsr/agent-keel--exit buf) 'gone))
          (should (equal (cadr (rsr/agent-keel-test--closed id)) "crash"))
          (should (equal rsr/agent-keel--instance "fake-2"))
          (should (string-search "gone" (with-current-buffer buf
                                          (rsr/agent-keel--mode-line)))))))))

(ert-deftest rsr/agent-keel-sync-unreachable-is-quiet ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir))))
          (let ((rsr/agent-keel-socket "/nonexistent-keel-dir/none.sock"))
            (should-not (rsr/agent-keel--sync)))
          (should (buffer-live-p buf))
          (should-not (buffer-local-value 'rsr/agent-keel--exit buf)))))))

(ert-deftest rsr/agent-keel-sync-records-cwd-and-title ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf)))
          (rsr/agent-keel-test--update id 'cwd "/private/tmp")
          (rsr/agent-keel-test--update id 'title "t")
          (rsr/agent-keel--sync)
          (let ((rec (rsr/agent-keel--recorded id)))
            (should (equal (plist-get rec :cwd) "/private/tmp"))
            (should (equal (plist-get rec :title) "t")))
          (should (equal (buffer-local-value 'default-directory buf) "/private/tmp/")))))))

;;; Spawning and launching

(defun rsr/agent-keel-test--env-of (start)
  "START's `env' as an alist with string keys."
  (mapcar (lambda (kv) (cons (symbol-name (car kv)) (cdr kv)))
          (alist-get 'env start)))

(ert-deftest rsr/agent-keel-launch-spawn-opens-under-keel ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((repo (rsr/agent-keel-test--repo dir))
               (parent (rsr/agent-keel-test--open repo))
               (parent-id (buffer-local-value 'rsr/agent-session-id parent))
               (owner-parent (buffer-local-value 'rsr/agent-keel--id parent))
               (before (window-buffer (selected-window)))
               result child child-id)
          (setq result
                (rsr/agent-sessions-launch-spawn
                 parent-id "" repo "review-plan" "" "review-plan: x" "claude -n x"
                 "LAUNCH_SKILL=review-plan\nEXPLORE_SLUG=x" t "brief" ""))
          (should (string-match "\\`Opened \\(\\S-+\\) \\(\\S-+\\)\\'" result))
          (setq child-id (match-string 2 result))
          (setq child (gethash child-id rsr/agent-session-id->buffer))
          (should (rsr/agent-keel-pane-p child))
          (should (equal (match-string 1 result)
                         (buffer-local-value 'rsr/agent-keel--id child)))
          (let* ((start (car (last (rsr/agent-keel-test--starts))))
                 (env (rsr/agent-keel-test--env-of start)))
            (should-not (equal (alist-get 'id start) owner-parent))
            (should (equal (cdr (assoc "LAUNCH_SKILL" env)) "review-plan"))
            (should (equal (cdr (assoc "EXPLORE_SLUG" env)) "x"))
            (should (equal (cdr (assoc "EMACS_AGENT_PARENT" env)) parent-id)))
          (let ((oid (buffer-local-value 'rsr/agent-keel--id child)))
            (should (rsr/agent-keel-test--wait
                     (lambda () (= 2 (length (rsr/agent-keel-test--input-frames oid))))))
            (should (equal (rsr/agent-keel-test--input-frames oid)
                           '("claude -n x" "\r"))))
          (should (equal (buffer-local-value 'rsr/agent-keel--group child)
                         (buffer-local-value 'rsr/agent-keel--group parent)))
          (should (eq (window-buffer (selected-window)) before)))))))

;; The backend-independent contracts of `rsr/agent-sessions-launch-spawn':
;; what `agent-launch', workflow children and explore-session rely on.

(defmacro rsr/agent-keel-test--with-launch (&rest body)
  "Run BODY with a tracked parent terminal and a work directory, on the fake owner.
Binds PARENT, PARENT-ID (its terminal id, registered with agent session id
\"parent-sid\"), WORK (a directory holding brief.md) and BRIEF, and isolates
the shared-file tables.  The parent is opened by hand, so the
`start' requests of everything else are the launches under test."
  (declare (indent 0) (debug t))
  `(rsr/agent-keel-test--with-ghostel
     (rsr/agent-keel-test--with-fake-owner
       (cl-letf (((symbol-function 'process-attributes) #'ignore))
         (let* ((rsr/agent-sessions-file-snapshot-directory
                 (make-temp-file "agent-sessions-launch-snap-" t))
                (rsr/agent-sessions--shared-files nil)
                (rsr/agent-sessions--shared-paths nil)
                (work (file-name-as-directory (make-temp-file "launch-" t)))
                (brief (expand-file-name "brief.md" work))
                (parent (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
                (parent-id (buffer-local-value 'rsr/agent-session-id parent)))
           (ignore brief)
           (with-temp-file brief (insert "# Brief\n"))
           (puthash parent-id (list :buffer parent :agent-type "claude"
                                    :agent-session-id "parent-sid" :status 'stopped)
                    rsr/agent-sessions)
           (rsr/agent-sessions--adopt-agent-id (gethash parent-id rsr/agent-sessions))
           (unwind-protect (progn ,@body)
             (remhash parent-id rsr/agent-sessions)))))))

(defun rsr/agent-keel-test--launched (reply)
  "The buffer of the terminal REPLY (\"Opened KEEL-ID TERMINAL-ID\") names."
  (should (string-match "\\`Opened \\(\\S-+\\) \\(\\S-+\\)\\'" reply))
  (gethash (match-string 2 reply) rsr/agent-session-id->buffer))

(defun rsr/agent-keel-test--parent-env (start)
  "START's `EMACS_AGENT_PARENT' value, or nil."
  (cdr (assoc "EMACS_AGENT_PARENT" (rsr/agent-keel-test--env-of start))))

(defun rsr/agent-keel-test--attachments-of (terminal-id)
  "The attachment rows of the session in terminal TERMINAL-ID, as plists."
  (rsr/agent-attachments--rows
   (list (rsr/agent-attachments--owner
          'session (rsr/agent-workspace--session-key
                    (rsr/agent-sessions--session-for-id terminal-id))))))

(ert-deftest rsr/agent-keel-launch-spawn-child-is-titled-nested-and-briefed ()
  (rsr/agent-keel-test--with-launch
    (let* ((child (rsr/agent-keel-test--launched
                   (rsr/agent-sessions-launch-spawn
                    parent-id "" work "review-plan" brief "review-plan"
                    "claude -n 'review-plan'" "LAUNCH_SKILL=review-plan")))
           (child-id (buffer-local-value 'rsr/agent-session-id child))
           (start (car (last (rsr/agent-keel-test--starts)))))
      (should (equal (rsr/agent-keel-test--parent-env start) parent-id))
      (should (equal (car (buffer-local-value 'rsr/agent-session--branched-from child))
                     "parent-sid"))
      (should (equal (buffer-local-value 'rsr/agent-session-title-override child)
                     "review-plan"))
      ;; What the child was told is a plain `file' attachment of its row,
      ;; under its one canonical spelling and not unread; only what an agent
      ;; sends is inbox.
      (let ((rows (rsr/agent-keel-test--attachments-of child-id)))
        (should (equal (mapcar (lambda (r) (plist-get r :target)) rows)
                       (list (concat "file:" (file-truename brief)))))
        (should (eq (plist-get (car rows) :kind) 'file))
        (should (eq (plist-get (car rows) :category) 'attachment))
        (should (equal (plist-get (car rows) :label) "brief"))
        (should-not (plist-get (car rows) :read-at))))))

(ert-deftest rsr/agent-keel-launch-spawn-attach-label-is-the-callers ()
  (rsr/agent-keel-test--with-launch
    (let* ((child (rsr/agent-keel-test--launched
                   (rsr/agent-sessions-launch-spawn
                    parent-id "" work "x" brief "" "claude" "" nil
                    "exploration brief")))
           (rows (rsr/agent-keel-test--attachments-of
                  (buffer-local-value 'rsr/agent-session-id child))))
      (should (equal (plist-get (car rows) :label) "exploration brief"))
      (should (eq (plist-get (car rows) :category) 'attachment))
      ;; No title given: the row keeps its own.
      (should-not (buffer-local-value 'rsr/agent-session-title-override child)))))

(ert-deftest rsr/agent-keel-launch-spawn-top-level-has-no-parent ()
  (rsr/agent-keel-test--with-launch
    (let* ((child (rsr/agent-keel-test--launched
                   (rsr/agent-sessions-launch-spawn
                    "" "" work "plan-implementation" "" "" "claude" "")))
           (start (car (last (rsr/agent-keel-test--starts)))))
      (should-not (rsr/agent-keel-test--parent-env start))
      (should-not (buffer-local-value 'rsr/agent-session--branched-from child)))))

(ert-deftest rsr/agent-keel-launch-spawn-top-level-starts-in-openers-folder ()
  "A top-level session opened from a dashboard session takes that session's
folder as its default, and is still not nested under it."
  (rsr/agent-keel-test--with-launch
    (let* ((workspace (plist-get (rsr/agent-workspace--buffer-member parent) :workspace-id))
           (folder (plist-get (rsr/agent-sessions--folder-create "Opener folder" workspace) :id))
           (_ (rsr/agent-workspace--member-set "parent-sid" workspace folder))
           (child (rsr/agent-keel-test--launched
                   (rsr/agent-sessions-launch-spawn
                    "" "" work "implement-plan" "" "" "claude" ""
                    nil "brief" parent-id)))
           (start (car (last (rsr/agent-keel-test--starts)))))
      (should-not (rsr/agent-keel-test--parent-env start))
      (should-not (buffer-local-value 'rsr/agent-session--branched-from child))
      (should (eql folder (plist-get (rsr/agent-workspace--buffer-member child) :folder-id))))))

(ert-deftest rsr/agent-workspace-landing-worker-follows-parent-not-cursor ()
  (rsr/agent-keel-test--with-launch
    (let* ((parent-ws (rsr/agent-workspace--create "Parent's work"))
           (cursor-ws (rsr/agent-workspace--create "Cursor's work"))
           (current (rsr/agent-workspace--create "Current work"))
           (folder (plist-get (rsr/agent-sessions--folder-create "Parent folder" parent-ws) :id))
           (cursor (let ((rsr/agent-workspace--landing-override (list :workspace-id cursor-ws))
                         (rsr/agent-sessions--open-options '(:silent t)))
                     (rsr/agent-sessions--create-terminal work))))
      (rsr/agent-workspace--member-set "parent-sid" parent-ws folder)
      (rsr/agent-workspace--set-current current)
      (save-window-excursion
        (set-window-buffer (selected-window) cursor)
        (let* ((screen (current-window-configuration))
               (child (rsr/agent-keel-test--launched
                       (rsr/agent-sessions-launch-spawn
                        parent-id "legacy group" work "x" "" "" "claude" "")))
               (member (rsr/agent-workspace--buffer-member child)))
          (should (= parent-ws (plist-get member :workspace-id)))
          (should (= folder (plist-get member :folder-id)))
          (should (equal "Parent's work" (buffer-local-value 'rsr/agent-keel--group child)))
          (should (eql rsr/agent-workspace-current current))
          (should (compare-window-configurations screen (current-window-configuration)))
          (should-not (get-buffer-window child)))))))

(ert-deftest rsr/agent-keel-launch-spawn-refuses-bad-requests ()
  (rsr/agent-keel-test--with-launch
    (let ((opened (length (rsr/agent-keel-test--starts)))
          (terminals (hash-table-count rsr/agent-session-id->buffer)))
      (should (string-prefix-p
               "No Emacs terminal registered"
               (rsr/agent-sessions-launch-spawn "0-0" "" work "x" "" "" "claude" "")))
      (should (string-prefix-p
               "No such directory"
               (rsr/agent-sessions-launch-spawn "" "" "/no/such/dir/" "x" "" "" "claude" "")))
      (should (string-prefix-p
               "No file to attach"
               (rsr/agent-sessions-launch-spawn
                "" "" work "x" "/no/such/brief.md" "" "claude" "")))
      (should (string-prefix-p
               "Refusing"
               (rsr/agent-sessions-launch-spawn "" "" work "x" "" "" "  " "")))
      ;; Nothing was asked of the owner, and no terminal was registered.
      (should (= opened (length (rsr/agent-keel-test--starts))))
      (should (= terminals (hash-table-count rsr/agent-session-id->buffer))))))

(ert-deftest rsr/agent-keel-orchestration-spawn-is-hidden ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-orchestration--ensure-trusted) #'ignore)
                ((symbol-function 'rsr/agent-orchestration--write-brief)
                 (lambda (&rest _) "/tmp/keel-test-brief.md")))
        (let* ((repo (rsr/agent-keel-test--repo dir))
               (coordinator (rsr/agent-keel-test--open repo))
               (coordinator-id (buffer-local-value 'rsr/agent-session-id coordinator))
               (config (current-window-configuration))
               (before (window-buffer (selected-window)))
               (result (rsr/agent-orchestration-spawn
                        coordinator-id "claude" repo "do the thing" "" "")))
          (should (string-prefix-p "Spawned" result))
          (string-match "\\`Spawned \\(\\S-+\\)" result)
          (let* ((worker (gethash (match-string 1 result) rsr/agent-session-id->buffer))
                 (env (rsr/agent-keel-test--env-of
                       (car (last (rsr/agent-keel-test--starts))))))
            (should (rsr/agent-keel-pane-p worker))
            (should (equal (cdr (assoc "EMACS_AGENT_ROLE" env)) "worker"))
            (should (equal (cdr (assoc "EMACS_AGENT_COORDINATOR" env)) coordinator-id))
            (should (equal (buffer-local-value 'rsr/agent-orchestration-coordinator worker)
                           coordinator-id)))
          (should (eq (window-buffer (selected-window)) before))
          (should (compare-window-configurations config (current-window-configuration))))))))

;;; The record

(ert-deftest rsr/agent-keel-record-has-ended-and-instance ()
  (rsr/agent-keel-test--with-fake-owner
    (let ((db (rsr/agent-sessions--db)))
      (sqlite-execute db "CREATE TABLE keel_terminals (
  owner_id TEXT PRIMARY KEY, id TEXT NOT NULL, group_name TEXT, cwd TEXT,
  title TEXT, status TEXT, last_event TEXT, updated_at INTEGER NOT NULL)")
      (sqlite-execute db "CREATE TABLE keel_layouts (
  group_name TEXT NOT NULL, arrangement INTEGER NOT NULL,
  current INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL,
  updated_at INTEGER NOT NULL, PRIMARY KEY (group_name, arrangement))")
      (sqlite-execute db "INSERT INTO keel_layouts VALUES ('g', 1, 1, 's', 1)")
      (sqlite-execute db "INSERT INTO keel_terminals (owner_id, id, updated_at)
                          VALUES ('o1', 'o1', 1)")
      (setq rsr/agent-keel--db-ensured nil)
      (rsr/agent-keel--db-ensure)
      (let ((cols (mapcar #'car (sqlite-select
                                 db "SELECT name FROM pragma_table_info('keel_terminals')"))))
        (should (member "ended" cols))
        (should (member "instance" cols)))
      (let ((row (rsr/agent-keel--recorded "o1")))
        (should (eql (plist-get row :ended) 0))
        (should-not (plist-get row :instance)))
      (should-not (sqlite-select
                   db "SELECT 1 FROM sqlite_master WHERE name = 'keel_layouts'")))))

(ert-deftest rsr/agent-keel-record-writes-the-instance ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-list)
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (oid (buffer-local-value 'rsr/agent-keel--id buf)))
          (rsr/agent-keel--record buf)
          (should (equal (plist-get (rsr/agent-keel--recorded oid) :instance) "fake-1"))
          (let ((rsr/agent-keel--instance nil))
            (rsr/agent-keel--record buf))
          (should (equal (plist-get (rsr/agent-keel--recorded oid) :instance) "fake-1")))))))

(ert-deftest rsr/agent-keel-exit-marks-the-record-ended ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (oid (buffer-local-value 'rsr/agent-keel--id buf)))
          (should (eql (plist-get (rsr/agent-keel--recorded oid) :ended) 0))
          (rsr/agent-keel-test--end oid 0)
          (should (rsr/agent-keel-test--wait
                   (lambda () (buffer-local-value 'rsr/agent-keel--exit buf))))
          (should (eql (plist-get (rsr/agent-keel--recorded oid) :ended) 1))
          ;; A later record of the same pane keeps the process ended, but
          ;; reconciling an owner without that terminal still keeps the row.
          (rsr/agent-keel--record buf)
          (should (eql (plist-get (rsr/agent-keel--recorded oid) :ended) 1))
          (should (rsr/agent-workspace--member (rsr/agent-keel--owner-key oid)))
          (rsr/agent-keel--reconcile-records nil t)
          (should (rsr/agent-keel--lost-for-owner oid)))))))

(ert-deftest rsr/agent-keel-mark-ended-runs-the-ended-hook ()
  (rsr/agent-keel-test--with-fake-owner
    (let ((seen nil)
          (rsr/agent-keel-ended-functions nil))
      (add-hook 'rsr/agent-keel-ended-functions (lambda (id) (push id seen)))
      (rsr/agent-keel--mark-ended "o1")
      (should (equal seen '("o1"))))
    ;; A defvar after an add-hook keeps the hook: the load order Track A relies on.
    (let ((v 'rsr/agent-keel-test--hook))
      (add-hook v #'ignore)
      (eval `(defvar ,v nil))
      (should (equal (symbol-value v) '(ignore))))))

(ert-deftest rsr/agent-keel-kill-marks-the-record-ended ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (oid (buffer-local-value 'rsr/agent-keel--id buf))
               (kept (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (kept-oid (buffer-local-value 'rsr/agent-keel--id kept)))
          (let ((kill-buffer-query-functions nil))
            (with-current-buffer buf (setq rsr/agent-keel--detach-only nil))
            (kill-buffer buf)
            (with-current-buffer kept (setq rsr/agent-keel--detach-only t))
            (kill-buffer kept))
          (should (eql (plist-get (rsr/agent-keel--recorded oid) :ended) 1))
          (should (= 1 (length (rsr/agent-keel-test--kills))))
          (should (eql (plist-get (rsr/agent-keel--recorded kept-oid) :ended) 0)))))))

;;; Lost terminals

(defun rsr/agent-keel-test--keel-row (owner-id instance &optional group cwd)
  "Insert OWNER-ID's `keel_terminals' row, its own dashboard id, under INSTANCE."
  (sqlite-execute (rsr/agent-keel--db-ensure)
                  "INSERT INTO keel_terminals
                     (owner_id, id, group_name, cwd, updated_at, instance)
                   VALUES (?, ?, ?, ?, ?, ?)"
                  (list owner-id owner-id group cwd (truncate (float-time)) instance)))

(defun rsr/agent-keel-test--ended-row (emacs-sid agent-sid title reason)
  "Insert a `sessions' row for EMACS-SID closed for REASON."
  (sqlite-execute (rsr/agent-sessions--db)
                  "INSERT INTO sessions (emacs_sid, agent_sid, agent_type, worktree,
                     repo, label, title, opened_at, closed_at, close_reason)
                   VALUES (?, ?, ?, '/private/tmp', 'r', 'wt', ?, ?, ?, ?)"
                  (list emacs-sid agent-sid (and agent-sid "claude") title
                        (rsr/agent-sessions--now) (rsr/agent-sessions--now) reason)))

(defun rsr/agent-keel-test--records-v2 ()
  "Say the first start with ended records has been made."
  (rsr/agent-sessions--meta-set (rsr/agent-keel--db-ensure) "keel_records_v2" 1))

(defmacro rsr/agent-keel-test--startup-isolated (&rest body)
  "Run BODY, keeping `rsr/agent-keel-startup''s timer and hooks to itself."
  (declare (indent 0) (debug t))
  `(let ((rsr/agent-keel--sync-timer nil)
         (rsr/agent-workspace--startup-state nil)
         ;; Startup of an Emacs that is starting, not a package loaded late.
         (after-init-time nil)
         (kill-emacs-hook kill-emacs-hook)
         (window-configuration-change-hook window-configuration-change-hook))
     (unwind-protect (progn ,@body)
       (when (timerp rsr/agent-keel--sync-timer)
         (cancel-timer rsr/agent-keel--sync-timer)))))

(defun rsr/agent-keel-test--windows ()
  "Each window of the frame with its buffer."
  (mapcar (lambda (w) (cons w (window-buffer w))) (window-list nil 'never)))

(defun rsr/agent-keel-test--shown-beside-scratch (buf)
  "Show BUF in a selected window beside `*scratch*'; return the window."
  (delete-other-windows)
  (switch-to-buffer "*scratch*")
  (let ((w (split-window-right)))
    (set-window-buffer w buf)
    (select-window w)
    w))

(defun rsr/agent-keel-test--restart-owner ()
  "Restart the fake owner with no terminals, as the sync would find it."
  (rsr/agent-keel--sync)
  (setq rsr/agent-keel-test--instance "fake-2"
        rsr/agent-keel-test--terminals nil)
  (rsr/agent-keel--sync))

(ert-deftest rsr/agent-keel-first-start-marks-old-records-ended ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--startup-isolated
          (rsr/agent-keel-test--keel-row "o-a" "fake-0")
          (rsr/agent-keel-test--keel-row "o-b" nil)
          (rsr/agent-keel-startup)
          (should (eql (plist-get (rsr/agent-keel--recorded "o-a") :ended) 1))
          (should (eql (plist-get (rsr/agent-keel--recorded "o-b") :ended) 1))
          (should-not rsr/agent-keel--lost)
          (should (equal (rsr/agent-sessions--meta-get (rsr/agent-keel--db-ensure)
                                                       "keel_records_v2")
                         "1")))))))

(ert-deftest rsr/agent-keel-startup-finds-the-lost-terminals ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--emacs-alive-p)
                 (lambda (sid) (equal sid "4242-1"))))
        (rsr/agent-keel-test--startup-isolated
          (rsr/agent-keel-test--records-v2)
          (rsr/agent-keel-test--keel-row "o-lost" "fake-0" "g1" "/private/tmp")
          (rsr/agent-keel-test--ended-row "o-lost" "sid-l" "work" "crash")
          (rsr/agent-keel-test--keel-row "o-ended" "fake-1")
          (rsr/agent-keel-test--keel-row "o-live" "fake-0")
          (rsr/agent-keel-test--add-terminal "o-live")
          (rsr/agent-keel-test--keel-row "o-other" "fake-0")
          (sqlite-execute (rsr/agent-keel--db-ensure)
                          "UPDATE keel_terminals SET id = '4242-1' WHERE owner_id = 'o-other'")
          (rsr/agent-keel-test--ended-row "4242-1" "sid-o" "theirs" "crash")
          (rsr/agent-keel-startup)
          (should (= 1 (length rsr/agent-keel--lost)))
          (let ((lost (car rsr/agent-keel--lost)))
            (should (equal (plist-get lost :owner-id) "o-lost"))
            (should (eq (plist-get lost :kind) 'agent))
            (should (equal (plist-get lost :agent-sid) "sid-l"))
            (should (equal (plist-get lost :title) "work"))
            (should (equal (plist-get lost :group) "g1"))
            (should (equal (plist-get lost :cwd) "/private/tmp")))
          (should (eql (plist-get (rsr/agent-keel--recorded "o-ended") :ended) 1))
          (should (rsr/agent-keel--buffer-for-owner-id "o-live"))
          (should-not (rsr/agent-keel--lost-for-owner "o-other"))
          (should (eql (plist-get (rsr/agent-keel--recorded "o-other") :ended) 0)))))))

(ert-deftest rsr/agent-keel-first-sync-finds-the-lost-terminals-startup-could-not ()
  ;; The owner was not up yet when Emacs started.
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--startup-isolated
          (rsr/agent-keel-test--records-v2)
          (rsr/agent-keel-test--keel-row "o-lost" "fake-0" "g1" "/private/tmp")
          (cl-letf (((symbol-function 'rsr/agent-keel--call)
                     (lambda (&rest _) (error "keel: the owner is not reachable"))))
            (rsr/agent-keel-startup))
          (should-not rsr/agent-keel--lost)
          (rsr/agent-keel--sync)
          (should (equal (mapcar (lambda (l) (plist-get l :owner-id)) rsr/agent-keel--lost)
                         '("o-lost")))
          ;; Once only: a later sync under the same owner changes nothing.
          (setq rsr/agent-keel--lost nil)
          (rsr/agent-keel--sync)
          (should-not rsr/agent-keel--lost))))))

(ert-deftest rsr/agent-keel-first-sync-ends-old-records-at-a-first-start ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--startup-isolated
          (rsr/agent-keel-test--keel-row "o-a" "fake-0")
          (cl-letf (((symbol-function 'rsr/agent-keel--call)
                     (lambda (&rest _) (error "keel: the owner is not reachable"))))
            (rsr/agent-keel-startup))
          (should-not (rsr/agent-sessions--meta-get (rsr/agent-keel--db-ensure)
                                                    "keel_records_v2"))
          (rsr/agent-keel--sync)
          (should (eql (plist-get (rsr/agent-keel--recorded "o-a") :ended) 1))
          (should-not rsr/agent-keel--lost)
          (should (equal (rsr/agent-sessions--meta-get (rsr/agent-keel--db-ensure)
                                                       "keel_records_v2")
                         "1")))))))

(defvar rsr/agent-workspace--startup-state nil)

(defun rsr/agent-keel-test--workspace-restart (late)
  "Prove startup restores a saved file and pane; LATE delays the owner's reply."
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (rsr/agent-keel-test--startup-isolated
        (let* ((pane (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (oid (buffer-local-value 'rsr/agent-keel--id pane))
               (workspace rsr/agent-workspace-current)
               (path (expand-file-name "note.txt" dir))
               (scratch (get-buffer-create "*scratch*"))
               (replay nil)
               (rsr/agent-workspace--startup-state nil))
          (write-region "saved" nil path)
          (unwind-protect
              (save-window-excursion
                (rsr/agent-keel-test--shown-beside-scratch pane)
                (set-window-buffer (next-window) (find-file-noselect path))
                (rsr/agent-workspace--leave workspace)
                (let ((rsr/agent-keel--detach-only t)
                      (kill-buffer-query-functions nil))
                  (kill-buffer pane))
                (rsr/agent-keel-test--cancel-timers)
                (kill-buffer (get-file-buffer path))
                (delete-other-windows)
                (set-window-buffer (selected-window) scratch)
                (sqlite-close rsr/agent-sessions--db)
                (setq rsr/agent-sessions--db nil rsr/agent-workspace-current nil)
                (cl-letf (((symbol-function 'rsr/agent-sessions-spool-replay)
                           (lambda ()
                             (should (rsr/agent-keel--buffer-for-owner-id oid))
                             (should (eq scratch (window-buffer)))
                             (setq replay (1+ (or replay 0))))))
                  (if late
                      (let ((saved (rsr/agent-workspace--screen workspace)))
                        (cl-letf (((symbol-function 'rsr/agent-keel--call) #'ignore))
                          (rsr/agent-keel-startup))
                        (should-not replay)
                        (should (eq scratch (window-buffer)))
                        (rsr/agent-workspace--track)
                        (rsr/agent-workspace--flush-screen)
                        (should (equal saved (rsr/agent-workspace--screen workspace)))
                        (rsr/agent-keel--sync))
                    (rsr/agent-keel-startup))
                  (should (eq workspace rsr/agent-workspace-current))
                  (should (get-buffer-window (rsr/agent-keel--buffer-for-owner-id oid)))
                  (should (get-buffer-window (get-file-buffer path)))
                  (should (= 1 replay))
                  (delete-other-windows)
                  (set-window-buffer (selected-window) scratch)
                  (rsr/agent-keel--sync)
                  (should (= 1 replay))
                  (should (eq scratch (window-buffer)))))
            (when-let ((buf (get-file-buffer path))) (kill-buffer buf))))))))

(ert-deftest rsr/agent-workspace-startup-restores-the-screen ()
  (rsr/agent-keel-test--workspace-restart nil))

(ert-deftest rsr/agent-workspace-startup-waits-for-the-owner ()
  (rsr/agent-keel-test--workspace-restart t))

(ert-deftest rsr/agent-keel-startup-puts-nothing-on-screen ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--startup-isolated
          (rsr/agent-keel-test--records-v2)
          (rsr/agent-keel-test--add-terminal "o-live")
          (rsr/agent-keel-test--keel-row "o-lost" "fake-0" "g1" "/private/tmp")
          (delete-other-windows)
          (switch-to-buffer "*scratch*")
          (let ((before (rsr/agent-keel-test--windows)))
            (rsr/agent-keel-startup)
            (should (equal (rsr/agent-keel-test--windows) before))
            (should (rsr/agent-keel--buffer-for-owner-id "o-live"))
            (should (rsr/agent-keel--lost-for-owner "o-lost"))
            (should (memq #'rsr/agent-keel--layout-changed
                          window-configuration-change-hook))))))))

(ert-deftest rsr/agent-keel-owner-restart-makes-a-lost-row-in-place ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf))
               (oid (buffer-local-value 'rsr/agent-keel--id buf))
               (w (rsr/agent-keel-test--shown-beside-scratch buf))
               (edges (window-edges w)))
          (rsr/agent-keel-test--restart-owner)
          (should (eq (buffer-local-value 'rsr/agent-keel--exit buf) 'gone))
          (should (eq (window-buffer w) buf))
          (should (equal (window-edges w) edges))
          (should (= 1 (length rsr/agent-keel--lost)))
          (should (equal (plist-get (car rsr/agent-keel--lost) :owner-id) oid))
          (should (eq (plist-get (car rsr/agent-keel--lost) :kind) 'shell))
          (should (eq (rsr/agent-keel-lost-p id) (car rsr/agent-keel--lost)))
          (should-not (rsr/agent-sessions--session-for-id id))
          (should-not (seq-find (lambda (e) (eq (plist-get (plist-get e :session) :buffer)
                                                buf))
                                (rsr/agent-sessions--live-entries))))))))

(ert-deftest rsr/agent-keel-forget-lost-ends-the-record-and-kills-the-dead-pane ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (oid (buffer-local-value 'rsr/agent-keel--id buf)))
          (rsr/agent-keel-test--shown-beside-scratch buf)
          (rsr/agent-keel-test--restart-owner)
          (should rsr/agent-keel--lost)
          (should (rsr/agent-workspace--member (rsr/agent-keel--owner-key oid)))
          (rsr/agent-keel-forget-lost (car rsr/agent-keel--lost))
          (should-not (rsr/agent-workspace--member (rsr/agent-keel--owner-key oid)))
          (should-not rsr/agent-keel--lost)
          (should (eql (plist-get (rsr/agent-keel--recorded oid) :ended) 1))
          (should-not (buffer-live-p buf))
          (should-not (rsr/agent-keel-test--kills)))))))

(ert-deftest rsr/agent-keel-forget-lost-ends-both-keys-of-a-refiled-pane ()
  ;; A pane whose agent went with the owner is filed again under its shell
  ;; key while the agent's row stays; forgetting it must end both, or the
  ;; shell's row keeps its workspace alive with nothing to draw.
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf))
               (oid (buffer-local-value 'rsr/agent-keel--id buf))
               (ws (plist-get (rsr/agent-workspace--buffer-member buf) :workspace-id)))
          (rsr/agent-keel-test--hook id "SessionStart" "sid-f")
          (rsr/agent-keel-test--restart-owner)
          (rsr/agent-workspace--register-terminal buf)
          (should (rsr/agent-workspace--member "sid-f"))
          (should (rsr/agent-workspace--member (rsr/agent-keel--owner-key oid)))
          (rsr/agent-keel-forget-lost (car rsr/agent-keel--lost))
          (should-not (rsr/agent-workspace--member "sid-f"))
          (should-not (rsr/agent-workspace--member (rsr/agent-keel--owner-key oid)))
          (should (plist-get (rsr/agent-workspace--get ws) :ended-at)))))))

(ert-deftest rsr/agent-keel-kill-terminal-ends-both-keys-of-a-terminal ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf))
               (oid (buffer-local-value 'rsr/agent-keel--id buf))
               (ws (plist-get (rsr/agent-workspace--buffer-member buf) :workspace-id)))
          (rsr/agent-keel-test--hook id "SessionStart" "sid-k")
          (rsr/agent-workspace--member-set (rsr/agent-keel--owner-key oid) ws)
          (should (rsr/agent-workspace--member "sid-k"))
          (should (rsr/agent-keel-kill-terminal oid))
          (should-not (rsr/agent-workspace--member "sid-k"))
          (should-not (rsr/agent-workspace--member (rsr/agent-keel--owner-key oid)))
          (should (plist-get (rsr/agent-workspace--get ws) :ended-at)))))))

(ert-deftest rsr/agent-keel-owner-restart-of-an-agent-pane-hides-it-from-the-agent-lookup ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
               (id (buffer-local-value 'rsr/agent-session-id buf))
               (w (rsr/agent-keel-test--shown-beside-scratch buf)))
          (rsr/agent-keel-test--hook id "SessionStart" "sid-g")
          (should (equal (plist-get (gethash id rsr/agent-sessions) :agent-session-id)
                         "sid-g"))
          (should (eq (rsr/agent-sessions--buffer-for-agent-session "sid-g") buf))
          (rsr/agent-keel-test--restart-owner)
          (should-not (rsr/agent-sessions--buffer-for-agent-session "sid-g"))
          (let ((lost (rsr/agent-keel-lost-for-agent "sid-g")))
            (should lost)
            (should (eq (plist-get lost :kind) 'agent))
            (should (equal (plist-get lost :id) id)))
          (should (eq (window-buffer w) buf)))))))

(ert-deftest rsr/agent-keel-an-agent-that-quit-is-lost-as-a-shell ()
  (rsr/agent-keel-test--with-fake-owner
    (cl-letf (((symbol-function 'process-attributes) #'ignore))
      (rsr/agent-keel-list)
      (rsr/agent-keel-test--keel-row "o-q" "fake-0")
      (rsr/agent-keel-test--ended-row "o-q" "sid-q" "quit" "agent-exit")
      (rsr/agent-keel--reconcile-records nil nil)
      (should (eq (plist-get (rsr/agent-keel--lost-for-owner "o-q") :kind) 'shell))
      (should-not (rsr/agent-keel-lost-for-agent "sid-q"))
      (sqlite-execute (rsr/agent-sessions--db)
                      "UPDATE sessions SET close_reason = 'crash' WHERE emacs_sid = 'o-q'")
      (rsr/agent-keel--reconcile-records nil nil)
      (should (eq (plist-get (rsr/agent-keel--lost-for-owner "o-q") :kind) 'agent)))))

(ert-deftest rsr/agent-keel-lost-for-agent-finds-only-agents ()
  (rsr/agent-keel-test--with-fake-owner
    (cl-letf (((symbol-function 'process-attributes) #'ignore))
      (rsr/agent-keel-list)
      (rsr/agent-keel-test--keel-row "o-l" "fake-0")
      (rsr/agent-keel-test--ended-row "o-l" "sid-l" "agent" "crash")
      (rsr/agent-keel-test--keel-row "o-s" "fake-0" nil "/private/tmp")
      (rsr/agent-keel--reconcile-records nil nil)
      (should (= 2 (length rsr/agent-keel--lost)))
      (should (equal (plist-get (rsr/agent-keel-lost-for-agent "sid-l") :owner-id) "o-l"))
      (should (eq (plist-get (rsr/agent-keel--lost-for-owner "o-s") :kind) 'shell))
      (should (equal (plist-get (rsr/agent-keel--lost-for-owner "o-s") :title) "tmp"))
      (should-not (rsr/agent-keel-lost-for-agent "o-s"))
      (should-not (rsr/agent-keel-lost-for-agent nil)))))

;;; Not-running rows

(defun rsr/agent-keel-test--dashboard-text ()
  "Render the dashboard; return its text."
  (with-current-buffer (get-buffer-create rsr/agent-sessions-buffer-name)
    (unless (derived-mode-p 'rsr/agent-sessions-mode) (rsr/agent-sessions-mode))
    (rsr/agent-sessions--refresh)
    (buffer-substring-no-properties (point-min) (point-max))))

(defmacro rsr/agent-keel-test--with-dashboard (&rest body)
  "Run BODY, then kill the dashboard buffer."
  (declare (indent 0) (debug t))
  `(unwind-protect (progn ,@body)
     (when-let* ((b (get-buffer rsr/agent-sessions-buffer-name)))
       (kill-buffer b))))

(defun rsr/agent-keel-test--row-sections ()
  "The `rsr/agent-session-row' sections of the dashboard, in order."
  (with-current-buffer rsr/agent-sessions-buffer-name
    (let (rows)
      (save-excursion
        (goto-char (point-min))
        (while (not (eobp))
          (let ((s (magit-current-section)))
            (when (and s (eq (oref s type) 'rsr/agent-session-row)
                       (= (point) (oref s start)))
              (push s rows)))
          (forward-line 1)))
      (nreverse rows))))

(defun rsr/agent-keel-test--goto-row (id)
  "Put point in the dashboard on the row of ID."
  (set-buffer rsr/agent-sessions-buffer-name)
  (goto-char (oref (seq-find (lambda (s) (equal (oref s value) id))
                             (rsr/agent-keel-test--row-sections))
                   start)))

(defun rsr/agent-keel-test--lost-agent (repo)
  "Record a lost agent \"o-lost\" titled \"work\" in REPO; return its entry.
As the startup test makes one: a record under an older owner instance and a
log row closed by a crash.  The owner must have been listed already."
  (rsr/agent-keel-test--keel-row "o-lost" "fake-0" "myrepo" repo)
  (rsr/agent-workspace--member-set "sid-lost" (rsr/agent-workspace--for-home repo))
  (sqlite-execute (rsr/agent-sessions--db)
                  "INSERT INTO sessions (emacs_sid, agent_sid, agent_type, worktree,
                     repo, label, title, opened_at, closed_at, close_reason)
                   VALUES ('o-lost', 'sid-lost', 'claude', ?, ?, 'main', 'work', ?, ?,
                           'crash')"
                  (list repo repo (rsr/agent-sessions--now) (rsr/agent-sessions--now)))
  (rsr/agent-keel--reconcile-records
   (mapcar (lambda (tm) (alist-get 'id tm)) rsr/agent-keel-test--terminals) nil)
  (should (= 1 (length rsr/agent-keel--lost)))
  (car rsr/agent-keel--lost))

(ert-deftest rsr/agent-keel-lost-terminal-is-a-not-running-row ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (_live (rsr/agent-keel-test--open repo))
                 (lost (rsr/agent-keel-test--lost-agent repo))
                 (text (rsr/agent-keel-test--dashboard-text))
                 (lines (seq-filter (lambda (l) (and (string-search "◌" l)
                                                     (string-search "work" l)))
                                    (split-string text "\n"))))
            (should (= 1 (length lines)))
            (should (= 2 (length (rsr/agent-keel-test--row-sections))))
            (rsr/agent-keel-test--goto-row (plist-get lost :id))
            (should (search-forward "◌" (line-end-position) t))
            ;; The row's own face is layered under the glyph's (`--dress').
            (should (memq 'rsr/agent-session-status-not-running
                          (ensure-list (get-text-property (match-beginning 0)
                                                          'font-lock-face))))))))))

(ert-deftest rsr/agent-keel-gone-pane-is-not-a-row ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
                 (id (buffer-local-value 'rsr/agent-session-id buf)))
            (rsr/agent-keel-test--shown-beside-scratch buf)
            (rsr/agent-keel-test--restart-owner)
            (should (buffer-live-p buf))
            (rsr/agent-keel-test--dashboard-text)
            (let ((rows (seq-filter (lambda (s) (equal (oref s value) id))
                                    (rsr/agent-keel-test--row-sections))))
              (should (= 1 (length rows)))
              (with-current-buffer rsr/agent-sessions-buffer-name
                (should (eq (alist-get (marker-position (oref (car rows) start))
                                       rsr/agent-sessions--row-status)
                            'not-running))))))))))

(ert-deftest rsr/agent-keel-killing-a-gone-pane-keeps-its-row ()
  ;; `C-x k' on the dead pane: there is no terminal to end, so it detaches.
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
                 (id (buffer-local-value 'rsr/agent-session-id buf))
                 (oid (buffer-local-value 'rsr/agent-keel--id buf))
                 (ended nil))
            (rsr/agent-keel-test--restart-owner)
            (should (rsr/agent-keel--lost-for-owner oid))
            (let ((rsr/agent-keel-ended-functions (list (lambda (o) (push o ended)))))
              (kill-buffer buf))
            (should-not (buffer-live-p buf))
            (should-not ended)
            (should (eql (plist-get (rsr/agent-keel--recorded oid) :ended) 0))
            (should (rsr/agent-keel--lost-for-owner oid))
            (should (member id (rsr/agent-keel-test--row-ids)))))))))

(ert-deftest rsr/agent-keel-killing-a-gone-member-keeps-its-set ()
  ;; `C-x k' on a dead member pane detaches it, so its set stays.
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((a (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir))))
            (rsr/agent-keel-test--shown-beside-scratch a)
            (let* ((b (with-current-buffer a (rsr/agent-keel-split-right)))
                   (bid (buffer-local-value 'rsr/agent-keel--id b))
                   (set (rsr/agent-keel-set-of a)))
              (should set)
              (rsr/agent-keel-test--restart-owner)
              (should (rsr/agent-keel--lost-for-owner bid))
              (kill-buffer b)
              (should (equal set (plist-get (rsr/agent-keel--recorded bid) :set-id))))))))))

(ert-deftest rsr/agent-keel-not-running-rows-are-not-counted ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (live (rsr/agent-keel-test--open repo))
                 (live-id (buffer-local-value 'rsr/agent-session-id live))
                 (lost (rsr/agent-keel-test--lost-agent repo))
                 (lost-id (plist-get lost :id))
                 (folder (plist-get (rsr/agent-sessions--folder-create
                                     "task" (rsr/agent-workspace--for-home repo))
                                    :id))
                 (entry (seq-find (lambda (e) (equal (plist-get e :id) lost-id))
                                  (rsr/agent-sessions--live-entries))))
            (should entry)
            (rsr/agent-sessions--folder-set
             (list :agent-session-id "sid-lost" :repo-root repo) folder)
            (rsr/agent-sessions--folder-set (rsr/agent-sessions--session-for-id live-id) folder)
            (with-current-buffer live
              (setq-local rsr/agent-session--marked-unread t))
            (let ((text (rsr/agent-keel-test--dashboard-text)))
              (should (string-search "task (1)" text))
              (should-not (string-search "task (2)" text)))
            (should-not (rsr/agent-sessions--attention-p 'not-running))
            ;; From the live row, the next row needing attention is not the lost one.
            (rsr/agent-keel-test--goto-row live-id)
            (let ((start (point)))
              (rsr/agent-sessions-next-attention)
              (should-not (equal (oref (magit-current-section) value) lost-id))
              (goto-char (point-min))
              (rsr/agent-sessions-next-attention)
              (should (= (point) start)))
            (should-not (rsr/agent-orchestration--live-id-for-key
                         (rsr/agent-orchestration--mail-key
                          lost-id (plist-get entry :session))))
            ;; The other readers of the entries take the lost row in their stride.
            (let ((offered nil)
                  (default-directory repo))
              (cl-letf (((symbol-function 'project-current) #'ignore)
                        ((symbol-function 'rsr/agent-sessions--show-terminal) #'ignore)
                        ((symbol-function 'completing-read)
                         (lambda (_prompt coll &rest _)
                           (setq offered coll)
                           (car coll))))
                (rsr/agent-session-switch-or-new))
              (should (= 1 (length offered)))
              (should (string-prefix-p (buffer-name live) (car offered))))
            (should-not (seq-find (lambda (e) (plist-get e :lost))
                                  (rsr/agent-sessions--prompt-entries nil)))))))))

(ert-deftest rsr/agent-keel-ret-on-a-not-running-row-opens-nothing ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (_live (rsr/agent-keel-test--open repo))
                 (lost (rsr/agent-keel-test--lost-agent repo))
                 (messages nil))
            (rsr/agent-keel-test--dashboard-text)
            (delete-other-windows)
            (switch-to-buffer rsr/agent-sessions-buffer-name)
            (rsr/agent-keel-test--goto-row (plist-get lost :id))
            (let ((before (rsr/agent-keel-test--windows)))
              ;; `current-message' is nil in batch; the message is caught instead.
              (cl-letf* ((orig (symbol-function 'message))
                         ((symbol-function 'message)
                          (lambda (fmt &rest args)
                            (when fmt (push (apply #'format fmt args) messages))
                            (apply orig fmt args))))
                (rsr/agent-sessions-jump))
              (should (equal (rsr/agent-keel-test--windows) before))
              (should (seq-find (lambda (m) (string-search "Not running" m))
                                messages)))))))))

(ert-deftest rsr/agent-keel-k-on-a-not-running-row-removes-it ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (_live (rsr/agent-keel-test--open repo))
                 (_lost (rsr/agent-keel-test--lost-agent repo)))
            (should (string-search "work" (rsr/agent-keel-test--dashboard-text)))
            (rsr/agent-keel-test--goto-row "o-lost")
            (rsr/agent-sessions-kill)
            (should-not (string-search "work" (rsr/agent-keel-test--dashboard-text)))
            (should-not rsr/agent-keel--lost)
            (should (eql (plist-get (rsr/agent-keel--recorded "o-lost") :ended) 1))
            (should-not (rsr/agent-keel-test--kills))))))))

(ert-deftest rsr/agent-keel-a-not-running-row-moves-and-r-keeps-its-place ()
  "M-n / M-p move a not-running row; R hands its place to the new terminal."
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (live (rsr/agent-keel-test--open repo))
                 (live-id (buffer-local-value 'rsr/agent-session-id live))
                 (lost-id (plist-get (rsr/agent-keel-test--lost-agent repo) :id))
                 (before (rsr/agent-keel-test--row-ids)))
            (should (equal (sort (copy-sequence before) #'string<)
                           (sort (list live-id lost-id) #'string<)))
            (switch-to-buffer rsr/agent-sessions-buffer-name)
            (rsr/agent-keel-test--goto-row lost-id)
            (if (equal (car before) lost-id)
                (rsr/agent-sessions-move-down)
              (rsr/agent-sessions-move-up))
            (let ((moved (rsr/agent-keel-test--row-ids)))
              (should (equal moved (reverse before)))
              (should (seq-some (lambda (keys) (member "keel:o-lost" keys))
                                (hash-table-values (rsr/agent-sessions--order-table))))
              (rsr/agent-keel-test--goto-row lost-id)
              (rsr/agent-sessions-restore)
              (rsr/agent-keel-test--run-restart-timers)
              (let* ((new (alist-get 'id (car (rsr/agent-keel-test--started "o-lost"))))
                     (pane (rsr/agent-keel--buffer-for-owner-id new))
                     (pane-id (buffer-local-value 'rsr/agent-session-id pane))
                     (keys (apply #'append
                                  (hash-table-values (rsr/agent-sessions--order-table)))))
                (should pane)
                (should (member (buffer-name pane) keys))
                (should-not (member "keel:o-lost" keys))
                (should (equal (rsr/agent-keel-test--row-ids)
                               (mapcar (lambda (id) (if (equal id lost-id) pane-id id))
                                       moved)))))))))))

;;; R

(defun rsr/agent-keel-test--lost-terminal (owner-id cwd &rest log)
  "Record terminal OWNER-ID of group g1 in CWD under an older owner instance.
LOG, when given, is the plist (:agent-sid :worktree :repo :title) of its log
row, closed by a crash.  `rsr/agent-keel-test--reconcile' makes it lost."
  (rsr/agent-keel-test--keel-row owner-id "fake-0" "g1" cwd)
  (let* ((repo (plist-get log :repo))
         (ws (if repo (rsr/agent-workspace--for-home repo)
               (or (plist-get (rsr/agent-workspace--by-name "g1") :id)
                   (rsr/agent-workspace--create "g1"))))
         (key (or (plist-get log :agent-sid) (rsr/agent-keel--owner-key owner-id))))
    (rsr/agent-workspace--member-set key ws))
  (when log
    (sqlite-execute (rsr/agent-sessions--db)
                    "INSERT INTO sessions (emacs_sid, agent_sid, agent_type, worktree,
                       repo, label, title, opened_at, closed_at, close_reason)
                     VALUES (?, ?, ?, ?, ?, 'main', ?, ?, ?, 'crash')"
                    (list owner-id (plist-get log :agent-sid)
                          (and (plist-get log :agent-sid) "claude")
                          (plist-get log :worktree) (plist-get log :repo)
                          (plist-get log :title)
                          (rsr/agent-sessions--now) (rsr/agent-sessions--now)))))

(defun rsr/agent-keel-test--reconcile ()
  "Sort the records against the terminals the fake lists."
  (rsr/agent-keel--reconcile-records
   (mapcar (lambda (tm) (alist-get 'id tm)) rsr/agent-keel-test--terminals) nil))

(defun rsr/agent-keel-test--restart-timers ()
  "The pending restart steps, oldest first."
  (sort (seq-filter (lambda (tm) (eq (timer--function tm)
                                     #'rsr/agent-sessions--restart-lost-step))
                    timer-list)
        (lambda (a b) (time-less-p (timer--time a) (timer--time b)))))

(defun rsr/agent-keel-test--run-restart-timers ()
  "Pop and run every pending restart step, oldest first; return their times."
  (let (times)
    (dolist (tm (rsr/agent-keel-test--restart-timers))
      (cancel-timer tm)
      (push (timer--time tm) times)
      (apply (timer--function tm) (timer--args tm)))
    (nreverse times)))

(defmacro rsr/agent-keel-test--with-messages (&rest body)
  "Run BODY with `messages' bound to what it said, newest first."
  (declare (indent 0) (debug t))
  `(let ((messages nil))
     (cl-letf* ((orig (symbol-function 'message))
                ((symbol-function 'message)
                 (lambda (fmt &rest args)
                   (when fmt (push (apply #'format fmt args) messages))
                   (apply orig fmt args))))
       ,@body)))

(defun rsr/agent-keel-test--said (regexp messages)
  "The first of MESSAGES matching REGEXP, or nil."
  (seq-find (lambda (m) (string-match-p regexp m)) messages))

(defun rsr/agent-keel-test--goto-repo ()
  "Put point in the dashboard on the first repository heading."
  (set-buffer rsr/agent-sessions-buffer-name)
  (goto-char (point-min))
  (while (not (and (magit-current-section)
                   (eq (oref (magit-current-section) type) 'rsr/agent-session-workspace)))
    (forward-line 1))
  (goto-char (oref (magit-current-section) start)))

(defun rsr/agent-keel-test--row-ids ()
  "The values of the dashboard's rows, after rendering it."
  (rsr/agent-keel-test--dashboard-text)
  (mapcar (lambda (s) (oref s value)) (rsr/agent-keel-test--row-sections)))

(defun rsr/agent-keel-test--started (old)
  "The `start' requests seeded with OLD's history."
  (seq-filter (lambda (r) (equal (alist-get 'history r) old))
              (rsr/agent-keel-test--starts)))

(ert-deftest rsr/agent-keel-r-restarts-a-shell-row-in-its-directory ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((gone (make-temp-file "keel-gone-" t)))
            (delete-directory gone)
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-s" "/private/tmp")
            (rsr/agent-keel-test--lost-terminal "o-g" gone)
            (rsr/agent-keel-test--reconcile)
            (should (= 2 (length rsr/agent-keel--lost)))
            (rsr/agent-keel-test--dashboard-text)
            (delete-other-windows)
            (switch-to-buffer "*scratch*")
            (let ((before (rsr/agent-keel-test--windows)))
              (rsr/agent-keel-test--goto-row "o-s")
              (rsr/agent-sessions-restore)
              (rsr/agent-keel-test--run-restart-timers)
              (should (equal (rsr/agent-keel-test--windows) before)))
            (let ((starts (rsr/agent-keel-test--starts)))
              (should (= 1 (length starts)))
              (should (equal (alist-get 'history (car starts)) "o-s"))
              (should (equal (file-name-as-directory (alist-get 'cwd (car starts)))
                             "/private/tmp/"))
              (should (equal (mapcar (lambda (l) (plist-get l :owner-id))
                                     rsr/agent-keel--lost)
                             '("o-g")))
              (should (eql (plist-get (rsr/agent-keel--recorded "o-s") :ended) 1))
              (let* ((buf (rsr/agent-keel--buffer-for-owner-id
                           (alist-get 'id (car starts))))
                     (ids (rsr/agent-keel-test--row-ids)))
                (should buf)
                (should (member (buffer-local-value 'rsr/agent-session-id buf) ids))
                (should-not (member "o-s" ids))))
            ;; A directory that is gone: the group's instead.
            (let ((expected (rsr/agent-keel--group-dir "g1")))
              (should (file-directory-p expected))
              (rsr/agent-keel-test--goto-row "o-g")
              (rsr/agent-sessions-restore)
              (rsr/agent-keel-test--run-restart-timers)
              (let ((start (car (rsr/agent-keel-test--started "o-g"))))
                (should start)
                (should (equal (file-name-as-directory (alist-get 'cwd start))
                               (file-name-as-directory expected))))
              (should-not rsr/agent-keel--lost))))))))

(ert-deftest rsr/agent-keel-r-restarts-a-shell-whose-directory-is-gone-in-its-repo ()
  ;; After a reboot no pane of the group is live, and the group's newest
  ;; record can be the very shell whose directory is gone.
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((repo (rsr/agent-keel-test--repo dir))
                (gone (make-temp-file "keel-gone-" t)))
            (delete-directory gone)
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-other" "/private/tmp")
            (rsr/agent-keel-test--lost-terminal "o-g" gone :worktree repo :repo repo)
            (sqlite-execute (rsr/agent-sessions--db)
                            "UPDATE keel_terminals SET updated_at = 9999999999
                              WHERE owner_id = 'o-g'")
            (rsr/agent-keel-test--reconcile)
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-row "o-g")
            (rsr/agent-sessions-restore)
            (rsr/agent-keel-test--run-restart-timers)
            (let ((start (car (rsr/agent-keel-test--started "o-g"))))
              (should start)
              (should (equal (file-name-as-directory (alist-get 'cwd start))
                             (file-name-as-directory repo))))))))))

(ert-deftest rsr/agent-keel-r-gives-a-restarted-shell-its-rows-title-and-note ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((rsr/agent-sessions--notes nil)
                (rsr/agent-sessions--states nil)
                (rsr/agent-sessions--shared-files nil))
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-s" "/private/tmp"
              :title "dev-server" :worktree "/private/tmp" :repo "/private/tmp")
            (rsr/agent-keel-test--lost-terminal "o-t" "/private/tmp")
            (sqlite-execute (rsr/agent-sessions--db)
                            "UPDATE keel_terminals SET title = 'zsh' WHERE owner_id = 'o-t'")
            (rsr/agent-sessions--note-set '(("session" "o-s")) "keep me")
            (rsr/agent-keel-test--reconcile)
            (rsr/agent-keel-test--dashboard-text)
            (dolist (old '("o-s" "o-t"))
              (rsr/agent-keel-test--goto-row old)
              (rsr/agent-sessions-restore)
              (rsr/agent-keel-test--run-restart-timers))
            (cl-flet ((pane-of (old)
                        (rsr/agent-keel--buffer-for-owner-id
                         (alist-get 'id (car (rsr/agent-keel-test--started old))))))
              ;; The log's title is the user's, kept as an override.
              (let* ((buf (pane-of "o-s"))
                     ;; A plain shell has no registry entry.
                     (session (list :buffer buf)))
                (should (equal (rsr/agent-sessions--session-title session) "dev-server"))
                (should (equal (buffer-local-value 'rsr/agent-session-title-override buf)
                               "dev-server"))
                (should (equal (cdr (rsr/agent-sessions--note-find
                                     (rsr/agent-sessions--session-note-keys session)))
                               "keep me"))
                (should-not (gethash '("session" "o-s") (rsr/agent-sessions--notes-table))))
              ;; The terminal's own title only labels it until the shell sets one.
              (let ((buf (pane-of "o-t")))
                (should (equal (buffer-local-value 'rsr/agent-session-title buf) "zsh"))
                (should-not (buffer-local-value 'rsr/agent-session-title-override buf))))))))))

(ert-deftest rsr/agent-keel-r-restarts-an-agent-row ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((repo (rsr/agent-keel-test--repo dir)))
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-a" repo :agent-sid "sid-l"
                                                :worktree repo :repo repo :title "work")
            (rsr/agent-keel-test--reconcile)
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-row "o-a")
            (rsr/agent-sessions-restore)
            (rsr/agent-keel-test--run-restart-timers)
            (let* ((starts (rsr/agent-keel-test--starts))
                   (new (alist-get 'id (car starts)))
                   (buf (rsr/agent-keel--buffer-for-owner-id new)))
              (should (= 1 (length starts)))
              (should (equal (alist-get 'history (car starts)) "o-a"))
              (should (rsr/agent-keel-test--wait
                       (lambda () (= 2 (length (rsr/agent-keel-test--input-frames new))))))
              (should (equal (rsr/agent-keel-test--input-frames new)
                             '("claude --resume sid-l" "\r")))
              (should (equal (buffer-local-value 'rsr/agent-session-title-override buf)
                             "work"))
              (should-not rsr/agent-keel--lost))))))))

(ert-deftest rsr/agent-keel-r-reports-what-it-cannot-restart ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((repo (rsr/agent-keel-test--repo dir))
                (gone (make-temp-file "keel-gone-" t)))
            (delete-directory gone)
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-a" gone :agent-sid "sid-l"
                                                :worktree gone :repo repo :title "work")
            (rsr/agent-keel-test--lost-terminal "o-s" "/private/tmp"
                                                :worktree repo :repo repo)
            (rsr/agent-keel-test--reconcile)
            (should (= 2 (length rsr/agent-keel--lost)))
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-repo)
            (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) nil)))
              (rsr/agent-keel-test--with-messages
                (rsr/agent-sessions-restore)
                (rsr/agent-keel-test--run-restart-timers)
                (should (rsr/agent-keel-test--said
                         "Restarted 1; could not restart: work: worktree is gone" messages))))
            (should (= 1 (length (rsr/agent-keel-test--starts))))
            (should (rsr/agent-keel-test--started "o-s"))
            (should (rsr/agent-keel--lost-for-owner "o-a"))
            ;; One never used has nothing to resume.
            (cl-letf (((symbol-function 'rsr/agent-sessions--never-saved-p)
                       (lambda (_) t)))
              (should (string-match-p
                       "nothing to resume"
                       (cdr (rsr/agent-keel-restart-lost
                             (plist-put (copy-sequence (rsr/agent-keel--lost-for-owner "o-a"))
                                        :worktree repo))))))
            ;; One the owner refuses is reported, stays lost, and is let go.
            (rsr/agent-keel-test--lost-terminal "o-x" "/private/tmp")
            (rsr/agent-keel-test--reconcile)
            (let ((lost (rsr/agent-keel--lost-for-owner "o-x")))
              (should lost)
              (cl-letf (((symbol-function 'rsr/agent-keel--restore-job)
                         (lambda (_) (user-error "keel: the owner at x is not reachable"))))
                (rsr/agent-keel-test--with-messages
                  (rsr/agent-sessions--restart-lost-rows (list lost))
                  (rsr/agent-keel-test--run-restart-timers)
                  (should (rsr/agent-keel-test--said
                           "Restarted 0; could not restart: tmp: keel: the owner at x is not reachable"
                           messages))))
              (should (rsr/agent-keel--lost-for-owner "o-x"))
              (should-not (member "o-x" rsr/agent-keel--restarting)))))))))

(ert-deftest rsr/agent-keel-r-resumes-missing-worktree-in-main-checkout ()
  "R on a lost agent whose worktree is gone offers main checkout and keeps membership."
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (gone (make-temp-file "keel-gone-" t))
                 (ws-id (rsr/agent-workspace--for-home repo))
                 (folder (plist-get (rsr/agent-sessions--folder-create "task" ws-id) :id))
                 (prompts nil))
            (delete-directory gone)
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-a" gone :agent-sid "sid-l"
                                                :worktree gone :repo repo :title "work")
            (rsr/agent-workspace--member-set "sid-l" ws-id folder)
            (rsr/agent-keel-test--reconcile)
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-row (plist-get (car rsr/agent-keel--lost) :id))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (prompt) (push prompt prompts) t)))
              (rsr/agent-sessions-restore)
              (rsr/agent-keel-test--run-restart-timers))
            (should (= 1 (length prompts)))
            (should (equal (car prompts)
                           (format "%s is gone. Resume work in %s?" gone repo)))
            (let* ((starts (rsr/agent-keel-test--starts))
                   (new (alist-get 'id (car starts)))
                   (member (rsr/agent-workspace--member "sid-l")))
              (should (= 1 (length starts)))
              (should (equal (file-name-as-directory (alist-get 'cwd (car starts)))
                             repo))
              (should (rsr/agent-keel-test--wait
                       (lambda () (= 2 (length (rsr/agent-keel-test--input-frames new))))))
              (should (equal (rsr/agent-keel-test--input-frames new)
                             '("claude --resume sid-l" "\r")))
              (should-not rsr/agent-keel--lost)
              (should (eql (plist-get member :workspace-id) ws-id))
              (should (eql (plist-get member :folder-id) folder))
              (should (= 1 (length (rsr/agent-workspace--live)))))))))))

(ert-deftest rsr/agent-keel-r-declines-missing-worktree-fallback ()
  "Declining the main-checkout prompt does nothing and leaves the lost row."
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (gone (make-temp-file "keel-gone-" t))
                 (prompts nil))
            (delete-directory gone)
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-a" gone :agent-sid "sid-l"
                                                :worktree gone :repo repo :title "work")
            (rsr/agent-keel-test--reconcile)
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-row (plist-get (car rsr/agent-keel--lost) :id))
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (prompt) (push prompt prompts) nil)))
              (rsr/agent-sessions-restore)
              (rsr/agent-keel-test--run-restart-timers))
            (should (= 1 (length prompts)))
            (should-not (rsr/agent-keel-test--starts))
            (should (rsr/agent-keel--lost-for-owner "o-a"))))))))

(ert-deftest rsr/agent-keel-r-missing-worktree-without-repo-says-so ()
  "When neither the worktree nor a main checkout exists, say so without prompting."
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((gone (make-temp-file "keel-gone-" t))
                (gone-repo (make-temp-file "keel-repo-gone-" t))
                (prompted nil))
            (delete-directory gone)
            (delete-directory gone-repo)
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-a" gone :agent-sid "sid-l"
                                                :worktree gone :repo gone-repo :title "work")
            (rsr/agent-keel-test--reconcile)
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (&rest _) (setq prompted t) t)))
              (rsr/agent-keel-test--with-messages
                (rsr/agent-sessions--restart-lost-rows rsr/agent-keel--lost)
                (rsr/agent-keel-test--run-restart-timers)
                (should (rsr/agent-keel-test--said "worktree is gone" messages))))
            (should-not prompted)
            (should-not (rsr/agent-keel-test--starts))
            (should (rsr/agent-keel--lost-for-owner "o-a"))))))))

(ert-deftest rsr/agent-session-start-missing-worktree-fallback ()
  "rsr/agent-session-start falls back to main checkout or reports clearly."
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (gone (make-temp-file "keel-gone-" t))
                 (db (rsr/agent-sessions--db))
                 (prompts nil))
            (delete-directory gone)
            (sqlite-execute
             db
             "INSERT INTO sessions (emacs_sid, agent_type, agent_sid, worktree, repo, title, opened_at, closed_at)
              VALUES ('es-1', 'claude', 'sid-1', ?, ?, 'my-task', 100, 200)"
             (list gone repo))
            ;; Decline -> nil, no spawn.
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (p) (push p prompts) nil)))
              (should-not (rsr/agent-session-start gone 'claude "sid-1")))
            (should (= 1 (length prompts)))
            (should-not (rsr/agent-keel-test--starts))
            ;; Accept -> resumes in main checkout.
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (p) (push p prompts) t)))
              (let ((buf (rsr/agent-session-start gone 'claude "sid-1")))
                (should (buffer-live-p buf))
                (should (equal (buffer-local-value 'default-directory buf) repo))))
            (should (= 1 (length (rsr/agent-keel-test--starts))))
            ;; No main checkout -> one clear message, no error.
            (let ((prompted nil))
              (cl-letf (((symbol-function 'y-or-n-p)
                         (lambda (&rest _) (setq prompted t) t)))
                (rsr/agent-keel-test--with-messages
                  (should-not (rsr/agent-session-start gone 'claude "sid-unknown"))
                  (should (rsr/agent-keel-test--said "no main checkout" messages)))
                (should-not prompted)))))))))

(ert-deftest rsr/agent-sessions--restore-row-missing-worktree-fallback ()
  "rsr/agent-sessions--restore-row offers main checkout once and keeps membership."
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (gone (make-temp-file "keel-gone-" t))
                 (gone-repo (make-temp-file "keel-repo-gone-" t))
                 (ws-id (rsr/agent-workspace--for-home repo))
                 (folder (plist-get (rsr/agent-sessions--folder-create "task" ws-id) :id))
                 (row (list :agent-type "claude" :agent-sid "sid-1"
                            :worktree gone :repo repo :title "my-task"))
                 (row-unknown (list :agent-type "claude" :agent-sid "sid-unknown"
                                    :worktree gone :repo gone-repo :title "lost-task"))
                 (prompts nil))
            (delete-directory gone)
            (delete-directory gone-repo)
            (rsr/agent-workspace--member-set "sid-1" ws-id folder)
            ;; Decline -> nil, no spawn.
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (p) (push p prompts) nil)))
              (should-not (rsr/agent-sessions--restore-row row)))
            (should (= 1 (length prompts)))
            (should-not (rsr/agent-keel-test--starts))
            ;; Accept -> prompts once, resumes in main checkout, keeps membership.
            (setq prompts nil)
            (cl-letf (((symbol-function 'y-or-n-p)
                       (lambda (p) (push p prompts) t)))
              (let ((buf (rsr/agent-sessions--restore-row row)))
                (should (buffer-live-p buf))
                (should (equal (buffer-local-value 'default-directory buf) repo))
                (should (equal (buffer-local-value 'rsr/agent-session-title-override buf)
                               "my-task"))))
            (should (= 1 (length prompts)))
            (should (equal (car prompts)
                           (format "%s is gone. Resume my-task in %s?" gone repo)))
            (let* ((starts (rsr/agent-keel-test--starts))
                   (member (rsr/agent-workspace--member "sid-1")))
              (should (= 1 (length starts)))
              (should (equal (file-name-as-directory (alist-get 'cwd (car starts)))
                             repo))
              (should (eql (plist-get member :workspace-id) ws-id))
              (should (eql (plist-get member :folder-id) folder))
              (should (= 1 (length (rsr/agent-workspace--live)))))
            ;; No main checkout -> one clear message, no prompt, no spawn.
            (let ((prompted nil))
              (cl-letf (((symbol-function 'y-or-n-p)
                         (lambda (&rest _) (setq prompted t) t)))
                (rsr/agent-keel-test--with-messages
                  (should-not (rsr/agent-sessions--restore-row row-unknown))
                  (should (rsr/agent-keel-test--said "no main checkout" messages)))
                (should-not prompted)
                (should (= 1 (length (rsr/agent-keel-test--starts))))))))))))

(ert-deftest rsr/agent-keel-r-on-a-heading-spaces-the-restarts ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((repo (rsr/agent-keel-test--repo dir)))
            (rsr/agent-keel-list)
            (dolist (o '("o-1" "o-2" "o-3"))
              (rsr/agent-keel-test--lost-terminal o "/private/tmp" :worktree repo :repo repo))
            (rsr/agent-keel-test--reconcile)
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-repo)
            (rsr/agent-sessions-restore)
            (let* ((times (mapcar #'timer--time (rsr/agent-keel-test--restart-timers)))
                   (offsets (mapcar (lambda (tm) (float-time (time-subtract tm (car times))))
                                    times)))
              (should (= 3 (length times)))
              (should (< (abs (- (nth 1 offsets) 2)) 0.1))
              (should (< (abs (- (nth 2 offsets) 4)) 0.1)))))))))

(ert-deftest rsr/agent-keel-restart-guards-a-row-being-restarted ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let ((repo (rsr/agent-keel-test--repo dir)))
            (rsr/agent-keel-list)
            (rsr/agent-keel-test--lost-terminal "o-1" "/private/tmp" :worktree repo :repo repo)
            (rsr/agent-keel-test--reconcile)
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-row "o-1")
            (rsr/agent-sessions-restore)
            (should (= 1 (length (rsr/agent-keel-test--restart-timers))))
            (rsr/agent-keel-test--with-messages
              (rsr/agent-sessions-restore)
              (should (= 1 (length (rsr/agent-keel-test--restart-timers))))
              (should (rsr/agent-keel-test--said "Already restarting" messages)))
            (rsr/agent-keel-test--goto-repo)
            (rsr/agent-sessions-restore)
            (should (= 1 (length (rsr/agent-keel-test--restart-timers))))
            (rsr/agent-keel-test--run-restart-timers)
            (should (= 1 (length (rsr/agent-keel-test--starts))))
            (should-not rsr/agent-keel--restarting)))))))

(ert-deftest rsr/agent-keel-k-on-a-row-being-restarted-stops-its-restart ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (rsr/agent-keel-list)
          (rsr/agent-keel-test--lost-terminal "o-s" "/private/tmp")
          (rsr/agent-keel-test--reconcile)
          (rsr/agent-keel-test--dashboard-text)
          (rsr/agent-keel-test--goto-row "o-s")
          (rsr/agent-sessions-restore)
          (rsr/agent-keel-test--goto-row "o-s")
          (rsr/agent-sessions-kill)
          (rsr/agent-keel-test--with-messages
            (rsr/agent-keel-test--run-restart-timers)
            (should (rsr/agent-keel-test--said "could not restart: .*removed" messages)))
          (should-not (rsr/agent-keel-test--started "o-s"))
          (should-not rsr/agent-keel--restarting))))))

(ert-deftest rsr/agent-keel-r-on-a-heading-with-nothing-says-so ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir))
          (rsr/agent-keel-test--dashboard-text)
          (rsr/agent-keel-test--goto-repo)
          (rsr/agent-keel-test--with-messages
            (rsr/agent-sessions-restore)
            (should-not (rsr/agent-keel-test--restart-timers))
            (should (rsr/agent-keel-test--said "Nothing to restart under" messages))))))))

(ert-deftest rsr/agent-keel-r-elsewhere-opens-the-picker ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((live (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
                 (reads 0)
                 (orig (symbol-function 'rsr/agent-sessions--restore-read)))
            (rsr/agent-keel-test--ended-row "x-1" "sid-x" "old" "crash")
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-row (buffer-local-value 'rsr/agent-session-id live))
            (cl-letf (((symbol-function 'rsr/agent-sessions--restore-read)
                       (lambda (&rest args) (cl-incf reads) (apply orig args)))
                      ((symbol-function 'completing-read)
                       (lambda (&rest _) (signal 'quit nil))))
              ;; `should-error' catches only `error', and `quit' is not one.
              (should (eq 'quit (condition-case nil
                                    (progn (rsr/agent-sessions-restore) nil)
                                  (quit 'quit)))))
            (should (= 1 reads))
            (should-not (rsr/agent-keel-test--restart-timers))))))))

(ert-deftest rsr/agent-keel-picker-resumes-a-lost-agent-through-its-row ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (let ((repo (rsr/agent-keel-test--repo dir)))
          (rsr/agent-keel-list)
          (rsr/agent-keel-test--lost-terminal "o-a" repo :agent-sid "sid-l"
                                              :worktree repo :repo repo :title "work")
          (rsr/agent-keel-test--reconcile)
          (let ((row (seq-find (lambda (r) (equal (plist-get r :agent-sid) "sid-l"))
                               (rsr/agent-sessions--log-rows "closed_at IS NOT NULL"))))
            (should row)
            (rsr/agent-sessions--restore-picked row)
            (rsr/agent-keel-test--run-restart-timers)
            (should (= 1 (length (rsr/agent-keel-test--starts))))
            (should (rsr/agent-keel-test--started "o-a"))
            (should-not rsr/agent-keel--lost)))))))

(ert-deftest rsr/agent-keel-r-restarts-a-lost-agent-whose-dead-pane-is-open ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
                 (id (buffer-local-value 'rsr/agent-session-id buf))
                 (oid (buffer-local-value 'rsr/agent-keel--id buf))
                 (w (rsr/agent-keel-test--shown-beside-scratch buf)))
            (rsr/agent-keel-test--hook id "SessionStart" "sid-g")
            (rsr/agent-keel-test--restart-owner)
            (should (rsr/agent-keel-lost-for-agent "sid-g"))
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-row id)
            (rsr/agent-sessions-restore)
            (rsr/agent-keel-test--run-restart-timers)
            (let* ((starts (rsr/agent-keel-test--started oid))
                   (new (alist-get 'id (car starts)))
                   (pane (rsr/agent-keel--buffer-for-owner-id new)))
              (should (= 1 (length starts)))
              (should (rsr/agent-keel-test--wait
                       (lambda () (= 2 (length (rsr/agent-keel-test--input-frames new))))))
              (should (equal (rsr/agent-keel-test--input-frames new)
                             '("claude --resume sid-g" "\r")))
              (should (eq (window-buffer w) pane))
              (should-not (buffer-live-p buf))
              (should-not rsr/agent-keel--lost)
              (should (eql (plist-get (rsr/agent-keel--recorded oid) :ended) 1))
              (should (= 1 (length (rsr/agent-keel-test--row-ids)))))))))))

(ert-deftest rsr/agent-keel-r-replaces-the-dead-pane-in-its-window ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((buf (rsr/agent-keel-test--open (rsr/agent-keel-test--repo dir)))
                 (id (buffer-local-value 'rsr/agent-session-id buf))
                 (oid (buffer-local-value 'rsr/agent-keel--id buf))
                 (w (rsr/agent-keel-test--shown-beside-scratch buf))
                 (left (window-in-direction 'left w)))
            (rsr/agent-keel-test--restart-owner)
            (rsr/agent-keel-test--dashboard-text)
            (rsr/agent-keel-test--goto-row id)
            (rsr/agent-sessions-restore)
            (rsr/agent-keel-test--run-restart-timers)
            (let ((pane (rsr/agent-keel--buffer-for-owner-id
                         (alist-get 'id (car (rsr/agent-keel-test--started oid))))))
              (should pane)
              (should (eq (window-buffer w) pane))
              (should-not (buffer-live-p buf))
              (should (eq (window-buffer left) (get-buffer "*scratch*")))
              (should (= 2 (length (window-list nil 'never)))))))))))

;;; Mail

(defun rsr/agent-keel-test--sender (repo)
  "Open a pane in REPO with an agent session, to send mail from; return its id."
  (let* ((buf (rsr/agent-keel-test--open repo))
         (id (buffer-local-value 'rsr/agent-session-id buf)))
    (rsr/agent-keel-test--hook id "SessionStart" "sid-sender")
    (should (rsr/agent-sessions--session-for-id id))
    id))

(defun rsr/agent-keel-test--revived-input (new sid)
  "Wait for NEW's input to resume SID; return it as one string."
  (should (rsr/agent-keel-test--wait
           (lambda () (member "\r" (rsr/agent-keel-test--input-frames new)))))
  (let ((frames (rsr/agent-keel-test--input-frames new)))
    (should (string-prefix-p (format "claude --resume %s " sid) (car frames)))
    (apply #'concat frames)))

(ert-deftest rsr/agent-keel-mail-revives-a-lost-agent-into-its-row ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (sender (rsr/agent-keel-test--sender repo))
                 windows result)
            (rsr/agent-keel-test--lost-terminal "o-l" repo :agent-sid "sid-l"
                                                :worktree repo :repo repo :title "work")
            (rsr/agent-keel-test--reconcile)
            (should (rsr/agent-keel-lost-for-agent "sid-l"))
            (setq windows (rsr/agent-keel-test--windows))
            (setq result (rsr/agent-orchestration-send
                          sender "sid-l" "status" "wake" "body" "" ""))
            (should (string-search "Sent" result))
            (let* ((starts (rsr/agent-keel-test--started "o-l"))
                   (new (alist-get 'id (car starts)))
                   (pane (rsr/agent-keel--buffer-for-owner-id new))
                   (ids (rsr/agent-keel-test--row-ids)))
              (should (= 1 (length starts)))
              (should (equal (cdr (assoc "EMACS_AGENT_ROLE"
                                         (rsr/agent-keel-test--env-of (car starts))))
                             "worker"))
              (should (string-search "wake" (rsr/agent-keel-test--revived-input new "sid-l")))
              (should-not rsr/agent-keel--lost)
              (should-not rsr/agent-keel--restarting)
              (should (equal (sort (copy-sequence ids) #'string<)
                             (sort (list sender (buffer-local-value
                                                 'rsr/agent-session-id pane))
                                   #'string<)))
              (should (equal (rsr/agent-keel-test--windows) windows)))))))))

(ert-deftest rsr/agent-keel-mail-revives-a-lost-agent-whose-dead-pane-is-open ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (buf (rsr/agent-keel-test--open repo))
                 (id (buffer-local-value 'rsr/agent-session-id buf))
                 (oid (buffer-local-value 'rsr/agent-keel--id buf))
                 (w (rsr/agent-keel-test--shown-beside-scratch buf))
                 sender result)
            (rsr/agent-keel-test--hook id "SessionStart" "sid-g")
            (rsr/agent-keel-test--restart-owner)
            (should (rsr/agent-keel-lost-for-agent "sid-g"))
            (setq sender (save-window-excursion (rsr/agent-keel-test--sender repo)))
            (setq result (rsr/agent-orchestration-send
                          sender "sid-g" "status" "wake" "body" "" ""))
            (should (string-search "Sent" result))
            (let* ((starts (rsr/agent-keel-test--started oid))
                   (new (alist-get 'id (car starts)))
                   (pane (rsr/agent-keel--buffer-for-owner-id new))
                   (ids (rsr/agent-keel-test--row-ids)))
              (should (= 1 (length starts)))
              (should (string-search "wake" (rsr/agent-keel-test--revived-input new "sid-g")))
              (should (eq (window-buffer w) pane))
              (should-not (buffer-live-p buf))
              (should-not rsr/agent-keel--lost)
              (should (= 2 (length ids)))
              (should (member (buffer-local-value 'rsr/agent-session-id pane) ids)))))))))

(ert-deftest rsr/agent-keel-mail-while-r-restarts-the-agent-is-held-for-it ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (buf (rsr/agent-keel-test--open repo))
                 (id (buffer-local-value 'rsr/agent-session-id buf))
                 (oid (buffer-local-value 'rsr/agent-keel--id buf))
                 sender result)
            (rsr/agent-keel-test--hook id "SessionStart" "sid-g")
            (rsr/agent-keel-test--restart-owner)
            (should (rsr/agent-keel-lost-for-agent "sid-g"))
            (setq sender (save-window-excursion (rsr/agent-keel-test--sender repo)))
            ;; R has the restart pending: the mail must neither start a second
            ;; copy nor be lost.
            (let ((rsr/agent-keel--restarting (list oid)))
              (setq result (rsr/agent-orchestration-send
                            sender "sid-g" "question" "held" "body" "" "")))
            (should (string-prefix-p "Sent question to sid-g" result))
            (should (string-search "held" result))
            (should-not (rsr/agent-keel-test--started oid))
            (should (equal '(("session" "sid-g" "held"))
                           (sqlite-select
                            (rsr/agent-sessions--db)
                            "SELECT to_kind, to_key, subject FROM mail
                              WHERE read_at IS NULL")))
            ;; R's restart comes up and its first hook picks the mail up.
            (let* ((result (rsr/agent-keel-restart-lost
                            (rsr/agent-keel-lost-for-agent "sid-g")))
                   (pane (rsr/agent-keel--buffer-for-owner-id (car result)))
                   (new-id (buffer-local-value 'rsr/agent-session-id pane)))
              (rsr/agent-keel-test--hook new-id "SessionStart" "sid-g")
              (should (equal '("held")
                             (mapcar (lambda (m) (plist-get m :subject))
                                     (rsr/agent-orchestration--pending new-id)))))))))))

(ert-deftest rsr/agent-sessions-folder-occupancy-counts-no-not-running-row ()
  (cl-letf (((symbol-function 'rsr/agent-sessions--live-entries)
             (lambda () (list (list :session '(:id "live"))
                              (list :session '(:id "lost") :lost t))))
            ((symbol-function 'rsr/agent-sessions--folder-for-session)
             (lambda (_session) 7)))
    (should (equal '(("work" . 1))
                   (rsr/agent-sessions--folder-occupancy
                    (list (list :id 7 :name "work")))))))

(ert-deftest rsr/agent-keel-mail-to-a-live-terminal-does-not-restart ()
  (rsr/agent-keel-test--with-ghostel
    (rsr/agent-keel-test--with-fake-owner
      (cl-letf (((symbol-function 'process-attributes) #'ignore)
                ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore))
        (rsr/agent-keel-test--with-dashboard
          (let* ((repo (rsr/agent-keel-test--repo dir))
                 (buf (rsr/agent-keel-test--open repo))
                 (id (buffer-local-value 'rsr/agent-session-id buf))
                 (sender (rsr/agent-keel-test--sender repo))
                 starts result)
            (rsr/agent-keel-test--hook id "SessionStart" "sid-v")
            (setq starts (length (rsr/agent-keel-test--starts)))
            (setq result (rsr/agent-orchestration-send
                          sender "sid-v" "status" "wake" "body" "" ""))
            (should (string-search "Sent" result))
            (should-not (string-search "revived" result))
            (should (= starts (length (rsr/agent-keel-test--starts))))
            (should (equal (plist-get (car (rsr/agent-orchestration--messages id)) :subject)
                           "wake"))))))))

(ert-deftest rsr/agent-sessions-jump-other-window-binds-no-keel-variable ()
  (with-temp-buffer
    (insert-file-contents (locate-library "agent-sessions.el" t))
    (should-not (search-forward "rsr/agent-keel-other-window" nil t))))

(ert-deftest rsr/agent-sessions-restore-previous-under-keel-says-where-the-rows-are ()
  (rsr/agent-keel-test--with-fake-owner
    (let ((said nil))
      (cl-letf (((symbol-function 'y-or-n-p)
                 (lambda (&rest _) (error "restore-previous asked")))
                ((symbol-function 'message)
                 (lambda (fmt &rest args)
                   (push (apply #'format-message fmt args) said))))
        (rsr/agent-sessions-restore-previous))
      (should (= 1 (length said)))
      (should (string-match-p "dashboard" (car said)))
      (should-not (rsr/agent-keel-test--starts)))))

(ert-deftest rsr/agent-keel-lost-shell-keeps-no-agent-identity ()
  "A lost shell whose agent quit shows as a shell: no agent type or session id."
  (let* ((rsr/agent-keel--lost
          (list (list :id "k1" :owner-id "o1" :kind 'shell :agent-type "claude" :agent-sid "gone-sid")
                (list :id "k2" :owner-id "o2" :kind 'agent :agent-type "claude" :agent-sid "live-sid"))))
    (pcase-let ((`(,shell ,agent) (rsr/agent-keel-lost-entries)))
      (should-not (plist-get (plist-get shell :session) :agent-type))
      (should-not (plist-get (plist-get shell :session) :agent-session-id))
      (should (equal "claude" (plist-get (plist-get agent :session) :agent-type)))
      (should (equal "live-sid" (plist-get (plist-get agent :session) :agent-session-id))))))

;;; Ending workers: `emacs-agent kill' and a plain `keel kill'

;; The workers here are real keel panes on the fake owner above, spawned the
;; way `emacs-agent spawn' does, and their reports go through
;; `rsr/agent-orchestration-send', so what the kill reads (the mail record, the
;; worktree, the coordinator tag) is what a run writes.
(defun rsr/agent-kill-test--git-dir (parent name)
  "Make NAME in PARENT a git checkout with one commit; return its directory."
  (let ((dir (file-name-as-directory (expand-file-name name parent))))
    (make-directory dir t)
    (let ((default-directory dir))
      (dolist (args '(("init" "-q") ("config" "user.email" "t@example.org")
                      ("config" "user.name" "T")
                      ("commit" "-q" "--allow-empty" "-m" "start")))
        (should (zerop (apply #'process-file "git" nil nil nil args)))))
    dir))

(defun rsr/agent-kill-test--dirty (dir)
  "Leave an untracked file in the checkout DIR."
  (with-temp-file (expand-file-name "wip.txt" dir) (insert "half done\n")))

(defun rsr/agent-kill-test--worker (coordinator-id dir)
  "Spawn a worker of COORDINATOR-ID in DIR; return its terminal id."
  (let ((result (rsr/agent-orchestration-spawn
                 coordinator-id "claude" dir (format "work in %s" dir) "" "")))
    (should (string-prefix-p "Spawned" result))
    (string-match "\\`Spawned \\(\\S-+\\)" result)
    (match-string 1 result)))

(defun rsr/agent-kill-test--report (worker-id coordinator-id type)
  "Mail of TYPE from WORKER-ID to COORDINATOR-ID."
  (should (string-prefix-p
           "Sent"
           (rsr/agent-orchestration-send
            worker-id coordinator-id type (capitalize type) "ok" "" ""))))

(defun rsr/agent-kill-test--live-p (id)
  "Non-nil when terminal ID still has a live buffer."
  (buffer-live-p (gethash id rsr/agent-session-id->buffer)))

(defmacro rsr/agent-kill-test--with-run (&rest body)
  "Run BODY with a coordinator `coord' (its id) and checkouts under `dir'.
Binds `coord', `coord-buf' and `dir'; the owner and database are the fake's."
  (declare (indent 0) (debug t))
  `(rsr/agent-keel-test--with-ghostel
     (rsr/agent-keel-test--with-fake-owner
       (cl-letf (((symbol-function 'process-attributes) #'ignore)
                 ((symbol-function 'rsr/agent-orchestration--ensure-trusted) #'ignore)
                 ((symbol-function 'rsr/agent-orchestration--write-brief)
                  (lambda (&rest _) "/tmp/kill-test-brief.md")))
         (let* ((coord-buf (rsr/agent-keel-test--open
                            (rsr/agent-kill-test--git-dir dir "coordinator")))
                (coord (buffer-local-value 'rsr/agent-session-id coord-buf)))
           ,@body)))))

(ert-deftest rsr/agent-orchestration-kill-done-worker-leaves-nothing ()
  "A done worker's buffer, row and keel record go, through `member-ended'."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer))
           (key (rsr/agent-keel--owner-key (buffer-local-value 'rsr/agent-keel--id buf)))
           (ended (symbol-function 'rsr/agent-workspace--member-ended))
           (refreshes 0) member-ended-keys)
      (should (rsr/agent-workspace--member key))
      (rsr/agent-kill-test--report worker coord "done")
      (cl-letf (((symbol-function 'rsr/agent-workspace--member-ended)
                 (lambda (k title) (push k member-ended-keys) (funcall ended k title)))
                ((symbol-function 'rsr/agent-sessions--refresh-if-visible)
                 (let ((orig (symbol-function 'rsr/agent-sessions--refresh-if-visible)))
                   (lambda (&rest args) (cl-incf refreshes) (apply orig args)))))
        (let ((out (rsr/agent-orchestration-kill coord worker nil)))
          (should (string-prefix-p "Killed" out))))
      (should-not (buffer-live-p buf))
      (should-not (rsr/agent-kill-test--live-p worker))
      (should (equal (list key) member-ended-keys))
      (should-not (rsr/agent-workspace--member key))
      (should-not (seq-find (lambda (e) (equal (plist-get e :id) worker))
                            (rsr/agent-sessions--live-entries)))
      (should (> refreshes 0))
      ;; The process is ended and the owner told to forget it.
      (let ((kills (rsr/agent-keel-test--kills)))
        (should (= 1 (length kills)))
        (should (eq t (alist-get 'forget (car kills)))))
      (should (eql 1 (plist-get (rsr/agent-keel--recorded
                                 (string-remove-prefix "keel:" key))
                                :ended)))
      ;; Its coordinator is untouched.
      (should (buffer-live-p coord-buf)))))

(ert-deftest rsr/agent-orchestration-kill-refuses-unfinished-dirty-worker ()
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (rsr/agent-kill-test--dirty wt)
      (let ((out (rsr/agent-orchestration-kill coord worker nil)))
        (should (string-prefix-p "Refusing" out))
        (should (string-match-p "done" out))
        (should-not (string-search "\n" (string-trim out))))
      (should (buffer-live-p buf))
      (should-not (rsr/agent-keel-test--kills))
      ;; A status is not a done.
      (rsr/agent-kill-test--report worker coord "status")
      (should (string-prefix-p "Refusing" (rsr/agent-orchestration-kill coord worker nil)))
      (should (buffer-live-p buf)))))

(ert-deftest rsr/agent-orchestration-kill-force-ends-unfinished-dirty-worker ()
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (rsr/agent-kill-test--dirty wt)
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord worker t)))
      (should-not (buffer-live-p buf))
      (should (= 1 (length (rsr/agent-keel-test--kills)))))))

(ert-deftest rsr/agent-orchestration-kill-takes-a-clean-worker-with-no-done ()
  "The refusal is for a worker with neither a done nor a clean tree."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt)))
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord worker nil)))
      (should-not (rsr/agent-kill-test--live-p worker)))))

(ert-deftest rsr/agent-orchestration-kill-takes-a-done-worker-with-a-dirty-tree ()
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt)))
      (rsr/agent-kill-test--dirty wt)
      (rsr/agent-kill-test--report worker coord "done")
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord worker nil))))))

(ert-deftest rsr/agent-orchestration-kill-never-the-caller ()
  (rsr/agent-kill-test--with-run
    (dolist (force '(nil t))
      (let ((out (rsr/agent-orchestration-kill coord coord force)))
        (should (string-prefix-p "Refusing" out))
        (should (string-match-p "your own" out)))
      (should (buffer-live-p coord-buf)))
    (should-not (rsr/agent-keel-test--kills))))

(ert-deftest rsr/agent-orchestration-kill-not-a-worker-of-this-coordinator ()
  "A shell of the user's, and another coordinator's worker, need --force."
  (rsr/agent-kill-test--with-run
    (let* ((shell-buf (rsr/agent-keel-test--open
                       (rsr/agent-kill-test--git-dir dir "shell")))
           (shell (buffer-local-value 'rsr/agent-session-id shell-buf))
           (other-buf (rsr/agent-keel-test--open
                       (rsr/agent-kill-test--git-dir dir "other")))
           (other (buffer-local-value 'rsr/agent-session-id other-buf))
           (theirs (rsr/agent-kill-test--worker
                    other (rsr/agent-kill-test--git-dir dir "theirs"))))
      (dolist (id (list shell theirs))
        (let ((out (rsr/agent-orchestration-kill coord id nil)))
          (should (string-prefix-p "Refusing" out))
          (should (string-match-p "worker" out)))
        (should (rsr/agent-kill-test--live-p id)))
      (should-not (rsr/agent-keel-test--kills))
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord shell t)))
      (should-not (buffer-live-p shell-buf))
      (should (rsr/agent-kill-test--live-p theirs)))))

(ert-deftest rsr/agent-orchestration-kill-unknown-address ()
  (rsr/agent-kill-test--with-run
    (should (string-prefix-p "No live" (rsr/agent-orchestration-kill coord "nope-1" nil)))
    (should (string-prefix-p "No Emacs terminal"
                             (rsr/agent-orchestration-kill "nope-2" coord nil)))))

(ert-deftest rsr/agent-orchestration-kill-by-durable-id ()
  "The agent's own session id addresses the worker, as `send --to' reads it."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (rsr/agent-keel-test--hook worker "SessionStart" "durable-sid")
      (rsr/agent-kill-test--report worker coord "done")
      (should (string-prefix-p
               "Killed" (rsr/agent-orchestration-kill coord "durable-sid" nil)))
      (should-not (buffer-live-p buf)))))

(ert-deftest rsr/agent-orchestration-kill-says-so-when-the-owner-cannot-end-it ()
  "An unreachable owner would make the kill only a detach; nothing is killed."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (worker (rsr/agent-kill-test--worker coord wt))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (rsr/agent-kill-test--report worker coord "done")
      (cl-letf (((symbol-function 'rsr/agent-keel-reachable-p) (lambda () nil)))
        (let ((out (rsr/agent-orchestration-kill coord worker nil)))
          (should (string-prefix-p "Refusing" out))
          (should (string-match-p "owner" out))))
      (should (buffer-live-p buf)))))

(ert-deftest rsr/agent-orchestration-kill-done-picks-only-eligible-workers ()
  (rsr/agent-kill-test--with-run
    (let* ((clean (rsr/agent-kill-test--worker
                   coord (rsr/agent-kill-test--git-dir dir "clean")))
           (dirty-wt (rsr/agent-kill-test--git-dir dir "dirty"))
           (dirty (rsr/agent-kill-test--worker coord dirty-wt))
           (working (rsr/agent-kill-test--worker
                     coord (rsr/agent-kill-test--git-dir dir "working")))
           (resumed (rsr/agent-kill-test--worker
                     coord (rsr/agent-kill-test--git-dir dir "resumed")))
           (other-buf (rsr/agent-keel-test--open
                       (rsr/agent-kill-test--git-dir dir "other")))
           (other (buffer-local-value 'rsr/agent-session-id other-buf))
           (theirs (rsr/agent-kill-test--worker
                    other (rsr/agent-kill-test--git-dir dir "theirs"))))
      (rsr/agent-kill-test--dirty dirty-wt)
      (dolist (id (list clean dirty resumed theirs))
        (rsr/agent-kill-test--report id (if (equal id theirs) other coord) "done"))
      ;; Reported done, then went on: its last word is a status.
      (rsr/agent-kill-test--report resumed coord "status")
      (let ((out (rsr/agent-orchestration-kill-done coord)))
        (should (string-match-p (format "^killed %s" (regexp-quote clean)) out))
        (should (string-match-p (format "^skipped %s.*not clean" (regexp-quote dirty)) out))
        (should (string-match-p (format "^skipped %s.*not sent done" (regexp-quote working)) out))
        (should (string-match-p (format "^skipped %s.*not sent done" (regexp-quote resumed)) out))
        (should-not (string-match-p (regexp-quote theirs) out))
        (should (string-match-p "killed 1, skipped 3" out)))
      (should-not (rsr/agent-kill-test--live-p clean))
      (dolist (id (list dirty working resumed theirs other coord))
        (should (rsr/agent-kill-test--live-p id)))
      (should (= 1 (length (rsr/agent-keel-test--kills)))))))

(ert-deftest rsr/agent-orchestration-kill-done-with-no-workers ()
  (rsr/agent-kill-test--with-run
    (let ((out (rsr/agent-orchestration-kill-done coord)))
      (should (string-match-p "killed 0, skipped 0" out)))))

;;; A plain `keel kill' from any shell

(defun rsr/agent-kill-test--keel-kill (owner-id &optional forget)
  "What `keel kill OWNER-ID' sends to the owner, from outside Emacs's pane."
  (rsr/agent-keel--call `((op . "kill") (id . ,owner-id) ,@(and forget '((forget . t))))))

(defun rsr/agent-kill-test--settle ()
  "Let the pane's frames and any timer they queued run."
  (dotimes (_ 6) (accept-process-output nil 0.05)))

(ert-deftest rsr/agent-keel-explicit-kill-runs-the-same-teardown ()
  "A `keel kill ID' ends the row and buffer like `emacs-agent kill' and `k'."
  (rsr/agent-kill-test--with-run
    (let* ((worker (rsr/agent-kill-test--worker
                    coord (rsr/agent-kill-test--git-dir dir "w1")))
           (buf (gethash worker rsr/agent-session-id->buffer))
           (owner (buffer-local-value 'rsr/agent-keel--id buf))
           (key (rsr/agent-keel--owner-key owner))
           (ended (symbol-function 'rsr/agent-workspace--member-ended))
           member-ended-keys)
      (cl-letf (((symbol-function 'rsr/agent-workspace--member-ended)
                 (lambda (k title) (push k member-ended-keys) (funcall ended k title))))
        (rsr/agent-kill-test--keel-kill owner)
        (should (rsr/agent-keel-test--wait (lambda () (not (buffer-live-p buf))))))
      (should (equal (list key) member-ended-keys))
      (should-not (rsr/agent-workspace--member key))
      (should-not (rsr/agent-kill-test--live-p worker))
      (should (eql 1 (plist-get (rsr/agent-keel--recorded owner) :ended)))
      ;; The record is forgotten at the owner too: the teardown asked for it.
      (should-not (rsr/agent-keel-test--term owner))
      (should (buffer-live-p coord-buf)))))

(ert-deftest rsr/agent-keel-forgetting-kill-runs-the-teardown-too ()
  "`keel kill --forget' leaves no record to ask, and is as explicit."
  (rsr/agent-kill-test--with-run
    (let* ((worker (rsr/agent-kill-test--worker
                    coord (rsr/agent-kill-test--git-dir dir "w1")))
           (buf (gethash worker rsr/agent-session-id->buffer))
           (owner (buffer-local-value 'rsr/agent-keel--id buf)))
      (rsr/agent-kill-test--keel-kill owner t)
      (should (rsr/agent-keel-test--wait (lambda () (not (buffer-live-p buf)))))
      (should-not (rsr/agent-workspace--member (rsr/agent-keel--owner-key owner))))))

(ert-deftest rsr/agent-keel-exit-and-crash-keep-the-stopped-row ()
  "An exit, a signal from elsewhere and a crash end no row: `k' does."
  (rsr/agent-kill-test--with-run
    (dolist (status '(0 3 129 137 139))
      (let* ((buf (rsr/agent-keel-test--open
                   (rsr/agent-kill-test--git-dir dir (format "sh-%d" status))))
             (id (buffer-local-value 'rsr/agent-session-id buf))
             (owner (buffer-local-value 'rsr/agent-keel--id buf)))
        (rsr/agent-keel-test--end owner status)
        (should (rsr/agent-keel-test--wait
                 (lambda () (equal status (buffer-local-value 'rsr/agent-keel--exit buf)))))
        (rsr/agent-kill-test--settle)
        (should (buffer-live-p buf))
        (should (rsr/agent-workspace--member (rsr/agent-keel--owner-key owner)))
        (should (rsr/agent-kill-test--live-p id))
        (should (rsr/agent-keel-test--term owner))))
    (should-not (rsr/agent-keel-test--kills))))

(ert-deftest rsr/agent-keel-an-owner-that-does-not-say-killed-ends-nothing ()
  "An old owner never reports `killed': what it ended reads as an exit."
  (rsr/agent-kill-test--with-run
    (let* ((buf (rsr/agent-keel-test--open (rsr/agent-kill-test--git-dir dir "old")))
           (owner (buffer-local-value 'rsr/agent-keel--id buf)))
      (cl-letf (((symbol-function 'rsr/agent-keel-test--update)
                 (let ((orig (symbol-function 'rsr/agent-keel-test--update)))
                   (lambda (id key value)
                     (unless (eq key 'killed) (funcall orig id key value))))))
        (rsr/agent-kill-test--keel-kill owner))
      (should (rsr/agent-keel-test--wait
               (lambda () (buffer-local-value 'rsr/agent-keel--exit buf))))
      (rsr/agent-kill-test--settle)
      (should (buffer-live-p buf))
      (should (rsr/agent-workspace--member (rsr/agent-keel--owner-key owner))))))

(ert-deftest rsr/agent-keel-sync-ends-a-kill-whose-frame-the-pane-missed ()
  (rsr/agent-kill-test--with-run
    (let* ((buf (rsr/agent-keel-test--open (rsr/agent-kill-test--git-dir dir "missed")))
           (owner (buffer-local-value 'rsr/agent-keel--id buf)))
      ;; The owner ended it by a kill; no `x' reached the pane.
      (rsr/agent-keel-test--update owner 'killed t)
      (rsr/agent-keel-test--update owner 'alive :json-false)
      (rsr/agent-keel-test--update owner 'exit 129)
      (should (buffer-live-p buf))
      (rsr/agent-keel--sync)
      (should (rsr/agent-keel-test--wait (lambda () (not (buffer-live-p buf)))))
      (should-not (rsr/agent-workspace--member (rsr/agent-keel--owner-key owner))))))

(ert-deftest rsr/agent-keel-killing-from-the-dashboard-ends-once ()
  "`k' and `emacs-agent kill' end the terminal themselves; the owner's
report of the kill they caused finds no pane left to end."
  (rsr/agent-kill-test--with-run
    (let* ((worker (rsr/agent-kill-test--worker
                    coord (rsr/agent-kill-test--git-dir dir "w1")))
           (buf (gethash worker rsr/agent-session-id->buffer))
           (ended (symbol-function 'rsr/agent-workspace--member-ended))
           (calls 0))
      (cl-letf (((symbol-function 'rsr/agent-workspace--member-ended)
                 (lambda (k title) (cl-incf calls) (funcall ended k title))))
        (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord worker t)))
        (rsr/agent-kill-test--settle))
      (should-not (buffer-live-p buf))
      (should (= 1 calls))
      (should (= 1 (length (rsr/agent-keel-test--kills)))))))

;;; A terminal killed while Emacs was not holding its pane

(defun rsr/agent-kill-test--detached-worker (coord dir name)
  "A worker of COORD whose pane is gone, as with an Emacs restart; its owner id.
The terminal and its member row remain; the tables that name the pane are
cleared, so a reattach finds a terminal with no pane."
  (let* ((worker (rsr/agent-kill-test--worker
                  coord (rsr/agent-kill-test--git-dir dir name)))
         (buf (gethash worker rsr/agent-session-id->buffer))
         (owner (buffer-local-value 'rsr/agent-keel--id buf)))
    (with-current-buffer buf (setq rsr/agent-keel--detach-only t))
    (let ((kill-buffer-query-functions nil)) (kill-buffer buf))
    (rsr/agent-keel-test--cancel-timers)
    (should (rsr/agent-workspace--member (rsr/agent-keel--owner-key owner)))
    owner))

(defun rsr/agent-kill-test--killed-meanwhile (owner)
  "The owner's view of OWNER after `keel kill OWNER', Emacs holding no pane."
  (rsr/agent-keel-test--update owner 'killed t)
  (rsr/agent-keel-test--update owner 'alive :json-false)
  (rsr/agent-keel-test--update owner 'exit 129))

(defmacro rsr/agent-kill-test--counting-panes (var &rest body)
  "Run BODY with VAR counting the panes `rsr/agent-keel-attach' opens."
  (declare (indent 1) (debug t))
  `(let ((,var 0)
         (attach (symbol-function 'rsr/agent-keel-attach)))
     (cl-letf (((symbol-function 'rsr/agent-keel-attach)
                (lambda (&rest args) (cl-incf ,var) (apply attach args))))
       ,@body)))

(defun rsr/agent-kill-test--open-log-rows ()
  "How many `sessions' rows are open."
  (caar (sqlite-select (rsr/agent-sessions--db)
                       "SELECT COUNT(*) FROM sessions WHERE closed_at IS NULL")))

(ert-deftest rsr/agent-keel-reattach-ends-a-terminal-killed-while-emacs-was-down ()
  "No pane, no log row and no registry entry: the teardown runs at the owner."
  (rsr/agent-kill-test--with-run
    (let* ((owner (rsr/agent-kill-test--detached-worker coord dir "w1"))
           (key (rsr/agent-keel--owner-key owner))
           (ended (symbol-function 'rsr/agent-workspace--member-ended))
           (rows (rsr/agent-kill-test--open-log-rows))
           (entries (hash-table-count rsr/agent-sessions))
           member-ended-keys)
      (rsr/agent-kill-test--killed-meanwhile owner)
      (rsr/agent-kill-test--counting-panes panes
        (cl-letf (((symbol-function 'rsr/agent-workspace--member-ended)
                   (lambda (k title) (push k member-ended-keys) (funcall ended k title))))
          (should-not (rsr/agent-keel-reattach)))
        (should (= 0 panes)))
      (should-not (rsr/agent-keel--buffer-for-owner-id owner))
      (should (= rows (rsr/agent-kill-test--open-log-rows)))
      (should (= entries (hash-table-count rsr/agent-sessions)))
      (should (equal (list key) member-ended-keys))
      (should-not (rsr/agent-workspace--member key))
      (should (eql 1 (plist-get (rsr/agent-keel--recorded owner) :ended)))
      ;; Forgotten at the owner, once.
      (should-not (rsr/agent-keel-test--term owner))
      (should (= 1 (length (rsr/agent-keel-test--kills)))))))

(ert-deftest rsr/agent-keel-sync-ends-an-orphan-killed-while-emacs-was-down ()
  (rsr/agent-kill-test--with-run
    (let* ((owner (rsr/agent-kill-test--detached-worker coord dir "w1"))
           (key (rsr/agent-keel--owner-key owner)))
      (rsr/agent-keel--sync)
      (rsr/agent-kill-test--killed-meanwhile owner)
      (rsr/agent-kill-test--counting-panes panes
        (rsr/agent-keel--sync)
        (should (= 0 panes)))
      (should-not (rsr/agent-keel--buffer-for-owner-id owner))
      (should-not (rsr/agent-workspace--member key))
      (should-not (rsr/agent-keel-test--term owner))
      (should (buffer-live-p coord-buf)))))

(ert-deftest rsr/agent-keel-startup-gives-spooled-events-no-pane-of-a-killed-terminal ()
  "Spool replay and the screen restore run after the take-up: neither may find
a pane for a terminal that was already killed."
  (rsr/agent-kill-test--with-run
    (let* ((owner (rsr/agent-kill-test--detached-worker coord dir "w1"))
           seen)
      (rsr/agent-kill-test--killed-meanwhile owner)
      (cl-letf (((symbol-function 'rsr/agent-sessions-spool-replay)
                 (lambda () (push (rsr/agent-keel--buffer-for-owner-id owner) seen)
                   (push 'replay seen)))
                ((symbol-function 'rsr/agent-workspace--startup-restore)
                 (lambda () (push (rsr/agent-keel--buffer-for-owner-id owner) seen)
                   (push 'restore seen))))
        (rsr/agent-kill-test--counting-panes panes
          (rsr/agent-keel-startup)
          (should (= 0 panes))))
      (should (equal '(restore nil replay nil) seen))
      (rsr/agent-kill-test--settle)
      (should-not (rsr/agent-keel--buffer-for-owner-id owner)))))

(ert-deftest rsr/agent-keel-reattach-leaves-a-killed-terminal-of-a-live-emacs ()
  "Another running Emacs holds it, as for any terminal: it is that Emacs's."
  (rsr/agent-kill-test--with-run
    (let ((wt (rsr/agent-kill-test--git-dir dir "theirs")))
      (cl-letf (((symbol-function 'process-attributes)
                 (lambda (pid) (and (= pid 88888) '((comm . "Emacs"))))))
        (rsr/agent-keel-test--log-row "88888-5" "sid-c" wt "other")
        (rsr/agent-keel-test--add-terminal-in "88888-5" wt)
        (rsr/agent-kill-test--killed-meanwhile "88888-5")
        (should-not (rsr/agent-keel-reattach))
        (should-not (rsr/agent-keel-test--kills))))))

;;; Ending a buffer: the query hooks and a quit

(ert-deftest rsr/agent-sessions-end-buffer-quit-leaves-no-ending-flag ()
  "`C-g' at `k's question leaves the pane as it was: a later `keel kill' ends it."
  (rsr/agent-kill-test--with-run
    (let* ((worker (rsr/agent-kill-test--worker
                    coord (rsr/agent-kill-test--git-dir dir "w1")))
           (buf (gethash worker rsr/agent-session-id->buffer))
           (owner (buffer-local-value 'rsr/agent-keel--id buf)))
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (signal 'quit nil))))
        (should (eq 'quit (condition-case err (rsr/agent-sessions--end-buffer buf t)
                            (quit (car err))))))
      (should (buffer-live-p buf))
      (should-not (buffer-local-value 'rsr/agent-sessions--ending buf))
      (should-not (rsr/agent-keel-test--kills))
      ;; The owner's report of an outside kill still reaches the pane.
      (rsr/agent-kill-test--keel-kill owner)
      (should (rsr/agent-keel-test--wait (lambda () (not (buffer-live-p buf)))))
      (should-not (rsr/agent-workspace--member (rsr/agent-keel--owner-key owner))))))

(ert-deftest rsr/agent-sessions-end-buffer-declined-leaves-no-ending-flag ()
  (rsr/agent-kill-test--with-run
    (let* ((worker (rsr/agent-kill-test--worker
                    coord (rsr/agent-kill-test--git-dir dir "w1")))
           (buf (gethash worker rsr/agent-session-id->buffer)))
      (with-current-buffer buf
        (add-hook 'kill-buffer-query-functions #'ignore nil t)
        (add-hook 'kill-buffer-query-functions (lambda () nil) 90 t))
      (should-not (rsr/agent-sessions--end-buffer buf t))
      (should (buffer-live-p buf))
      (should-not (buffer-local-value 'rsr/agent-sessions--ending buf)))))

(ert-deftest rsr/agent-orchestration-kill-ignores-a-buffer-local-query-hook ()
  "A pane's own query hook must not make `emacs-agent kill' ask or refuse."
  (rsr/agent-kill-test--with-run
    (let* ((worker (rsr/agent-kill-test--worker
                    coord (rsr/agent-kill-test--git-dir dir "w1")))
           (buf (gethash worker rsr/agent-session-id->buffer))
           (asked nil))
      (with-current-buffer buf
        (add-hook 'kill-buffer-query-functions
                  (lambda () (setq asked t) nil) nil t))
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord worker nil)))
      (should-not asked)
      (should-not (buffer-live-p buf)))))

;;; A forget the pane was never told of

(ert-deftest rsr/agent-keel-sync-ends-an-exited-pane-whose-terminal-was-forgotten ()
  "`keel kill --forget' of a terminal that had already exited sends no `x'."
  (rsr/agent-kill-test--with-run
    (let* ((buf (rsr/agent-keel-test--open (rsr/agent-kill-test--git-dir dir "sh")))
           (owner (buffer-local-value 'rsr/agent-keel--id buf))
           (key (rsr/agent-keel--owner-key owner)))
      (rsr/agent-keel--sync)            ; the instance is known
      (rsr/agent-keel-test--end owner 0)
      (should (rsr/agent-keel-test--wait
               (lambda () (equal 0 (buffer-local-value 'rsr/agent-keel--exit buf)))))
      (rsr/agent-kill-test--settle)
      (should (buffer-live-p buf))
      (rsr/agent-kill-test--keel-kill owner t)
      (should-not (rsr/agent-keel-test--term owner))
      (rsr/agent-kill-test--settle)
      (should (buffer-live-p buf))
      (rsr/agent-keel--sync)
      (should (rsr/agent-keel-test--wait (lambda () (not (buffer-live-p buf)))))
      (should-not (rsr/agent-workspace--member key))
      (should (buffer-live-p coord-buf)))))

(ert-deftest rsr/agent-keel-sync-ends-a-dropped-pane-whose-terminal-was-forgotten ()
  "A pane whose connection dropped misses the kill's `x' frame as well."
  (rsr/agent-kill-test--with-run
    (let* ((buf (rsr/agent-keel-test--open (rsr/agent-kill-test--git-dir dir "sh")))
           (owner (buffer-local-value 'rsr/agent-keel--id buf))
           (key (rsr/agent-keel--owner-key owner)))
      (rsr/agent-keel--sync)            ; the instance is known
      (delete-process (buffer-local-value 'rsr/agent-keel--proc buf))
      (rsr/agent-keel-test--cancel-timers)
      (rsr/agent-kill-test--keel-kill owner t)
      (rsr/agent-kill-test--settle)
      (should (buffer-live-p buf))
      (rsr/agent-keel--sync)
      (should (rsr/agent-keel-test--wait (lambda () (not (buffer-live-p buf)))))
      (should-not (rsr/agent-workspace--member key))
      (should (eql 1 (plist-get (rsr/agent-keel--recorded owner) :ended))))))

(ert-deftest rsr/agent-keel-sync-keeps-panes-the-owner-still-lists-or-lost ()
  "Only a terminal the same owner no longer lists is ended: a listed one, one
lost with an earlier owner (`gone') and a pane still being made stay."
  (rsr/agent-kill-test--with-run
    (let* ((listed (rsr/agent-keel-test--open (rsr/agent-kill-test--git-dir dir "a")))
           (lost (rsr/agent-keel-test--open (rsr/agent-kill-test--git-dir dir "b")))
           (lost-owner (buffer-local-value 'rsr/agent-keel--id lost)))
      (rsr/agent-keel--sync)
      (rsr/agent-keel--gone lost)
      (rsr/agent-keel-test--update lost-owner 'alive :json-false)
      (setq rsr/agent-keel-test--terminals
            (seq-remove (lambda (tm) (equal (alist-get 'id tm) lost-owner))
                        rsr/agent-keel-test--terminals))
      (rsr/agent-keel--sync)
      (rsr/agent-kill-test--settle)
      (should (buffer-live-p listed))
      (should (buffer-live-p lost))
      (should-not (rsr/agent-keel-test--kills)))))

;;; A worker revived after it reported done

(ert-deftest rsr/agent-orchestration-kill-ignores-a-done-from-before-a-revival ()
  "A `done' filed under the conversation's id by an earlier terminal is not the
revived worker's: it has sent nothing since it started."
  (rsr/agent-kill-test--with-run
    (let* ((wt (rsr/agent-kill-test--git-dir dir "w1"))
           (first (rsr/agent-kill-test--worker coord wt)))
      (rsr/agent-keel-test--hook first "SessionStart" "durable-sid")
      (rsr/agent-kill-test--report first coord "done")
      (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord first nil)))
      ;; Long enough ago to precede the terminal that revives the conversation.
      (sqlite-execute (rsr/agent-sessions--db)
                      "UPDATE mail SET sent_at = sent_at - 100")
      (let* ((second (rsr/agent-kill-test--worker coord wt))
             (buf (gethash second rsr/agent-session-id->buffer)))
        (rsr/agent-keel-test--hook second "SessionStart" "durable-sid")
        (rsr/agent-kill-test--dirty wt)
        (let ((out (rsr/agent-orchestration-kill coord second nil)))
          (should (string-prefix-p "Refusing" out))
          (should (string-match-p "not sent done" out)))
        (should (buffer-live-p buf))
        ;; --done reads the same record.
        (should (string-match-p "^skipped .*not sent done"
                                (rsr/agent-orchestration-kill-done coord)))
        (should (buffer-live-p buf))
        ;; Its own done counts.
        (rsr/agent-kill-test--report second coord "done")
        (should (string-prefix-p "Killed" (rsr/agent-orchestration-kill coord second nil)))
        (should-not (buffer-live-p buf))))))

(provide 'agent-sessions-keel-test)
;;; agent-sessions-keel-test.el ends here
