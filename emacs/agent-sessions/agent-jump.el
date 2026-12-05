;;; agent-jump.el --- The C-c s keys over workspaces and attachments  -*- lexical-binding: t; -*-

;; The keys: `rsr/agent-jump-map' (C-c s) and `rsr/agent-jump-all-map' (C-c S).
;; Lowercase finds a kind of thing, uppercase attaches one of that kind, `l'
;; attaches the thing at point, `s' switches workspace.  Every command is a thin
;; caller of the attachments core (`agent-attachments.el') and the workspace
;; model (`agent-workspace.el'); nothing here stores, recognises or opens
;; anything itself, and nothing runs a process but what opening a thing does.
;; The keys are the user's to bind: this file binds none globally.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'agent-sessions)

(declare-function rsr/agent-attachments-history "agent-attachments" (name))

;;;; Where a key looks

(defun rsr/agent-jump--owner (&optional all)
  "The owner a key works on: the level at point, or with ALL the current workspace.
With no workspace alive the keys say so and offer to create one."
  (if all
      (progn (rsr/agent-workspace--require-current)
             (or (rsr/agent-attachments--current-owner) (user-error "No workspace")))
    (or (rsr/agent-attachments--level)
        (progn (rsr/agent-workspace--require-current)
               (or (rsr/agent-attachments--current-owner) (user-error "No workspace"))))))

