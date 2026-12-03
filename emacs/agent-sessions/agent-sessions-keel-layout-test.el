;;; agent-sessions-keel-layout-test.el --- Tests for keel groups and the area  -*- lexical-binding: t; -*-

;; Batch Emacs has one frame; each test lays it out with a *scratch* window
;; on the left and the panes of a group on the right.  Panes come from the
;; fake owner of agent-sessions-keel-test.el.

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
                    ("C-b c" . rsr/agent-keel-new-arrangement)))
      (should (eq (cdr pair) (lookup-key rsr/agent-keel-pane-mode-map (kbd (car pair))))))
    (let ((a (rsr/agent-keel-layout-test--pane "ta" "g1")))
      (with-current-buffer a
        (should (eq 'rsr/agent-keel-split-right (key-binding (kbd "C-b %"))))
        (define-key rsr/agent-keel-prefix-map (kbd "z") #'ignore)
        (unwind-protect
            (should (eq 'ignore (key-binding (kbd "C-b z"))))
          (define-key rsr/agent-keel-prefix-map (kbd "z") nil))))))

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
           (rsr/agent-keel-project-roots (list root)))
      (unwind-protect
          (progn
            (make-directory (expand-file-name "a/.git" root) t)
            (make-directory (expand-file-name "b/c/.git" root) t)
            (let ((projects (rsr/agent-keel--projects)))
              (should (seq-find (lambda (p) (string-suffix-p "/a" p)) projects))
              (should (seq-find (lambda (p) (string-suffix-p "/b/c" p)) projects)))
            (cl-letf (((symbol-function 'completing-read)
                       (lambda (&rest _) (format "project %s/a" root))))
              (rsr/agent-keel-sessionizer))
            (should (equal (file-name-as-directory (concat root "/a"))
                           (file-name-as-directory
                            (alist-get 'cwd (car (last (rsr/agent-keel-test--starts)))))))
            (should (equal "a" (rsr/agent-keel-current-group)))
            (should (equal "a" (buffer-local-value 'rsr/agent-keel--group
                                                   (window-buffer (selected-window))))))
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

(provide 'agent-sessions-keel-layout-test)
;;; agent-sessions-keel-layout-test.el ends here
