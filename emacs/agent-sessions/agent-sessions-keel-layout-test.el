;;; agent-sessions-keel-layout-test.el --- Tests for keel groups and the area  -*- lexical-binding: t; -*-

;; Batch Emacs has one frame; each test lays it out with a *scratch* window
;; on the left and the panes of a group on the right.  Panes come from the
;; fake owner of agent-sessions-keel-test.el.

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
  "Run BODY with the fake owner, fresh group tables and one window."
  (declare (indent 0) (debug t))
  `(rsr/agent-keel-test--with-ghostel
     (rsr/agent-keel-test--with-fake-owner
       (let ((rsr/agent-keel--last-group nil)
             (rsr/agent-keel--arrangements (make-hash-table :test 'equal))
             (rsr/agent-keel--arrangement-index (make-hash-table :test 'equal)))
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

(ert-deftest rsr/agent-keel-area-is-the-pane-subtree ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1")))
      (rsr/agent-keel-layout-test--a-over-b a b)
      (let ((root (rsr/agent-keel--area-root (get-buffer-window a))))
        (should (eq root (window-parent (get-buffer-window a))))
        (should (eq root (window-parent (get-buffer-window b))))
        (should-not (eq root (frame-root-window)))
        (should-not (window-live-p root))))))

(ert-deftest rsr/agent-keel-area-excludes-foreign-window ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1")))
      (rsr/agent-keel-layout-test--a-over-b a b)
      (set-window-buffer (get-buffer-window b) "*scratch*")
      (should (eq (rsr/agent-keel--area-root (get-buffer-window a))
                  (get-buffer-window a))))))

(ert-deftest rsr/agent-keel-switch-replaces-only-the-area ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2"))
           (left (rsr/agent-keel-layout-test--a-over-b a b)))
      (should (equal (rsr/agent-keel-current-group) "g1"))
      (rsr/agent-keel-show c)
      (should (equal (rsr/agent-keel-current-group) "g2"))
      (should (= 1 (length (gethash "g2" rsr/agent-keel--arrangements))))
      (should (= 2 (length (window-list nil 'nomini))))
      (should (eq (window-buffer left) (get-buffer "*scratch*")))
      (should (rsr/agent-keel-switch-group "g1"))
      (should (rsr/agent-keel-layout-test--a-above-b-p a b))
      (should (= 3 (length (window-list nil 'nomini))))
      (should (window-live-p left))
      (should (eq (window-buffer left) (get-buffer "*scratch*")))
      (should-not (get-buffer-window c)))))

(ert-deftest rsr/agent-keel-state-round-trip ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (left (rsr/agent-keel-layout-test--a-over-b a b))
           (root (rsr/agent-keel--area-root (get-buffer-window a)))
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

(ert-deftest rsr/agent-keel-state-put-missing-id-is-a-placeholder ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (win (progn (set-window-buffer (selected-window) a) (selected-window)))
           (state (rsr/agent-keel--state-get win)))
      (setq state (cl-subst "keel:gone1" "keel:ta" state :test #'equal))
      (rsr/agent-keel--state-put state win)
      (let ((gone (get-buffer "*keel: gone gone1*")))
        (should gone)
        (should (get-buffer-window gone))
        (with-current-buffer gone
          (should (derived-mode-p 'special-mode))
          (should (string-search "terminal gone1 is gone" (buffer-string))))))))

(ert-deftest rsr/agent-keel-show-uses-the-area ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (left (rsr/agent-keel-layout-test--a-over-b a b))
           (d (rsr/agent-keel-layout-test--pane "td" "g1"))
           (count (length (window-list nil 'nomini))))
      (select-window (get-buffer-window b))
      (let ((win (rsr/agent-keel-show d)))
        (should (eq win (selected-window)))
        (should (eq (window-buffer win) d))
        (should-not (get-buffer-window b))
        (should (get-buffer-window a))
        (should (= count (length (window-list nil 'nomini)))))
      (select-window left)
      (set-window-buffer (get-buffer-window d) b)
      (let ((win (rsr/agent-keel-show d t)))
        (should (eq (selected-window) left))
        (should (eq (window-buffer win) d))
        (should (eq (window-buffer left) (get-buffer "*scratch*")))
        (should (= count (length (window-list nil 'nomini))))))))

(defun rsr/agent-keel-layout-test--other-window (buf beside)
  "Show BUF as the dashboard's `o' does, the picked window a split of BESIDE."
  (let ((rsr/agent-keel-other-window t)
        (display-buffer-overriding-action
         (list (lambda (buffer alist)
                 (window--display-buffer buffer (split-window-right nil (get-buffer-window beside))
                                         'window alist)))))
    (rsr/agent-keel-show buf)))

(ert-deftest rsr/agent-keel-other-window-shows-beside-the-group ()
  ;; `o' on a pane of the group on screen: both panes stay in view.
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (_left (rsr/agent-keel-layout-test--a-over-b a b))
           (d (rsr/agent-keel-layout-test--pane "td" "g1")))
      (rsr/agent-keel--capture-current)
      (let ((saved (copy-tree (gethash "g1" rsr/agent-keel--arrangements)))
            (win (rsr/agent-keel-layout-test--other-window d b)))
        (should (eq win (selected-window)))
        (should (eq (window-buffer win) d))
        (should (get-buffer-window a))
        (should (get-buffer-window b))
        (should (equal saved (gethash "g1" rsr/agent-keel--arrangements)))))))

(ert-deftest rsr/agent-keel-other-window-keeps-another-group-outside ()
  ;; `o' on a pane of another group: no group switch, neither arrangement
  ;; changes, and later captures and switches neither swallow nor lose it.
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2"))
           (e (rsr/agent-keel-layout-test--pane "te" "g3"))
           (left (rsr/agent-keel-layout-test--a-over-b a b)))
      (rsr/agent-keel--capture-current)
      (let ((saved (copy-tree (gethash "g1" rsr/agent-keel--arrangements)))
            (win (rsr/agent-keel-layout-test--other-window c b)))
        (should (eq (window-buffer win) c))
        (should (eq win (selected-window)))
        (should (get-buffer-window a))
        (should (get-buffer-window b))
        (should (equal (rsr/agent-keel-current-group) "g1"))
        (should (equal saved (gethash "g1" rsr/agent-keel--arrangements)))
        (should-not (gethash "g2" rsr/agent-keel--arrangements))
        ;; C's window sits inside g1's subtree, but is not part of its area.
        (should-not (memq win (rsr/agent-keel--area-windows (rsr/agent-keel--area-root))))
        (rsr/agent-keel--capture-current)
        (should (equal saved (gethash "g1" rsr/agent-keel--arrangements)))
        ;; RET on g3's pane from C's window replaces g1's area, not C,
        ;; which moves beside the area.
        (rsr/agent-keel-show e)
        (should (equal (rsr/agent-keel-current-group) "g3"))
        (setq win (get-buffer-window c))
        (should (rsr/agent-keel--loose-p win))
        (should-not (get-buffer-window a))
        (should (eq (window-buffer left) (get-buffer "*scratch*")))
        ;; And back to g1: its panes return, C is still beside them.
        (should (rsr/agent-keel-switch-group "g1"))
        (should (rsr/agent-keel-layout-test--a-above-b-p a b))
        (should (eq (window-buffer win) c))
        (should (equal saved (gethash "g1" rsr/agent-keel--arrangements)))
        (should-not (string-search "keel:tc" (prin1-to-string
                                              (gethash "g1" rsr/agent-keel--arrangements))))
        (should-not (string-search "keel:tc" (prin1-to-string
                                              (gethash "g3" rsr/agent-keel--arrangements))))
        ;; RET on C itself takes it into g2's area: one window shows it.
        (rsr/agent-keel-show c)
        (should (equal (rsr/agent-keel-current-group) "g2"))
        (should (= 1 (length (get-buffer-window-list c 'nomini))))
        (should-not (rsr/agent-keel--loose-p (get-buffer-window c)))
        (should (eq (window-buffer left) (get-buffer "*scratch*")))))))

(ert-deftest rsr/agent-keel-arrangements-cycle ()
  (rsr/agent-keel-layout-test--with
    (let* ((repo (rsr/agent-keel-test--repo dir))
           (a (rsr/agent-keel-layout-test--pane "ta" "g1" repo))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1" repo))
           (left (rsr/agent-keel-layout-test--a-over-b a b)))
      (rsr/agent-keel-new-arrangement)
      (let* ((start (car (last (rsr/agent-keel-test--starts))))
             (new (rsr/agent-keel--buffer-for-owner-id (alist-get 'id start))))
        (should (equal (file-name-as-directory (alist-get 'cwd start)) repo))
        (should (rsr/agent-keel-pane-p new))
        (should (equal (buffer-local-value 'rsr/agent-keel--group new) "g1"))
        (should (= 2 (length (window-list nil 'nomini))))
        (should (eq (window-buffer (rsr/agent-keel--area-root)) new))
        (should (= 2 (length (gethash "g1" rsr/agent-keel--arrangements))))
        (rsr/agent-keel-next-arrangement)
        (should (rsr/agent-keel-layout-test--a-above-b-p a b))
        (should-not (get-buffer-window new))
        (rsr/agent-keel-previous-arrangement)
        (should (= 2 (length (window-list nil 'nomini))))
        (should (get-buffer-window new))
        (should (eq (window-buffer left) (get-buffer "*scratch*")))))))

;;; Saved layouts

(defun rsr/agent-keel-layout-test--two-arrangements ()
  "Put g1 on screen with two arrangements: A/B (current) and C alone.
Return (A B C LEFT)."
  (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
         (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
         (c (rsr/agent-keel-layout-test--pane "tc" "g1"))
         (left (rsr/agent-keel-layout-test--a-over-b a b))
         (root (rsr/agent-keel--area-root (get-buffer-window a))))
    (puthash "g1" (list (rsr/agent-keel--state-get root)
                        (save-window-excursion
                          (rsr/agent-keel--state-get (rsr/agent-keel--fill c root))))
             rsr/agent-keel--arrangements)
    (puthash "g1" 0 rsr/agent-keel--arrangement-index)
    (list a b c left)))

(defun rsr/agent-keel-layout-test--rows ()
  "The `keel_layouts' rows as (GROUP ARRANGEMENT CURRENT STATE UPDATED-AT)."
  (sqlite-select (rsr/agent-keel--db-ensure)
                 "SELECT group_name, arrangement, current, state, updated_at
                    FROM keel_layouts ORDER BY group_name, arrangement"))

(ert-deftest rsr/agent-keel-save-writes-rows ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--two-arrangements)
    (rsr/agent-keel-save-layout)
    (let ((rows (rsr/agent-keel-layout-test--rows)))
      (should (= 2 (length rows)))
      (should (seq-every-p (lambda (r) (equal (car r) "g1")) rows))
      (should (equal (mapcar #'caddr rows) '(1 0)))
      (should (string-search "\"keel:ta\"" (nth 3 (car rows))))
      (should (string-search "\"keel:tb\"" (nth 3 (car rows))))
      (should (string-search "\"keel:tc\"" (nth 3 (cadr rows)))))
    (should (equal (rsr/agent-sessions--meta-get (rsr/agent-keel--db-ensure)
                                                 "keel_current_group")
                   "g1"))))

(ert-deftest rsr/agent-keel-restore-puts-the-current-arrangement ()
  (rsr/agent-keel-layout-test--with
    (pcase-let ((`(,a ,b ,_c ,_left) (rsr/agent-keel-layout-test--two-arrangements)))
      (rsr/agent-keel-save-layout)
      (clrhash rsr/agent-keel--arrangements)
      (clrhash rsr/agent-keel--arrangement-index)
      ;; Emacs restarted: no pane on screen, *scratch* beside an empty window.
      (delete-other-windows)
      (set-window-buffer (selected-window) "*scratch*")
      (let ((left (selected-window))
            (right (split-window-right)))
        (set-window-buffer right (get-buffer-create "*Messages*"))
        (rsr/agent-keel-restore-layout)
        (should (rsr/agent-keel-layout-test--a-above-b-p a b))
        (should (window-live-p left))
        (should (eq (window-buffer left) (get-buffer "*scratch*")))
        (should (= 3 (length (window-list nil 'nomini))))
        (should (equal rsr/agent-keel--last-group "g1"))
        (should (= 2 (length (gethash "g1" rsr/agent-keel--arrangements))))
        (should (= 0 (gethash "g1" rsr/agent-keel--arrangement-index)))))))

(ert-deftest rsr/agent-keel-restore-with-no-live-pane-does-nothing ()
  (rsr/agent-keel-layout-test--with
    (pcase-let ((`(,a ,b ,c ,_left) (rsr/agent-keel-layout-test--two-arrangements)))
      (rsr/agent-keel-save-layout)
      (let ((rsr/agent-keel--detach-only t)
            (kill-buffer-query-functions nil))
        (mapc #'kill-buffer (list a b c)))
      (rsr/agent-keel-test--cancel-timers)
      (let ((before (window-state-get (frame-root-window) t))
            (buffers (buffer-list)))
        (rsr/agent-keel-restore-layout)
        (should (equal before (window-state-get (frame-root-window) t)))
        (should (equal buffers (buffer-list)))
        (should-not (seq-find (lambda (buf) (string-prefix-p "*keel: gone" (buffer-name buf)))
                              (buffer-list)))))))

(ert-deftest rsr/agent-keel-layout-change-debounces ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--two-arrangements)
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
                (should-not (memq timer timer-list))
                (should (= 2 (length (rsr/agent-keel-layout-test--rows))))))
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
                    ("C-b n" . rsr/agent-keel-next-arrangement)
                    ("C-b p" . rsr/agent-keel-previous-arrangement)
                    ("C-b c" . rsr/agent-keel-new-arrangement)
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
      ;; Alone in the frame, so the two panes share one subtree.
      (set-window-buffer (selected-window) a)
      (with-current-buffer a (rsr/agent-keel-split-right))
      (should (equal "/private/tmp/"
                     (file-name-as-directory
                      (alist-get 'cwd (car (last (rsr/agent-keel-test--starts)))))))
      (let ((new (window-buffer (selected-window))))
        (should-not (eq new a))
        (should (equal "g1" (buffer-local-value 'rsr/agent-keel--group new)))
        (should (memq (get-buffer-window new)
                      (rsr/agent-keel--subtree-windows (rsr/agent-keel--area-root))))
        (should (memq (get-buffer-window a)
                      (rsr/agent-keel--subtree-windows (rsr/agent-keel--area-root))))))))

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
              (cl-letf (((symbol-function 'completing-read)
                         (lambda (&rest _) (format "project %s/a" (abbreviate-file-name root)))))
                (rsr/agent-keel-sessionizer))
              (should (equal (file-name-as-directory (concat root "/a"))
                             (file-name-as-directory
                              (alist-get 'cwd (car (last (rsr/agent-keel-test--starts)))))))))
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
                             (sort (list "group g1"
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

(ert-deftest rsr/agent-keel-choose-switches-group ()
  (rsr/agent-keel-layout-test--with
    (let* ((a (rsr/agent-keel-layout-test--pane "ta" "g1"))
           (b (rsr/agent-keel-layout-test--pane "tb" "g1"))
           (c (rsr/agent-keel-layout-test--pane "tc" "g2")))
      (rsr/agent-keel-layout-test--a-over-b a b)
      (rsr/agent-keel-show c)
      (should (equal "g2" (rsr/agent-keel-current-group)))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p cands &rest _)
                   (should (member "group g1" cands))
                   (should (member "group g2" cands))
                   "group g1")))
        (rsr/agent-keel-choose))
      (should (equal "g1" (rsr/agent-keel-current-group)))
      (should (rsr/agent-keel-layout-test--a-above-b-p a b)))))

;;; The reboot

(defun rsr/agent-keel-layout-test--rebooted (terminals)
  "Leave the state of a reboot: an empty owner, and the database's memory.
The owner is a new instance listing nothing.  `keel_terminals' holds
TERMINALS, each (OWNER-ID ID CWD), all in group g1; g1's one arrangement
is 99999-1 above 99999-2 and g1 is the current group."
  (let* ((a (rsr/agent-keel-layout-test--pane "99999-1" "g1"))
         (b (rsr/agent-keel-layout-test--pane "99999-2" "g1"))
         (state (progn (rsr/agent-keel-layout-test--a-over-b a b)
                       (rsr/agent-keel--area-state
                        (rsr/agent-keel--area-root (get-buffer-window a)))))
         (db (rsr/agent-keel--db-ensure)))
    (let ((rsr/agent-keel--detach-only t)
          (kill-buffer-query-functions nil))
      (kill-buffer a)
      (kill-buffer b))
    (rsr/agent-keel-test--cancel-timers)
    (delete-other-windows)
    (set-window-buffer (selected-window) (get-buffer-create "*scratch*"))
    (setq rsr/agent-keel-test--terminals nil
          rsr/agent-keel-test--instance "fake-2"
          rsr/agent-keel-test--requests nil
          rsr/agent-keel-test--inputs nil)
    (clrhash rsr/agent-keel--arrangements)
    (clrhash rsr/agent-keel--arrangement-index)
    (setq rsr/agent-keel--last-group nil)
    (sqlite-execute db "DELETE FROM keel_terminals")
    (pcase-dolist (`(,owner-id ,id ,cwd) terminals)
      (sqlite-execute db "INSERT INTO keel_terminals (owner_id, id, group_name, cwd, updated_at)
                          VALUES (?, ?, 'g1', ?, 1)"
                      (list owner-id id cwd)))
    (let ((print-length nil) (print-level nil))
      (sqlite-execute db "INSERT INTO keel_layouts (group_name, arrangement, current, state, updated_at)
                          VALUES ('g1', 0, 1, ?, 1)"
                      (list (prin1-to-string state))))
    (rsr/agent-sessions--meta-set db "keel_current_group" "g1")))

(defun rsr/agent-keel-layout-test--closed-row (emacs-sid agent-sid worktree reason closed)
  "Insert a `sessions' row of EMACS-SID running AGENT-SID, closed with REASON at CLOSED."
  (sqlite-execute (rsr/agent-sessions--db)
                  "INSERT INTO sessions (emacs_sid, agent_sid, agent_type, worktree,
                     label, title, opened_at, closed_at, close_reason)
                   VALUES (?, ?, 'claude', ?, 'wt', 'work', ?, ?, ?)"
                  (list emacs-sid agent-sid worktree (- closed 10) closed reason)))

(defun rsr/agent-keel-layout-test--run-restore-timers ()
  "Run the restore's pending steps, oldest first, until none is left."
  (let (timer)
    (while (setq timer (seq-find (lambda (tm) (eq (timer--function tm)
                                                  'rsr/agent-keel--restore-step))
                                 timer-list))
      (cancel-timer timer)
      (apply (timer--function timer) (timer--args timer)))))

(defun rsr/agent-keel-layout-test--restore (expect-agent-input)
  "Run the restore with y-or-n-p yes; return the new panes, agent's first.
EXPECT-AGENT-INPUT is the command the agent's pane must receive."
  (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
            ((symbol-function 'rsr/agent-sessions--never-saved-p) #'ignore)
            ((symbol-function 'process-attributes) #'ignore))
    (rsr/agent-keel-restore-previous)
    (rsr/agent-keel-layout-test--run-restore-timers))
  (let* ((starts (rsr/agent-keel-test--starts))
         (agent (seq-find (lambda (r) (equal (alist-get 'history r) "99999-1")) starts))
         (shell (seq-find (lambda (r) (equal (alist-get 'history r) "99999-2")) starts)))
    (should (= 2 (length starts)))
    (should agent)
    (should shell)
    (should (equal (file-name-as-directory (alist-get 'cwd shell)) "/private/tmp/"))
    (should (rsr/agent-keel-test--wait
             (lambda () (= 2 (length (rsr/agent-keel-test--input-frames
                                      (alist-get 'id agent)))))))
    (should (equal (rsr/agent-keel-test--input-frames (alist-get 'id agent))
                   (list expect-agent-input "\r")))
    (should-not (rsr/agent-keel-test--input-frames (alist-get 'id shell)))
    (list agent shell)))

(defun rsr/agent-keel-layout-test--relaid-out (agent shell)
  "Check the saved layout and the area name the new terminals AGENT and SHELL."
  (let* ((new-a (alist-get 'id agent))
         (new-b (alist-get 'id shell))
         (text (caar (sqlite-select (rsr/agent-keel--db-ensure)
                                    "SELECT state FROM keel_layouts WHERE group_name = 'g1'"))))
    (should (string-search (format "\"keel:%s\"" new-a) text))
    (should (string-search (format "\"keel:%s\"" new-b) text))
    (should-not (string-search "\"keel:99999-1\"" text))
    (should-not (string-search "\"keel:99999-2\"" text))
    (should (rsr/agent-keel-layout-test--a-above-b-p
             (rsr/agent-keel--buffer-for-owner-id new-a)
             (rsr/agent-keel--buffer-for-owner-id new-b)))))

(ert-deftest rsr/agent-keel-restore-previous-seeds-and-relays-out ()
  (rsr/agent-keel-layout-test--with
    (let ((wt (rsr/agent-keel-test--repo dir)))
      (rsr/agent-keel-layout-test--rebooted
       '(("99999-1" "99999-1" nil) ("99999-2" "99999-2" "/private/tmp")))
      (rsr/agent-keel-layout-test--closed-row "99999-1" "sid-a" wt "crash" 1000)
      (pcase-let ((`(,agent ,shell)
                   (rsr/agent-keel-layout-test--restore "claude --resume sid-a")))
        (should (equal (file-name-as-directory (alist-get 'cwd agent)) wt))
        (rsr/agent-keel-layout-test--relaid-out agent shell)))))

(ert-deftest rsr/agent-keel-restore-after-a-reattached-agent ()
  (rsr/agent-keel-layout-test--with
    (let ((wt (rsr/agent-keel-test--repo dir))
          (later (format "%d-40" (emacs-pid))))
      (rsr/agent-keel-layout-test--rebooted
       `(("99999-1" ,later nil) ("99999-2" "99999-2" "/private/tmp")))
      (rsr/agent-keel-layout-test--closed-row "99999-1" "sid-a" wt "emacs-exit" 900)
      (rsr/agent-keel-layout-test--closed-row later "sid-b" wt "crash" 1000)
      (pcase-let ((`(,agent ,shell)
                   (rsr/agent-keel-layout-test--restore "claude --resume sid-b")))
        (should (equal (file-name-as-directory (alist-get 'cwd agent)) wt))
        (rsr/agent-keel-layout-test--relaid-out agent shell)))))

;; Reboot, start Emacs, open a terminal of the group, then R: the old
;; shells must still be offered, and the new pane must not be lost.
(ert-deftest rsr/agent-keel-new-pane-before-restore-keeps-the-old-shells ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--rebooted
     '(("99999-1" "99999-1" "/private/tmp") ("99999-2" "99999-2" "/private/tmp")))
    ;; Startup: nothing of the arrangement is live, so nothing is put.
    (rsr/agent-keel-restore-layout)
    (let ((new (rsr/agent-keel-layout-test--pane "new-1" "g1")))
      (rsr/agent-keel-show new)
      (should (eq (window-buffer (selected-window)) new))
      (should-not (seq-find (lambda (w) (string-prefix-p "*keel: gone"
                                                         (buffer-name (window-buffer w))))
                            (window-list nil 'nomini)))
      ;; The debounced save.
      (rsr/agent-keel-save-layout)
      (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
                ((symbol-function 'process-attributes) #'ignore))
        (rsr/agent-keel-restore-previous)
        (rsr/agent-keel-layout-test--run-restore-timers))
      (let ((seeded (mapcar (lambda (r) (alist-get 'history r))
                            (rsr/agent-keel-test--starts))))
        (should (member "99999-1" seeded))
        (should (member "99999-2" seeded)))
      ;; The new pane's arrangement is kept too, and nothing still names
      ;; the old terminals.
      (let ((text (mapconcat #'car (sqlite-select (rsr/agent-keel--db-ensure)
                                                  "SELECT state FROM keel_layouts
                                                    WHERE group_name = 'g1'")
                             "\n")))
        (should (string-search "\"keel:new-1\"" text))
        (should-not (string-search "\"keel:99999-1\"" text))
        (should-not (string-search "\"keel:99999-2\"" text)))
      (should-not (rsr/agent-keel--restore-pending)))))

;; Every arrangement comes back after a reboot, as tmux-resurrect brings
;; back every window (requirement E10): not only each group's current one.
(ert-deftest rsr/agent-keel-restore-brings-back-every-arrangement ()
  (rsr/agent-keel-layout-test--with
    (rsr/agent-keel-layout-test--rebooted
     '(("99999-1" "99999-1" "/private/tmp") ("99999-2" "99999-2" "/private/tmp")
       ("99999-3" "99999-3" "/private/tmp") ("99999-4" "99999-4" "/private/tmp")))
    ;; A second arrangement, not the current one: 99999-3 above 99999-4.
    (let* ((db (rsr/agent-keel--db-ensure))
           (first (caar (sqlite-select db "SELECT state FROM keel_layouts")))
           (second (replace-regexp-in-string
                    "99999-2" "99999-4"
                    (replace-regexp-in-string "99999-1" "99999-3" first))))
      (sqlite-execute db "INSERT INTO keel_layouts (group_name, arrangement, current, state, updated_at)
                          VALUES ('g1', 1, 0, ?, 1)"
                      (list second)))
    (rsr/agent-keel-restore-layout)
    (cl-letf (((symbol-function 'y-or-n-p) (lambda (&rest _) t))
              ((symbol-function 'process-attributes) #'ignore))
      (rsr/agent-keel-restore-previous)
      (rsr/agent-keel-layout-test--run-restore-timers))
    (should (equal (mapcar (lambda (r) (alist-get 'history r)) (rsr/agent-keel-test--starts))
                   '("99999-1" "99999-2" "99999-3" "99999-4")))
    (let ((text (mapconcat #'car (sqlite-select (rsr/agent-keel--db-ensure)
                                                "SELECT state FROM keel_layouts")
                           "\n")))
      (should-not (string-match-p "\"keel:99999-[1-4]\"" text)))))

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

(ert-deftest rsr/agent-sessions-restore-previous-delegates-on-keel ()
  ;; The fake owner for its throwaway database: the body this replaces
  ;; would read the session log, and must never reach the real one.
  (rsr/agent-keel-test--with-fake-owner
    (let ((calls 0))
      (cl-letf (((symbol-function 'rsr/agent-keel-restore-previous)
                 (lambda () (interactive) (cl-incf calls)))
                ((symbol-function 'y-or-n-p) #'ignore))
        (rsr/agent-sessions-restore-previous))
      (should (= 1 calls)))))

(provide 'agent-sessions-keel-layout-test)
;;; agent-sessions-keel-layout-test.el ends here