(defun rsr/agent-jump--find (kind owner)
  "Open the one thing of KIND at OWNER and below it, else list them narrowed to KIND.
With none, the list offers to attach one."
  (let ((rows (rsr/agent-attachments--collect (rsr/agent-attachments--below owner)
                                              (list kind) 'attachment)))
    (if (and rows (null (cdr rows)))
        (rsr/agent-attachments--open (car rows))
      (rsr/agent-attachments-list owner kind))))

(defun rsr/agent-jump--reach (owner key)
  "How to find what was attached to OWNER with the find KEY, from where point is.
A find looks at the level at point and below, so an owner above it needs
\\[universal-argument]; one in another workspace is out of reach of either."
  (let ((level (rsr/agent-attachments--level)))
    (cond ((or (null level) (member owner (rsr/agent-attachments--below level)))
           (format "C-c s %s opens it" key))
          ((eql (rsr/agent-attachments--owner-workspace owner) rsr/agent-workspace-current)
           (format "C-u C-c s %s opens it" key))
          (t "it is in another workspace"))))

(defun rsr/agent-jump--attach-thing (owner kind thing)
  "Attach THING, as (:kind :target :label), to OWNER, and say what was done.
KIND is the kind of key pressed: it names the find key in the message."
  (let* ((attached-kind (plist-get thing :kind))
         (result (plist-get (rsr/agent-attachments--attach
                             owner attached-kind (plist-get thing :target) (plist-get thing :label))
                            :result))
         (key (plist-get (rsr/agent-attachments--kind (if (eq kind 'both) attached-kind kind)) :key))
         (where (rsr/agent-attachments--owner-description owner)))
    (if (memq result '(added retyped))
        (message "Attached %s to %s; %s" attached-kind where (rsr/agent-jump--reach owner key))
      (message "Already attached to %s" where))
    result))

;;;; The keys

(defvar-keymap rsr/agent-jump-map
  :doc "The workspace jump: lowercase finds a kind at the level at point (with \\[universal-argument],
at the workspace), uppercase attaches one here, `l' attaches this, `s' switches workspace."
  :prefix 'rsr/agent-jump-map)

(defvar-keymap rsr/agent-jump-all-map
  :doc "The workspace jump at the current workspace: every level, as `C-u' on `C-c s'."
  :prefix 'rsr/agent-jump-all-map)

;; `defvar-keymap' keeps the map of an older load, and `keymap-set' never clears
;; a key the new code no longer sets: start both maps empty at every load.
(setcdr (indirect-function rsr/agent-jump-map) nil)
(setcdr (indirect-function rsr/agent-jump-all-map) nil)

(dolist (kind rsr/agent-attachments-kinds)
  (let* ((name (plist-get kind :kind))
         (label (plist-get kind :label))
         (key (plist-get kind :key))
         (find (intern (format "rsr/agent-jump-find-%s" name)))
         (find-all (intern (format "rsr/agent-jump-find-all-%s" name)))
         (attach (intern (format "rsr/agent-jump-attach-%s" name))))
    (defalias find
      (lambda (&optional all)
        (interactive "P")
        (rsr/agent-jump--find name (rsr/agent-jump--owner all)))
      (format "Find a %s at the level at point and below: one opens, several are listed.
With a prefix argument, look at the whole current workspace, as `C-c S %s'.
With none, the list offers to attach one." label key))
    (defalias find-all
      (lambda ()
        (interactive)
        (rsr/agent-jump--find name (rsr/agent-jump--owner t)))
      (format "Find a %s anywhere in the current workspace: one opens, several are listed." label))
    (keymap-set rsr/agent-jump-map key find)
    (keymap-set rsr/agent-jump-all-map key find-all)
    ;; Uppercase attaches; `T' is a new shell, so terminals are attached with `A'.
    (unless (eq name 'terminal)
      (let ((pick (if (eq name 'agent) 'both name)))
        (defalias attach
          (lambda (&optional ask)
            (interactive "P")
            (let* ((level (rsr/agent-jump--owner))
                   (owner (if ask (rsr/agent-attachments--read-owner level) level)))
              (when-let ((thing (rsr/agent-attachments--pick pick owner)))
                (rsr/agent-jump--attach-thing owner pick thing))))
          (format "Attach a %s%s to the level at point, picked by its own picker.
With a prefix argument, ask which workspace, folder or agent first." label
                  (if (eq name 'agent) " or a shell" "")))
        (keymap-set rsr/agent-jump-map (upcase key) attach)))))

(defun rsr/agent-jump-list (&optional all)
  "List everything attached at the level at point and below, grouped by kind.
With a prefix argument, start at the current workspace."
  (interactive "P")
  (rsr/agent-attachments-list (rsr/agent-jump--owner all)))

(defun rsr/agent-jump-inbox (&optional all)
  "List the inbox at the level at point and below.
With a prefix argument, start at the current workspace."
  (interactive "P")
  (rsr/agent-attachments-list (rsr/agent-jump--owner all) nil 'inbox))

(defun rsr/agent-jump-list-all ()
  "List everything attached in the current workspace, grouped by owner and kind."
  (interactive)
  (rsr/agent-attachments-list (rsr/agent-jump--owner t)))

(defalias 'rsr/agent-jump-edit #'rsr/agent-jump-list
  "Edit what is attached: the list, where k, l, K and m remove, relabel, re-kind and move.")

(defun rsr/agent-jump-attach (&optional _arg)
  "Attach the thing at point to a workspace, folder or agent you pick.
The level at point is preselected; the thing is what the cursor is on: an agent
or shell, a heading, a file, a URL."
  (interactive "P")
  (let* ((level (rsr/agent-jump--owner))
         (thing (or (rsr/agent-attachments--thing-at-point)
                    (user-error "Nothing to attach here")))
         (owner (rsr/agent-attachments--read-owner level)))
    (rsr/agent-jump--attach-thing owner (plist-get thing :kind) thing)))

(defun rsr/agent-jump-switch ()
  "Switch workspace: an existing name switches, a new one creates."
  (interactive)
  (call-interactively #'rsr/agent-workspace-switch))

(defun rsr/agent-jump-move ()
  "Move the agent or shell at point, with what is attached to it, to another
workspace or folder."
  (interactive)
  (let ((owner (rsr/agent-jump--owner)))
    (unless (eq (car owner) 'session)
      (user-error "Point is not on an agent or a shell"))
    (rsr/agent-sessions--load-folders)
    (let ((member (or (rsr/agent-workspace--member (cdr owner))
                      (user-error "Not in a workspace"))))
      (pcase (rsr/agent-sessions--read-move-destination (plist-get member :workspace-id))
        (`(,workspace ,folder) (rsr/agent-workspace-move (cdr owner) workspace folder))))))

(defun rsr/agent-jump-history ()
  "The history of the current workspace's name: what ended workspaces of it held."
  (interactive)
  (require 'agent-attachments)
  (rsr/agent-attachments-history
   (plist-get (rsr/agent-workspace--get (rsr/agent-workspace--require-current)) :name)))

(defun rsr/agent-jump-working-view ()
  "Open the working view of the dashboard."
  (interactive)
  (rsr/agent-sessions-working-view))

(defun rsr/agent-jump-dashboard ()
  "Open the full dashboard."
  (interactive)
  (rsr/agent-sessions-list))

(defun rsr/agent-jump-new-terminal ()
  "Open a shell beside this window, in the workspace and folder at point.
Start it at this checkout's root, or this directory outside a checkout."
  (interactive)
  (let* ((rsr/agent-workspace--landing-override (rsr/agent-workspace--landing-interactive))
         (dir (or (nth 2 (and (not (file-remote-p default-directory))
                              (rsr/agent-sessions--checkout default-directory)))
                  default-directory))
         (buf (let ((rsr/agent-sessions--open-options '(:silent t)))
                (rsr/agent-sessions--create-terminal dir))))
    (when (buffer-live-p buf)
      (let ((display-buffer-overriding-action
             '((display-buffer-in-direction) (direction . right))))
        (rsr/agent-sessions--show-terminal buf)))
    buf))

(keymap-set rsr/agent-jump-map "SPC" #'rsr/agent-jump-list)
(keymap-set rsr/agent-jump-map "b" #'rsr/agent-jump-inbox)
(keymap-set rsr/agent-jump-map "e" #'rsr/agent-jump-edit)
(keymap-set rsr/agent-jump-map "l" #'rsr/agent-jump-attach)
(keymap-set rsr/agent-jump-map "s" #'rsr/agent-jump-switch)
(keymap-set rsr/agent-jump-map "m" #'rsr/agent-jump-move)
(keymap-set rsr/agent-jump-map "h" #'rsr/agent-jump-history)
(keymap-set rsr/agent-jump-map "d" #'rsr/agent-jump-working-view)
(keymap-set rsr/agent-jump-map "D" #'rsr/agent-jump-dashboard)
(keymap-set rsr/agent-jump-map "T" #'rsr/agent-jump-new-terminal)
(keymap-set rsr/agent-jump-all-map "SPC" #'rsr/agent-jump-list-all)

(provide 'agent-jump)
;;; agent-jump.el ends here
