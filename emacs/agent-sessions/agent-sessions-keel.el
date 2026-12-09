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
(require 'agent-sessions-spool)

(declare-function ghostel-make-terminal "ghostel")
(declare-function ghostel-write-output "ghostel")
(declare-function ghostel-set-size "ghostel")
(declare-function ghostel-end-terminal "ghostel")
(declare-function ghostel-fit-window "ghostel")
(declare-function ghostel--commit-frame "ghostel")
(declare-function rsr/agent-sessions-end-terminal "agent-sessions-commands" (buf))
(declare-function rsr/agent-sessions--resolve-resume-dir "agent-sessions-commands")
(declare-function rsr/agent-sessions--emacsclient "agent-sessions-hooks")
(declare-function rsr/agent-sessions--refresh-if-visible "agent-sessions-base")
(declare-function rsr/agent-sessions--terminal-environment "agent-sessions-base")
(declare-function rsr/agent-sessions--log-open "agent-sessions-db")
(declare-function rsr/agent-sessions--take-status-alerts "agent-sessions-terminals")
(declare-function rsr/agent-sessions--put-buffer "agent-sessions-base")
(declare-function rsr/agent-sessions--call-with-window-excursion "agent-sessions-base")
(declare-function rsr/agent-sessions--buffer-window "agent-sessions-base")
(declare-function rsr/agent-sessions--window-for-pane "agent-sessions-base")
(declare-function rsr/agent-sessions--db "agent-sessions-db")
(declare-function rsr/agent-session--cleanup "agent-sessions-terminals")
(declare-function rsr/agent-sessions--log-update "agent-sessions-db")
(declare-function rsr/agent-sessions--log-close-row "agent-sessions-db")
(declare-function rsr/agent-sessions--log-supersede "agent-sessions-db")
(declare-function rsr/agent-sessions--emacs-alive-p "agent-sessions-db")
(declare-function rsr/agent-sessions--meta-get "agent-sessions-db")
(declare-function rsr/agent-sessions--meta-set "agent-sessions-db")
(declare-function rsr/agent-sessions--buffer-repo-info "agent-sessions-base")
(declare-function rsr/agent-sessions--folder-hydrate "agent-sessions-store")
(declare-function rsr/agent-sessions--rekey-session "agent-sessions-store" (old new))
(declare-function rsr/agent-orchestration--hydrate "agent-sessions-terminals")
(declare-function rsr/agent-keel-save-layout "agent-sessions-keel-layout")
(declare-function rsr/agent-keel--layout-changed "agent-sessions-keel-layout")
(declare-function rsr/agent-keel-show "agent-sessions-keel-layout")
(declare-function rsr/agent-keel--restore-job "agent-sessions-keel-layout")
(declare-function rsr/agent-keel--group-dir "agent-sessions-keel-layout")
(declare-function rsr/agent-sessions--never-saved-p "agent-sessions-restore")
(declare-function rsr/agent-sessions--take-lost-place "agent-sessions-restore")
(declare-function rsr/agent-sessions--checkout "agent-sessions-base")
(declare-function rsr/agent-sessions--safe-name "agent-sessions-base")
(declare-function ghostel-window-size "ghostel")
(declare-function ghostel-terminal-size "ghostel")
(defvar ghostel--pty-out-function)
(defvar ghostel-notification-functions)
(defvar rsr/agent-session-title)
(defvar rsr/agent-session-id)
(defvar rsr/agent-session--created-at)
(defvar rsr/agent-session--previous-id)
(defvar rsr/agent-session--log-row)
(defvar rsr/agent-session-id->buffer)
(defvar rsr/agent-session-counter)
(defvar rsr/agent-sessions)
(defvar rsr/agent-sessions--last-focused-buffer)
(defvar rsr/agent-sessions-db-file)
(defvar rsr/agent-sessions--db)
(defvar rsr/agent-sessions--open-options)
(declare-function rsr/agent-workspace--register-terminal "agent-workspace")
(declare-function rsr/agent-workspace--member-ended "agent-workspace")
(declare-function rsr/agent-workspace--member "agent-workspace")
(declare-function rsr/agent-workspace--buffer-member "agent-workspace")
(declare-function rsr/agent-sessions--session-title "agent-sessions-terminals")
(defvar rsr/agent-workspace--resume-key nil)
(defvar rsr/agent-workspace--replacing nil)
(declare-function rsr/agent-sessions--previewing-p "agent-sessions-picker")
(declare-function rsr/agent-workspace--before-jump "agent-workspace")
(declare-function rsr/agent-workspace--startup-begin "agent-workspace")
(declare-function rsr/agent-workspace--startup-restore "agent-workspace")
(defvar rsr/agent-sessions--restore-prompt)
(defvar server-socket-dir)
(defvar server-name)
(defvar server-use-tcp)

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

(defcustom rsr/agent-keel-enter-delay 0.05
  "Seconds between a sent command's text and its Enter in a keel pane.
The owner writes input to the terminal as it comes, so text and Enter sent
together are one read for the program, and a TUI such as Claude takes that
as a paste: Enter becomes a newline.  This delay makes them two reads."
  :type 'number)

(define-error 'rsr/agent-keel-error "keel")

(defun rsr/agent-keel--owner-key (owner-id)
  "Return the durable key \"keel:OWNER-ID\" for OWNER-ID, or nil."
  (and owner-id (format "keel:%s" owner-id)))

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
(defvar-local rsr/agent-keel--reconnected-at nil
  "`float-time' of the last new connection after a drop, or nil.")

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
into last wins instead.  A transient preview cannot resize the PTY."
  (unless (and (fboundp 'rsr/agent-sessions--previewing-p)
               (rsr/agent-sessions--previewing-p))
    (let ((win rsr/agent-keel--last-typed-window))
      (when (and (window-live-p win) (eq (window-buffer win) (current-buffer)))
        (setq size (rsr/agent-keel--window-size win))))
    (rsr/agent-keel--frame rsr/agent-keel--proc ?s
                           (json-encode (list (car size) (cdr size))))))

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
  (format " %s · %s · %s%s" (or rsr/agent-keel--group "")
          (abbreviate-file-name default-directory)
          (or rsr/agent-session-title "")
          (pcase rsr/agent-keel--exit
            ('nil "")
            ('gone " · gone (the owner restarted)")
            (n (format " · exited %d" n)))))

(defun rsr/agent-keel-attach (owner-id &optional size buffer-name)
  "Attach a new pane to the owner's terminal OWNER-ID and return its buffer.
The buffer is not displayed.  SIZE, (COLS . ROWS), is the size until the
replay's size frame; BUFFER-NAME defaults to \"*keel:OWNER-ID*\".  Returns
nil when the owner cannot be reached."
  (let ((buf (generate-new-buffer (or buffer-name (format "*keel:%s*" owner-id)))))
    (rsr/agent-keel--make-terminal buf (or size '(80 . 24)))
    (if (not (rsr/agent-keel--connect buf owner-id))
        (progn (let ((kill-buffer-query-functions nil)) (kill-buffer buf)) nil)
      (with-current-buffer buf
        ;; After `ghostel-make-terminal': its major mode would clear these.
        (rsr/agent-keel-pane-mode 1)
        (setq-local ghostel-notification-functions nil)
        (setq-local mode-line-format rsr/agent-keel-mode-line-format)
        (add-hook 'post-command-hook #'rsr/agent-keel--note-typing nil t)
        (add-hook 'kill-buffer-hook #'rsr/agent-keel--on-detach nil t))
      buf)))

(defun rsr/agent-keel--make-terminal (buf size)
  "Make BUF a bridged ghostel terminal of SIZE whose I/O goes to its connection.
On a pane that is one already, the terminal is replaced by an empty one and
the pane's own variables are kept."
  (ghostel-make-terminal
   buf :size size
   :send #'rsr/agent-keel--send-input
   :resize #'rsr/agent-keel--resize))

(defun rsr/agent-keel--send-input (bytes)
  "Send BYTES, which ghostel wrote for the current pane, as an input frame.
A focus report (mode 1004) is dropped: the program always believes it is
focused.  Otherwise an agent the user looked at and left is told it is
unfocused, and it then takes typed or delivered input differently."
  (unless (member bytes '("\e[I" "\e[O"))
    (rsr/agent-keel--frame rsr/agent-keel--proc ?i bytes)))

(defun rsr/agent-keel--connect (buf owner-id)
  "Open an attach connection from pane BUF to the owner's terminal OWNER-ID.
Returns the connection, or nil when the owner cannot be reached."
  (when-let* ((proc (condition-case nil
                        (make-network-process
                         :name (format "keel:%s" owner-id) :family 'local
                         :service rsr/agent-keel-socket :coding 'binary :noquery t
                         :filter #'rsr/agent-keel--filter
                         :sentinel #'rsr/agent-keel--sentinel)
                      (error nil))))
    (process-put proc 'pane buf)
    (with-current-buffer buf
      (setq rsr/agent-keel--id owner-id
            rsr/agent-keel--proc proc
            rsr/agent-keel--pending ""
            rsr/agent-keel--replaying t
            rsr/agent-keel--attached-at (float-time)))
    (process-send-string
     proc (concat (json-encode `((op . "attach") (id . ,owner-id))) "\n"))
    proc))

(defun rsr/agent-keel--reconnect (buf &optional wait)
  "Give pane BUF, whose connection dropped, a new one on the same terminal.
The screen is replayed into an emptied terminal.  With WAIT, return only
once the replay is in, for at most 2 seconds.  Returns non-nil when BUF
has a live connection after it; nil, changing nothing, when the owner
cannot be reached."
  (with-current-buffer buf
    (cond
     ((process-live-p rsr/agent-keel--proc) t)
     ((or rsr/agent-keel--exit (not rsr/agent-keel--id)) nil)
     (t
      (let ((size (or (ignore-errors (ghostel-terminal-size)) '(80 . 24))))
        ;; Connect first: an unreachable owner leaves the old screen alone.
        (when-let* ((proc (rsr/agent-keel--connect buf rsr/agent-keel--id)))
          (setq rsr/agent-keel--pending "" rsr/agent-keel--replaying t)
          (rsr/agent-keel--make-terminal buf size)
          (setq rsr/agent-keel--reconnected-at (float-time))
          (when wait
            (let ((deadline (+ (float-time) 2)))
              (while (and rsr/agent-keel--replaying (process-live-p proc)
                          (< (float-time) deadline))
                (accept-process-output proc 0.05))))
          (process-live-p proc)))))))

(defun rsr/agent-keel-ensure-connected (buf)
  "Make sure pane BUF can reach its terminal before input is sent to it.
A dropped connection is replaced first.  Signals `rsr/agent-keel-error'
when the terminal cannot be reached, so input is never counted as sent
when it went nowhere.  Does nothing for a buffer that is not a pane."
  (when (rsr/agent-keel-pane-p buf)
    (with-current-buffer buf
      (unless (or rsr/agent-keel--exit (rsr/agent-keel--reconnect buf t))
        (signal 'rsr/agent-keel-error
                (list (format "terminal %s: no connection to the owner at %s"
                              rsr/agent-keel--id rsr/agent-keel-socket)))))))

(defun rsr/agent-keel--reply (line)
  "Read the attach reply LINE into the current pane."
  (let ((reply (ignore-errors
                 (json-parse-string (decode-coding-string line 'utf-8)
                                    :object-type 'alist :array-type 'list
                                    :null-object nil :false-object nil))))
    (if (not (eq (alist-get 'ok reply) t))
        (progn (process-put rsr/agent-keel--proc 'refused t)
               (message "keel: cannot attach %s: %s" rsr/agent-keel--id
                        (or (alist-get 'error reply) "bad reply")))
      (setq rsr/agent-keel--pid (alist-get 'pid reply))
      (when-let* ((title (alist-get 'title reply)))
        (setq-local rsr/agent-session-title title))
      (when-let* ((cwd (alist-get 'cwd reply))
                  ((file-directory-p cwd)))
        (setq default-directory (file-name-as-directory cwd))))))

(defconst rsr/agent-keel--replay-dropped-effects
  '(ghostel--osc52-handle ghostel--osc52-eval ghostel--bell
    ghostel--handle-notification)
  "ghostel's effects a replay must never run: clipboard writes, evals, bells
and notifications that the program sent long ago.")

(defvar rsr/agent-keel--replayed nil
  "Non-nil while an effect of replayed output runs.
What it applies is what the program said long ago: a status record it sets
is kept, so the pane shows what its program last reported, but it is old
news and alerts nothing (`rsr/agent-sessions--program-status-changed').")

(defun rsr/agent-keel--run-replayed (fn &rest args)
  "Apply FN to ARGS as an effect of replayed output (`rsr/agent-keel--replayed')."
  (let ((rsr/agent-keel--replayed t))
    (apply fn args)))

(defun rsr/agent-keel--write-replay (payload)
  "Write replayed PAYLOAD with no replies and none of its side effects.
ghostel only schedules an effect while it parses (`ghostel--defer') and runs
it from a timer, after the `r' frame may have come, when the pane no longer
reads as replaying; so each effect is settled here, as it is scheduled.  The
ones a replay must never run are dropped; the rest, OSC 7501 records among
them, run as replayed (`rsr/agent-keel--run-replayed'), which they carry to
their timer."
  (let ((defer (symbol-function 'ghostel--defer))
        (rsr/agent-keel--replayed t))
    (cl-letf (((symbol-function 'ghostel--defer)
               (lambda (fn &rest args)
                 (unless (memq fn rsr/agent-keel--replay-dropped-effects)
                   (apply defer #'rsr/agent-keel--run-replayed fn args)))))
      (ghostel-write-output payload t))))

(defun rsr/agent-keel--handle (buf type payload)
  "Act on one frame of TYPE carrying PAYLOAD in pane BUF."
  (pcase type
    (?o (if rsr/agent-keel--replaying
            (rsr/agent-keel--write-replay payload)
          (ghostel-write-output payload)))
    (?s (pcase (ignore-errors (json-parse-string payload :array-type 'list))
          (`(,cols ,rows) (ghostel-set-size (cons cols rows)))))
    (?t (setq-local rsr/agent-session-title (decode-coding-string payload 'utf-8))
        (rsr/agent-sessions--refresh-if-visible))
    (?r (setq rsr/agent-keel--replaying nil
              rsr/agent-keel--replayed-at (float-time))
        ;; Now say how big this pane really is.
        (when-let* ((win (rsr/agent-sessions--buffer-window buf t)))
          (ghostel-fit-window win)))
    ;; The pid may now name another process.
    (?x (setq rsr/agent-keel--exit (string-to-number payload)
              rsr/agent-keel--pid nil)
        (when rsr/agent-keel--id
          (ignore-errors (rsr/agent-keel--mark-ended rsr/agent-keel--id)))
        (when ghostel--pty-out-function (ghostel-end-terminal))
        (rsr/agent-sessions--refresh-if-visible)
        ;; The frame carries the status only: whether a kill caused it is the
        ;; owner's to say, once this frame is handled.
        (run-at-time 0 nil #'rsr/agent-keel--end-if-killed buf))))

(defun rsr/agent-keel--end-if-killed (buf &optional info)
  "End pane BUF's row and buffer when its terminal was ended by an explicit kill.
That is `keel kill ID' (the owner reports the terminal as `killed') or
`keel kill --forget ID' (the terminal has left the owner's table), run from
any shell: the same confirmed end as `k' and `emacs-agent kill', through
`rsr/agent-sessions-end-terminal'.  An exit, a signal from elsewhere and a
crash end nothing here, and neither does an owner that does not answer or that
predates the field: the row stays, stopped, until `k'.  INFO is the owner's
`list' entry for the terminal when the caller has it."
  (when (and (buffer-live-p buf) (rsr/agent-keel-pane-p buf)
             (or info (integerp (buffer-local-value 'rsr/agent-keel--exit buf)))
             (not (buffer-local-value 'rsr/agent-sessions--ending buf)))
    (let* ((owner-id (buffer-local-value 'rsr/agent-keel--id buf))
           (reply (and (not info)
                       (ignore-errors (rsr/agent-keel--call '((op . "list"))))))
           (info (or info
                     (seq-find (lambda (tm) (equal (alist-get 'id tm) owner-id))
                               (alist-get 'terminals reply)))))
      (when (and (or info reply) (or (null info) (eq (alist-get 'killed info) t)))
        (when-let* ((reason (rsr/agent-sessions-end-terminal buf)))
          (message "keel: %s was killed but could not be ended: %s" owner-id reason))))))

(defun rsr/agent-keel--filter (proc chunk)
  "Read the owner's reply line, then its frames, from CHUNK for PROC's pane."
  (let ((buf (process-get proc 'pane)))
    (when (and (buffer-live-p buf)
               (eq proc (buffer-local-value 'rsr/agent-keel--proc buf)))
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
  "Act on PROC's connection to the owner being gone.
A pane whose terminal still runs gets a new connection at once, unless
the last one was made moments ago (then the sync timer retries).  A
pane that was detached, or whose terminal ended, is left as it is."
  (let ((buf (process-get proc 'pane)))
    (when (and (not (process-live-p proc)) (buffer-live-p buf)
               (eq proc (buffer-local-value 'rsr/agent-keel--proc buf)))
      (with-current-buffer buf
        (when ghostel--pty-out-function (ghostel-end-terminal))
        (unless (or rsr/agent-keel--exit (process-get proc 'detached)
                    (process-get proc 'refused)
                    (and rsr/agent-keel--reconnected-at
                         (< (- (float-time) rsr/agent-keel--reconnected-at) 5)))
          (run-at-time 0 nil #'rsr/agent-keel--reconnect-if-dropped buf))))))

(defun rsr/agent-keel--reconnect-if-dropped (buf)
  "Reconnect pane BUF when it is still live and without a connection."
  (when (buffer-live-p buf)
    (ignore-errors (rsr/agent-keel--reconnect buf))))

(defun rsr/agent-keel-sync-screen (buf)
  "Draw pane BUF's screen into its text now; nil when BUF is not a pane."
  (when (rsr/agent-keel-pane-p buf)
    (with-current-buffer buf (ghostel--commit-frame buf) t)))

(defun rsr/agent-keel--on-detach ()
  "Close this pane's connection; the terminal keeps running."
  (when (process-live-p rsr/agent-keel--proc)
    (process-put rsr/agent-keel--proc 'detached t)
    (delete-process rsr/agent-keel--proc)))

;;; Opening a terminal

(defvar rsr/agent-keel--group-override nil "A group name bound by a caller that knows it.")
(defvar rsr/agent-keel--seed nil
  "An old owner id whose file seeds the next terminal opened.
Bound by `rsr/agent-keel--restore-job' around each terminal it opens.")

(defun rsr/agent-keel--group-of-session (session)
  "The group of SESSION's buffer when it is a pane, else nil."
  (when-let* ((buf (plist-get session :buffer))
              ((buffer-live-p buf))
              ((rsr/agent-keel-pane-p buf)))
    (buffer-local-value 'rsr/agent-keel--group buf)))

(defun rsr/agent-keel-group-of (dir)
  "The dashboard group a terminal in DIR belongs to.
The repository's name when DIR is in a checkout, else DIR's last component."
  (or rsr/agent-keel--group-override
      (if-let* ((checkout (rsr/agent-sessions--checkout dir)))
          (rsr/agent-sessions--safe-name (car checkout))
        (file-name-nondirectory (directory-file-name dir)))))

(defconst rsr/agent-keel--dropped-env-prefixes
  '("EMACS_AGENT_" "EXPLORE_" "LAUNCH_" "CLAUDE_CODE_" "PI_SESSION" "PI_CODING_AGENT")
  "Prefixes of names never copied from `process-environment' into a terminal.")

(defconst rsr/agent-keel--dropped-env-names
  '("TMUX" "TMUX_PANE" "CLAUDECODE" "CLAUDE_PID" "EMACS_SOCKET_NAME")
  "Names never copied from `process-environment' into a terminal.")

(defun rsr/agent-keel--env-dropped-p (name)
  "Non-nil when NAME must not be inherited by a terminal."
  (or (member name rsr/agent-keel--dropped-env-names)
      (seq-some (lambda (prefix) (string-prefix-p prefix name))
                rsr/agent-keel--dropped-env-prefixes)))

(defun rsr/agent-keel--environment (id)
  "The whole environment, an alist, of a terminal whose dashboard id is ID.
This Emacs's own environment without its agent and tmux variables, then
the variables every session terminal gets, which win over inherited ones."
  (let ((env nil))
    (dolist (entry process-environment)
      (when-let* ((eq (string-search "=" entry))
                  (name (substring entry 0 eq))
                  ((not (assoc name env)))
                  ((not (rsr/agent-keel--env-dropped-p name))))
        (push (cons name (substring entry (1+ eq))) env)))
    (dolist (pair (append
                   (mapcar (lambda (entry)
                             (let ((eq (string-search "=" entry)))
                               (cons (substring entry 0 eq) (substring entry (1+ eq)))))
                           (rsr/agent-sessions--terminal-environment id))
                   `(("TERM" . ,rsr/agent-keel-term)
                     ("INSIDE_EMACS" . "ghostel")
                     ("EMACS_AGENT_SPOOL" . ,rsr/agent-sessions-spool-directory))
                   (when (and (boundp 'server-socket-dir) server-socket-dir
                              (not (bound-and-true-p server-use-tcp)))
                     `(("EMACS_SOCKET_NAME"
                        . ,(expand-file-name server-name server-socket-dir))))
                   (when-let* ((client (rsr/agent-sessions--emacsclient)))
                     `(("EMACSCLIENT" . ,client)))))
      (setq env (cons pair (cl-remove (car pair) env :key #'car :test #'equal))))
    (nreverse env)))

(defun rsr/agent-keel--open-size ()
  "The size (COLS . ROWS) a new terminal starts with."
  (let ((win (rsr/agent-sessions--window-for-pane)))
    (or (and win
             (with-selected-window win
               (with-current-buffer (window-buffer win)
                 (and (derived-mode-p 'ghostel-mode) (ghostel-window-size)))))
        (and win
             (ignore-errors (with-selected-window win
                              (cons (window-max-chars-per-line win)
                                    (window-screen-lines)))))
        '(80 . 24))))

(defun rsr/agent-keel--new-id ()
  "A fresh dashboard id, \"<emacs-pid>-<counter>\", that nothing knows yet.
An earlier Emacs with the same pid may have left ids in the owner-id map,
and another pane may carry one as an alias; those are skipped."
  (let ((db (rsr/agent-keel--db-ensure))
        id)
    (while (progn
             (setq id (format "%d-%d" (emacs-pid) (cl-incf rsr/agent-session-counter)))
             (or (gethash id rsr/agent-session-id->buffer)
                 (sqlite-select db "SELECT 1 FROM keel_terminals
                                     WHERE owner_id = ?1 OR id = ?1 LIMIT 1"
                                (list id)))))
    id))

(defun rsr/agent-keel-open (dir bufname)
  "Start a shell in DIR under the owner and show it in a pane named BUFNAME.
With `rsr/agent-keel--seed', the old terminal's output comes first; when
the owner has none for it, the shell starts fresh.  Returns the pane."
  (let* ((size (rsr/agent-keel--open-size))
         (start (lambda (id history)
                  (rsr/agent-keel--call
                   `((op . "start") (id . ,id)
                     (cmd . ,(vector (or (getenv "SHELL") "/bin/zsh") "-l"))
                     (cwd . ,(expand-file-name dir))
                     (env . ,(rsr/agent-keel--environment id))
                     (cols . ,(truncate (car size))) (rows . ,(truncate (cdr size)))
                     ,@(when history `((history . ,history)))))))
         (id (rsr/agent-keel--new-id))
         (history rsr/agent-keel--seed)
         (id-retried nil)
         (reply 'retry)
         (buf nil))
    (while (eq reply 'retry)
      (setq reply
            (condition-case err
                (funcall start id history)
              (rsr/agent-keel-error
               (cond
                ;; A terminal of an earlier Emacs with this pid, unknown here.
                ((and (equal (cadr err) "id in use") (not id-retried))
                 (setq id (rsr/agent-keel--new-id) id-retried t)
                 'retry)
                ((and history (string-prefix-p "no history" (or (cadr err) "")))
                 (message "keel: no old output for %s; starting fresh" history)
                 (setq history nil)
                 'retry)
                (t (signal (car err) (cdr err))))))))
    (unless reply
      (user-error "keel: the owner at %s is not reachable" rsr/agent-keel-socket))
    (setq buf (rsr/agent-keel-attach id nil bufname))
    (unless buf
      (user-error "keel: the owner at %s is not reachable" rsr/agent-keel-socket))
    (rsr/agent-keel--register buf id)
    (when (fboundp 'rsr/agent-workspace--register-terminal)
      (when (and rsr/agent-keel--seed (not rsr/agent-workspace--resume-key))
        (rsr/agent-sessions--rekey-session
         (rsr/agent-keel--owner-key rsr/agent-keel--seed) (rsr/agent-keel--owner-key id)))
      (rsr/agent-workspace--register-terminal buf t))
    (rsr/agent-sessions--log-open buf)
    (rsr/agent-keel--record buf)
    (unless (plist-get rsr/agent-sessions--open-options :silent)
      (when (fboundp 'rsr/agent-workspace--before-jump)
        (rsr/agent-workspace--before-jump))
      (rsr/agent-keel-show buf))
    (rsr/agent-sessions--refresh-if-visible)
    buf))

(defun rsr/agent-keel--query-kill ()
  "Ask whether killing this pane also ends its terminal; always allow the kill.
Runs before any `kill-buffer-hook', so the answer, kept in
`rsr/agent-keel--detach-only', is what the hooks act on.  An ended terminal
and a programmatic kill (query functions bound to nil) never ask.  It is on the
global hook, not a buffer-local one, so that such a binding silences it."
  (unless (or (not (rsr/agent-keel-pane-p (current-buffer)))
              rsr/agent-keel--exit rsr/agent-keel--detach-only
              (y-or-n-p
               (format "End terminal %s and its program too? (n keeps it running under keel and only detaches this pane) "
                       rsr/agent-keel--id)))
    (setq rsr/agent-keel--detach-only t))
  t)

;; Global on purpose: see the docstring.
(add-hook 'kill-buffer-query-functions #'rsr/agent-keel--query-kill)

(defun rsr/agent-keel--workspace-member-key (owner-id &optional agent-sid)
  "Return OWNER-ID's existing membership key, trying durable AGENT-SID first."
  (when (fboundp 'rsr/agent-workspace--member)
    (let ((shell-key (rsr/agent-keel--owner-key owner-id)))
      (cond ((and agent-sid (rsr/agent-workspace--member agent-sid)) agent-sid)
            ((rsr/agent-workspace--member shell-key) shell-key)))))

(defun rsr/agent-keel--workspace-member-keys (owner-id &optional agent-sid)
  "Return every existing membership key of OWNER-ID, durable AGENT-SID's first.
A pane whose agent went with the owner can be filed again under its shell
key while the agent's row stays, so a terminal may hold both."
  (when (fboundp 'rsr/agent-workspace--member)
    (seq-filter #'rsr/agent-workspace--member
                (delete-dups (delq nil (list agent-sid (rsr/agent-keel--owner-key owner-id)))))))

(defun rsr/agent-keel--end-members (keys title)
  "End each workspace member of KEYS, passing its things up under TITLE.
The owner has ended the terminal: a failure here must not turn it into a detach."
  (dolist (key keys)
    (condition-case err (rsr/agent-workspace--member-ended key title)
      (error (message "keel: could not end %s: %s" key (error-message-string err))))))

(defun rsr/agent-keel-kill-terminal (owner-id)
  "End the owner's terminal OWNER-ID and forget its row on confirmation.
When the owner cannot answer, retain membership for the next reconciliation."
  (let* ((buf (rsr/agent-keel--buffer-for-owner-id owner-id))
         (row (rsr/agent-keel--log-row-for owner-id))
         (keys (unless rsr/agent-workspace--replacing
                 (delete-dups
                  (delq nil (cons (and buf (fboundp 'rsr/agent-workspace--buffer-member)
                                       (plist-get (rsr/agent-workspace--buffer-member buf) :key))
                                  (rsr/agent-keel--workspace-member-keys
                                   owner-id (plist-get row :agent-sid)))))))
         (title (or (and buf (fboundp 'rsr/agent-sessions--session-title)
                         (rsr/agent-sessions--session-title (list :buffer buf)))
                    (plist-get row :title) (and buf (buffer-name buf)) owner-id))
         (ended (condition-case err
                    (rsr/agent-keel--call `((op . "kill") (id . ,owner-id) (forget . t)))
                  (rsr/agent-keel-error
                   (if (equal (cadr err) "no such terminal") t
                     (signal (car err) (cdr err)))))))
    (when ended
      (rsr/agent-keel--mark-ended owner-id)
      (rsr/agent-keel--end-members keys title))
    ended))

(defun rsr/agent-keel--on-kill ()
  "End or detach the terminal of the pane being killed, from `kill-buffer-hook'.
Runs before `rsr/agent-session--cleanup'.  An unreachable owner is ignored.
A pane whose terminal went with the owner only detaches: there is nothing
to end, and its record stays lost, so its row stays until `k'."
  (rsr/agent-keel--on-detach)
  (unless (or (eq rsr/agent-keel--exit 'gone)
              rsr/agent-keel--detach-only
              (ignore-errors (rsr/agent-keel-kill-terminal rsr/agent-keel--id)))
    (setq rsr/agent-keel--detach-only t))
  (when (or rsr/agent-keel--detach-only (eq rsr/agent-keel--exit 'gone))
    (progn
        (ignore-errors (rsr/agent-keel--record (current-buffer)))
        (let ((buf (current-buffer)))
          ;; Its own id and every alias: none may resolve to a dead buffer.
          (maphash (lambda (k v) (when (eq v buf) (remhash k rsr/agent-session-id->buffer)))
                   rsr/agent-session-id->buffer)
          (when (eq rsr/agent-sessions--last-focused-buffer buf)
            (setq rsr/agent-sessions--last-focused-buffer nil)))
        (when rsr/agent-session-id
          (remhash rsr/agent-session-id rsr/agent-sessions)
          (rsr/agent-sessions--refresh-if-visible))
        (rsr/agent-keel--adopt-later rsr/agent-keel--id))))

(defun rsr/agent-keel--adopt-later (owner-id)
  "Give the owner's terminal OWNER-ID a hidden pane as soon as this command ends.
For a pane just detached: its terminal stays a row, and hooks carrying its
old id land on the new pane instead of waiting for the sync.  The socket
and database in effect now are the ones used then."
  (run-at-time 0 nil #'rsr/agent-keel--adopt owner-id
               (list rsr/agent-keel-socket rsr/agent-sessions-db-file
                     rsr/agent-sessions--db)))

(defun rsr/agent-keel--adopt (owner-id context)
  "Take up the owner's terminal OWNER-ID if it runs and has no pane.
CONTEXT is (SOCKET DB-FILE DB) from `rsr/agent-keel--adopt-later'."
  (let ((rsr/agent-keel-socket (nth 0 context))
        (rsr/agent-sessions-db-file (nth 1 context))
        (rsr/agent-sessions--db (nth 2 context)))
    (ignore-errors
      (when-let* ((info (seq-find (lambda (tm) (equal (alist-get 'id tm) owner-id))
                                  (rsr/agent-keel-list))))
        (rsr/agent-keel--take-up (list info))))))

(defun rsr/agent-keel--register (buf id &optional previous-id)
  "Make pane BUF the dashboard's terminal ID, also known as PREVIOUS-ID.
What was kept under PREVIOUS-ID (a member row, attachments) moves to the
pane's durable key; a pane's is its owner's id, which a reattach keeps."
  (rsr/agent-sessions--take-status-alerts buf)
  (with-current-buffer buf
    (setq-local rsr/agent-session-id id)
    (setq-local rsr/agent-session--created-at (current-time))
    (setq rsr/agent-keel--group (rsr/agent-keel-group-of default-directory))
    (puthash id buf rsr/agent-session-id->buffer)
    (when previous-id
      (setq-local rsr/agent-session--previous-id previous-id)
      (puthash previous-id buf rsr/agent-session-id->buffer)
      (when rsr/agent-keel--id
        (rsr/agent-sessions--rekey-session
         previous-id (rsr/agent-keel--owner-key rsr/agent-keel--id))))
    (add-hook 'kill-buffer-hook #'rsr/agent-session--cleanup nil t)
    (add-hook 'kill-buffer-hook #'rsr/agent-keel--on-kill nil t)))

;; The table maps the owner's ids to the dashboard's: a pane opened again
;; after a restart is a new dashboard id on the same owner terminal.

(defvar rsr/agent-keel--db-ensured nil
  "The database handle `keel_terminals' was last made sure of in.")

(defun rsr/agent-keel--db-columns (db)
  "Give DB's `keel_terminals' the columns later records added, if it lacks them.
A record from before them is a terminal not ended.  The changeover to schema 4
calls this too, on the handle it is given, before it reads the records."
  (dolist (col '(("ended" . "INTEGER NOT NULL DEFAULT 0")
                 ("instance" . "TEXT")
                 ("set_id" . "TEXT")))
    (unless (sqlite-select
             db "SELECT 1 FROM pragma_table_info('keel_terminals') WHERE name = ?"
             (list (car col)))
      (sqlite-execute db (format "ALTER TABLE keel_terminals ADD COLUMN %s %s"
                                 (car col) (cdr col))))))

(defun rsr/agent-keel--db-ensure ()
  "Make sure `keel_terminals' and `keel_sets' are current, the old tables gone.
Return the database."
  (let ((db (rsr/agent-sessions--db)))
    (unless (eq db rsr/agent-keel--db-ensured)
      (sqlite-execute db "CREATE TABLE IF NOT EXISTS keel_terminals (
  owner_id TEXT PRIMARY KEY, id TEXT NOT NULL, group_name TEXT, cwd TEXT,
  title TEXT, status TEXT, last_event TEXT, updated_at INTEGER NOT NULL)")
      (sqlite-execute db "CREATE INDEX IF NOT EXISTS keel_terminals_id
  ON keel_terminals (id)")
      (rsr/agent-keel--db-columns db)
      (sqlite-execute db "CREATE TABLE IF NOT EXISTS keel_sets (
  set_id TEXT PRIMARY KEY, state TEXT NOT NULL, updated_at INTEGER NOT NULL)")
      (sqlite-execute db "DROP TABLE IF EXISTS keel_layouts")
      (setq rsr/agent-keel--db-ensured db))
    db))

(defun rsr/agent-keel--record (buf &optional info)
  "Write pane BUF's row of `keel_terminals'.
INFO, an alist from the owner's `list', supplies the directory."
  (let ((db (rsr/agent-keel--db-ensure)))
    (with-current-buffer buf
      (let ((session (and rsr/agent-session-id
                          (gethash rsr/agent-session-id rsr/agent-sessions))))
        (sqlite-execute
         db "INSERT INTO keel_terminals
               (owner_id, id, group_name, cwd, title, status, last_event, updated_at,
                instance)
             VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
             ON CONFLICT (owner_id) DO UPDATE SET
               id = excluded.id, group_name = excluded.group_name,
               cwd = excluded.cwd, title = excluded.title, status = excluded.status,
               last_event = excluded.last_event, updated_at = excluded.updated_at,
               instance = COALESCE(excluded.instance, keel_terminals.instance)"
         (list rsr/agent-keel--id rsr/agent-session-id rsr/agent-keel--group
               (or (alist-get 'cwd info) default-directory)
               rsr/agent-session-title
               (and (plist-get session :status)
                    (format "%s" (plist-get session :status)))
               (plist-get session :last-event)
               (truncate (float-time))
               ;; A gone pane ran under the old instance; the record keeps it.
               (and (not (eq rsr/agent-keel--exit 'gone)) rsr/agent-keel--instance)))))))

(defvar rsr/agent-keel-ended-functions nil
  "Run with the owner id of a terminal whose record was just marked ended.")

(defun rsr/agent-keel--mark-ended (owner-id)
  "Mark OWNER-ID's record ended, then run `rsr/agent-keel-ended-functions'."
  (sqlite-execute (rsr/agent-keel--db-ensure)
                  "UPDATE keel_terminals SET ended = 1, updated_at = ?
                    WHERE owner_id = ?"
                  (list (truncate (float-time)) owner-id))
  (run-hook-with-args 'rsr/agent-keel-ended-functions owner-id))

(defun rsr/agent-keel--recorded (owner-id)
  "The row of OWNER-ID as a plist.
Keys: :owner-id :id :group :cwd :title :status :last-event :ended :instance
:set-id."
  (when-let* ((row (car (sqlite-select
                         (rsr/agent-keel--db-ensure)
                         "SELECT owner_id, id, group_name, cwd, title, status, last_event,
                                 ended, instance, set_id
                            FROM keel_terminals WHERE owner_id = ?"
                         (list owner-id)))))
    (cl-mapcan #'list '(:owner-id :id :group :cwd :title :status :last-event :ended :instance
                        :set-id)
                row)))

(defun rsr/agent-keel--owner-id-for (dashboard-id)
  "The owner id whose terminal is now the dashboard's DASHBOARD-ID, or nil."
  (caar (sqlite-select (rsr/agent-keel--db-ensure)
                       "SELECT owner_id FROM keel_terminals WHERE id = ?"
                       (list dashboard-id))))

;;; Reattach, adopt and sync

;; After a restart the owner still runs the terminals; each gets a pane under
;; a fresh dashboard id.  Its identity (agent, title, status) comes from the
;; session log through `keel_terminals', and the ids it had before are kept
;; as aliases so hooks and mail carrying them still land.

(defun rsr/agent-keel--buffer-for-owner-id (owner-id)
  "The live pane on the owner's terminal OWNER-ID, or nil."
  (seq-find (lambda (b)
              (and (rsr/agent-keel-pane-p b)
                   (equal (buffer-local-value 'rsr/agent-keel--id b) owner-id)))
            (buffer-list)))

(defun rsr/agent-keel--log-row-for (owner-id)
  "The last session-log row of the owner's terminal OWNER-ID, as a plist.
Looked up under the dashboard id the map holds for it, else OWNER-ID itself.
Returns (:agent-sid :agent-type :worktree :title :emacs-sid :repo :label
:close-reason :closed-at) or nil."
  (let ((dashboard-id (or (plist-get (rsr/agent-keel--recorded owner-id) :id)
                          owner-id)))
    (when-let* ((row (car (sqlite-select
                           (rsr/agent-sessions--db)
                           "SELECT agent_sid, agent_type, worktree, title, emacs_sid,
                                   repo, label, close_reason, closed_at
                              FROM sessions WHERE emacs_sid = ?
                             ORDER BY id DESC LIMIT 1"
                           (list dashboard-id)))))
      (cl-mapcan #'list '(:agent-sid :agent-type :worktree :title :emacs-sid
                          :repo :label :close-reason :closed-at)
                 row))))

(defun rsr/agent-keel--other-emacs-p (emacs-sid)
  "Non-nil when EMACS-SID was minted by another Emacs that still runs.
This Emacs never counts: an id of its own with no pane was detached here."
  (and (/= (string-to-number emacs-sid) (emacs-pid))
       (rsr/agent-sessions--emacs-alive-p emacs-sid)))

(defun rsr/agent-keel--end-killed-orphan (owner-id)
  "End OWNER-ID, a killed terminal that has no pane, as its pane's end would.
That is `rsr/agent-keel-kill-terminal': forget it at the owner, mark its record
ended and end its member.  An owner that does not answer leaves it for the
next sync."
  (condition-case err (rsr/agent-keel-kill-terminal owner-id)
    (error (message "keel: %s was killed but could not be ended: %s"
                    owner-id (error-message-string err)))))

(defun rsr/agent-keel--take-up (terminals &optional skip-live-emacs)
  "Give each terminal in TERMINALS that has no pane a pane, and return them.
TERMINALS are alists from the owner's `list'.  With SKIP-LIVE-EMACS, a
terminal whose last log row belongs to another Emacs still running is left
to it.  A terminal the owner reports as killed gets no pane: it is ended."
  (let (made)
    (dolist (info terminals)
      (let* ((owner-id (alist-get 'id info))
             (row (rsr/agent-keel--log-row-for owner-id))
             (rec (rsr/agent-keel--recorded owner-id))
             (cwd (alist-get 'cwd info))
             (worktree (plist-get row :worktree))
             (dir (file-name-as-directory
                   (cond ((and worktree (file-directory-p worktree)) worktree)
                         ((and cwd (file-directory-p cwd)) cwd)
                         (t default-directory))))
             (agent-sid (plist-get row :agent-sid)))
        (unless (or (rsr/agent-keel--buffer-for-owner-id owner-id)
                    (and skip-live-emacs row
                         (rsr/agent-keel--other-emacs-p (plist-get row :emacs-sid)))
                    ;; Killed while no pane held it: end it at the owner, as
                    ;; the pane would have, rather than adopt what the spool
                    ;; replay and the screen restore would then reach.
                    (and (eq (alist-get 'killed info) t)
                         (progn (rsr/agent-keel--end-killed-orphan owner-id) t)))
          (when-let* ((id (rsr/agent-keel--new-id))
                      (buf (rsr/agent-keel-attach
                            owner-id nil
                            (format "%s-keel" (file-name-nondirectory
                                               (directory-file-name dir))))))
            (with-current-buffer buf (setq default-directory dir))
            (rsr/agent-keel--register buf id (plist-get row :emacs-sid))
            (with-current-buffer buf
              (unless (member owner-id (list id (plist-get row :emacs-sid)))
                (puthash owner-id buf rsr/agent-session-id->buffer))
              (when-let* ((group (plist-get rec :group)))
                (setq rsr/agent-keel--group group))
              (when (plist-get row :title)
                (setq-local rsr/agent-session-title (plist-get row :title))))
            (rsr/agent-sessions--log-open buf)
            (when agent-sid
              (let ((repo (rsr/agent-sessions--buffer-repo-info buf))
                    (status (plist-get rec :status)))
                ;; A registry entry as a hook would write it, with the status last recorded.
                (puthash id (list :buffer buf
                                  :agent-type (plist-get row :agent-type)
                                  :agent-session-id agent-sid
                                  :status (if status (intern status) 'stopped)
                                  :last-event (or (plist-get rec :last-event) "reattach")
                                  :repo (plist-get repo :repo)
                                  :repo-root (plist-get repo :repo-root)
                                  :worktree (plist-get repo :worktree)
                                  :worktree-name (plist-get repo :worktree-name)
                                  :branch (plist-get repo :branch)
                                  :worktree-path (plist-get repo :worktree-path))
                         rsr/agent-sessions))
              (rsr/agent-sessions--log-update buf (plist-get row :agent-type) agent-sid)
              (rsr/agent-sessions--folder-hydrate buf agent-sid)
              (rsr/agent-orchestration--hydrate id))
            (when (fboundp 'rsr/agent-workspace--register-terminal)
              (rsr/agent-workspace--register-terminal buf))
            (rsr/agent-keel--supersede-own-rows (plist-get row :emacs-sid) buf)
            (rsr/agent-keel--record buf info)
            (push buf made)))))
    (when made (rsr/agent-sessions--refresh-if-visible))
    (nreverse made)))

(defun rsr/agent-keel--supersede-own-rows (old-id buf)
  "Retire the log rows still open under OLD-ID now that pane BUF has the terminal.
Only an id of this Emacs: its pane was detached here and its row left
open, while a dead Emacs's rows are the startup reaper's to close."
  (when (and old-id (= (string-to-number old-id) (emacs-pid)))
    (dolist (r (sqlite-select (rsr/agent-sessions--db)
                              "SELECT id FROM sessions
                                WHERE emacs_sid = ? AND closed_at IS NULL AND id <> ?"
                              (list old-id (or (buffer-local-value
                                                'rsr/agent-session--log-row buf)
                                               -1))))
      (rsr/agent-sessions--log-supersede (car r)))))

(defun rsr/agent-keel-reattach ()
  "Give a pane to each of the owner's terminals that has none.
Terminals another running Emacs holds are left to it.  Returns the new panes."
  (interactive)
  ;; Not `rsr/agent-keel-list': an empty owner must not read as unreachable.
  (let ((reply (ignore-errors (rsr/agent-keel--call '((op . "list"))))))
    (if (not reply)
        (progn (message "keel: owner not reachable") nil)
      (setq rsr/agent-keel--instance (alist-get 'instance reply))
      (let ((made (rsr/agent-keel--take-up (alist-get 'terminals reply) t)))
        (when (called-interactively-p 'interactive)
          (message "Reattached %d keel terminal(s)" (length made)))
        made))))

(defun rsr/agent-keel-adopt-all ()
  "Give a pane to each of the owner's terminals that has none, whoever held it."
  (interactive)
  (rsr/agent-keel--take-up (rsr/agent-keel-list)))

(defun rsr/agent-keel--panes ()
  "The live keel panes."
  (seq-filter #'rsr/agent-keel-pane-p (buffer-list)))

(defun rsr/agent-keel--gone (buf)
  "End pane BUF, whose terminal a restarted owner no longer has."
  (with-current-buffer buf
    (rsr/agent-keel--on-detach)
    (when ghostel--pty-out-function (ghostel-end-terminal))
    (setq rsr/agent-keel--exit 'gone)
    (when rsr/agent-session--log-row
      (rsr/agent-sessions--log-close-row rsr/agent-session--log-row "crash")
      (setq-local rsr/agent-session--log-row nil))))

(defun rsr/agent-keel--end-forgotten (ids)
  "End each pane whose terminal the same owner no longer lists among IDS.
With the owner unrestarted, a terminal leaves its table only by
`keel kill --forget', which a pane already exited or disconnected is never
told of: it is as explicit as a kill, and the same teardown ends it.  A pane
lost with an earlier owner (`gone'), one already being ended and one with no
terminal yet are not this."
  (dolist (buf (rsr/agent-keel--panes))
    (let ((owner-id (buffer-local-value 'rsr/agent-keel--id buf)))
      (when (and owner-id
                 (not (member owner-id ids))
                 (not (eq (buffer-local-value 'rsr/agent-keel--exit buf) 'gone))
                 (not (buffer-local-value 'rsr/agent-sessions--ending buf)))
        (when-let* ((reason (rsr/agent-sessions-end-terminal buf)))
          (message "keel: %s was forgotten but could not be ended: %s"
                   owner-id reason))))))

(defvar rsr/agent-keel--reconcile-pending nil
  "Non-nil when startup could not reach the owner to sort the records.
The first sync that reaches it does so instead.")

(defun rsr/agent-keel--sync ()
  "Bring the panes in line with the owner's terminals; the sync timer's body.
A changed instance id means the owner restarted: panes on terminals it no
longer lists read as gone; with the same owner, a pane on a terminal it no
longer lists was forgotten and is ended.  Terminals another running Emacs
holds are left to it.  Nothing escapes: an unreachable owner is nil."
  (condition-case err
      ;; Not `rsr/agent-keel-list': an empty owner must not read as unreachable.
      (when-let* ((reply (rsr/agent-keel--call '((op . "list")))))
        (let ((before rsr/agent-keel--instance)
              (starting rsr/agent-keel--reconcile-pending)
              (terminals (alist-get 'terminals reply))
              (ids nil))
          (setq rsr/agent-keel--instance (alist-get 'instance reply)
                ids (mapcar (lambda (tm) (alist-get 'id tm)) terminals))
          (when (and before (not (equal before rsr/agent-keel--instance)))
            (let ((gone (seq-remove (lambda (b) (or (buffer-local-value 'rsr/agent-keel--exit b)
                                                    (member (buffer-local-value 'rsr/agent-keel--id b)
                                                            ids)))
                                    (rsr/agent-keel--panes))))
              (mapc #'rsr/agent-keel--gone gone)
              (message "keel restarted: %d terminal(s) gone" (length gone)))
            (unless rsr/agent-keel--reconcile-pending
              (rsr/agent-keel--reconcile-records ids nil)))
          (when (and before (equal before rsr/agent-keel--instance))
            (rsr/agent-keel--end-forgotten ids))
          (when rsr/agent-keel--reconcile-pending
            (rsr/agent-keel--reconcile-at-startup ids))
          (let (orphans)
            (dolist (info terminals)
              (if-let* ((buf (rsr/agent-keel--buffer-for-owner-id (alist-get 'id info))))
                  (with-current-buffer buf
                    (when-let* ((cwd (alist-get 'cwd info))
                                ((file-directory-p cwd)))
                      (setq default-directory (file-name-as-directory cwd)))
                    (when-let* ((title (alist-get 'title info)))
                      (setq-local rsr/agent-session-title title))
                    (rsr/agent-keel--reconnect buf)
                    (rsr/agent-keel--record buf info)
                    ;; A kill whose frame this pane missed.
                    (when (eq (alist-get 'killed info) t)
                      (run-at-time 0 nil #'rsr/agent-keel--end-if-killed buf info)))
                (push info orphans)))
            ;; Only `rsr/agent-keel-adopt-all' takes another live Emacs's.
            (rsr/agent-keel--take-up (nreverse orphans) t))
          (when starting (rsr/agent-keel--finish-startup))
          (rsr/agent-sessions--refresh-if-visible)
          t))
    (error (message "keel: sync failed: %s" (error-message-string err))
           nil)))

;;; Lost terminals

;; A record not ended whose terminal the owner no longer lists was lost with
;; an owner that went away.  It is kept in memory, read at startup and when
;; the sync learns of a restart; the render path never asks the database.

(defvar rsr/agent-keel--lost nil
  "The terminals lost with the owner, newest record first.
Each is a plist (:owner-id :id :group :cwd :title :instance :agent-type
:agent-sid :worktree :repo :label :close-reason :kind); :kind is `agent'
or `shell'.")

(defun rsr/agent-keel--log-kind (agent-sid close-reason)
  "What a terminal whose last log row names AGENT-SID and CLOSE-REASON holds.
`agent' while that agent runs, or was cut off with it (a crash, Emacs
exiting) and is to resume; `shell' when the agent quit, was replaced or
never started, leaving the shell.  The changeover to schema 4 asks the same."
  (if (and agent-sid (member close-reason '(nil "crash" "emacs-exit")))
      'agent
    'shell))

(defun rsr/agent-keel--lost-entry (rec row)
  "The lost entry of record REC, whose last log row is ROW."
  (let* ((reason (plist-get row :close-reason))
         (cwd (plist-get rec :cwd))
         (sid (plist-get row :agent-sid))
         (kind (rsr/agent-keel--log-kind sid reason))
         (agent-type (or (plist-get row :agent-type)
                         (when (eq kind 'agent)
                           (caar (sqlite-select
                                  (rsr/agent-sessions--db)
                                  "SELECT agent_type FROM sessions
                                    WHERE agent_sid = ? AND agent_type IS NOT NULL
                                    ORDER BY id DESC LIMIT 1"
                                  (list sid)))))))
    (list :owner-id (plist-get rec :owner-id)
          :id (plist-get rec :id)
          :group (plist-get rec :group)
          :cwd cwd
          :title (or (plist-get row :title) (plist-get rec :title)
                     (and cwd (file-name-nondirectory (directory-file-name cwd))))
          :instance (plist-get rec :instance)
          :agent-type agent-type
          :agent-sid sid
          :worktree (plist-get row :worktree)
          :repo (plist-get row :repo)
          :label (plist-get row :label)
          :close-reason reason
          :kind kind)))

(defun rsr/agent-keel--reconcile-records (listed-ids first-start)
  "Sort the records whose terminals the owner no longer lists.
LISTED-IDS are owner ids.  A workspace member stays lost until removed,
even when the terminal ended.  For legacy records with no member, mark them
ended at FIRST-START or when the owner's instance has not changed.  Leave
terminals held by another running Emacs to that Emacs."
  (let (lost)
    (dolist (owner-id (mapcar #'car (sqlite-select
                                     (rsr/agent-keel--db-ensure)
                                     "SELECT k.owner_id FROM keel_terminals k
                                       WHERE k.ended = 0 OR EXISTS (
                                         SELECT 1 FROM members m
                                          WHERE m.key = (? || k.owner_id)
                                             OR m.key IN (SELECT s.agent_sid FROM sessions s
                                                           WHERE s.emacs_sid IN (k.id, k.owner_id)
                                                             AND s.id = (SELECT MAX(latest.id) FROM sessions latest
                                                                          WHERE latest.agent_sid = s.agent_sid)))
                                       ORDER BY k.updated_at DESC, k.rowid DESC"
                                     (list (rsr/agent-keel--owner-key "")))))
      (unless (member owner-id listed-ids)
        (let* ((rec (rsr/agent-keel--recorded owner-id))
               (row (rsr/agent-keel--log-row-for owner-id))
               (emacs-sid (plist-get row :emacs-sid)))
          (cond ((and emacs-sid (rsr/agent-keel--other-emacs-p emacs-sid)))
                ((rsr/agent-keel--workspace-member-key owner-id (plist-get row :agent-sid))
                 (push (rsr/agent-keel--lost-entry rec row) lost))
                ((or first-start
                     (equal (plist-get rec :instance) rsr/agent-keel--instance))
                 (rsr/agent-keel--mark-ended owner-id))
                (t (push (rsr/agent-keel--lost-entry rec row) lost))))))
    (setq rsr/agent-keel--lost (nreverse lost))))

(defun rsr/agent-keel-lost-p (id)
  "The lost entry whose dashboard id is ID, or nil."
  (seq-find (lambda (l) (equal (plist-get l :id) id)) rsr/agent-keel--lost))

(defun rsr/agent-keel--lost-for-owner (owner-id)
  "The lost entry of the owner's terminal OWNER-ID, or nil."
  (seq-find (lambda (l) (equal (plist-get l :owner-id) owner-id)) rsr/agent-keel--lost))

(defun rsr/agent-keel-lost-for-agent (agent-sid)
  "The lost agent whose agent session id is AGENT-SID, or nil."
  (and agent-sid
       (seq-find (lambda (l) (and (eq (plist-get l :kind) 'agent)
                                  (equal (plist-get l :agent-sid) agent-sid)))
                 rsr/agent-keel--lost)))

(defun rsr/agent-keel-lost-entries ()
  "A dashboard entry for each lost terminal, marked `:lost'.
Its session has no buffer and the status `not-running'."
  (mapcar (lambda (l)
            (let ((wt (plist-get l :worktree))
                  ;; A shell the agent left behind keeps no agent identity.
                  (agent (eq (plist-get l :kind) 'agent)))
              (list :id (plist-get l :id)
                    :lost t
                    :title (plist-get l :title)
                    :session (list :buffer nil
                                   :status 'not-running
                                   :agent-type (and agent (plist-get l :agent-type))
                                   :agent-session-id (and agent (plist-get l :agent-sid))
                                   :repo (plist-get l :group)
                                   :repo-root (plist-get l :repo)
                                   :worktree (plist-get l :label)
                                   :worktree-name
                                   (and wt (file-name-nondirectory
                                            (directory-file-name wt)))
                                   :worktree-path wt
                                   :branch nil
                                   :last-event nil
                                   :lost t
                                   :owner-id (plist-get l :owner-id)))))
          rsr/agent-keel--lost))

(defun rsr/agent-keel-gone-pane-p (buf)
  "Non-nil when BUF is a pane whose terminal went with the owner."
  (and buf
       (rsr/agent-keel-pane-p buf)
       (eq (buffer-local-value 'rsr/agent-keel--exit buf) 'gone)))

(defun rsr/agent-keel-forget-lost (lost)
  "Forget the lost terminal LOST: its record ends and its dead pane goes.
Nothing is sent to the owner, which no longer has the terminal."
  (let* ((owner-id (plist-get lost :owner-id))
         (keys (rsr/agent-keel--workspace-member-keys owner-id (plist-get lost :agent-sid))))
    (rsr/agent-keel--mark-ended owner-id)
    (setq rsr/agent-keel--lost
          (seq-remove (lambda (l) (equal (plist-get l :owner-id) owner-id))
                      rsr/agent-keel--lost))
    (when-let* ((buf (rsr/agent-keel--buffer-for-owner-id owner-id)))
      (rsr/agent-keel--kill-dead-pane buf))
    (rsr/agent-keel--end-members keys (or (plist-get lost :title) owner-id))
    (rsr/agent-sessions--refresh-if-visible)))

(defun rsr/agent-keel--kill-dead-pane (buf)
  "Kill BUF, a pane whose terminal is gone, sending nothing to the owner."
  ;; `--on-kill' reads the dying buffer's own value.
  (with-current-buffer buf (setq rsr/agent-keel--detach-only t))
  (let ((rsr/agent-keel--detach-only t)
        (kill-buffer-query-functions nil))
    (kill-buffer buf)))

(defun rsr/agent-keel--replace-in-windows (dead new)
  "Show pane NEW in every window that shows pane DEAD, but not a minibuffer window."
  (dolist (w (get-buffer-window-list dead 'nomini t))
    (rsr/agent-sessions--put-buffer w new)))

(defvar rsr/agent-keel--restarting nil
  "The owner ids of the lost terminals with a restart pending or running.")

(defun rsr/agent-keel-restart-lost (lost &optional prompt)
  "Start the lost terminal LOST again, in place of its row.
An agent is resumed in its worktree, given PROMPT as its first prompt when
non-nil; a shell opens in its directory, else its checkout, else its
group's.  Either shows its old terminal's output above and takes its row's
title and note.  Its dead pane, if one is still open, is replaced in every
window by the new one and killed.  Windows are left as they were.
Returns (NEW-OWNER-ID . nil), or (nil . REASON) when nothing
was started."
  (let* ((old (plist-get lost :owner-id))
         (kind (plist-get lost :kind))
         (wt (plist-get lost :worktree))
         (row (list :agent-sid (plist-get lost :agent-sid)
                    :agent-type (plist-get lost :agent-type)
                    :worktree wt
                    :title (plist-get lost :title)
                    :label (plist-get lost :label)
                    :repo (plist-get lost :repo)))
         (res (when (and (eq kind 'agent)
                         (not (rsr/agent-sessions--never-saved-p row)))
                (rsr/agent-sessions--resolve-resume-dir
                 wt (plist-get lost :agent-sid)
                 (plist-get lost :repo) (plist-get lost :title) t)))
         (missing-reason (cdr res)))
    (when (car res)
      (setq wt (car res))
      (plist-put row :worktree wt))
    (cond
     ((and (eq kind 'agent) (rsr/agent-sessions--never-saved-p row))
      (cons nil "nothing to resume: never used"))
     (missing-reason
      (cons nil missing-reason))
     (t
      (let* ((cwd (plist-get lost :cwd))
             (group (plist-get lost :group))
             ;; An agent's comes back through `--restore-row'.
             (log-title (and (not (eq kind 'agent))
                             (plist-get (rsr/agent-keel--log-row-for old) :title)))
             (job (if (eq kind 'agent)
                      (list 'agent row old)
                    (list 'shell
                          (list :owner-id old
                                ;; Its own checkout before the group's: with
                                ;; no pane of it live, the group's newest
                                ;; record may be this very shell.
                                :cwd (or (seq-find
                                          (lambda (d) (and d (file-directory-p d)))
                                          (list cwd wt (plist-get lost :repo)))
                                         (rsr/agent-keel--group-dir group))
                                :group group))))
             (reason nil)
             (new (condition-case err
                      (let ((rsr/agent-sessions--restore-prompt prompt))
                        (rsr/agent-sessions--call-with-window-excursion
                         (lambda () (rsr/agent-keel--restore-job job))))
                    (error (setq reason (error-message-string err))
                           nil))))
        (cond
         (reason (cons nil reason))
         ((null new) (cons nil "could not start"))
         ;; `--restore-row' found the agent in a pane and started nothing.
         ((equal new old) (cons nil "still has a pane"))
         (t
          (rsr/agent-keel--mark-ended old)
          (setq rsr/agent-keel--lost
                (seq-remove (lambda (l) (equal (plist-get l :owner-id) old))
                            rsr/agent-keel--lost))
          (when-let* ((dead (rsr/agent-keel--buffer-for-owner-id old)))
            (when-let* ((buf (rsr/agent-keel--buffer-for-owner-id new)))
              (rsr/agent-keel--replace-in-windows dead buf))
            (rsr/agent-keel--kill-dead-pane dead))
          (when-let* ((buf (rsr/agent-keel--buffer-for-owner-id new)))
            (rsr/agent-sessions--take-lost-place buf lost log-title))
          (cons new nil))))))))

(defvar rsr/agent-keel--sync-timer nil "The timer running `rsr/agent-keel--sync'.")

(defun rsr/agent-keel--record-cwds ()
  "Record the directory the owner reports now for each terminal it lists.
One `list' call.  A pane takes it as its `default-directory' and its row is
written; a terminal with a row and no pane here gets the row's cwd.  The
sync learns a `cd' only once a minute; this is for the moments when the
directory is about to be relied on.  Nothing when the owner cannot be reached."
  (when-let* ((reply (ignore-errors (rsr/agent-keel--call '((op . "list"))))))
    (dolist (info (alist-get 'terminals reply))
      (when-let* ((cwd (alist-get 'cwd info))
                  ((file-directory-p cwd)))
        (if-let* ((buf (rsr/agent-keel--buffer-for-owner-id (alist-get 'id info))))
            (with-current-buffer buf
              (setq default-directory (file-name-as-directory cwd))
              (rsr/agent-keel--record buf info))
          (sqlite-execute (rsr/agent-keel--db-ensure)
                          "UPDATE keel_terminals SET cwd = ? WHERE owner_id = ?"
                          (list cwd (alist-get 'id info))))))))

(defun rsr/agent-keel--record-all ()
  "Record every pane's directory, title and status, and the layout.
The last chance at exit; the directories are asked of the owner first."
  (ignore-errors (rsr/agent-keel--record-cwds))
  (dolist (buf (rsr/agent-keel--panes))
    (ignore-errors (rsr/agent-keel--record buf)))
  (when (fboundp 'rsr/agent-keel-save-layout)
    (ignore-errors (rsr/agent-keel-save-layout))))

(defun rsr/agent-keel--reconcile-at-startup (listed-ids)
  "Sort the records against LISTED-IDS, the owner's first answer since startup.
The first start that keeps ended records ends every older one; after it, a
record the owner does not list was lost with an earlier owner."
  (let* ((db (rsr/agent-keel--db-ensure))
         (first (null (rsr/agent-sessions--meta-get db "keel_records_v2"))))
    (rsr/agent-keel--reconcile-records listed-ids first)
    (when first (rsr/agent-sessions--meta-set db "keel_records_v2" 1))
    (setq rsr/agent-keel--reconcile-pending nil)))

(defun rsr/agent-keel--finish-startup ()
  "Replay held events after adopting panes, then restore the workspace screen."
  (when (fboundp 'rsr/agent-sessions-spool-replay)
    (rsr/agent-sessions-spool-replay))
  (when (fboundp 'rsr/agent-workspace--startup-restore)
    (rsr/agent-workspace--startup-restore)))

(defun rsr/agent-keel-startup ()
  "Adopt terminals and restore the saved workspace after replaying held events.
If the owner is still starting, the first successful sync finishes startup."
  (when (fboundp 'rsr/agent-workspace--startup-begin)
    (rsr/agent-workspace--startup-begin))
  (let ((finished nil))
    ;; An error here must not leave the workspace screen waiting for good.
    (unwind-protect
        (progn
          (rsr/agent-keel--db-ensure)
          (rsr/agent-keel-reattach)
          (if-let* ((reply (ignore-errors (rsr/agent-keel--call '((op . "list"))))))
              (progn
                (rsr/agent-keel--reconcile-at-startup
                 (mapcar (lambda (tm) (alist-get 'id tm)) (alist-get 'terminals reply)))
                (rsr/agent-keel--finish-startup))
            ;; An owner not up yet (launchd races Emacs at login): the sync does it.
            (setq rsr/agent-keel--reconcile-pending t))
          (setq finished t))
      (unless finished
        (when (fboundp 'rsr/agent-workspace--startup-restore)
          (rsr/agent-workspace--startup-restore)))))
  (when (fboundp 'rsr/agent-keel--layout-changed)
    (add-hook 'window-configuration-change-hook #'rsr/agent-keel--layout-changed))
  (unless rsr/agent-keel--sync-timer
    (setq rsr/agent-keel--sync-timer
          (run-with-timer rsr/agent-keel-sync-interval rsr/agent-keel-sync-interval
                          #'rsr/agent-keel--sync)))
  (add-hook 'kill-emacs-hook #'rsr/agent-keel--record-all))

(provide 'agent-sessions-keel)
;;; agent-sessions-keel.el ends here
