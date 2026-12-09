;;; agent-sessions-keel-layout-test.el --- Tests for keel panes in the place  -*- lexical-binding: t; -*-

;; Batch Emacs has one frame; each test lays it out from one *scratch*
;; window.  Panes come from the fake owner of agent-sessions-keel-test.el.

(require 'ert)
(require 'cl-lib)
(require 'agent-sessions)
(require 'agent-sessions-keel-layout)
;; The fake owner's helpers, without that file's tests: tests/run.sh loads
;; every test file itself, and batch ERT refuses a test defined twice.
(unless (featurep 'agent-sessions-keel-test)
  (cl-letf (((symbol-function 'ert-set-test) #'ignore))
    (load "agent-sessions-keel-test" nil t))
  (setq features (delq 'agent-sessions-keel-test features)))

(defun rsr/agent-keel-layout-test--pane (id group &optional cwd)
  "Open a pane on the fake's terminal ID in GROUP, adding it in CWD if new."
  (unless (rsr/agent-keel-test--term id)
    (rsr/agent-keel-test--add-terminal-in id (or cwd "/tmp")))
  (let ((buf (rsr/agent-keel-attach id nil (format "pane-%s" id))))
    (should (buffer-live-p buf))
    (rsr/agent-keel-test--replayed (list buf))
    (let ((rsr/agent-keel--group-override group))
      (rsr/agent-keel--register buf id))
    (let ((workspace (or (plist-get (rsr/agent-workspace--by-name group) :id)
                         (rsr/agent-workspace--create group))))
      (rsr/agent-workspace--member-set (rsr/agent-keel--owner-key id) workspace))
    (rsr/agent-keel--record buf)
    buf))

(defmacro rsr/agent-keel-layout-test--with (&rest body)
  "Run BODY with the fake owner, no last-used panes and one window."
  (declare (indent 0) (debug t))
  `(rsr/agent-keel-test--with-ghostel
     (rsr/agent-keel-test--with-fake-owner
       (ignore server) ; The fixture starts it; these tests only use the client.
       (let ((rsr/agent-keel--last-used (make-hash-table :test 'equal)))
         (save-window-excursion
           (delete-other-windows)
           (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
           ,@body)))))

(defun rsr/agent-keel-layout-test--a-over-b (a b)
  "Lay out *scratch* | (A above B); return the *scratch* window."
  (let* ((left (selected-window))
         (right (split-window-right)))
    (set-window-buffer right a)
    (set-window-buffer (split-window-below nil right) b)
    (select-window right)
    left))

(defun rsr/agent-keel-layout-test--a-above-b-p (a b)
  "Non-nil when A's window is directly above B's under one parent."
  (let ((wa (get-buffer-window a)) (wb (get-buffer-window b)))
    (and wa wb (eq (window-parent wa) (window-parent wb))
         (eq (window-next-sibling wa) wb)
         (window-combined-p wa))))

(defun rsr/agent-keel-layout-test--notes-and (buf)
  "Lay out *scratch* on the left, BUF on the right; return the left window."
  (let* ((left (selected-window))
         (right (split-window-right)))
    (set-window-buffer left (get-buffer-create "*scratch*"))
    (set-window-buffer right buf)
    (select-window left)
    left))

(defun rsr/agent-keel-layout-test--edges (window)
  "WINDOW's edges."
  (window-edges window))

(defun rsr/agent-keel-layout-test--shown ()
  "The names of the buffers the frame's windows show, in window order."
  (mapcar (lambda (w) (buffer-name (window-buffer w)))
          (window-list nil 'nomini (frame-first-window))))

(defun rsr/agent-keel-layout-test--new-pane ()
  "The pane of the newest `start' the fake received."
  (rsr/agent-keel--buffer-for-owner-id
   (alist-get 'id (car (last (rsr/agent-keel-test--starts))))))

;;; States

(ert-deftest rsr/agent-workspace-screen-round-trip ()
  (rsr/agent-keel-layout-test--with
    (let* ((file (make-temp-file "workspace-screen-"))
           (pane (rsr/agent-keel-layout-test--pane "ws-pane" "workspace"))
           (help (get-buffer-create "*workspace-help*"))
           (scratch (get-buffer "*scratch*"))
           (id (rsr/agent-workspace--create "Workspace Screen")))
      (unwind-protect
          (let* ((left (rsr/agent-keel-layout-test--a-over-b pane (find-file-noselect file)))
                 (aux (split-window-below nil left)))
            (set-window-buffer aux help)
            (rsr/agent-workspace--leave id)
            (let ((state (rsr/agent-workspace--screen id)))
              (should (member (concat "file:" file) (flatten-tree state)))
              (should (member "keel:ws-pane" (flatten-tree state))))
            (kill-buffer (get-file-buffer file))
            (kill-buffer help)
            (delete-other-windows)
            (set-window-buffer (selected-window) scratch)
            (rsr/agent-workspace--arrive id)
            (should (= 3 (length (window-list nil 'nomini))))
            (should (get-buffer-window pane))
            (should (get-buffer-window scratch))
            (should (get-buffer-window (get-file-buffer file))))
        (when-let ((buf (get-file-buffer file))) (kill-buffer buf))
        (when (buffer-live-p help) (kill-buffer help))
        (delete-file file)))))

(ert-deftest rsr/agent-workspace-screen-direct-jump-does-not-bring-set ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ws-a" "workspace"))
           (b (rsr/agent-keel-layout-test--pane "ws-b" "workspace"))
           (scratch (get-buffer "*scratch*"))
           (rsr/agent-workspace-current (rsr/agent-workspace--create "Jump From"))
           (rsr/agent-workspace--state-now nil)
           (rsr/agent-workspace--state-before nil)
           (rsr/agent-workspace--state-frame nil)
           (rsr/agent-workspace--state-workspace nil)
           (rsr/agent-workspace--screen-timer nil))
      (unwind-protect
          (progn
            (set-window-buffer (selected-window) a)
            (set-window-buffer (split-window-right) b)
            (let ((set (rsr/agent-keel--set-new)))
              (rsr/agent-keel--set-join "ws-a" set)
              (rsr/agent-keel--set-join "ws-b" set)
              (rsr/agent-keel--set-capture set))
            (delete-other-windows)
            (set-window-buffer (selected-window) scratch)
            (rsr/agent-keel--show-here b)
            (should (eq (window-buffer) b))
            (should-not (get-buffer-window a))
            (should (= 1 (length (window-list nil 'nomini))))
            (let ((saved (rsr/agent-workspace--screen rsr/agent-workspace-current)))
              (should (member "*scratch*" (flatten-tree saved)))
              (should-not (member "keel:ws-b" (flatten-tree saved)))
              (rsr/agent-workspace--track)
              (should (equal saved rsr/agent-workspace--state-before))
              (should (member "keel:ws-b" (flatten-tree rsr/agent-workspace--state-now)))))
        (when rsr/agent-workspace--screen-timer
          (cancel-timer rsr/agent-workspace--screen-timer))))))

(ert-deftest rsr/agent-keel-state-round-trip ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (left (rsr/agent-keel-layout-test--a-over-b a b))
           (root (window-parent (get-buffer-window a)))
           (text (let ((print-length nil) (print-level nil))
                   (prin1-to-string (rsr/agent-keel--state-get root))))
           (state (read text)))
      (should (string-search "\"keel:ta\"" text))
      (should (string-search "\"keel:tb\"" text))
      (should-not (string-search (buffer-name a) text))
      (should-not (string-search (buffer-name b) text))
      ;; A state keeps no window history, which would name other buffers.
      (should-not (string-search "prev-buffers" text))
      (let ((rsr/agent-keel--detach-only t)
            (kill-buffer-query-functions nil))
        (kill-buffer a)
        (kill-buffer b))
      ;; As after a restart: these panes stand in for the ones taken up.
      (rsr/agent-keel-test--cancel-timers)
      (let ((a2 (rsr/agent-keel-layout-test--pane "ta" "g1"))
            (b2 (rsr/agent-keel-layout-test--pane "tb" "g1")))
        (rsr/agent-keel--state-put state root)
        (should (rsr/agent-keel-layout-test--a-above-b-p a2 b2))
        (should (eq (window-buffer left) (get-buffer "*scratch*")))))))

(ert-deftest rsr/agent-keel-state-put-drops-a-missing-terminal ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (win (progn (set-window-buffer (selected-window) a) (selected-window)))
           (state (rsr/agent-keel--state-get win)))
      (setq state (cl-subst "keel:gone1" "keel:ta" state :test #'equal))
      (rsr/agent-keel--state-put state win)
      (should-not (get-buffer "*keel: gone gone1*"))
      (should (eq (window-buffer win) a))
      (should (= 1 (length (window-list nil 'nomini)))))))

(ert-deftest rsr/agent-keel-state-put-nests-in-a-same-direction-split ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (c (rsr/agent-keel-layout-test--pane "tc" "g1"))
           (state (progn (rsr/agent-keel-layout-test--a-over-b a b)
                         (rsr/agent-keel--state-get (window-parent (get-buffer-window a))))))
      (delete-other-windows)
      (set-window-buffer (selected-window) "*scratch*")
      (let* ((top (selected-window))
             (bottom (split-window-below)))
        (set-window-buffer bottom c)
        (let ((edges (rsr/agent-keel-layout-test--edges top)))
          (rsr/agent-keel--state-put state bottom)
          (let ((parent (window-parent (get-buffer-window a))))
            (should-not (eq parent (frame-root-window)))
            (should (eq (window-parent parent) (frame-root-window))))
          (should (window-live-p top))
          (should (equal edges (rsr/agent-keel-layout-test--edges top))))))))

;;; Show

(ert-deftest rsr/agent-keel-show-uses-the-selected-window ()
  (rsr/agent-keel-layout-test--with
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (b (rsr/agent-keel-layout-test--pane "tb" "g1")))
      (rsr/agent-keel-show a)
      (should (eq (window-buffer (selected-window)) a))
      (should (= 1 (length (window-list nil 'nomini))))
      (set-window-buffer (selected-window) "*scratch*")
      (let ((left (rsr/agent-keel-layout-test--notes-and b)))
        (rsr/agent-keel-show a)
        (should (eq (window-buffer left) a))
        (should (equal (rsr/agent-keel-layout-test--shown) (list (buffer-name a) (buffer-name b))))
        (should (eq (selected-window) left))))))

(ert-deftest rsr/agent-keel-show-jumps-to-a-pane-on-screen ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (left (selected-window))
           (right (split-window-right)))
      (set-window-buffer left a)
      (set-window-buffer right "*scratch*")
      (select-window right)
      (should (eq (rsr/agent-keel-show a) left))
      (should (eq (selected-window) left))
      (should (equal (rsr/agent-keel-layout-test--shown) (list (buffer-name a) "*scratch*")))
      (select-window right)
      (should (eq (rsr/agent-keel-show a t) left))
      (should (eq (selected-window) right)))))

(ert-deftest rsr/agent-keel-show-from-a-side-window-uses-the-other-window ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (main (selected-window))
           (dash (display-buffer-in-side-window (get-buffer-create "*dash*") '((side . left)))))
      (unwind-protect
          (progn
            (select-window dash)
            (rsr/agent-keel-show a)
            (should (eq (window-buffer main) a))
            (should (eq (window-buffer dash) (get-buffer "*dash*")))
            (should (= 2 (length (window-list nil 'nomini)))))
        (when (window-live-p dash) (delete-window dash))))))

(ert-deftest rsr/agent-keel-show-honours-an-overriding-action ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (left (rsr/agent-keel-layout-test--notes-and b))
           (right (get-buffer-window b))
           (display-buffer-overriding-action
            (list (lambda (buffer alist)
                    (window--display-buffer buffer right 'reuse alist)
                    right))))
      (rsr/agent-keel-show a)
      (should (eq (window-buffer right) a))
      (should (eq (window-buffer left) (get-buffer "*scratch*"))))))

(ert-deftest rsr/agent-keel-show-with-display-keeps-the-selection ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (left (rsr/agent-keel-layout-test--notes-and b))
           (right (get-buffer-window b)))
      (should (eq (rsr/agent-keel-show a t) right))
      (should (eq (window-buffer right) a))
      (should (eq (selected-window) left))
      (should (eq (window-buffer left) (get-buffer "*scratch*"))))))

;;; Terminals of a repository

(ert-deftest rsr/agent-keel-new-terminal-opens-in-this-window ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1" "/private/tmp"))
           (left (selected-window))
           (right (split-window-right))
           (dir (rsr/agent-keel--group-dir "g1")))
      (set-window-buffer left a)
      (set-window-buffer right "*scratch*")
      (select-window left)
      (with-current-buffer a (rsr/agent-keel-new-terminal))
      (should (= 1 (length (rsr/agent-keel-test--starts))))
      (should (equal (file-name-as-directory dir)
                     (file-name-as-directory
                      (alist-get 'cwd (car (rsr/agent-keel-test--starts))))))
      (let ((new (rsr/agent-keel-layout-test--new-pane)))
        (should (equal "g1" (buffer-local-value 'rsr/agent-keel--group new)))
        (should (eq (window-buffer left) new))
        (should (eq (window-buffer right) (get-buffer "*scratch*")))
        (should (= 2 (length (window-list nil 'nomini))))
        (should-not (get-buffer-window a))
        (should (buffer-live-p a))))))

(defun rsr/agent-keel-layout-test--next (n)
  "Step N terminals from the pane in the selected window."
  (with-current-buffer (window-buffer (selected-window))
    (if (> n 0) (rsr/agent-keel-next-terminal) (rsr/agent-keel-previous-terminal))))

(ert-deftest rsr/agent-keel-next-terminal-steps-through-the-repository ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (c (rsr/agent-keel-layout-test--pane "tc" "g1"))
           (d (rsr/agent-keel-layout-test--pane "td" "g2"))
           (left (selected-window))
           (right (split-window-right)))
      (set-window-buffer left a)
      (set-window-buffer right "*scratch*")
      (select-window left)
      (dolist (step `((1 . ,b) (1 . ,c) (1 . ,a) (-1 . ,c)))
        (rsr/agent-keel-layout-test--next (car step))
        (should (eq (window-buffer left) (cdr step)))
        (should (eq (window-buffer right) (get-buffer "*scratch*")))
        (should-not (get-buffer-window d)))
      (set-window-buffer left a)
      (set-window-buffer right b)
      (select-window left)
      (rsr/agent-keel-layout-test--next 1)
      (should (eq (selected-window) right))
      (should (eq (window-buffer right) b))
      (should (eq (window-buffer left) a))
      (should (= 2 (length (window-list nil 'nomini)))))))

(ert-deftest rsr/agent-keel-repo-terminals-follow-the-data-order-without-a-dashboard ()
  "The group's order is the computed dashboard order; a pane with no row follows."
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (c (rsr/agent-keel-layout-test--pane "tc" "g1"))
           (d (rsr/agent-keel-layout-test--pane "td" "g2"))
           (entry (lambda (buf) (list :id (buffer-name buf) :session (list :buffer buf)))))
      (with-current-buffer a (setq-local rsr/agent-session--created-at '(1 0 0 0)))
      (with-current-buffer b (setq-local rsr/agent-session--created-at '(2 0 0 0)))
      (with-current-buffer c (setq-local rsr/agent-session--created-at '(3 0 0 0)))
      (should-not (get-buffer rsr/agent-sessions-buffer-name))
      (cl-letf (((symbol-function 'rsr/agent-sessions--display-order)
                 (lambda () (mapcar entry (list d c a)))))
        (should (equal (list c a b) (rsr/agent-keel--repo-terminals "g1"))))
      (cl-letf (((symbol-function 'rsr/agent-sessions--display-order) (lambda () nil)))
        (should (equal (list a b c) (rsr/agent-keel--repo-terminals "g1")))))))

(ert-deftest rsr/agent-keel-next-terminal-alone-says-so ()
  (rsr/agent-keel-layout-test--with
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (said nil))
      (set-window-buffer (selected-window) a)
      (let ((before (rsr/agent-keel-layout-test--shown)))
        ;; Batch Emacs has no echo area for `current-message' to read.
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args) (setq said (apply #'format fmt args)))))
          (should-not (rsr/agent-keel-layout-test--next 1)))
        (should (string-search "No other terminal" said))
        (should (equal before (rsr/agent-keel-layout-test--shown)))))))

(ert-deftest rsr/agent-keel-gone-pane-is-not-counted ()
  ;; After an owner restart a dead pane stays a live buffer, marked gone.
  (rsr/agent-keel-layout-test--with
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
          (z (rsr/agent-keel-layout-test--pane "tz" "g9"))
          (said nil))
      (rsr/agent-keel--note-used z)
      (with-current-buffer b (setq-local rsr/agent-keel--exit 'gone))
      (with-current-buffer z (setq-local rsr/agent-keel--exit 'gone))
      (should (equal (list a) (rsr/agent-keel--stops "g1")))
      (should (equal '("g1") (rsr/agent-keel--groups)))
      (should-not (rsr/agent-keel--last-used-in "g9"))
      (set-window-buffer (selected-window) a)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (setq said (apply #'format fmt args)))))
        (should-not (rsr/agent-keel-layout-test--next 1)))
      (should (string-search "No other terminal" said))
      (should (eq (window-buffer (selected-window)) a))
      (should (equal '("g1") (rsr/agent-keel--groups))))))

(ert-deftest rsr/agent-keel-terminal-shows-the-last-used-or-opens-a-shell ()
  (rsr/agent-keel-layout-test--with
    ;; `default-directory' is buffer-local and showing a pane changes the
    ;; current buffer, so it is bound around each call.
    (let* ((repo (rsr/agent-keel-test--repo dir))
           (group (rsr/agent-keel-group-of repo))
           (a (rsr/agent-keel-layout-test--pane "ta" group repo)))
      (let ((default-directory repo)) (rsr/agent-keel-terminal))
      (should (eq (window-buffer (selected-window)) a))
      (should-not (rsr/agent-keel-test--starts))
      (set-window-buffer (selected-window) "*scratch*")
      (let ((rsr/agent-keel--detach-only t)
            (kill-buffer-query-functions nil))
        (kill-buffer a))
      (rsr/agent-keel-test--cancel-timers)
      (let ((default-directory repo)) (rsr/agent-keel-terminal))
      (should (= 1 (length (rsr/agent-keel-test--starts))))
      (should (equal repo (file-name-as-directory
                           (alist-get 'cwd (car (rsr/agent-keel-test--starts))))))
      (should (eq (window-buffer (selected-window)) (rsr/agent-keel-layout-test--new-pane))))))

(ert-deftest rsr/agent-keel-terminal-resolves-through-the-workspace-of-the-checkout ()
  "A workspace named apart from its repository (a collision) is still found."
  (rsr/agent-keel-layout-test--with
    (let* ((repo (rsr/agent-keel-test--repo dir))
           (name (format "%s (Projects)" (rsr/agent-keel-group-of repo)))
           (workspace (rsr/agent-workspace--create name repo))
           (a (rsr/agent-keel-layout-test--pane "ta" name repo)))
      (should-not (equal name (rsr/agent-keel-group-of repo)))
      (rsr/agent-workspace--set-current workspace)
      (let ((default-directory repo)) (rsr/agent-keel-terminal))
      (should (eq (window-buffer (selected-window)) a))
      (should-not (rsr/agent-keel-test--starts)))))

;;; Saving

(ert-deftest rsr/agent-keel-layout-change-debounces ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let ((rsr/agent-keel--layout-timer nil)
          (saves 0)
          (save (symbol-function 'rsr/agent-keel-save-layout)))
      (cl-letf (((symbol-function 'rsr/agent-keel-save-layout)
                 (lambda () (cl-incf saves) (funcall save))))
        (unwind-protect
            (progn
              (rsr/agent-keel--layout-changed)
              (let ((timer rsr/agent-keel--layout-timer))
                (should (timerp timer))
                (rsr/agent-keel--layout-changed)
                (should (eq timer rsr/agent-keel--layout-timer))
                (should (= 1 (seq-count (lambda (tm) (eq (timer--function tm)
                                                          #'rsr/agent-keel--layout-save-now))
                                        timer-list)))
                (should (= 0 saves))
                (timer-event-handler timer)
                (should (= 1 saves))
                (should (= 1 (caar (sqlite-select (rsr/agent-keel--db-ensure)
                                                  "SELECT count(*) FROM keel_sets"))))
                (should-not rsr/agent-keel--layout-timer)
                (should-not (memq timer timer-list))))
          (when (timerp rsr/agent-keel--layout-timer)
            (cancel-timer rsr/agent-keel--layout-timer)))))))

(ert-deftest rsr/agent-keel-layout-change-needs-a-set-on-screen ()
  (rsr/agent-keel-layout-test--with
    (set-window-buffer (selected-window) (rsr/agent-keel-layout-test--pane "ta" "g1"))
    (let ((rsr/agent-keel--layout-timer nil))
      (rsr/agent-keel--layout-changed)
      (should-not rsr/agent-keel--layout-timer))
    (should (memq #'rsr/agent-keel--layout-changed
                  (default-value 'window-configuration-change-hook)))))

;;; Keys

(ert-deftest rsr/agent-keel-keys-are-bound ()
  (rsr/agent-keel-layout-test--with
    (dolist (pair '(("C-b %" . rsr/agent-keel-split-right)
                    ("C-b \"" . rsr/agent-keel-split-below)
                    ("C-b s" . rsr/agent-workspace-switch)
                    ("C-b f" . rsr/agent-keel-find-project)
                    ("C-b C-b" . rsr/agent-keel-send-prefix)
                    ("C-b n" . rsr/agent-keel-next-terminal)
                    ("C-b p" . rsr/agent-keel-previous-terminal)
                    ("C-b c" . rsr/agent-keel-new-terminal)
                    ("C-b x" . rsr/agent-keel-kill-pane)))
      (should (eq (cdr pair) (lookup-key rsr/agent-keel-pane-mode-map (kbd (car pair))))))
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1")))
      (with-current-buffer a
        (should (eq 'rsr/agent-keel-split-right (key-binding (kbd "C-b %"))))
        (define-key rsr/agent-keel-prefix-map (kbd "z") #'ignore)
        (unwind-protect
            (should (eq 'ignore (key-binding (kbd "C-b z"))))
          (define-key rsr/agent-keel-prefix-map (kbd "z") nil))))))

(ert-deftest rsr/agent-keel-kill-pane-ends-the-terminal-and-closes-its-window ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (asked 0))
      (set-window-buffer (selected-window) a)
      (set-window-buffer (split-window-right) b)
      (let ((before (length (window-list nil 'nomini))))
        ;; "n" changes nothing.
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (setq asked (1+ asked)) nil)))
          (with-selected-window (get-buffer-window a)
            (rsr/agent-keel-kill-pane)))
        (should (buffer-live-p a))
        (should-not (rsr/agent-keel-test--kills))
        ;; "y" ends the program, and asks only once.
        (setq asked 0)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (setq asked (1+ asked)) t))
                  ((symbol-function 'y-or-n-p) (lambda (&rest _) (setq asked (1+ asked)) t)))
          (with-selected-window (get-buffer-window a)
            (rsr/agent-keel-kill-pane)))
        (should (= 1 asked))
        (should-not (buffer-live-p a))
        (should-not (rsr/agent-workspace--member "keel:ta"))
        (should (rsr/agent-workspace--member "keel:tb"))
        (let ((kills (rsr/agent-keel-test--kills)))
          (should (= 1 (length kills)))
          (should (equal "ta" (alist-get 'id (car kills))))
          (should (eq t (alist-get 'forget (car kills)))))
        (should (= (1- before) (length (window-list nil 'nomini))))
        (should (get-buffer-window b))))))

(ert-deftest rsr/agent-keel-kill-pane-keeps-a-pane-whose-owner-cannot-end-it ()
  "With the owner out of reach, ending would only detach and the program would
run on with no pane: the pane and its window stay, and the user is told."
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (said nil))
      (set-window-buffer (selected-window) a)
      (set-window-buffer (split-window-right) b)
      (let ((before (length (window-list nil 'nomini))))
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                  ((symbol-function 'rsr/agent-keel-reachable-p) (lambda () nil))
                  ((symbol-function 'message)
                   (lambda (fmt &rest args) (push (apply #'format fmt args) said))))
          (with-selected-window (get-buffer-window a)
            (rsr/agent-keel-kill-pane)))
        (should (buffer-live-p a))
        (should (get-buffer-window a))
        (should (= before (length (window-list nil 'nomini))))
        (should-not (rsr/agent-keel-test--kills))
        (should (rsr/agent-workspace--member "keel:ta"))
        (should (seq-find (lambda (m) (string-search "owner cannot be reached" m)) said))))))

(ert-deftest rsr/agent-keel-split-opens-in-the-same-cwd-and-group ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1" "/private/tmp")))
      (rsr/agent-keel-test--update "ta" 'cwd "/private/tmp")
      (set-window-buffer (selected-window) a)
      (with-current-buffer a (rsr/agent-keel-split-right))
      (should (equal "/private/tmp/"
                     (file-name-as-directory
                      (alist-get 'cwd (car (last (rsr/agent-keel-test--starts)))))))
      (let ((new (window-buffer (selected-window))))
        (should-not (eq new a))
        (should (equal "g1" (buffer-local-value 'rsr/agent-keel--group new)))
        (should (eq (window-parent (get-buffer-window new))
                    (window-parent (get-buffer-window a))))
        (should (window-combined-p (get-buffer-window a) t))))))

(ert-deftest rsr/agent-keel-split-that-cannot-open-leaves-the-windows ()
  (rsr/agent-keel-layout-test--with
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1")))
      (set-window-buffer (selected-window) a)
      (let ((before (length (window-list nil 'nomini))))
        (cl-letf (((symbol-function 'rsr/agent-keel--open-shell)
                   (lambda (&rest _) (signal 'rsr/agent-keel-error '("unreachable")))))
          (should-error (with-current-buffer a (rsr/agent-keel-split-below))
                        :type 'rsr/agent-keel-error))
        (should (= before (length (window-list nil 'nomini))))
        ;; A shell that comes back as nothing writes no set row either.
        (cl-letf (((symbol-function 'rsr/agent-keel--open-shell) #'ignore))
          (should-error (with-current-buffer a (rsr/agent-keel-split-below)) :type 'user-error))
        (should (= before (length (window-list nil 'nomini))))
        (should-not (sqlite-select (rsr/agent-keel--db-ensure)
                                   "SELECT 1 FROM keel_terminals WHERE set_id IS NOT NULL"))))))

(ert-deftest rsr/agent-keel-send-prefix-sends-control-b ()
  (rsr/agent-keel-layout-test--with
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1")))
      (set-window-buffer (selected-window) a)
      (with-current-buffer a (rsr/agent-keel-send-prefix))
      (should (rsr/agent-keel-test--wait
               (lambda () (rsr/agent-keel-test--input-frames "ta"))))
      (should (equal "\x02" (car (last (rsr/agent-keel-test--input-frames "ta"))))))))

(ert-deftest rsr/agent-keel-picker-defers-layout-writes-and-pane-recency ()
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (let ((pane (current-buffer))
            (rsr/agent-keel--layout-timer nil)
            (writes 0) (armed 0) (used 0))
        (cl-letf (((symbol-function 'rsr/agent-keel--sets-on-screen) (lambda () '("test-set")))
                  ((symbol-function 'rsr/agent-keel-pane-p) (lambda (buffer) (eq buffer pane)))
                  ((symbol-function 'rsr/agent-keel--note-used) (lambda (_) (cl-incf used)))
                  ((symbol-function 'rsr/agent-keel--record-cwds) #'ignore)
                  ((symbol-function 'rsr/agent-keel-save-layout) (lambda () (cl-incf writes)))
                  ((symbol-function 'run-at-time) (lambda (&rest _) (cl-incf armed) 'fake-timer)))
          (let ((state (rsr/agent-sessions--preview-state
                        (lambda (buffer) (set-window-buffer (selected-window) buffer)))))
            (funcall state 'setup nil)
            (unwind-protect
                (progn
                  (funcall state 'preview pane)
                  (should (eq pane (window-buffer (selected-window))))
                  (rsr/agent-keel--note-selected (selected-frame))
                  (rsr/agent-keel--layout-changed)
                  (should (= 0 armed used writes))
                  ;; A timer from before the prompt must not persist the preview either.
                  (rsr/agent-keel--layout-save-now)
                  (should (= 1 armed))
                  (should (= 0 writes)))
              (funcall state 'exit nil)
              (funcall state 'return nil)))
          (should-not (eq pane (window-buffer (selected-window))))
          (rsr/agent-keel--layout-save-now)
          (should (= 1 writes)))))))

(ert-deftest rsr/agent-keel-non-preview-minibuffer-does-not-inhibit-layout ()
  "Only previewing (not any minibuffer or workspace restore) inhibits keel layout hooks."
  (save-window-excursion
    (delete-other-windows)
    (with-temp-buffer
      (let ((pane (current-buffer))
            (rsr/agent-keel--layout-timer nil)
            (rsr/agent-workspace--restoring t)
            (writes 0) (armed 0) (used 0))
        (set-window-buffer (selected-window) pane)
        (cl-letf (((symbol-function 'active-minibuffer-window) (lambda () (selected-window)))
                  ((symbol-function 'rsr/agent-keel--sets-on-screen) (lambda () '("test-set")))
                  ((symbol-function 'rsr/agent-keel-pane-p) (lambda (buffer) (eq buffer pane)))
                  ((symbol-function 'rsr/agent-keel--note-used) (lambda (_) (cl-incf used)))
                  ((symbol-function 'rsr/agent-keel--record-cwds) #'ignore)
                  ((symbol-function 'rsr/agent-keel-save-layout) (lambda () (cl-incf writes)))
                  ((symbol-function 'run-at-time) (lambda (&rest _) (cl-incf armed) 'fake-timer)))
          (rsr/agent-keel--note-selected (selected-frame))
          (rsr/agent-keel--layout-changed)
          (should (= 1 used))
          (should (= 1 armed))
          (setq rsr/agent-keel--layout-timer nil)
          (rsr/agent-keel--layout-save-now)
          (should (= 1 writes)))))))

;;;; Project search from a pane

(declare-function rsr/agent-search--table "agent-search" (string pred action))
(declare-function rsr/agent-search--value "agent-search" (s))
(declare-function rsr/agent-search--lookup "agent-search" (candidate &optional _ input &rest _ignored))

(ert-deftest rsr/agent-keel-find-project-opens-a-repository-workspace-and-shell ()
  (require 'agent-search)
  (rsr/agent-keel-layout-test--with
    (let* ((root (make-temp-file "keel-project-" t))
           (repo (expand-file-name "a/" root))
           (magit-repository-directories (list (cons root 1))))
      (unwind-protect
          (progn
            (make-directory (expand-file-name ".git" repo) t)
            (rsr/agent-workspace--create "Prior workspace")
            (cl-letf (((symbol-function 'rsr/agent-search--read-prompt)
                       (lambda (line _resume)
                         (should (equal "all › @workspace @project " line))
                         (let* ((candidates (all-completions line #'rsr/agent-search--table))
                                (project (seq-find (lambda (s)
                                                     (equal repo (plist-get (rsr/agent-search--value s) :project)))
                                                   candidates)))
                           (should project)
                           (rsr/agent-search--lookup (concat line (substring-no-properties project)) nil line)))))
              (call-interactively (keymap-lookup rsr/agent-keel-prefix-map "f")))
            (should (equal repo (file-name-as-directory
                                 (alist-get 'cwd (car (last (rsr/agent-keel-test--starts)))))))
            (should (eq (window-buffer (selected-window)) (rsr/agent-keel-layout-test--new-pane)))
            (should (equal (file-truename repo) (plist-get (rsr/agent-workspace--by-name "a") :home))))
        (delete-directory root t)))))

(ert-deftest rsr/agent-keel-open-retries-without-history ()
  (rsr/agent-keel-layout-test--with
    (let ((orig (symbol-function 'rsr/agent-keel-test--handle))
          (refused nil)
          (messages nil))
      (cl-letf (((symbol-function 'rsr/agent-keel-test--handle)
                 (lambda (proc req)
                   (if (and (not refused) (equal (alist-get 'op req) "start")
                            (alist-get 'history req))
                       (progn
                         (setq refused t
                               rsr/agent-keel-test--requests
                               (append rsr/agent-keel-test--requests (list req)))
                         (rsr/agent-keel-test--send
                          proc (rsr/agent-keel-test--err
                                (format "no history for %s" (alist-get 'history req))))
                         (delete-process proc))
                     (funcall orig proc req))))
                ((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
        (let* ((rsr/agent-sessions--open-options '(:silent t))
               (buf (let ((rsr/agent-keel--seed "x"))
                      (rsr/agent-sessions--create-terminal "/tmp/")))
               (starts (rsr/agent-keel-test--starts)))
          (should (rsr/agent-keel-pane-p buf))
          (should (= 2 (length starts)))
          (should (equal "x" (alist-get 'history (car starts))))
          (should-not (assq 'history (cadr starts)))
          (should (member "keel: no old output for x; starting fresh" messages)))))))

;;; Split sets

(defun rsr/agent-keel-layout-test--id (buf)
  "BUF's owner id."
  (buffer-local-value 'rsr/agent-keel--id buf))

(defun rsr/agent-keel-layout-test--end (buf)
  "Kill pane BUF, ending its terminal, as answering yes to the question does."
  (with-current-buffer buf (setq-local rsr/agent-keel--detach-only nil))
  (let ((kill-buffer-query-functions nil))
    (kill-buffer buf)))

(defun rsr/agent-keel-layout-test--set-of-three (a)
  "Split A right, then the new pane below; return the two new panes."
  (set-window-buffer (selected-window) a)
  (let* ((n1 (with-current-buffer a (rsr/agent-keel-split-right)))
         (n2 (with-current-buffer n1 (rsr/agent-keel-split-below))))
    (list n1 n2)))

(ert-deftest rsr/agent-keel-set-tables-exist ()
  (rsr/agent-keel-layout-test--with
    (let ((db (rsr/agent-keel--db-ensure)))
      (should (equal '(("keel_sets"))
                     (sqlite-select db "SELECT name FROM sqlite_master
                                         WHERE name LIKE 'keel_set%' ORDER BY name")))
      (should (sqlite-select db "SELECT 1 FROM pragma_table_info('keel_terminals')
                                  WHERE name = 'set_id'")))))

(ert-deftest rsr/agent-keel-split-makes-a-set ()
  (rsr/agent-keel-layout-test--with
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1")))
      (set-window-buffer (selected-window) a)
      (should-not (rsr/agent-keel-set-of a))
      (let* ((n (with-current-buffer a (rsr/agent-keel-split-right)))
             (set (rsr/agent-keel-set-of a)))
        (should set)
        (should (equal set (rsr/agent-keel-set-of n)))
        (should (equal (list "ta" (rsr/agent-keel-layout-test--id n))
                       (rsr/agent-keel--set-members set)))
        (let ((n2 (with-current-buffer n (rsr/agent-keel-split-below))))
          (should (equal (list "ta" (rsr/agent-keel-layout-test--id n)
                               (rsr/agent-keel-layout-test--id n2))
                         (rsr/agent-keel--set-members set))))))))

(ert-deftest rsr/agent-keel-emacs-splits-make-no-set ()
  (rsr/agent-keel-layout-test--with
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (b (rsr/agent-keel-layout-test--pane "tb" "g1")))
      (set-window-buffer (selected-window) a)
      (set-window-buffer (split-window-below) b)
      (should-not (rsr/agent-keel-set-of a))
      (should-not (rsr/agent-keel-set-of b))
      (should-not (sqlite-select (rsr/agent-keel--db-ensure)
                                 "SELECT 1 FROM keel_terminals WHERE set_id IS NOT NULL")))))

(ert-deftest rsr/agent-keel-ending-a-member-leaves-the-set ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (new (rsr/agent-keel-layout-test--set-of-three a))
           (n1 (car new)) (n2 (cadr new))
           (set (rsr/agent-keel-set-of a))
           (db (rsr/agent-keel--db-ensure)))
      (sqlite-execute db "INSERT INTO keel_sets VALUES (?, ?, 0)" (list set "()"))
      (rsr/agent-keel-layout-test--end n1)
      (should (equal (list "ta" (rsr/agent-keel-layout-test--id n2))
                     (rsr/agent-keel--set-members set)))
      (should (= 1 (length (rsr/agent-keel-test--kills))))
      (rsr/agent-keel-layout-test--end n2)
      (should-not (rsr/agent-keel-set-of a))
      (should-not (sqlite-select db "SELECT 1 FROM keel_terminals
                                      WHERE owner_id = 'ta' AND set_id IS NOT NULL"))
      (should-not (sqlite-select db "SELECT * FROM keel_sets WHERE set_id = ?" (list set))))
    ;; A detach keeps the terminal running, and its place in the set.
    (let* ((b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (m (progn (delete-other-windows)
                     (set-window-buffer (selected-window) b)
                     (with-current-buffer b (rsr/agent-keel-split-right))))
           (mid (rsr/agent-keel-layout-test--id m))
           (set (rsr/agent-keel-set-of b)))
      (let ((rsr/agent-keel--detach-only t)
            (kill-buffer-query-functions nil))
        (kill-buffer m))
      (rsr/agent-keel-test--cancel-timers)
      (should (equal (list "tb" mid) (rsr/agent-keel--set-members set))))))

(ert-deftest rsr/agent-keel-a-member-ended-elsewhere-leaves-the-set ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (n (progn (set-window-buffer (selected-window) a)
                     (with-current-buffer a (rsr/agent-keel-split-right))))
           (db (rsr/agent-keel--db-ensure)))
      (run-hook-with-args 'rsr/agent-keel-ended-functions (rsr/agent-keel-layout-test--id n))
      (should-not (rsr/agent-keel-set-of a))
      (should-not (sqlite-select db "SELECT 1 FROM keel_terminals WHERE set_id IS NOT NULL")))
    (delete-other-windows)
    (let* ((b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (new (rsr/agent-keel-layout-test--set-of-three b))
           (set (rsr/agent-keel-set-of b)))
      (run-hook-with-args 'rsr/agent-keel-ended-functions
                          (rsr/agent-keel-layout-test--id (car new)))
      (should (equal (list "tb" (rsr/agent-keel-layout-test--id (cadr new)))
                     (rsr/agent-keel--set-members set)))
      (should (equal set (rsr/agent-keel-set-of (cadr new)))))))

(ert-deftest rsr/agent-keel-set-follows-a-restart ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (n (progn (set-window-buffer (selected-window) a)
                     (with-current-buffer a (rsr/agent-keel-split-right))))
           (set (rsr/agent-keel-set-of a))
           (db (rsr/agent-keel--db-ensure)))
      ;; The fake gives the split's shell its own id; call it "tn" here.  A
      ;; restarted terminal has its record before it takes a place.
      (sqlite-execute db "INSERT INTO keel_terminals (owner_id, id, updated_at)
                          VALUES ('tx', 'tx', 0), ('tn', 'tn', 0)")
      (rsr/agent-keel-set-remap (rsr/agent-keel-layout-test--id n) "tn")
      (sqlite-execute db "INSERT INTO keel_sets VALUES (?, ?, 0)"
                      (list set "(vc nil (leaf (buffer \"keel:ta\")) (leaf (buffer \"keel:tn\")))"))
      (rsr/agent-keel-set-remap "ta" "tx")
      (should (equal '("tx" "tn") (rsr/agent-keel--set-members set)))
      (let ((text (caar (sqlite-select db "SELECT state FROM keel_sets WHERE set_id = ?"
                                       (list set)))))
        (should (string-search "keel:tx" text))
        (should-not (string-search "keel:ta" text)))
      (let ((new (rsr/agent-keel--restore-job
                  (list 'shell (list :owner-id "tn" :cwd "/private/tmp" :group "g1")))))
        (should new)
        (should (equal "tn" (alist-get 'history (car (last (rsr/agent-keel-test--starts))))))
        (should (equal (list "tx" new) (rsr/agent-keel--set-members set)))))))

;;; The set's place

(defun rsr/agent-keel-layout-test--picture ()
  "Lay out *scratch* | (a above b), a set of g1; return the left window.
A is the pane \"ta\"; b is made from it by C-b \"."
  (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
         (left (selected-window))
         (right (split-window-right)))
    (set-window-buffer right a)
    (select-window right)
    (with-current-buffer a (rsr/agent-keel-split-below))
    left))

(defun rsr/agent-keel-layout-test--from (window buf)
  "Show BUF from WINDOW, as a key pressed there does."
  (select-window window)
  (rsr/agent-keel--show-here buf t))

(defun rsr/agent-keel-layout-test--a ()
  "The picture's pane a."
  (rsr/agent-keel--buffer-for-owner-id "ta"))

(defun rsr/agent-keel-layout-test--b ()
  "The picture's pane b: a's other member."
  (rsr/agent-keel--buffer-for-owner-id
   (car (remove "ta" (rsr/agent-keel--set-members
                      (rsr/agent-keel-set-of (rsr/agent-keel-layout-test--a)))))))

(defun rsr/agent-keel-layout-test--row (set)
  "SET's `keel_sets' row: (STATE UPDATED-AT)."
  (car (sqlite-select (rsr/agent-keel--db-ensure)
                      "SELECT state, updated_at FROM keel_sets WHERE set_id = ?"
                      (list set))))

(ert-deftest rsr/agent-keel-set-is-saved-when-its-windows-change ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let* ((a (rsr/agent-keel-layout-test--a))
           (b (rsr/agent-keel-layout-test--b))
           (set (rsr/agent-keel-set-of a))
           (saved (rsr/agent-keel-save-layout))
           (text (car (rsr/agent-keel-layout-test--row set))))
      (should (equal (list set) saved))
      (should (string-search "\"keel:ta\"" text))
      (should (string-search (format "\"keel:%s\"" (rsr/agent-keel-layout-test--id b)) text))
      (should-not (string-search "*scratch*" text)))))

(ert-deftest rsr/agent-keel-set-is-written-only-when-it-changed ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let* ((a (rsr/agent-keel-layout-test--a))
           (set (rsr/agent-keel-set-of a))
           (db (rsr/agent-keel--db-ensure))
           (stamp (lambda () (cadr (rsr/agent-keel-layout-test--row set)))))
      (rsr/agent-keel-save-layout)
      (sqlite-execute db "UPDATE keel_sets SET updated_at = 0")
      (rsr/agent-keel-save-layout)
      (should (= 0 (funcall stamp)))
      (with-selected-window (get-buffer-window a) (enlarge-window 3))
      (rsr/agent-keel-save-layout)
      (should (< 0 (funcall stamp))))))

(ert-deftest rsr/agent-keel-set-comes-back-in-the-place ()
  (rsr/agent-keel-layout-test--with
    (let* ((left (rsr/agent-keel-layout-test--picture))
           (a (rsr/agent-keel-layout-test--a))
           (b (rsr/agent-keel-layout-test--b))
           (edges (window-edges left))
           (ha (window-total-height (get-buffer-window a)))
           (hb (window-total-height (get-buffer-window b)))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2")))
      (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
      (should (equal (list "*scratch*" (buffer-name c)) (rsr/agent-keel-layout-test--shown)))
      (should (and (buffer-live-p a) (buffer-live-p b)))
      (should-not (or (get-buffer-window a) (get-buffer-window b)))
      (should (equal edges (window-edges left)))
      (rsr/agent-keel-layout-test--from (get-buffer-window c) a)
      (should (equal (list "*scratch*" (buffer-name a) (buffer-name b))
                     (rsr/agent-keel-layout-test--shown)))
      (should (rsr/agent-keel-layout-test--a-above-b-p a b))
      (should (<= (abs (- ha (window-total-height (get-buffer-window a)))) 1))
      (should (<= (abs (- hb (window-total-height (get-buffer-window b)))) 1))
      (should (equal edges (window-edges left)))
      (should (eq (window-buffer (selected-window)) a))
      (should-not (get-buffer-window c))
      ;; A pane already on screen is selected where it is (F2).
      (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
      (let ((n (length (window-list nil 'nomini))))
        (select-window left)
        (rsr/agent-keel-show c)
        (should (eq (selected-window) (get-buffer-window c)))
        (should (= n (length (window-list nil 'nomini))))))))

(ert-deftest rsr/agent-keel-show-captures-before-it-collapses ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let* ((a (rsr/agent-keel-layout-test--a))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2"))
           (ha (progn (with-selected-window (get-buffer-window a) (enlarge-window 3))
                      (window-total-height (get-buffer-window a)))))
      (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
      (rsr/agent-keel-layout-test--from (get-buffer-window c) a)
      (should (<= (abs (- ha (window-total-height (get-buffer-window a)))) 1)))))

(ert-deftest rsr/agent-keel-set-put-nests-in-a-same-direction-split ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (top (selected-window))
           (bottom (split-window-below))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2")))
      (set-window-buffer bottom a)
      (select-window bottom)
      (with-current-buffer a (rsr/agent-keel-split-below))
      (let ((edges (window-edges top)))
        (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
        (should (equal (list "*scratch*" (buffer-name c)) (rsr/agent-keel-layout-test--shown)))
        (should (eq (window-parent (get-buffer-window c)) (frame-root-window)))
        (rsr/agent-keel-layout-test--from (get-buffer-window c) a)
        (let ((parent (window-parent (get-buffer-window a))))
          (should-not (eq parent (frame-root-window)))
          (should (eq (window-parent parent) (frame-root-window))))
        (should (equal edges (window-edges top)))
        (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
        (should (equal (list "*scratch*" (buffer-name c)) (rsr/agent-keel-layout-test--shown)))))))

(ert-deftest rsr/agent-keel-hand-placed-window-comes-back ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let ((a (rsr/agent-keel-layout-test--a))
          (b (rsr/agent-keel-layout-test--b))
          (c (rsr/agent-keel-layout-test--pane "tc" "g2")))
      ;; The save the layout-change timer makes after the split.
      (rsr/agent-keel-save-layout)
      (with-selected-window (get-buffer-window a)
        (set-window-buffer (split-window-right) (get-buffer-create "file.txt")))
      (should (rsr/agent-keel-save-layout))
      (rsr/agent-keel-layout-test--from (get-buffer-window b) c)
      (should (equal (list "*scratch*" (buffer-name c)) (rsr/agent-keel-layout-test--shown)))
      (rsr/agent-keel-layout-test--from (get-buffer-window c) a)
      (should (equal (list "*scratch*" (buffer-name a) "file.txt" (buffer-name b))
                     (rsr/agent-keel-layout-test--shown)))
      (kill-buffer "file.txt")
      (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
      (rsr/agent-keel-layout-test--from (get-buffer-window c) a)
      (should (= 3 (length (window-list nil 'nomini))))
      (should (and (get-buffer-window a) (get-buffer-window b)))
      (should-not (member "file.txt" (rsr/agent-keel-layout-test--shown))))))

(ert-deftest rsr/agent-keel-set-is-saved-only-while-whole ()
  ;; C-x 1 and C-x 0 on a member never rewrite the layout.
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (progn (set-window-buffer (selected-window) a)
                     (with-current-buffer a (rsr/agent-keel-split-right))))
           (set (rsr/agent-keel-set-of a))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2")))
      (should (equal (list set) (rsr/agent-keel-save-layout)))
      (let ((row (rsr/agent-keel-layout-test--row set)))
        (delete-other-windows (get-buffer-window a))
        (should-not (rsr/agent-keel-save-layout))
        (should (equal row (rsr/agent-keel-layout-test--row set)))
        (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
        (rsr/agent-keel-layout-test--from (get-buffer-window c) b)
        (should (equal (list (buffer-name a) (buffer-name b)) (rsr/agent-keel-layout-test--shown)))
        (should (window-combined-p (get-buffer-window a) t))
        (should (eq (window-buffer (selected-window)) b))
        ;; C-x 0 on the left member: the right one alone is not saved.
        (delete-window (get-buffer-window a))
        (should-not (rsr/agent-keel-save-layout))
        (should (equal row (rsr/agent-keel-layout-test--row set)))))))

(ert-deftest rsr/agent-keel-member-the-layout-never-held-is-added-below ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let ((a (rsr/agent-keel-layout-test--a))
          (b (rsr/agent-keel-layout-test--b))
          (c (rsr/agent-keel-layout-test--pane "tc" "g2")))
      (rsr/agent-keel-save-layout)
      ;; b hidden, then n joins from a: the set is never whole on screen.
      (delete-window (get-buffer-window b))
      (let ((n (with-current-buffer a (rsr/agent-keel-split-below))))
        (should-not (rsr/agent-keel-save-layout))
        (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
        (should (equal (list "*scratch*" (buffer-name c)) (rsr/agent-keel-layout-test--shown)))
        (rsr/agent-keel-layout-test--from (get-buffer-window c) a)
        (should (equal (list "*scratch*" (buffer-name a) (buffer-name b) (buffer-name n))
                       (rsr/agent-keel-layout-test--shown)))
        (should (rsr/agent-keel-layout-test--a-above-b-p a b))
        (should (eq (window-next-sibling (window-parent (get-buffer-window a)))
                    (get-buffer-window n)))
        (should (eq (window-buffer (selected-window)) a))))))

(ert-deftest rsr/agent-keel-set-survives-an-emacs-restart ()
  (rsr/agent-keel-layout-test--with
    (let* ((left (rsr/agent-keel-layout-test--picture))
           (a (rsr/agent-keel-layout-test--a))
           (b (rsr/agent-keel-layout-test--b))
           (bid (buffer-local-value 'rsr/agent-keel--id b))
           (set (rsr/agent-keel-set-of a)))
      (should (rsr/agent-keel-save-layout))
      (let ((rsr/agent-keel--detach-only t)
            (kill-buffer-query-functions nil))
        (kill-buffer a)
        (kill-buffer b))
      (rsr/agent-keel-test--cancel-timers)
      (select-window left)
      (delete-other-windows)
      ;; A new Emacs remembers no place.
      (clrhash rsr/agent-keel--set-places)
      (let ((a2 (rsr/agent-keel-layout-test--pane "ta" "g1"))
            (b2 (rsr/agent-keel-layout-test--pane bid "g1")))
        (should (equal '("*scratch*") (rsr/agent-keel-layout-test--shown)))
        (should (rsr/agent-keel-set-of a2))
        (rsr/agent-keel-show a2)
        (should (rsr/agent-keel-layout-test--a-above-b-p a2 b2))
        (should (= 2 (length (window-list nil 'nomini))))
        (should (equal set (rsr/agent-keel-set-of b2)))
        ;; The put recorded the place, so a window put in it by hand is kept.
        (let ((place (window-parent (get-buffer-window a2))))
          (should (eq place (gethash set rsr/agent-keel--set-places)))
          (with-selected-window (get-buffer-window a2)
            (set-window-buffer (split-window-right) (get-buffer-create "file.txt")))
          (should (eq place (rsr/agent-keel--set-place set)))
          (kill-buffer "file.txt"))))))

(ert-deftest rsr/agent-keel-set-has-no-place-until-put-after-a-restart ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let* ((a (rsr/agent-keel-layout-test--a))
           (set (rsr/agent-keel-set-of a))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2")))
      (rsr/agent-keel-save-layout)
      (with-selected-window (get-buffer-window a)
        (set-window-buffer (split-window-right) (get-buffer-create "file.txt")))
      (should (rsr/agent-keel--set-place set))
      ;; As after a restart, with the windows still laid out so.
      (clrhash rsr/agent-keel--set-places)
      (should-not (rsr/agent-keel--set-place set))
      (should-not (rsr/agent-keel-save-layout))
      ;; Collapsed by hand and put again, it has its place back.
      (delete-other-windows (get-buffer-window a))
      (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
      (rsr/agent-keel-layout-test--from (get-buffer-window c) a)
      (should (rsr/agent-keel--set-place set))
      (should (gethash set rsr/agent-keel--set-places))
      (kill-buffer "file.txt"))))

(ert-deftest rsr/agent-keel-dashboard-pick-inside-a-set-takes-the-place ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let* ((a (rsr/agent-keel-layout-test--a))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2"))
           (dash (display-buffer-in-side-window (get-buffer-create "*dash*") '((side . left)))))
      (unwind-protect
          (progn
            (select-window dash)
            (let ((display-buffer-overriding-action
                   (list (lambda (buffer alist)
                           (let ((w (get-buffer-window a)))
                             (window--display-buffer buffer w 'reuse alist)
                             w)))))
              (rsr/agent-keel-show c))
            (should (equal (list "*dash*" "*scratch*" (buffer-name c))
                           (rsr/agent-keel-layout-test--shown))))
        (when (window-live-p dash) (delete-window dash))))))

(ert-deftest rsr/agent-keel-scattered-members-are-left-alone ()
  (rsr/agent-keel-layout-test--with
    (let* ((left (rsr/agent-keel-layout-test--picture))
           (a (rsr/agent-keel-layout-test--a))
           (b (rsr/agent-keel-layout-test--b))
           (set (rsr/agent-keel-set-of a))
           (d (with-current-buffer b (rsr/agent-keel-split-below)))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2")))
      (rsr/agent-keel-save-layout)
      (let ((row (rsr/agent-keel-layout-test--row set)))
        ;; Plain Emacs scatters them: d hidden, b moved left, notes between.
        (delete-window (get-buffer-window d))
        (delete-window (get-buffer-window b))
        (set-window-buffer left b)
        (set-window-buffer (split-window (get-buffer-window b) nil 'right)
                           (get-buffer-create "*notes*"))
        (should (equal (list (buffer-name b) "*notes*" (buffer-name a))
                       (rsr/agent-keel-layout-test--shown)))
        (should-not (rsr/agent-keel--set-place set))
        (should-not (rsr/agent-keel-save-layout))
        (should (equal row (rsr/agent-keel-layout-test--row set)))
        (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
        (should (equal (list (buffer-name b) "*notes*" (buffer-name c))
                       (rsr/agent-keel-layout-test--shown)))
        ;; b alone is the place, wherever it is; a and d are hidden, so
        ;; the saved layout is kept.
        (should (eq (get-buffer-window b) (rsr/agent-keel--set-place set)))
        (should-not (rsr/agent-keel-save-layout))
        (should (equal row (rsr/agent-keel-layout-test--row set)))
        ;; d opened: the set comes back together around b, c stays.
        (rsr/agent-keel-layout-test--from (get-buffer-window c) d)
        (should (equal (list (buffer-name a) (buffer-name b) (buffer-name d) "*notes*" (buffer-name c))
                       (rsr/agent-keel-layout-test--shown)))
        (should (eq (window-buffer (selected-window)) d))
        (should (equal row (rsr/agent-keel-layout-test--row set)))))))

(defun rsr/agent-keel-layout-test--once-each-p ()
  "Non-nil when no buffer is shown in two windows."
  (let ((shown (rsr/agent-keel-layout-test--shown)))
    (= (length shown) (length (delete-dups (copy-sequence shown))))))

(ert-deftest rsr/agent-keel-hidden-member-comes-back-around-the-visible-one ()
  (dolist (save-after-hiding '(nil t))
    (rsr/agent-keel-layout-test--with
      (let* ((left (rsr/agent-keel-layout-test--picture))
             (a (rsr/agent-keel-layout-test--a))
             (b (rsr/agent-keel-layout-test--b))
             (edges (window-edges left)))
        (rsr/agent-keel-save-layout)
        (delete-window (get-buffer-window b))
        ;; A save now changes nothing: b is hidden.
        (when save-after-hiding (should-not (rsr/agent-keel-save-layout)))
        (rsr/agent-keel-layout-test--from left b)
        (should (equal (list "*scratch*" (buffer-name a) (buffer-name b))
                       (rsr/agent-keel-layout-test--shown)))
        (should (rsr/agent-keel-layout-test--a-above-b-p a b))
        (should (eq (window-buffer left) (get-buffer "*scratch*")))
        (should (equal edges (window-edges left)))
        (should (eq (window-buffer (selected-window)) b))
        (should (rsr/agent-keel-layout-test--once-each-p))))))

(ert-deftest rsr/agent-keel-o-on-a-member-brings-the-set ()
  (rsr/agent-keel-layout-test--with
    (let* ((left (rsr/agent-keel-layout-test--picture))
           (a (rsr/agent-keel-layout-test--a))
           (b (rsr/agent-keel-layout-test--b))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2"))
           ;; `o': split the selected window to the right, show it there.
           (display-buffer-overriding-action
            (list (lambda (buffer alist)
                    (let ((w (split-window (selected-window) nil 'right)))
                      (window--display-buffer buffer w 'window alist))))))
      (rsr/agent-keel-layout-test--from (get-buffer-window a) c)
      (should-not (or (get-buffer-window a) (get-buffer-window b)))
      (rsr/agent-keel-show a)
      (should (equal (list "*scratch*" (buffer-name c) (buffer-name a) (buffer-name b))
                     (rsr/agent-keel-layout-test--shown)))
      (should (rsr/agent-keel-layout-test--a-above-b-p a b))
      (should (eq (window-buffer left) (get-buffer "*scratch*")))
      ;; *scratch* | a, b hidden: b comes back below a, no window is split off.
      (delete-window (get-buffer-window c))
      (delete-window (get-buffer-window b))
      (should (equal (list "*scratch*" (buffer-name a)) (rsr/agent-keel-layout-test--shown)))
      (select-window left)
      (rsr/agent-keel-show b)
      (should (= 3 (length (window-list nil 'nomini))))
      (should (equal (list "*scratch*" (buffer-name a) (buffer-name b))
                     (rsr/agent-keel-layout-test--shown)))
      (should (eq (window-parent (get-buffer-window a)) (window-parent (get-buffer-window b)))))))

(ert-deftest rsr/agent-keel-next-terminal-treats-a-set-as-one-stop ()
  (rsr/agent-keel-layout-test--with
    (let* ((_left (rsr/agent-keel-layout-test--picture))
           (a (rsr/agent-keel-layout-test--a))
           (b (rsr/agent-keel-layout-test--b))
           (tt (rsr/agent-keel-layout-test--pane "tt" "g1"))
           (b-alone (lambda ()
                      (should-not (and (eq (window-buffer (selected-window)) b)
                                       (not (get-buffer-window a)))))))
      (should-not (get-buffer-window tt))
      (select-window (get-buffer-window a))
      (rsr/agent-keel-layout-test--next 1)
      (funcall b-alone)
      (should (equal (list "*scratch*" (buffer-name tt)) (rsr/agent-keel-layout-test--shown)))
      (should (eq (window-buffer (selected-window)) tt))
      (let ((tt-window (selected-window)))
        (rsr/agent-keel-layout-test--next 1)
        (funcall b-alone)
        (should (equal (list "*scratch*" (buffer-name a) (buffer-name b))
                       (rsr/agent-keel-layout-test--shown)))
        (should (rsr/agent-keel-layout-test--a-above-b-p a b))
        (should (memq (get-buffer-window a) (rsr/agent-keel--subtree-windows
                                             (window-parent (get-buffer-window a)))))
        (should-not (get-buffer-window tt))
        (should (or (eq (get-buffer-window a) tt-window) (eq (get-buffer-window b) tt-window))))
      (select-window (get-buffer-window b))
      (rsr/agent-keel-layout-test--next -1)
      (funcall b-alone)
      (should (equal (list "*scratch*" (buffer-name tt)) (rsr/agent-keel-layout-test--shown)))))
  ;; A set holding all the repository's terminals is the only stop.
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let ((a (rsr/agent-keel-layout-test--a))
          (said nil))
      (select-window (get-buffer-window a))
      (let ((before (rsr/agent-keel-layout-test--shown)))
        (cl-letf (((symbol-function 'message)
                   (lambda (fmt &rest args) (setq said (apply #'format fmt args)))))
          (should-not (rsr/agent-keel-layout-test--next 1)))
        (should (string-search "No other terminal" said))
        (should (equal before (rsr/agent-keel-layout-test--shown)))))))

(ert-deftest rsr/agent-keel-new-terminal-from-a-set-takes-the-place ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let ((a (rsr/agent-keel-layout-test--a))
          (b (rsr/agent-keel-layout-test--b)))
      (with-selected-window (get-buffer-window b)
        (with-current-buffer b (rsr/agent-keel-new-terminal)))
      (let ((new (rsr/agent-keel-layout-test--new-pane)))
        (should-not (memq new (list a b)))
        (should (equal (list "*scratch*" (buffer-name new)) (rsr/agent-keel-layout-test--shown)))
        (should (and (buffer-live-p a) (buffer-live-p b)))
        (should-not (rsr/agent-keel-set-of new))))))

(ert-deftest rsr/agent-keel-kill-pane-in-a-set-ends-only-its-pane ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (right (split-window-right))
           (n1 (progn (set-window-buffer right a)
                      (select-window right)
                      (with-current-buffer a (rsr/agent-keel-split-below))))
           (n2 (with-current-buffer n1 (rsr/agent-keel-split-below)))
           (column (apply #'+ (mapcar (lambda (p) (window-total-height (get-buffer-window p)))
                                      (list a n1 n2)))))
      (should (equal (rsr/agent-keel-set-of a) (rsr/agent-keel-set-of n2)))
      (cl-letf (((symbol-function 'y-or-n-p) #'always)
                ((symbol-function 'y-or-n-p) #'always))
        (with-selected-window (get-buffer-window a)
          (with-current-buffer a (rsr/agent-keel-kill-pane)))
        (let ((kills (rsr/agent-keel-test--kills)))
          (should (= 1 (length kills)))
          (should (equal "ta" (alist-get 'id (car kills)))))
        (should-not (buffer-live-p a))
        (should (equal (list "*scratch*" (buffer-name n1) (buffer-name n2))
                       (rsr/agent-keel-layout-test--shown)))
        (should (= column (+ (window-total-height (get-buffer-window n1))
                             (window-total-height (get-buffer-window n2)))))
        (should (rsr/agent-keel-set-of n1))
        (should (equal (rsr/agent-keel-set-of n1) (rsr/agent-keel-set-of n2)))
        (with-selected-window (get-buffer-window n1)
          (with-current-buffer n1 (rsr/agent-keel-kill-pane)))
        (should-not (buffer-live-p n1))
        (should-not (rsr/agent-keel-set-of n2))
        (should (get-buffer-window n2))))))

(ert-deftest rsr/agent-keel-o-never-collapses-a-set ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--picture)
    (let* ((a (rsr/agent-keel-layout-test--a))
           (b (rsr/agent-keel-layout-test--b))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2"))
           (display-buffer-overriding-action
            (list (lambda (buffer alist)
                    (let ((w (split-window (get-buffer-window a) nil 'right)))
                      (window--display-buffer buffer w 'window alist))))))
      (rsr/agent-keel-show c)
      (should (and (get-buffer-window a) (get-buffer-window b) (get-buffer-window c)))
      (should (= 4 (length (window-list nil 'nomini)))))))

(ert-deftest rsr/agent-keel-deleted-names-are-gone ()
  (dolist (sym '(rsr/agent-keel--pane-window-p rsr/agent-keel--loose-p
                 rsr/agent-keel--area-pane-window-p rsr/agent-keel--area-pane-windows
                 rsr/agent-keel--group-of-window rsr/agent-keel-current-group
                 rsr/agent-keel--area-root rsr/agent-keel--area-windows
                 rsr/agent-keel--lift-loose rsr/agent-keel--area-window
                 rsr/agent-keel--placeholder rsr/agent-keel--area-state
                 rsr/agent-keel--capture-current rsr/agent-keel--current-state
                 rsr/agent-keel--state-live-p rsr/agent-keel--restore-pending
                 rsr/agent-keel--set-restore-pending rsr/agent-keel--kept-for-restore-p
                 rsr/agent-keel-switch-group rsr/agent-keel--fill
                 rsr/agent-keel--show-beside rsr/agent-keel--show-in-area
                 rsr/agent-keel-new-arrangement rsr/agent-keel--cycle-arrangement
                 rsr/agent-keel-next-arrangement rsr/agent-keel-previous-arrangement
                 rsr/agent-keel-load-layouts rsr/agent-keel-restore-layout
                 rsr/agent-keel--owner-id-for-agent rsr/agent-keel--shell-rows-to-restore
                 rsr/agent-keel--remap-arrangements rsr/agent-keel--restore-step
                 rsr/agent-keel-restore-previous rsr/agent-keel--enter-group
                 rsr/agent-keel--group-has-panes-p rsr/agent-keel--open-in-group
                 rsr/agent-keel--window-set rsr/agent-keel--abbreviate-projects
                 rsr/agent-keel--magit-projects rsr/agent-keel--projectile-projects
                 rsr/agent-keel--known-projects rsr/agent-keel-sessionizer rsr/agent-workspace--pick))
    (should-not (fboundp sym)))
  (dolist (sym '(rsr/agent-keel--last-group rsr/agent-keel--arrangements
                 rsr/agent-keel--arrangement-index rsr/agent-keel-other-window))
    (should-not (boundp sym))))

;;; No pane in a minibuffer window

(defmacro rsr/agent-keel-layout-test--with-prompt (&rest body)
  "Run BODY with a minibuffer active and its window selected.
A pane put in that window hides the prompt until a restore without
DONT-SET-MINIWINDOW or a hand puts the prompt's buffer back, so each test
checks the window and puts its buffer back."
  (declare (indent 0) (debug t))
  `(let ((executing-kbd-macro t)
         (enable-recursive-minibuffers t)
         (unread-command-events (list ?\r)))
     (minibuffer-with-setup-hook
         (lambda ()
           (let ((mini (minibuffer-window)) (own (window-buffer (minibuffer-window))))
             (unwind-protect (progn ,@body)
               (set-window-buffer mini own))))
       (read-string "Prompt: "))))

(ert-deftest rsr/agent-keel-show-never-uses-the-minibuffer-window ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (main (selected-window)))
      (rsr/agent-keel-layout-test--with-prompt
        (let ((mini (minibuffer-window)) (own (window-buffer (minibuffer-window))))
          (should (window-minibuffer-p (selected-window)))
          (let ((w (rsr/agent-keel-show a)))
            (should (eq w main))
            (should (eq (window-buffer main) a))
            (should (eq (window-buffer mini) own))))))))

(ert-deftest rsr/agent-keel-show-ignores-a-pane-stuck-in-the-minibuffer-window ()
  ;; A pane that got into the minibuffer window once is not "on screen": the
  ;; next show would take that window and keep the prompt hidden.
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (main (selected-window)))
      (rsr/agent-keel-layout-test--with-prompt
        (let ((mini (minibuffer-window)) (own (window-buffer (minibuffer-window))))
          (set-window-buffer mini a)
          (let ((w (rsr/agent-keel-show a)))
            (should-not (window-minibuffer-p w))
            (should (eq (window-buffer main) a))
            (should (eq (selected-window) main)))
          (set-window-buffer mini own)
          (set-window-buffer main (get-buffer "*scratch*"))
          (set-window-buffer mini a)
          (should (eq (rsr/agent-sessions--display-buffer-here a nil) main))
          (set-window-buffer mini own))))))

(ert-deftest rsr/agent-keel-restart-replaces-the-dead-pane-only-in-ordinary-windows ()
  ;; `rsr/agent-keel-restart-lost' replaces the dead pane in every window that
  ;; shows it; one left in the minibuffer window is not one of them.
  (rsr/agent-keel-layout-test--with
    (let* ((dead (rsr/agent-keel-layout-test--pane "td" "g1"))
           (live (rsr/agent-keel-layout-test--pane "tl" "g1"))
           (main (selected-window)))
      (set-window-buffer main dead)
      (rsr/agent-keel-layout-test--with-prompt
        (let ((mini (minibuffer-window)) (own (window-buffer (minibuffer-window))))
          (set-window-buffer mini dead)
          (rsr/agent-keel--replace-in-windows dead live)
          (should (eq (window-buffer main) live))
          (should (eq (window-buffer mini) dead))
          (set-window-buffer mini own))))))

(ert-deftest rsr/agent-keel-put-set-refuses-a-minibuffer-window ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (set (rsr/agent-keel--set-new)))
      (rsr/agent-keel--set-join "ta" set)
      (rsr/agent-keel--set-join "tb" set)
      (rsr/agent-keel-layout-test--with-prompt
        (let ((mini (minibuffer-window)) (own (window-buffer (minibuffer-window))))
          ;; The guard of `--put-set' itself, before it reads the saved state.
          (should (string-match-p
                   "no ordinary window"
                   (cadr (should-error (rsr/agent-keel--put-set set a mini)))))
          ;; A real state, so only the guard of `--state-put' stops it.
          (let ((state (window-state-get (frame-root-window) t)))
            (should (string-match-p
                     "minibuffer window"
                     (cadr (should-error (rsr/agent-keel--state-put state mini))))))
          (should (eq (window-buffer mini) own)))))))

(ert-deftest rsr/agent-sessions-excursion-leaves-the-minibuffer-window-alone ()
  ;; `save-window-excursion' restores the buffer it saved for the minibuffer
  ;; window over the active one, hiding the prompt.  Ours asks Emacs not to.
  (rsr/agent-keel-layout-test--with
    (let ((pane (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (main (selected-window))
          (args nil))
      (rsr/agent-keel-layout-test--with-prompt
        (let ((orig (symbol-function 'set-window-configuration)))
          (cl-letf (((symbol-function 'set-window-configuration)
                     (lambda (c &optional frame no-mini)
                       (setq args (list frame no-mini))
                       (funcall orig c frame no-mini))))
            (rsr/agent-sessions--save-window-excursion
              (set-window-buffer main pane)))
          (should (cadr args))
          (should (eq (window-buffer main) (get-buffer "*scratch*"))))))))

(ert-deftest rsr/agent-sessions-tripwire-puts-the-prompt-back ()
  ;; A configuration restored from elsewhere, saved while a pane sat in the
  ;; minibuffer window, writes it over the active prompt; the tripwire undoes it.
  (rsr/agent-keel-layout-test--with
    (let ((pane (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (mini (minibuffer-window))
          (rsr/agent-sessions--minibuffer-trips nil))
      (set-window-buffer mini pane)
      (let ((conf (current-window-configuration)))
        (set-window-buffer mini (get-buffer-create " *Echo Area 0*"))
        (rsr/agent-keel-layout-test--with-prompt
          (let ((own (window-buffer mini)))
            (set-window-configuration conf)
            (should (eq (window-buffer mini) own))
            (should (= 1 (length rsr/agent-sessions--minibuffer-trips)))
            (should (equal (buffer-name pane)
                           (plist-get (car rsr/agent-sessions--minibuffer-trips) :buffer)))
            ;; And a pane put there by plain `set-window-buffer' is found at
            ;; the next window change.
            (set-window-buffer mini pane)
            (rsr/agent-sessions--guard-minibuffer-window)
            (should (eq (window-buffer mini) own))
            (should (= 2 (length rsr/agent-sessions--minibuffer-trips)))))))))

(ert-deftest rsr/agent-sessions-ace-pick-never-returns-the-minibuffer-window ()
  ;; ace-window lists the active minibuffer window; picking its letter used to
  ;; show the terminal there.
  (skip-unless (require 'ace-window nil t))
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (main (selected-window))
           (other (split-window-right)))
      (rsr/agent-keel-layout-test--with-prompt
        (let ((mini (minibuffer-window)) (own (window-buffer (minibuffer-window))))
          (cl-letf (((symbol-function 'aw-window-list) (lambda () (list main other mini)))
                    ((symbol-function 'aw-select) (lambda (&rest _) mini)))
            (should-error (rsr/agent-sessions--display-buffer-in-ace-window a nil)
                          :type 'user-error))
          ;; With one ordinary window the minibuffer window is no choice at all.
          (delete-window other)
          (cl-letf (((symbol-function 'aw-window-list) (lambda () (list main mini)))
                    ((symbol-function 'aw-select) (lambda (&rest _) mini)))
            (should-not (rsr/agent-sessions--ace-pick)))
          (should (eq (window-buffer mini) own))
          (should-not (rsr/agent-sessions--pane-window-p mini))
          (should (rsr/agent-sessions--pane-window-p main)))))))

(ert-deftest rsr/agent-sessions-window-for-pane-leaves-the-minibuffer ()
  (rsr/agent-keel-layout-test--with
    (let ((main (selected-window)))
      (rsr/agent-keel-layout-test--with-prompt
        (should (eq (rsr/agent-sessions--window-for-pane) main))
        (should (eq (rsr/agent-sessions--window-for-pane (minibuffer-window)) main))
        (should-error (rsr/agent-sessions--put-buffer (minibuffer-window) (current-buffer)))))))

;; The ?r refit and a terminal opened by a timer, with a prompt up.

(ert-deftest rsr/agent-keel-replay-refit-skips-the-minibuffer-window ()
  (rsr/agent-keel-layout-test--with
    (let ((pane (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (main (selected-window))
          (fitted nil))
      (set-window-buffer main pane)
      (rsr/agent-keel-layout-test--with-prompt
        (let ((mini (minibuffer-window)) (own (window-buffer (minibuffer-window))))
          (set-window-buffer mini pane)
          (cl-letf (((symbol-function 'ghostel-fit-window)
                     (lambda (w) (push w fitted))))
            (with-current-buffer pane (rsr/agent-keel--handle pane ?r "")))
          (set-window-buffer mini own)
          (should (equal fitted (list main))))))))

(ert-deftest rsr/agent-keel-open-size-ignores-the-minibuffer-window ()
  (rsr/agent-keel-layout-test--with
    (let* ((main (selected-window))
           (want (with-selected-window main
                   (cons (window-max-chars-per-line main) (window-screen-lines)))))
      (rsr/agent-keel-layout-test--with-prompt
        (should (window-minibuffer-p (selected-window)))
        (should (equal want (rsr/agent-keel--open-size)))
        (should (> (cdr (rsr/agent-keel--open-size)) 1))))))

;; The tripwire's own behaviour.

(ert-deftest rsr/agent-sessions-tripwire-is-installed-and-removable ()
  (unwind-protect
      (progn
        (should (advice-member-p #'rsr/agent-sessions--guard-minibuffer-window
                                 'set-window-configuration))
        (should (memq #'rsr/agent-sessions--guard-minibuffer-window
                      window-buffer-change-functions))
        (agent-sessions-base-unload-function)
        (should-not (advice-member-p #'rsr/agent-sessions--guard-minibuffer-window
                                     'set-window-configuration))
        (should-not (memq #'rsr/agent-sessions--guard-minibuffer-window
                          window-buffer-change-functions)))
    (rsr/agent-sessions--install-minibuffer-tripwire)))

(ert-deftest rsr/agent-sessions-tripwire-never-waits ()
  ;; `minibuffer-message' sits out `minibuffer-message-timeout' (2 s) with timers
  ;; running nested, inside redisplay or the caller of `set-window-configuration'.
  (rsr/agent-keel-layout-test--with
    (let ((pane (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (rsr/agent-sessions--minibuffer-trips nil)
          (slept nil))
      (rsr/agent-keel-layout-test--with-prompt
        (let* ((mini (minibuffer-window)) (own (window-buffer mini))
               (start (float-time)))
          (set-window-buffer mini pane)
          (cl-letf (((symbol-function 'sit-for) (lambda (&rest _) (setq slept t)))
                    ((symbol-function 'sleep-for) (lambda (&rest _) (setq slept t))))
            (rsr/agent-sessions--guard-minibuffer-window))
          (should (eq (window-buffer mini) own))
          (should-not slept)
          (should (< (- (float-time) start) 1.0)))))))

(ert-deftest rsr/agent-sessions-tripwire-repairs-before-it-records-and-never-signals ()
  ;; A tty Emacs signalled from `backtrace' (wrong-type-argument stringp 5000)
  ;; before the repair ran, leaving the pane in the prompt window.
  (rsr/agent-keel-layout-test--with
    (let ((pane (rsr/agent-keel-layout-test--pane "ta" "g1"))
          (rsr/agent-sessions--minibuffer-trips nil))
      (rsr/agent-keel-layout-test--with-prompt
        (let* ((mini (minibuffer-window)) (own (window-buffer mini)))
          (set-window-buffer mini pane)
          (cl-letf (((symbol-function 'backtrace)
                     (lambda () (signal 'wrong-type-argument '(stringp 5000))))
                    ((symbol-function 'recent-keys)
                     (lambda (&rest _) (error "no keys")))
                    ((symbol-function 'message)
                     (lambda (&rest _) (error "no message"))))
            (should (progn (rsr/agent-sessions--guard-minibuffer-window) t)))
          (should (eq (window-buffer mini) own))
          (should (equal (buffer-name pane)
                         (plist-get (car rsr/agent-sessions--minibuffer-trips) :buffer))))))))

;; Structural: the rule has no exceptions, so no test per caller can drift.

(ert-deftest rsr/agent-sessions-no-raw-save-window-excursion-in-the-package ()
  ;; `save-window-excursion' restores the minibuffer window's saved buffer over
  ;; the active one; background callers use
  ;; `rsr/agent-sessions--save-window-excursion'.
  (let (hits)
    (dolist (file (directory-files rsr/agent-sessions--dir t "\\.el\\'"))
      (unless (string-match-p "-test\\.el\\'" file)
        (with-temp-buffer
          (insert-file-contents file)
          (goto-char (point-min))
          (while (re-search-forward "(save-window-excursion\\_>" nil t)
            (unless (nth 8 (syntax-ppss))
              (push (format "%s:%d" (file-name-nondirectory file) (line-number-at-pos))
                    hits))))))
    (should-not hits)))

(provide 'agent-sessions-keel-layout-test)
;;; agent-sessions-keel-layout-test.el ends here
