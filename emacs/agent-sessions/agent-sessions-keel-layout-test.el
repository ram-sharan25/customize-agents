;;; agent-sessions-keel-layout-test.el --- Tests for keel panes in the place  -*- lexical-binding: t; -*-

;; Batch Emacs has one frame; each test lays it out from one *scratch*
;; window.  Panes come from the fake owner of agent-sessions-keel-test.el.

(require 'ert)
(require 'cl-lib)
(require 'agent-sessions)
(require 'agent-sessions-keel-layout)
(defvar projectile-known-projects)
(defvar projectile-known-projects-file)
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
    (rsr/agent-keel--record buf)
    buf))

(defmacro rsr/agent-keel-layout-test--with (&rest body)
  "Run BODY with the fake owner, no last-used panes and one window."
  (declare (indent 0) (debug t))
  `(rsr/agent-keel-test--with-ghostel
     (rsr/agent-keel-test--with-fake-owner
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
  (mapcar (lambda (w) (buffer-name (window-buffer w))) (window-list nil 'nomini)))

(defun rsr/agent-keel-layout-test--new-pane ()
  "The pane of the newest `start' the fake received."
  (rsr/agent-keel--buffer-for-owner-id
   (alist-get 'id (car (last (rsr/agent-keel-test--starts))))))

;;; States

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

(ert-deftest rsr/agent-keel-choose-goes-to-the-last-used-terminal ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (left (selected-window))
           (right (split-window-right))
           (cands nil))
      (sqlite-execute (rsr/agent-keel--db-ensure)
                      "INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at)
                       VALUES ('old9', 'old9', 'g9', '/tmp', 1)")
      (set-window-buffer right "*scratch*")
      (select-window left)
      (rsr/agent-keel-show a)
      (rsr/agent-keel-show b)
      (should (eq (window-buffer left) b))
      ;; B is no longer on screen, but is still the last used of g1.
      (set-window-buffer left "*Messages*")
      (select-window right)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p coll &rest _)
                   (setq cands (all-completions "" coll))
                   "repository g1")))
        (rsr/agent-keel-choose))
      (should (eq (window-buffer right) b))
      (should (equal (sort (copy-sequence cands) #'string<)
                     (sort (list "repository g1"
                                 (format "terminal %s [g1]"
                                         (or (buffer-local-value 'rsr/agent-session-title a)
                                             (buffer-name a)))
                                 (format "terminal %s [g1]"
                                         (or (buffer-local-value 'rsr/agent-session-title b)
                                             (buffer-name b))))
                           #'string<)))
      (clrhash rsr/agent-keel--last-used)
      (set-window-buffer right "*scratch*")
      (set-window-buffer left "*Messages*")
      (select-window right)
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "repository g1")))
        (rsr/agent-keel-choose))
      (should (eq (window-buffer right) (car (rsr/agent-keel--repo-terminals "g1")))))))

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

;;; Saving

(ert-deftest rsr/agent-keel-layout-change-debounces ()
  (rsr/agent-keel-layout-test--with
    (set-window-buffer (selected-window) (rsr/agent-keel-layout-test--pane "ta" "g1"))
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
                (should-not rsr/agent-keel--layout-timer)
                (should-not (memq timer timer-list))))
          (when (timerp rsr/agent-keel--layout-timer)
            (cancel-timer rsr/agent-keel--layout-timer)))))))

;;; Keys, chooser, sessionizer

