;;; roam-shell.el --- A terminal-friendly Pi Roam client -*- lexical-binding: t; -*-
;; Package-Requires: ((emacs "29.1"))
;; Version: 0.1.0
;;; Commentary:
;; M-x roam-shell opens a workspace.  One live buffer per session.
;;; Code:
(require 'cl-lib)
(require 'subr-x)
(require 'ring)

(defgroup roam-shell nil "Pi Roam in Emacs." :group 'applications)
(defcustom roam-shell-command
  (list (expand-file-name "run" (file-name-directory (or load-file-name buffer-file-name))))
  "Local bridge command.  Append --pi NAME or --dir PATH for a different Pi."
  :type '(repeat string))
(defcustom roam-shell-markdown t
  "Render Pi replies when the optional markdown-mode package is available."
  :type 'boolean)
(defvar-local roam-shell--rows nil)
(defvar-local roam-shell--tail nil)
(defvar-local roam-shell--format-cache nil)
(defvar roam-shell--process nil)
(defvar roam-shell--counter 0)
(defvar roam-shell--answers (make-hash-table))
(defvar roam-shell--sessions (make-hash-table :test 'equal))
(defvar-local roam-shell--session nil)
(defvar-local roam-shell--workspace nil)
(defvar-local roam-shell--parent nil)
(defvar-local roam-shell--prompt nil)
(defvar-local roam-shell--live-start 1)
(defvar-local roam-shell--committed nil)
(defvar-local roam-shell--history nil)
(defvar-local roam-shell--index -1)
(defvar-local roam-shell--saved "")
(defvar-local roam-shell--status "connecting")
(defvar-local roam-shell--busy nil)

(defun roam-shell--dispatch (packet)
  (if-let* ((id (alist-get 'id packet)))
      (when (gethash id roam-shell--answers) (puthash id packet roam-shell--answers))
    (let ((buf (gethash (alist-get 'session packet) roam-shell--sessions)))
      (when (buffer-live-p buf)
        (with-current-buffer buf
          (pcase (alist-get 'event packet)
            ("history" (setq roam-shell--committed (cons t (alist-get 'lines packet))))
            ("view" (setq roam-shell--status (alist-get 'status packet))
             (roam-shell--render (alist-get 'lines packet)))
            ("failed" (setq roam-shell--status (alist-get 'error packet))))
          (force-mode-line-update))))))

(defun roam-shell--filter (proc chunk)
  (let ((data (concat (process-get proc 'fragment) chunk)) (start 0))
    (while (string-match "\n" data start)
      (let ((line (substring data start (match-beginning 0))))
        (setq start (match-end 0))
        (condition-case err
            (roam-shell--dispatch (json-parse-string line :object-type 'alist :array-type 'list :null-object nil))
          (error (message "Roam frame: %s" (error-message-string err))))))
    (process-put proc 'fragment (substring data start))))

(defun roam-shell--connect ()
  (unless (process-live-p roam-shell--process)
    (let ((default-directory (expand-file-name "~/")))
      (setq roam-shell--process
            (make-process
             :name "roam-shell" :command roam-shell-command :noquery t
             :connection-type 'pipe :coding 'utf-8-unix :stderr " *roam-shell-log*"
             :filter #'roam-shell--filter
             :sentinel (lambda (proc _)
                         (when (and (eq proc roam-shell--process) (not (process-live-p proc)))
                           (maphash (lambda (_ b) (when (buffer-live-p b)
                                                    (with-current-buffer b (setq roam-shell--status "disconnected · C-c C-r"))))
                                    roam-shell--sessions)
                           (force-mode-line-update t)))))))
  roam-shell--process)

(defun roam-shell--call (op &rest fields)
  "Wait for an acknowledgement, never for the model's turn."
  (let* ((proc (roam-shell--connect)) (id (cl-incf roam-shell--counter))
         (deadline (+ (float-time) 30)) (reply nil))
    (puthash id t roam-shell--answers)
    (unwind-protect
        (progn
          (process-send-string proc (concat (json-serialize (append (list :id id :op op) fields)) "\n"))
          (while (and (eq t (setq reply (gethash id roam-shell--answers)))
                      (process-live-p proc) (< (float-time) deadline))
            (accept-process-output proc 0.1))
          (when (eq t reply) (user-error "Roam: no reply; check  *roam-shell-log* before retrying"))
          (when-let* ((err (alist-get 'error reply))) (user-error "Roam: %s" err))
          (alist-get 'result reply))
      (remhash id roam-shell--answers))))

(defun roam-shell--request (op &rest fields)
  (apply #'roam-shell--call op :session roam-shell--session fields))

(defun roam-shell--rebase-undo (delta)
  ;; Emacs stores absolute positions.  The only user edits are in the draft.
  (unless (or (zerop delta) (eq buffer-undo-list t))
    (cl-loop for cell on buffer-undo-list for entry = (car cell) do
             (pcase entry
               ((pred integerp) (setcar cell (max 1 (+ delta entry))))
               (`(,(pred integerp) . ,(pred integerp))
                (cl-incf (car entry) delta) (cl-incf (cdr entry) delta))
               (`(,(pred stringp) . ,pos)
                (setcdr entry (+ pos (if (< pos 0) (- delta) delta))))
               (`(nil ,_ ,_ ,_ . ,_)
                (cl-incf (nth 3 entry) delta) (setcdr (nthcdr 3 entry) (+ delta (nthcdr 4 entry))))))))

(declare-function markdown-mode "markdown-mode")
(declare-function markdown-toggle-markup-hiding "markdown-mode")
(defvar markdown-fontify-code-blocks-natively)

(defun roam-shell--markdown (source)
  "Fontify SOURCE as one isolated message, keeping the exact source text."
  (save-match-data
    (with-temp-buffer
      ;; Never let a language name in an agent reply select an Emacs mode.
      (let ((markdown-fontify-code-blocks-natively nil))
        (delay-mode-hooks (markdown-mode))
        (markdown-toggle-markup-hiding 1)
        (insert source "\n")
        (font-lock-ensure))
      ;; Discard parser state, buffer references and Markdown's interactive
      ;; keymaps.  Only inert presentation properties belong in the shell.
      (let ((result (substring-no-properties source))
            (pos 1) (end (1+ (length source))))
        (while (< pos end)
          (let ((next (next-property-change pos nil end)))
            (dolist (prop '(face display invisible help-echo))
              (let ((value (get-text-property pos prop)))
                (when (and value (or (memq prop '(face invisible)) (stringp value)))
                  (put-text-property (1- pos) (1- next) prop value result))))
            (setq pos next)))
        result))))

(defun roam-shell--json (source)
  "Highlight formatted tool arguments without changing their JSON text."
  (with-temp-buffer
    (delay-mode-hooks (js-json-mode))
    (insert source)
    (font-lock-ensure)
    (let ((result (substring-no-properties source)) (pos 1))
      (while (< pos (point-max))
        (let ((next (next-single-property-change pos 'face nil (point-max)))
              (face (get-text-property pos 'face)))
          (when face
            (put-text-property (1- pos) (1- next) 'face
                               (if (eq (char-after next) ?:) 'font-lock-keyword-face face)
                               result))
          (setq pos next)))
      result)))

(defun roam-shell--insert-lines (lines markdown &optional cache)
  (dolist (row lines)
    (let* ((body (cadr row))
           (renderer (pcase (nth 2 row)
                       ("json" #'roam-shell--json)
                       ("markdown" (and markdown #'roam-shell--markdown))))
           (formatted
            (when renderer
              (let ((cached (and cache (gethash body cache))))
                (if (eq renderer (car cached)) (cdr cached)
                  (let ((text (condition-case nil (funcall renderer body)
                                (error body))))
                    (when cache (puthash body (cons renderer text) cache))
                    text))))))
      (insert (propertize (car row) 'face (pcase (car row)
                                            ("Pi" 'font-lock-keyword-face)
                                            ("Error" 'error) (_ 'font-lock-function-name-face)))
              "\n" (or formatted body) "\n\n"))))

(defun roam-shell-toggle-markdown ()
  "Switch between rendered replies and their original Markdown source."
  (interactive)
  (unless (or roam-shell-markdown (require 'markdown-mode nil t))
    (user-error "Install markdown-mode to render replies"))
  (setq-local roam-shell-markdown (not roam-shell-markdown))
  (setq roam-shell--committed (or roam-shell--committed (cons t roam-shell--rows)))
  (roam-shell--render roam-shell--tail)
  (message "Roam: %s" (if roam-shell-markdown "rendered Markdown" "source")))

(defun roam-shell--sync-properties (base text length)
  ;; A closing delimiter can change the styling of already displayed text.
  ;; Updating properties in place also preserves point and window positions.
  (let ((pos 0))
    (while (< pos length)
      (let ((next (next-property-change pos text length)))
        (set-text-properties (+ base pos) (+ base next) (text-properties-at pos text))
        (setq pos next)))))

(defun roam-shell--render (lines)
  ;; A token update replaces only the live tail.  Leave both a reader's
  ;; position in history and an in-progress draft alone.
  (save-restriction
    (widen)
    (let* ((draft-offset (- (point) roam-shell--prompt))
           (old-end (marker-position roam-shell--prompt))
           (base (if roam-shell--committed 1 roam-shell--live-start))
           (committed roam-shell--committed)
           (markdown roam-shell-markdown)
           (cache roam-shell--format-cache)
           (boundary nil)
           (text (with-temp-buffer
                   (roam-shell--insert-lines (cdr committed) markdown cache)
                   (setq boundary (+ base (buffer-size)))
                   (roam-shell--insert-lines lines markdown)
                   (insert (propertize "❯ " 'face 'success))
                   (add-text-properties (point-min) (point-max)
                                        '(read-only t rear-nonsticky t front-sticky (read-only)))
                   (buffer-string)))
           (match (compare-strings text nil nil (buffer-substring-no-properties base old-end) nil nil)))
      (when committed (setq roam-shell--rows (cdr committed)))
      (setq roam-shell--committed nil roam-shell--live-start boundary roam-shell--tail lines)
      (let ((inhibit-read-only t)
            (start (if (eq match t) (length text) (1- (abs match)))))
        (with-silent-modifications
          (roam-shell--sync-properties base text start)
          (unless (eq match t)
            (save-excursion
              (goto-char (+ base start))
              (delete-region (point) old-end)
              (insert (substring text start))
              (set-marker roam-shell--prompt (point))))))
      (roam-shell--rebase-undo (- roam-shell--prompt old-end))
      (when (>= draft-offset 0) (goto-char (+ roam-shell--prompt draft-offset))))))

(defun roam-shell--draft () (buffer-substring-no-properties roam-shell--prompt (point-max)))
(defun roam-shell--replace (text)
  (delete-region roam-shell--prompt (point-max))
  (goto-char (point-max)) (insert text))

(defun roam-shell-send (&optional steer)
  "Send the draft.  With prefix STEER, interrupt the current plan at its next step."
  (interactive "P")
  (let ((text (roam-shell--draft)))
    (when (string-blank-p text) (user-error "Empty prompt"))
    (when roam-shell--busy (user-error "Already sending"))
    (let ((roam-shell--busy t))
      (roam-shell--request "send" :text text :steer (if steer t :false)))
    (ring-insert roam-shell--history text)
    (setq roam-shell--index -1)
    (when (equal text (roam-shell--draft))
      (roam-shell--replace "")
      (setq buffer-undo-list nil)
      (set-buffer-modified-p nil))))
(defun roam-shell-steer () (interactive) (roam-shell-send t))
(defun roam-shell-stop () (interactive) (roam-shell--request "stop"))
(defun roam-shell-compact () (interactive) (roam-shell--request "compact"))
(defun roam-shell-older () (interactive) (message "Loaded %s entries" (roam-shell--request "older")))
(defun roam-shell-refresh ()
  (interactive)
  (if roam-shell--session (roam-shell--request "open") (roam-shell roam-shell--workspace)))
(defun roam-shell-previous (&optional newer)
  (interactive)
  (let ((i (+ roam-shell--index (if newer -1 1))))
    (when (and (>= i -1) (< i (ring-length roam-shell--history)))
      (when (= roam-shell--index -1) (setq roam-shell--saved (roam-shell--draft)))
      (setq roam-shell--index i)
      (roam-shell--replace (if (< i 0) roam-shell--saved (ring-ref roam-shell--history i))))))
(defun roam-shell-next () (interactive) (roam-shell-previous t))
(defun roam-shell-compose ()
  (interactive) (goto-char (point-max))
  (when (and (bound-and-true-p evil-local-mode) (fboundp 'evil-insert-state)) (evil-insert-state)))

(defun roam-shell-model ()
  (interactive)
  (let (choices)
    (dolist (p (roam-shell--request "models"))
      (dolist (m (alist-get 'models p))
        (push (list (format "%s / %s" (alist-get 'name p) (alist-get 'model m))
                    (alist-get 'provider p) m) choices)))
    (unless choices (user-error "No models available in this session"))
    (pcase-let* ((`(,_ ,provider ,m) (assoc (completing-read "Model: " choices nil t) choices))
                 (levels (alist-get 'thinkingLevels m))
                 (level (if levels (completing-read "Thinking: " levels nil t) "off")))
      (roam-shell--request "model" :choice (list :provider provider :model (alist-get 'model m) :thinking level))
      (message "Using %s · %s" (alist-get 'model m) level))))

(defvar-keymap roam-shell-mode-map
  "C-c C-v" #'roam-shell-toggle-markdown
  "C-c C-c" #'roam-shell-send "C-c C-s" #'roam-shell-steer "C-c C-k" #'roam-shell-stop
  "C-c C-r" #'roam-shell-refresh "C-c C-p" #'roam-shell-compose "C-c C-o" #'roam-shell-older
  "C-c C-m" #'roam-shell-model "C-c C-u" #'roam-shell-up "M-p" #'roam-shell-previous "M-n" #'roam-shell-next)

(define-derived-mode roam-shell-mode fundamental-mode "Roam"
  "Live session with a writable draft below the transcript."
  (setq-local header-line-format '(:eval (concat "  " roam-shell--status "     C-c C-c send   C-c C-k stop   C-c C-u up")))
  (setq-local roam-shell--prompt (point-min-marker) roam-shell--history (make-ring 100))
  (setq-local roam-shell-markdown (and roam-shell-markdown (require 'markdown-mode nil t) t)
              roam-shell--format-cache (make-hash-table :test 'equal :weakness 'key))
  (add-to-invisibility-spec 'markdown-markup)
  (visual-line-mode 1)
  (roam-shell--render nil)
  (add-hook 'kill-buffer-query-functions
            (lambda () (or (string-empty-p (roam-shell--draft)) (yes-or-no-p "Discard Roam draft? "))) nil t)
  (add-hook 'kill-buffer-hook #'roam-shell--release nil t))

(defun roam-shell--release ()
  (when roam-shell--session
    (remhash roam-shell--session roam-shell--sessions)
    (when (process-live-p roam-shell--process)
      (process-send-string roam-shell--process
                           (concat (json-serialize (list :op "close" :session roam-shell--session)) "\n")))))

(defun roam-shell--open (id name parent)
  (let ((buf (gethash id roam-shell--sessions)))
    (unless (buffer-live-p buf)
      (setq buf (generate-new-buffer (format "*Pi: %s*" name)))
      (puthash id buf roam-shell--sessions)
      (with-current-buffer buf
        (roam-shell-mode)
        (setq roam-shell--session id roam-shell--workspace id roam-shell--parent parent)))
    (switch-to-buffer buf)
    (roam-shell-refresh)))

(defun roam-shell--choose ()
  (let ((names (cl-loop for b in (buffer-list)
                        when (buffer-local-value 'roam-shell--session b)
                        collect (buffer-name b))))
    (unless names (user-error "Open a session with M-x roam-shell first"))
    (get-buffer (completing-read "Roam session: " names nil t nil nil (car names)))))

;;;###autoload
(defun roam-shell-switch ()
  "Switch between open sessions using Emacs completion."
  (interactive) (switch-to-buffer (roam-shell--choose)))

;;;###autoload
(defun roam-shell-add-region (beg end)
  "Append the region with its source location to a session draft, without sending."
  (interactive "r")
  (let ((source (or buffer-file-name (buffer-name)))
        (line (line-number-at-pos beg t))
        (text (buffer-substring-no-properties beg end)))
    (pop-to-buffer (roam-shell--choose))
    (goto-char (point-max))
    (unless (= (point) roam-shell--prompt) (insert "\n\n"))
    (insert (format "%s:%d\n```\n%s\n```\n" source line text))
    (roam-shell-compose)))

(defun roam-shell-disconnect ()
  "End the local sign-in.  Open buffers and their drafts stay in Emacs."
  (interactive)
  (when (process-live-p roam-shell--process)
    (process-send-eof roam-shell--process)))

(defun roam-shell-up () (interactive) (roam-shell roam-shell--parent))
(defun roam-shell-visit ()
  (interactive)
  (let* ((row (get-text-property (line-beginning-position) 'roam-row)) (id (alist-get 'workspace row)))
    (unless id (user-error "No workspace here"))
    (if (equal (alist-get 'kind row) "pi.sessions.session")
        (roam-shell--open id (alist-get 'name row) roam-shell--workspace)
      (roam-shell id))))
(defun roam-shell-new (name)
  (interactive "sSession name: ")
  (let ((result (roam-shell--call "create" :workspace roam-shell--workspace :name name)))
    (roam-shell--open (alist-get 'workspace result) name roam-shell--workspace)))
(defun roam-shell-project (folder name)
  (interactive (let ((dir (read-directory-name "Local project folder: " nil nil t)))
                 (list dir (read-string "Project name: " (file-name-nondirectory (directory-file-name dir))))))
  (when (file-remote-p folder) (user-error "Choose a local directory"))
  (roam-shell (alist-get 'workspace (roam-shell--call "create" :workspace roam-shell--workspace
                                                    :name name :folder (expand-file-name folder)))))
(defun roam-shell-things ()
  (interactive)
  (let ((rows (roam-shell--call "things" :workspace roam-shell--workspace)))
    (with-help-window "*Roam things*"
      (dolist (r rows) (princ (format "%-32s %s\n" (alist-get 'name r) (alist-get 'kind r)))))))

(defvar-keymap roam-shell-list-mode-map
  "RET" #'roam-shell-visit "^" #'roam-shell-up "g" #'roam-shell-refresh
  "s" #'roam-shell-new "P" #'roam-shell-project "t" #'roam-shell-things)
(define-derived-mode roam-shell-list-mode special-mode "Roam places"
  "Browse Pi workspaces."
  (setq truncate-lines t))

;;;###autoload
(defun roam-shell (&optional workspace)
  "Browse the local Pi, starting at WORKSPACE or the root."
  (interactive)
  (let* ((data (roam-shell--call "list" :workspace (or workspace "")))
         (rows (sort (alist-get 'children data)
                     (lambda (a b) (> (or (alist-get 'touched a) 0) (or (alist-get 'touched b) 0))))))
    (switch-to-buffer (get-buffer-create "*Roam*"))
    (roam-shell-list-mode)
    (setq roam-shell--workspace (alist-get 'workspace data) roam-shell--parent (alist-get 'parent data))
    (setq header-line-format (list (propertize (concat "  " (alist-get 'name data)) 'face 'bold)
                                   "    RET open   ^ up   s session   P project   t things"))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (dolist (r rows)
        (insert (propertize (format "  %-12s %-9s %s\n" (car (last (split-string (alist-get 'kind r) "\\.")))
                                   (or (alist-get 'status r) "") (alist-get 'name r)) 'roam-row r)))
      (unless rows (insert "  No workspaces here.  Press s or P to create one.\n"))
      (goto-char (point-min)))))

(declare-function evil-set-initial-state "evil-core")
(declare-function evil-define-key* "evil-core")
(with-eval-after-load 'evil
  (evil-set-initial-state 'roam-shell-mode 'normal)
  (evil-set-initial-state 'roam-shell-list-mode 'normal)
  (evil-define-key* 'normal roam-shell-list-mode-map
    (kbd "RET") #'roam-shell-visit "h" #'roam-shell-up "l" #'roam-shell-visit
    "s" #'roam-shell-new "P" #'roam-shell-project "t" #'roam-shell-things
    "gr" #'roam-shell-refresh "q" #'quit-window)
  (evil-define-key* 'normal roam-shell-mode-map
    "i" #'roam-shell-compose "gr" #'roam-shell-refresh "[m" #'roam-shell-older
    (kbd "RET") #'roam-shell-send "q" #'quit-window))
(provide 'roam-shell)
;;; roam-shell.el ends here
