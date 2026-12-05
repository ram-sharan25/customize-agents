;;; agent-jump.el --- Jump to what belongs to where you are  -*- lexical-binding: t; -*-

;; The workspace jump: from wherever the cursor is (a session's terminal, a
;; dashboard line, or any file) work out the place it belongs to, at three
;; levels: the session, its folder, and its workspace (the main checkout of
;; its repository).  The jump's commands list what is attached at a level and
;; go to it.  Everything is read from `.git' files, the dashboard's memory and
;; SQLite; no key runs a process.  The keys are the user's to bind: this file
;; binds none.

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'org)
(require 'ol)
(require 'agent-sessions)
(require 'agent-workflow)

(defcustom rsr/agent-jump-brain-directory
  (file-name-as-directory (rsr/agent-sessions--config-default "NOTES_DIR"))
  "The notes folder: files under it are of kind note, its `Areas/<Area>/'
project files of kind agenda.
Defaults to NOTES_DIR in `rsr/agent-sessions-config-file'."
  :type 'directory
  :group 'rsr/agent-sessions)

;;;; Directories and registrations

(defun rsr/agent-jump--dir (path)
  "PATH as a canonical directory name, or nil for nil."
  (and path (file-name-as-directory (file-truename (expand-file-name path)))))

(defun rsr/agent-jump--checkout (dir)
  "(ROOT . MAIN) of the git checkout DIR is in, or nil.
ROOT is the checkout's own top directory and MAIN its main checkout's, read
from `.git' by `rsr/agent-sessions--checkout'.  A remote DIR is never tested."
  (unless (file-remote-p dir)
    (when-let ((checkout (rsr/agent-sessions--checkout dir)))
      (cons (rsr/agent-jump--dir (nth 2 checkout))
            (rsr/agent-jump--dir (nth 3 checkout))))))

(defvar rsr/agent-jump--registered nil
  "The registrations read for the jump in progress, or nil between jumps.")

(defvar rsr/agent-jump--entries nil
  "The live entries read for the jump in progress, or nil between jumps.")

(defun rsr/agent-jump--registration-row-p (owner-kind row)
  "Non-nil when attachment ROW of OWNER-KIND is a session's registered folder:
a plan or code folder, which the jump lists as a registration."
  (and (equal owner-kind "session")
       (memq (plist-get row :kind) '(plan codebase worktree file))
       (string-prefix-p "file:" (plist-get row :target))
       (string-suffix-p "/" (plist-get row :target))))

(defun rsr/agent-jump--read-registrations ()
  "Every session's registered folder, newest first, from SQLite.
A registered folder is a session's plan or code folder attachment."
  (mapcar (pcase-lambda (`(,owner ,kind ,target ,time))
            (list :owner owner :kind (if (equal kind "plan") "plans" "code")
                  :path (rsr/agent-jump--dir (substring target 5))
                  :time (rsr/agent-sessions--attachment-time time)))
          (sqlite-select (rsr/agent-sessions--db)
                         "SELECT owner_key, kind, target, attached_at FROM attachments
                           WHERE owner_kind = 'session' AND category = 'attachment'
                             AND kind IN ('plan', 'codebase', 'worktree', 'file')
                             AND target LIKE 'file:%/'
                           ORDER BY CAST(attached_at AS INTEGER) DESC, id DESC")))

(defun rsr/agent-jump--registrations ()
  "The registrations of this jump, read now when none were."
  (or rsr/agent-jump--registered (rsr/agent-jump--read-registrations)))

(defun rsr/agent-jump--owners (registrations)
  "The owners of REGISTRATIONS, each once, in order."
  (seq-uniq (mapcar (lambda (r) (plist-get r :owner)) registrations)))

(defun rsr/agent-jump--main (r)
  "The main checkout registration R is in, read on first use and kept in R."
  (if (plist-member r :main) (plist-get r :main)
    (let ((main (cdr (rsr/agent-jump--checkout (plist-get r :path)))))
      (nconc r (list :main main))
      main)))

(defun rsr/agent-jump--code-registrations (pred)
  "The code registrations PRED holds for, newest first."
  (seq-filter (lambda (r) (and (equal (plist-get r :kind) "code") (funcall pred r)))
              (rsr/agent-jump--registrations)))

(defun rsr/agent-jump--containing-registration (dir)
  "(PATH . OWNERS) for the deepest registered folder holding DIR, or nil.
OWNERS are the sessions that registered PATH, of any kind, newest first."
  (let* ((dir (rsr/agent-jump--dir dir))
         (inside (seq-filter (lambda (r) (string-prefix-p (plist-get r :path) dir))
                             (rsr/agent-jump--registrations)))
         (path (car (seq-sort-by #'length #'>
                                 (mapcar (lambda (r) (plist-get r :path)) inside)))))
    (and path
         (cons path (rsr/agent-jump--owners
                     (seq-filter (lambda (r) (equal (plist-get r :path) path))
                                 inside))))))

(defun rsr/agent-jump--session-keys (session)
  "The keys a live SESSION's rows may be filed under."
  (mapcar #'cadr (rsr/agent-sessions--session-note-keys session)))

(defun rsr/agent-jump--folder-of (key)
  "The dashboard folder durable session KEY is assigned to, or nil."
  (rsr/agent-sessions--load-folders)
  (gethash key rsr/agent-sessions--folder-assignments))

(defun rsr/agent-jump--workspaces-of (keys)
  "The main checkouts of the code folders the sessions KEYS registered."
  (seq-uniq (delq nil (mapcar #'rsr/agent-jump--main
                    (rsr/agent-jump--code-registrations
                     (lambda (r) (member (plist-get r :owner) keys)))))))

;;;; The place

(defun rsr/agent-jump--session-workspace (session)
  "The main checkout SESSION's worktree, else its directory, is in, or nil."
  (let ((buf (plist-get session :buffer)))
    (or (when-let ((wt (plist-get session :worktree-path)))
          (cdr (rsr/agent-jump--checkout wt)))
        (and (buffer-live-p buf)
             (cdr (rsr/agent-jump--checkout
                   (buffer-local-value 'default-directory buf)))))))

(defun rsr/agent-jump--session-place (session)
  "The place of live SESSION.
Its workspace is its own checkout's, else that of the sessions that
registered the folder its directory is in; the session level stays SESSION."
  (let ((keys (rsr/agent-jump--session-keys session))
        (buf (plist-get session :buffer)))
    (list :self keys
          :sessions keys
          :folders (delq nil (list (rsr/agent-sessions--folder-for-session session)))
          :workspaces
          (if-let ((main (rsr/agent-jump--session-workspace session)))
              (list main)
            (and (buffer-live-p buf)
                 (rsr/agent-jump--workspaces-of
                  (cdr (rsr/agent-jump--containing-registration
                        (buffer-local-value 'default-directory buf)))))))))

(defun rsr/agent-jump--section-workspaces ()
  "The workspace of the repository section at point, as a list, or nil."
  (when-let* ((repo (rsr/agent-sessions--enclosing-section 'rsr/agent-session-repo))
              (main (cdr (rsr/agent-jump--checkout
                          (plist-get (oref repo value) :root)))))
    (list main)))

(defun rsr/agent-jump--dashboard-place ()
  "The place of the dashboard line at point, or nil outside every repository."
  (let ((row (rsr/agent-sessions--enclosing-section 'rsr/agent-session-row))
        (folder (rsr/agent-sessions--enclosing-section 'rsr/agent-session-folder)))
    (cond
     (row
      (let ((id (oref row value)))
        (if-let ((session (rsr/agent-sessions--session-for-id id)))
            (rsr/agent-jump--session-place session)
          ;; A not-running row: a stand-in session, as `rsr/agent-keel-lost-entries' makes.
          (when-let ((lost (rsr/agent-keel-lost-p id)))
            (rsr/agent-jump--session-place
             (list :agent-session-id (plist-get lost :agent-sid)
                   :repo-root (plist-get lost :repo) :worktree-path (plist-get lost :cwd)))))))
     ((and folder (oref folder value))
      (list :folders (list (oref folder value))
            :workspaces (rsr/agent-jump--section-workspaces)))
     ((rsr/agent-sessions--enclosing-section 'rsr/agent-session-repo)
      (list :workspaces (rsr/agent-jump--section-workspaces))))))