(ert-deftest rsr/agent-keel-keys-are-bound ()
  (rsr/agent-keel-layout-test--with
    (dolist (pair '(("C-b %" . rsr/agent-keel-split-right)
                    ("C-b \"" . rsr/agent-keel-split-below)
                    ("C-b s" . rsr/agent-keel-choose)
                    ("C-b f" . rsr/agent-keel-sessionizer)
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
        ;; "y" ends the program, as tmux's prefix x does, and asks only once.
        (setq asked 0)
        (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) (setq asked (1+ asked)) t))
                  ((symbol-function 'yes-or-no-p) (lambda (&rest _) (setq asked (1+ asked)) t)))
          (with-selected-window (get-buffer-window a)
            (rsr/agent-keel-kill-pane)))
        (should (= 1 asked))
        (should-not (buffer-live-p a))
        (let ((kills (rsr/agent-keel-test--kills)))
          (should (= 1 (length kills)))
          (should (equal "ta" (alist-get 'id (car kills))))
          (should (eq t (alist-get 'forget (car kills)))))
        (should (= (1- before) (length (window-list nil 'nomini))))
        (should (get-buffer-window b))))))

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
        (should (= before (length (window-list nil 'nomini))))))))

(ert-deftest rsr/agent-keel-send-prefix-sends-control-b ()
  (rsr/agent-keel-layout-test--with
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1")))
      (set-window-buffer (selected-window) a)
      (with-current-buffer a (rsr/agent-keel-send-prefix))
      (should (rsr/agent-keel-test--wait
               (lambda () (rsr/agent-keel-test--input-frames "ta"))))
      (should (equal "\x02" (car (last (rsr/agent-keel-test--input-frames "ta"))))))))

(ert-deftest rsr/agent-keel-sessionizer-lists-projects ()
  (rsr/agent-keel-layout-test--with
    (let* ((root (make-temp-file "keel-roots-" t))
           (known (expand-file-name "known.eld" root)))
      (unwind-protect
          (progn
            (make-directory (expand-file-name "a/.git" root) t)
            (make-directory (expand-file-name "b/c/.git" root) t)
            (with-temp-file known
              (prin1 (list "~/zz-known-project/" (concat root "/d/")) (current-buffer)))
            (require 'projectile)
            (let ((magit-repository-directories (list (cons root 1)))
                  (projectile-known-projects-file known)
                  (projectile-known-projects nil))
              (projectile-load-known-projects)
              (let ((projects (rsr/agent-keel--known-projects)))
                (should (seq-find (lambda (p) (string-suffix-p "/a" p)) projects))
                (should (seq-find (lambda (p) (string-suffix-p "/d" p)) projects))
                (should (member "~/zz-known-project" projects))
                (should-not (seq-find (lambda (p) (string-suffix-p "/b/c" p)) projects)))
              (should-not (fboundp 'rsr/agent-keel--projects))
              (should-not (boundp 'rsr/agent-keel-project-roots))
              (should-not (string-search
                           "\"find\""
                           (with-temp-buffer
                             (insert-file-contents (locate-library "agent-sessions-keel-layout.el"))
                             (buffer-string))))
              (rsr/agent-keel-layout-test--pane "ta" "g1")
              (should (member "repository g1" (rsr/agent-keel--sessionizer-candidates)))
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (&rest _) (format "project %s/a" (abbreviate-file-name root)))))
                (rsr/agent-keel-sessionizer))
              (should (equal (file-name-as-directory (concat root "/a"))
                             (file-name-as-directory
                              (alist-get 'cwd (car (last (rsr/agent-keel-test--starts)))))))
              (should (eq (window-buffer (selected-window))
                          (rsr/agent-keel-layout-test--new-pane)))))
        (delete-directory root t)))))

(ert-deftest rsr/agent-keel-sessionizer-without-projectile ()
  (rsr/agent-keel-layout-test--with
    (let ((root (make-temp-file "keel-roots-" t))
          (had (boundp 'projectile-known-projects))
          (saved (and (boundp 'projectile-known-projects) projectile-known-projects)))
      (unwind-protect
          (progn
            (makunbound 'projectile-known-projects)
            (make-directory (expand-file-name "m/.git" root) t)
            (rsr/agent-keel-layout-test--pane "ta" "g1")
            (let* ((magit-repository-directories (list (cons root 1)))
                   (cands (rsr/agent-keel--sessionizer-candidates)))
              (should (equal (sort (copy-sequence cands) #'string<)
                             (sort (list "repository g1"
                                         (concat "project " (abbreviate-file-name root) "/m"))
                                   #'string<)))))
        (when had (setq projectile-known-projects saved))
        (delete-directory root t)))))

(ert-deftest rsr/agent-keel-sessionizer-is-fast ()
  (rsr/agent-keel-layout-test--with
    (let ((root (make-temp-file "keel-roots-" t)))
      (unwind-protect
          (progn
            (dotimes (i 81)
              (make-directory (expand-file-name (format "r%02d/.git" i) root) t))
            (rsr/agent-keel-layout-test--pane "ta" "g1")
            (let ((magit-repository-directories (list (cons root 1)))
                  (projectile-known-projects
                   (cl-loop for i below 91 collect (format "~/p%d/" i)))
                  cands)
              (should (< (car (benchmark-run 1
                                (setq cands (rsr/agent-keel--sessionizer-candidates))))
                         0.1))
              (should (= (length cands) (+ 1 81 91)))))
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
        (let* ((rsr/agent-sessions--tmux-window-options '(:silent t))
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
    (let ((db (rsr/agent-keel--sets-db)))
      (should (equal '(("keel_set_members") ("keel_sets"))
                     (sqlite-select db "SELECT name FROM sqlite_master
                                         WHERE name LIKE 'keel_set%' ORDER BY name"))))))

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
      (should-not (sqlite-select (rsr/agent-keel--sets-db)
                                 "SELECT * FROM keel_set_members")))))

(ert-deftest rsr/agent-keel-ending-a-member-leaves-the-set ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (new (rsr/agent-keel-layout-test--set-of-three a))
           (n1 (car new)) (n2 (cadr new))
           (set (rsr/agent-keel-set-of a))
           (db (rsr/agent-keel--sets-db)))
      (sqlite-execute db "INSERT INTO keel_sets VALUES (?, ?, 0)" (list set "()"))
      (rsr/agent-keel-layout-test--end n1)
      (should (equal (list "ta" (rsr/agent-keel-layout-test--id n2))
                     (rsr/agent-keel--set-members set)))
      (should (= 1 (length (rsr/agent-keel-test--kills))))
      (rsr/agent-keel-layout-test--end n2)
      (should-not (rsr/agent-keel-set-of a))
      (should-not (sqlite-select db "SELECT * FROM keel_set_members WHERE owner_id = 'ta'"))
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
           (db (rsr/agent-keel--sets-db)))
      (run-hook-with-args 'rsr/agent-keel-ended-functions (rsr/agent-keel-layout-test--id n))
      (should-not (rsr/agent-keel-set-of a))
      (should-not (sqlite-select db "SELECT * FROM keel_set_members")))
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
           (db (rsr/agent-keel--sets-db)))
      ;; The fake gives the split's shell its own id; call it "tn" here.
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
                 rsr/agent-keel--group-has-panes-p rsr/agent-keel--open-in-group))
    (should-not (fboundp sym)))
  (dolist (sym '(rsr/agent-keel--last-group rsr/agent-keel--arrangements
                 rsr/agent-keel--arrangement-index rsr/agent-keel-other-window))
    (should-not (boundp sym))))

(provide 'agent-sessions-keel-layout-test)
;;; agent-sessions-keel-layout-test.el ends here
