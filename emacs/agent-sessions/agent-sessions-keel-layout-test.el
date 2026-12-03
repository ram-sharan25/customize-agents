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

(provide 'agent-sessions-keel-layout-test)
;;; agent-sessions-keel-layout-test.el ends here