(defun rsr/agent-jump--directory-place (dir)
  "The place of a buffer in DIR: the sessions that registered it."
  (unless (file-remote-p dir)
    (let* ((checkout (rsr/agent-jump--checkout dir))
           (owners (if checkout
                       (rsr/agent-jump--owners
                        (rsr/agent-jump--code-registrations
                         (lambda (r) (equal (plist-get r :path) (car checkout)))))
                     (cdr (rsr/agent-jump--containing-registration dir)))))
      (when (or checkout owners)
        (list :directory t
              :sessions owners
              :folders (seq-uniq (delq nil (mapcar #'rsr/agent-jump--folder-of owners)))
              :workspaces (if checkout (list (cdr checkout))
                            (rsr/agent-jump--workspaces-of owners)))))))

(defun rsr/agent-jump--place ()
  "The place the cursor is in, as a plist, or nil when it is nowhere.
:self is the session the cursor is in, :sessions, :folders and :workspaces
the session keys, folder ids and main checkouts of the place's three levels,
:directory t when it came from a buffer's directory."
  (if-let ((session (and rsr/agent-session-id
                         (rsr/agent-sessions--session-for-id rsr/agent-session-id))))
      (rsr/agent-jump--session-place session)
    (if (derived-mode-p 'rsr/agent-sessions-mode)
        (rsr/agent-jump--dashboard-place)
      (rsr/agent-jump--directory-place default-directory))))

;;;; Links and kinds

(defconst rsr/agent-jump-kinds '("plan" "code" "agent" "terminal" "agenda" "note" "other")
  "The kinds a jump lists, in the order the keys name them.")

(defun rsr/agent-jump--dashboard-kinds ()
  "The link kinds the dashboard owns, which the jump leaves alone."
  (mapcar #'car rsr/agent-sessions--link-kind-labels))

(defun rsr/agent-jump--split-stored (string)
  "(LINK . DESCRIPTION) of STRING, an Org link with or without brackets."
  (if (string-match (concat "\\`" org-link-bracket-re "\\'") string)
      (cons (match-string 1 string) (match-string 2 string))
    (list string)))

(defun rsr/agent-jump--file-link (link)
  "(PATH . SEARCH) of a `file:' LINK, PATH expanded; nil for other links."
  (when (string-match "\\`file:\\(.*?\\)\\(?:::\\(.*\\)\\)?\\'" link)
    (cons (expand-file-name (match-string 1 link)) (match-string 2 link))))

(defun rsr/agent-jump--normalise (link)
  "LINK as it is stored: a `file:' link expanded, a directory ending in a
slash, and its search kept only when it names an Org heading."
  (pcase (rsr/agent-jump--file-link link)
    (`(,path . ,search)
     (concat "file:"
             (if (or (string-suffix-p "/" path)
                     (and (not (file-remote-p path)) (file-directory-p path)))
                 (file-name-as-directory path)
               path)
             (and search (string-match-p "\\`[*#]" search) (concat "::" search))))
    (_ link)))

(defun rsr/agent-jump--identity (link)
  "The string two links are the same thing by.
A remote file is its path as written, read over no network; an agent its sid."
  (pcase (rsr/agent-jump--file-link (rsr/agent-jump--normalise link))
    (`(,path . ,search)
     (concat (cond ((file-remote-p path) path)
                   ((string-suffix-p "/" path) (rsr/agent-jump--dir path))
                   (t (file-truename path)))
             (and search (concat "::" search))))
    (_ (if (string-prefix-p "agent-session:" link)
           (cadr (rsr/agent-sessions--parse-session-link link))
         link))))

(defun rsr/agent-jump--heading-p (link)
  "Non-nil when LINK names an Org heading."
  (or (string-prefix-p "id:" link)
      (string-match-p "\\`[*#]" (or (cdr (rsr/agent-jump--file-link link)) ""))))

(defun rsr/agent-jump--path-of (link buffer)
  "The file LINK names; for an `id:' link, the file of BUFFER."
  (if (equal (car (split-string link ":")) "id")
      (buffer-file-name buffer)
    (car (rsr/agent-jump--file-link link))))

(defun rsr/agent-jump--kind-of (link &optional buffer)
  "The kind of LINK, by the seven rules in order.
BUFFER, the current buffer by default, holds the heading an `id:' or heading
link names, at point: its file and its TODO keyword are read there."
  (let* ((buffer (or buffer (current-buffer)))
         (type (car (split-string link ":")))
         (path (rsr/agent-jump--path-of link buffer))
         (areas (expand-file-name "Areas/" rsr/agent-jump-brain-directory))
         (area-file (and path (string-prefix-p areas path)
                         (substring path (length areas)))))
    (cl-flet ((under (dir) (and path (string-prefix-p
                                      (file-name-as-directory (expand-file-name dir))
                                      path))))
      (cond
       ((equal type "agent-session") "agent")
       ((under rsr/agent-workflow-plans-directory) "plan")
       ((or (and (rsr/agent-jump--heading-p link)
                 (with-current-buffer buffer
                   (and (derived-mode-p 'org-mode)
                        (not (org-before-first-heading-p))
                        (save-excursion (org-back-to-heading t)
                                        (org-get-todo-state)))))
            ;; A project file of an Area, but not the Area's hub <Area>/<Area>.org.
            (and area-file
                 (string-match-p "\\`[^/]+/." area-file)
                 (not (string-match-p "\\`\\([^/]+\\)/\\1\\.[^/]*\\'" area-file))))
        "agenda")
       ((or (rsr/agent-jump--heading-p link) (under rsr/agent-jump-brain-directory))
        "note")
       ((member type '("orgit" "orgit-rev" "orgit-log" "orgit-topic")) "code")
       ((and (equal type "file") (rsr/agent-jump--checkout (file-name-directory path)))
        "code")
       (t "other")))))

;;;; Rows

(defun rsr/agent-jump--store-owner (owner-kind key &optional create)
  "The attachments owner of the jump's OWNER-KIND and KEY, or nil.
A workspace KEY is a main checkout: the live workspace with that home, made
with CREATE when there is none.  A session KEY needs a member row, made with
CREATE for a live session."
  (pcase owner-kind
    ("workspace"
     (when-let ((id (if create
                        (rsr/agent-workspace--for-home key)
                      (plist-get (rsr/agent-workspace--by-home key) :id))))
       (rsr/agent-attachments--owner 'workspace id)))
    ("folder" (rsr/agent-attachments--owner 'folder key))
    ("session"
     (when create
       (when-let ((entry (seq-find (lambda (e)
                                     (member key (rsr/agent-sessions--member-keys
                                                  (plist-get e :session))))
                                   (rsr/agent-sessions--live-entries))))
         (rsr/agent-workspace--ensure-member (plist-get entry :session))))
     (rsr/agent-attachments--owner 'session key))))

(defun rsr/agent-jump--row-kind (row)
  "The jump's kind name of attachment ROW: a codebase, worktree or file is code."
  (pcase (plist-get row :kind)
    ((or 'codebase 'worktree 'file) "code")
    ('issue "linear")
    (kind (symbol-name kind))))

(defun rsr/agent-jump--owner-row (owner-kind key link)
  "The attachment of OWNER-KIND KEY at LINK, or nil."
  (when-let ((owner (rsr/agent-jump--store-owner owner-kind key)))
    (let ((target (rsr/agent-sessions--canonical-target link)))
      (seq-find (lambda (row) (equal (plist-get row :target) target))
                (rsr/agent-attachments--rows (list owner) nil 'attachment)))))

(defun rsr/agent-jump--rows (owner-kind keys)
  "The candidates attached to OWNER-KIND under each of KEYS."
  (let ((kinds (rsr/agent-jump--dashboard-kinds)))
    (mapcan
     (lambda (key)
       (when-let ((owner (rsr/agent-jump--store-owner owner-kind key)))
         (delq nil
               (mapcar (lambda (row)
                         (let ((kind (rsr/agent-jump--row-kind row)))
                           (unless (or (member kind kinds)
                                       (rsr/agent-jump--registration-row-p owner-kind row))
                             (list :kind kind :link (plist-get row :target)
                                   :label (plist-get row :label)
                                   :owner (cons owner-kind key) :source 'attachment
                                   :time (rsr/agent-sessions--attachment-time
                                          (or (plist-get row :visited-at)
                                              (plist-get row :attached-at)))))))
                       (rsr/agent-attachments--rows (list owner) nil 'attachment)))))
     keys)))

(defun rsr/agent-jump--attach (owner-kind key kind link label)
  "Attach LINK as KIND with LABEL to OWNER-KIND KEY; nil when it already was."
  (let ((owner (rsr/agent-jump--store-owner owner-kind key t))
        (kind-target (rsr/agent-sessions--changeover-kind kind link)))
    (eq 'added (plist-get (rsr/agent-attachments--attach
                           owner (intern (car kind-target)) (cdr kind-target) label)
                          :result))))

(defun rsr/agent-jump--remove (owner-kind key link)
  "Detach LINK from OWNER-KIND KEY."
  (when-let ((row (rsr/agent-jump--owner-row owner-kind key link)))
    (rsr/agent-attachments--detach (plist-get row :id))))

(defun rsr/agent-jump--update (owner-kind key link column value)
  "Set COLUMN (`link_kind', `label' or `visited_at') of LINK's row to VALUE."
  (when-let ((row (rsr/agent-jump--owner-row owner-kind key link)))
    (let ((id (plist-get row :id)))
      (pcase column
        ('link_kind
         (rsr/agent-attachments--set
          id 'kind (intern (car (rsr/agent-sessions--changeover-kind value link)))))
        ('label (rsr/agent-attachments--set id 'label value))
        ('visited_at (rsr/agent-attachments--set id 'visited_at value))
        (_ (error "Not a column the jump edits: %s" column))))))

;;;; Levels

(defun rsr/agent-jump--registration-candidates (keys &optional place)
  "The folders the sessions KEYS registered, as candidates.
From a directory PLACE, only the code folders in one of its workspaces."
  (mapcan (lambda (r)
            (when (and (member (plist-get r :owner) keys)
                       (not (and (plist-get place :directory) (equal (plist-get r :kind) "code")
                                 (not (member (rsr/agent-jump--main r)
                                              (plist-get place :workspaces))))))
              (let ((path (plist-get r :path)))
                (list (list :kind (if (equal (plist-get r :kind) "plans") "plan" "code")
                            :link (concat "file:" path)
                            :label (file-name-nondirectory (directory-file-name path))
                            :source 'registration :time (plist-get r :time)
                            :owner (cons "session" (plist-get r :owner)))))))
          (rsr/agent-jump--registrations)))

(defun rsr/agent-jump--live-entries ()
  "The dashboard's live entries, without keel's lost terminals; once per jump."
  (or rsr/agent-jump--entries
      (seq-remove (lambda (e) (plist-get e :lost)) (rsr/agent-sessions--live-entries))))

(defun rsr/agent-jump--status-word (status)
  "The word the jump shows for a session's STATUS."
  (cond ((eq status 'running) "running")
        ((rsr/agent-sessions--attention-p status) "waiting")
        ((memq status '(stopped idle)) "stopped")
        (t "not running")))

(defun rsr/agent-jump--entry-candidate (entry)
  "The live ENTRY as a candidate, timed by when it was last viewed.
An agent has a session id; a terminal without one is a shell, of kind terminal."
  (let* ((session (plist-get entry :session))
         (buf (plist-get session :buffer))
         (sid (plist-get session :agent-session-id))
         (viewed (buffer-local-value 'rsr/agent-session--viewed-at buf)))
    (list :kind (if sid "agent" "terminal") :buffer buf
          :label (or (plist-get entry :title) (buffer-name buf))
          :link (and sid (format "agent-session:%s::%s::%s"
                                 (plist-get session :agent-type) sid
                                 (file-name-as-directory
                                  (or (plist-get session :worktree-path)
                                      (buffer-local-value 'default-directory buf)))))
          :source 'live
          :status (and sid (rsr/agent-jump--status-word (plist-get session :status)))
          :time (and viewed (float-time viewed)))))

(defun rsr/agent-jump--folder-sessions (id)
  "The sessions assigned to folder ID, open or closed."
  (rsr/agent-sessions--load-folders)
  (let (sids)
    (maphash (lambda (sid folder) (when (equal folder id) (push sid sids)))
             rsr/agent-sessions--folder-assignments)
    sids))

(defun rsr/agent-jump--workspace-sessions (key)
  "The sessions logged in workspace KEY, or that registered code in it, each once."
  (let* ((db (rsr/agent-sessions--db))
         (repos (seq-filter (lambda (repo) (equal (rsr/agent-jump--dir repo) key))
                            (mapcar #'car (sqlite-select
                                           db "SELECT DISTINCT repo FROM sessions
                                                WHERE repo IS NOT NULL")))))
    (seq-uniq
     (append
      (and repos
           (mapcar #'car (sqlite-select
                          db (format "SELECT DISTINCT agent_sid FROM sessions
                                       WHERE agent_sid IS NOT NULL AND repo IN (%s)"
                                     (mapconcat (lambda (_) "?") repos ", "))
                          repos)))
      (rsr/agent-jump--owners
       (rsr/agent-jump--code-registrations
        (lambda (r) (equal (rsr/agent-jump--main r) key))))))))

(defun rsr/agent-jump--kind-matches-p (kind candidate)
  "Non-nil when CANDIDATE is of KIND; every kind for nil, unknown ones for \"other\"."
  (let ((own (plist-get candidate :kind)))
    (or (null kind)
        (equal kind (if (member own (remove "other" rsr/agent-jump-kinds)) own "other")))))

(defun rsr/agent-jump--mark (candidate)
  "CANDIDATE with :missing when its local file is gone, and an attached
agent with the status of its live session."
  (let* ((link (or (plist-get candidate :link) ""))
         (path (car (rsr/agent-jump--file-link link))))
    (cond ((and path (not (file-remote-p path)) (not (file-exists-p path)))
           (plist-put candidate :missing t))
          ((and (eq (plist-get candidate :source) 'attachment)
                (string-prefix-p "agent-session:" link))
           (plist-put candidate :status
                      (rsr/agent-jump--status-word
                       (plist-get (rsr/agent-sessions--session-for-agent-id
                                   (cadr (rsr/agent-sessions--parse-session-link link)))
                                  :status))))
          (t candidate))))

(defun rsr/agent-jump--order (candidates)
  "CANDIDATES by source (attachments, registrations, live, main), newest first."
  (let ((rank '(attachment 0 registration 1 live 2 main 3)))
    (sort candidates
          (lambda (a b)
            (let ((ra (plist-get rank (plist-get a :source)))
                  (rb (plist-get rank (plist-get b :source))))
              (or (< ra rb)
                  (and (= ra rb)
                       (> (or (plist-get a :time) -1) (or (plist-get b :time) -1)))))))))

(defun rsr/agent-jump--merge (candidates seen)
  "CANDIDATES not yet in the hash SEEN, which records the ones kept."
  (seq-filter (lambda (c)
                (let ((id (if-let ((link (plist-get c :link)))
                              (rsr/agent-jump--identity link)
                            (plist-get c :buffer))))
                  (unless (gethash id seen) (puthash id t seen))))
              candidates))

(defun rsr/agent-jump--group (name kind candidates)
  "(NAME . CANDIDATES), only those of KIND, marked and in order."
  (cons name (rsr/agent-jump--order
              (mapcar #'rsr/agent-jump--mark
                      (seq-filter (lambda (c) (rsr/agent-jump--kind-matches-p kind c))
                                  candidates)))))

(defun rsr/agent-jump--live (place pred)
  "The live sessions whose entry PRED holds for, except PLACE's own."
  (mapcar #'rsr/agent-jump--entry-candidate
          (seq-filter (lambda (e)
                        (and (funcall pred e)
                             (not (seq-intersection (rsr/agent-jump--session-keys (plist-get e :session))
                                                    (plist-get place :self)))))
                      (rsr/agent-jump--live-entries))))

(defun rsr/agent-jump--level-session (place kind)
  "The things of KIND of PLACE's sessions, as one group, or nil."
  (when-let ((keys (plist-get place :sessions)))
    (list (rsr/agent-jump--group
           "session" kind
           (append (rsr/agent-jump--rows "session" keys)
                   (rsr/agent-jump--registration-candidates keys place)
                   (rsr/agent-jump--live
                    place (lambda (e) (seq-intersection (rsr/agent-jump--session-keys (plist-get e :session))
                                                        keys))))))))

(defun rsr/agent-jump--level-folder (place kind)
  "A group for each of PLACE's folders: its own things and its sessions'."
  (mapcar (lambda (id)
            (let ((sids (rsr/agent-jump--folder-sessions id)))
              (rsr/agent-jump--group
               (concat "folder " (plist-get (rsr/agent-sessions--folder id) :name)) kind
               (append (rsr/agent-jump--rows "folder" (list (number-to-string id)))
                       (rsr/agent-jump--rows "session" sids)
                       (rsr/agent-jump--registration-candidates sids place)
                       (rsr/agent-jump--live
                        place (lambda (e) (equal id (rsr/agent-sessions--folder-for-session
                                                     (plist-get e :session)))))))))
          (plist-get place :folders)))

(defun rsr/agent-jump--level-workspace (place kind)
  "Each workspace's own things, its folders' and sessions', then its main checkout."
  (mapcar (lambda (key)
            (let* ((ids (mapcar (lambda (f) (plist-get f :id))
                                (rsr/agent-sessions--folders-for-repo key)))
                   (sids (seq-uniq (append (mapcan #'rsr/agent-jump--folder-sessions ids)
                                           (rsr/agent-jump--workspace-sessions key))))
                   (name (rsr/agent-sessions--repo-name key)))
              (rsr/agent-jump--group
               (concat "workspace " name) kind
               (append (rsr/agent-jump--rows "workspace" (list key))
                       (rsr/agent-jump--rows "folder" (mapcar #'number-to-string ids))
                       (rsr/agent-jump--rows "session" sids)
                       (rsr/agent-jump--registration-candidates sids place)
                       (rsr/agent-jump--live
                        place (lambda (e) (equal key (rsr/agent-jump--session-workspace
                                                  (plist-get e :session)))))
                       (list (list :kind "code" :link (concat "file:" key) :label name
                                   :source 'main))))))
          (plist-get place :workspaces)))

(defun rsr/agent-jump--levels (place kind all)
  "PLACE's non-empty (NAME . CANDIDATES) groups of KIND, nearest level first.
A thing is listed once, at its nearest level.  With ALL nil, only the
groups of the nearest level that has any."
  (let ((seen (make-hash-table :test #'equal))
        (levels (list #'rsr/agent-jump--level-session #'rsr/agent-jump--level-folder
                      #'rsr/agent-jump--level-workspace))
        groups)
    (while (and levels (or all (null groups)))
      (setq groups
            (append groups
                    (seq-filter #'cdr
                                (mapcar (lambda (group)
                                          (cons (car group)
                                                (rsr/agent-jump--merge (cdr group) seen)))
                                        (funcall (pop levels) place kind))))))
    groups))

;;;; Opening

(defun rsr/agent-jump--target (candidate)
  "Where CANDIDATE points, as its line shows it."
  (let ((link (plist-get candidate :link)))
    (pcase (and link (rsr/agent-jump--file-link link))
      (`(,path . ,search) (concat (abbreviate-file-name path) (and search (concat "::" search))))
      (_ (cond ((null link) (buffer-name (plist-get candidate :buffer)))
               ((string-prefix-p "agent-session:" link)
                (pcase-let ((`(,agent ,sid) (rsr/agent-sessions--parse-session-link link)))
                  (concat agent " " (string-limit sid 8))))
               (t link))))))

(defun rsr/agent-jump--line (candidate)
  "CANDIDATE as KIND  LABEL  TARGET, dimmed when its file is missing."
  (let* ((target (rsr/agent-jump--target candidate))
         (path (car (rsr/agent-jump--file-link (or (plist-get candidate :link) ""))))
         (line (format "%-6s  %s  %s" (plist-get candidate :kind)
                       (or (plist-get candidate :label)
                           (and path (file-name-nondirectory (directory-file-name path)))
                           target)
                       target)))
    (if (plist-get candidate :missing) (propertize line 'face 'shadow) line)))

(defun rsr/agent-jump--annotation (candidate)
  "\"missing\" or the agent's status after CANDIDATE's line."
  (cond ((plist-get candidate :missing) "  missing")
        ((plist-get candidate :status) (concat "  " (plist-get candidate :status)))
        (t "")))

(defun rsr/agent-jump--read (prompt groups &optional annotate default)
  "The VALUE chosen among GROUPS, each (NAME . ((LINE . VALUE) ...)).
A line repeated in a later group gets \" (N)\"; ANNOTATE maps a VALUE to its
annotation.  The line of DEFAULT, a VALUE, is listed first and is what RET
on empty input takes."
  (let ((count (make-hash-table :test #'equal))
        lines)
    (pcase-dolist (`(,name . ,alist) groups)
      (pcase-dolist (`(,line . ,value) alist)
        (let ((n (puthash line (1+ (gethash line count 0)) count)))
          (push (list (if (= n 1) line (format "%s (%d)" line n)) name value) lines))))
    (setq lines (nreverse lines))
    (let* ((first (and default (seq-find (lambda (l) (equal (nth 2 l) default)) lines)))
           (lines (if first (cons first (remq first lines)) lines))
           (metadata
             `(metadata (category . agent-jump)
                        (group-function
                         . ,(lambda (line transform)
                              (if transform line (nth 1 (assoc line lines)))))
                        (annotation-function
                         . ,(lambda (line)
                              (if annotate (funcall annotate (nth 2 (assoc line lines))) "")))
                        (display-sort-function . identity)
                        (cycle-sort-function . identity))))
      (nth 2 (assoc (completing-read
                     prompt
                     (lambda (string pred action)
                       (if (eq action 'metadata) metadata
                         (complete-with-action action lines string pred)))
                     nil t nil nil (car first))
                    lines)))))

(defun rsr/agent-jump--open (candidate)
  "Open CANDIDATE in the selected window; non-nil when something opened.
An attachment's visit is stamped after it opens: a failed open stamps none."
  (let* ((link (plist-get candidate :link))
         (path (and link (car (rsr/agent-jump--file-link (rsr/agent-jump--normalise link))))))
    (cond
     ((plist-get candidate :missing) (message "Missing: %s" path) nil)
     ((null link)
      (rsr/agent-sessions--show-terminal (plist-get candidate :buffer) nil t)
      t)
     (t
      (rsr/agent-workspace--before-jump)
      (if (and path (string-suffix-p "/" path))
          (rsr/agent-workflow--open-dir
           (if (equal (plist-get candidate :kind) "code") "code" "plans") path)
        (rsr/agent-workflow--select-main-window)
        ;; `find-file' rather than Org's other window, so C-x 4 4 and C-x 5 5 decide.
        (let ((org-link-frame-setup (cons '(file . find-file) org-link-frame-setup)))
          (org-link-open-from-string link)))
      (when (eq (plist-get candidate :source) 'attachment)
        (let ((owner (plist-get candidate :owner)))
          (rsr/agent-jump--update (car owner) (cdr owner) link 'visited_at
                                  (rsr/agent-sessions--now))))
      t))))

;;;; The jump

(defun rsr/agent-jump--open-from (kind &optional all)
  "Open a thing of KIND from the nearest level that has one, or from every
level with ALL; nil when there is none, else non-nil.  One thing opens at
once; several are listed to choose from."
  (let* ((rsr/agent-jump--registered (rsr/agent-jump--read-registrations))
         (rsr/agent-jump--entries (rsr/agent-jump--live-entries))
         (groups (rsr/agent-jump--levels (rsr/agent-jump--place) kind all)))
    (when groups
      (rsr/agent-jump--open
       (if (and (null (cdr groups)) (null (cddr (car groups))))
           (cadr (car groups))
         (rsr/agent-jump--read
          "Open: "
          (mapcar (lambda (group)
                    (cons (car group)
                          (mapcar (lambda (c) (cons (rsr/agent-jump--line c) c)) (cdr group))))
                  groups)
          #'rsr/agent-jump--annotation)))
      t)))

(defun rsr/agent-jump (kind &optional all)
  "Open a thing of KIND from the nearest level that has one, or from every
level with ALL.  One thing opens at once; several are listed to choose from."
  (unless (rsr/agent-jump--open-from kind all)
    (message "Nothing attached here")))

;;;; A new terminal

(defun rsr/agent-jump--new-terminal-folder (place repos)
  "The id of the folder of PLACE a new terminal joins, or nil when none.
Only folders of REPOS count, since a terminal can join only a folder of its
own repository.  Several are asked between."
  (let* ((folders (seq-filter (lambda (f) (member (plist-get f :repo) repos))
                              (delq nil (mapcar #'rsr/agent-sessions--folder
                                                (plist-get place :folders)))))
         (names (mapcar (lambda (f) (cons (plist-get f :name) f)) folders)))
    (plist-get (if (cdr folders)
                   (cdr (assoc (completing-read "Folder for the new terminal: " names nil t)
                               names))
                 (car folders))
               :id)))

(defun rsr/agent-jump-new-terminal ()
  "Open a new shell at the root of this checkout, in a window beside this one.
It joins the dashboard folder of the place, asked for when there are
several; outside a checkout it opens in this directory, in no folder."
  (interactive)
  (let* ((checkout (rsr/agent-jump--checkout default-directory))
         (dir (or (car checkout) default-directory))
         (folder (let ((rsr/agent-jump--registered (rsr/agent-jump--read-registrations)))
                   (and checkout
                        (rsr/agent-jump--new-terminal-folder
                         (rsr/agent-jump--place)
                         (delete-dups (list (cdr checkout) (car checkout)))))))
         (buf (let ((rsr/agent-sessions--open-options '(:silent t)))
                (rsr/agent-sessions--create-terminal dir))))
    (when folder
      (rsr/agent-sessions--folder-set
       (list :buffer buf :repo-root (plist-get (rsr/agent-sessions--folder folder) :repo))
       folder)
      (rsr/agent-sessions--refresh-if-visible))
    (let ((display-buffer-overriding-action
           '((display-buffer-in-direction) (direction . right))))
      (rsr/agent-sessions--show-terminal buf))
    buf))

;;;; Attaching and editing

(defun rsr/agent-jump--stored-link ()
  "(LINK . DESCRIPTION) of what the cursor is on, LINK normalised, or nil.
`org-stored-links' is left alone."
  (when-let ((stored (org-store-link nil)))
    (let ((split (rsr/agent-jump--split-stored stored)))
      (cons (rsr/agent-jump--normalise (car split)) (cdr split)))))

(defun rsr/agent-jump--owner-name (owner)
  "OWNER, an (OWNER-KIND . KEY) pair, as a message names it."
  (pcase-let ((`(,kind . ,key) owner))
    (concat kind " "
            (pcase kind
              ("workspace" (rsr/agent-sessions--repo-name key))
              ("folder" (plist-get (rsr/agent-sessions--folder (string-to-number key)) :name))
              (_ key)))))

(defun rsr/agent-jump--owner-groups (place)
  "Every workspace, folder and live session a thing can be attached to, for
`rsr/agent-jump--read': PLACE's workspaces and the dashboard's."
  (let ((entries (rsr/agent-jump--live-entries)))
    (rsr/agent-sessions--load-folders)
    (seq-filter
     #'cdr
     (list (cons "workspace"
                 (mapcar (lambda (key) (cons (rsr/agent-sessions--repo-name key)
                                             (cons "workspace" key)))
                         (seq-uniq (delq nil (append (mapcar (lambda (e)
                                                               (rsr/agent-jump--session-workspace
                                                                (plist-get e :session)))
                                                             entries)
                                                     (plist-get place :workspaces))))))
           (cons "folder"
                 (mapcar (lambda (f)
                           (cons (format "%s / %s" (rsr/agent-sessions--repo-name (plist-get f :repo))
                                         (plist-get f :name))
                                 (cons "folder" (number-to-string (plist-get f :id)))))
                         rsr/agent-sessions--folders))
           (cons "session"
                 (mapcar (lambda (e) (cons (plist-get e :title)
                                           (cons "session" (car (rsr/agent-jump--session-keys
                                                                 (plist-get e :session))))))
                         entries))))))

(defun rsr/agent-jump--default-owner (place link)
  "PLACE's one workspace as an owner, or nil when LINK is an agent or PLACE
has not exactly one workspace."
  (let ((workspaces (plist-get place :workspaces)))
    (and (not (string-prefix-p "agent-session:" link))
         (= 1 (length workspaces))
         (cons "workspace" (car workspaces)))))

(defun rsr/agent-jump--guess-owner (place link groups)
  "The owner to preselect for LINK among GROUPS, or nil.
A file under the Brain directory goes to the workspace named like it, as
`disasters-portal.org' to `disasters-portal'; otherwise PLACE's default."
  (let* ((path (rsr/agent-jump--path-of link (current-buffer)))
         (brain (rsr/agent-jump--dir rsr/agent-jump-brain-directory))
         (name (and path (string-prefix-p brain (file-truename path)) (file-name-base path))))
    (or (and name
             (cdr (seq-find (lambda (entry) (equal (car entry) name))
                            (cdr (assoc "workspace" groups)))))
        (rsr/agent-jump--default-owner place link))))

(defun rsr/agent-jump-attach ()
  "Attach what the cursor is on to a workspace, folder or session you pick.
The best guess is preselected: the workspace named like the Brain file the
thing is in, else the place's one workspace."
  (interactive)
  (let* ((rsr/agent-jump--registered (rsr/agent-jump--read-registrations))
         (rsr/agent-jump--entries (rsr/agent-jump--live-entries))
         (place (rsr/agent-jump--place))
         (stored (rsr/agent-jump--stored-link))
         (owner (and stored
                     (when-let ((groups (rsr/agent-jump--owner-groups place)))
                       (rsr/agent-jump--read "Attach to: " groups nil
                                             (rsr/agent-jump--guess-owner
                                              place (car stored) groups))))))
    (cond
     ((null stored) (message "Nothing to attach here"))
     ((null owner) (message "Nothing to attach to"))
     (t
      (pcase-let* ((`(,link . ,description) stored)
                   (kind (rsr/agent-jump--kind-of link)))
        (if (rsr/agent-jump--attach (car owner) (cdr owner) kind link description)
            (message "Attached %s \"%s\" to %s" kind
                     (or description
                         (file-name-nondirectory
                          (directory-file-name (or (car (rsr/agent-jump--file-link link)) link))))
                     (rsr/agent-jump--owner-name owner))
          (message "Already attached to %s" (rsr/agent-jump--owner-name owner))))))))

(defun rsr/agent-jump-edit ()
  "Remove, re-kind or relabel a thing attached at a level of the place here."
  (interactive)
  (let* ((rsr/agent-jump--registered (rsr/agent-jump--read-registrations))
         (rsr/agent-jump--entries (rsr/agent-jump--live-entries))
         (place (rsr/agent-jump--place))
         (groups
          (seq-filter
           #'cdr
           (mapcar (lambda (owner)
                     (cons (if (equal (car owner) "session") "session"
                             (rsr/agent-jump--owner-name owner))
                           (mapcar (lambda (c) (cons (rsr/agent-jump--line c) c))
                                   (rsr/agent-jump--rows (car owner) (list (cdr owner))))))
                   (cl-loop for (kind prop) in '(("session" :sessions) ("folder" :folders)
                                                 ("workspace" :workspaces))
                            append (mapcar (lambda (key)
                                             (cons kind (if (numberp key) (number-to-string key) key)))
                                           (plist-get place prop)))))))
    (if (null groups)
        (message "Nothing attached here")
      (let* ((chosen (rsr/agent-jump--read "Edit: " groups #'rsr/agent-jump--annotation))
             (owner (plist-get chosen :owner))
             (link (plist-get chosen :link)))
        (pcase (read-char-choice "Remove, change Kind, change Label? [r/k/l] " '(?r ?k ?l))
          (?r (rsr/agent-jump--remove (car owner) (cdr owner) link)
              (message "Removed %s" (rsr/agent-jump--line chosen)))
          (?k (let ((kind (completing-read "Kind: " rsr/agent-jump-kinds nil nil nil nil
                                           (plist-get chosen :kind))))
                (when (member kind (rsr/agent-jump--dashboard-kinds))
                  (user-error "%s is the dashboard's own kind" kind))
                (rsr/agent-jump--update (car owner) (cdr owner) link 'link_kind kind)))
          (?l (let ((label (read-string "Label: " (plist-get chosen :label))))
                (rsr/agent-jump--update (car owner) (cdr owner) link 'label
                                        (and (not (string-empty-p label)) label)))))))))

;;; Keys -------------------------------------------------------------------

(defconst rsr/agent-jump--letters
  '(("p" "plan") ("c" "code") ("a" "agent") ("t" "terminal") ("g" "agenda") ("n" "note")
    ("o" "other") ("s" nil))
  "Key and kind of each jump command; the nil kind is everything.")

(defvar-keymap rsr/agent-jump-map
  :doc "Jump to what belongs to the place; with \\[universal-argument], every level, as `C-c S'."
  :prefix 'rsr/agent-jump-map)

(defvar-keymap rsr/agent-jump-all-map
  :doc "Jump to what belongs to the place and every level above it."
  :prefix 'rsr/agent-jump-all-map)

(pcase-dolist (`(,key ,kind) rsr/agent-jump--letters)
  (let ((name (or kind "everything")))
    (defalias (intern (format "rsr/agent-jump-%s" name))
      (lambda (&optional all) (interactive "P") (rsr/agent-jump kind all))
      (format "Jump to %s of the place; with a prefix argument, every level, as `C-c S'." name))
    (defalias (intern (format "rsr/agent-jump-all-%s" name))
      (lambda () (interactive) (rsr/agent-jump kind t))
      (format "Jump to %s of the place and every level above it." name))
    (keymap-set rsr/agent-jump-map key (intern (format "rsr/agent-jump-%s" name)))
    (keymap-set rsr/agent-jump-all-map key (intern (format "rsr/agent-jump-all-%s" name)))))

(keymap-set rsr/agent-jump-map "l" #'rsr/agent-jump-attach)
(keymap-set rsr/agent-jump-map "e" #'rsr/agent-jump-edit)
(keymap-set rsr/agent-jump-map "T" #'rsr/agent-jump-new-terminal)

(provide 'agent-jump)
;;; agent-jump.el ends here
