;;; smoke-lsp.el --- lsp-mode smoke test for zig-analyzer.el -*- lexical-binding: t; -*-

;;; Commentary:

;; Opens a copy of editors/test-project with a real server through lsp-mode.
;; Run from editors/emacs; needs lsp-mode installed, package-initialize (or
;; lsp-mode on load-path), and Zig 0.17 in PATH:
;;
;;     ZIG_ANALYZER=/path/to/zig-analyzer emacs -Q --batch -L . -l test/smoke-lsp.el

;;; Code:

(require 'cl-lib)
(require 'zig-analyzer)
(require 'lsp-mode)

;; The test environment has no Zig major mode package; the server integration
;; does not depend on one, so a minimal mode is enough here.
(unless (fboundp 'zig-mode)
  (define-derived-mode zig-mode prog-mode "Zig"))
(add-to-list 'auto-mode-alist '("\\.\\(zig\\|zon\\)\\'" . zig-mode))

(defvar zig-analyzer-lsp-smoke-failures 0)

(defun zig-analyzer-lsp-smoke--check (condition what)
  (message "%s %s" (if condition "ok  " "FAIL") what)
  (unless condition
    (cl-incf zig-analyzer-lsp-smoke-failures)))

(defun zig-analyzer-lsp-smoke--wait (predicate timeout)
  (let ((deadline (+ (float-time) timeout)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall predicate)))

(defun zig-analyzer-lsp-smoke--first (value)
  "Return the first item of VALUE, which may be a vector, a list or one object."
  (cond ((hash-table-p value) value)
        ((vectorp value) (and (> (length value) 0) (aref value 0)))
        ((and (listp value) (keywordp (car value))) value)
        ((consp value) (car value))))

(defun zig-analyzer-lsp-smoke--pos (file needle delta)
  "Return the position of NEEDLE in FILE, DELTA characters after its start."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (unless (search-forward needle nil t)
      (error "not found: %s" needle))
    (list :line (1- (line-number-at-pos (match-beginning 0)))
          :character (+ (- (match-beginning 0) (line-beginning-position))
                        (or delta 0)))))

(defun zig-analyzer-lsp-smoke--request (method params)
  (let ((lsp-response-timeout 120))
    (lsp-request method params)))

(let* ((root (file-name-directory
              (directory-file-name
               (file-name-directory (or load-file-name buffer-file-name)))))
       (source (expand-file-name "../test-project" root))
       (dir (file-truename (make-temp-file "zig-analyzer-emacs-lsp-" t)))
       (log (expand-file-name "server.log" dir)))
  (copy-directory source dir nil t t)
  ;; On case-insensitive file systems a lookup of `build.zig` from `src` finds
  ;; this file; the project root must still be `dir`.
  (with-temp-file (expand-file-name "src/Build.zig" dir)
    (insert "pub const name = \"Build\";\n"))
  (setq zig-analyzer-executable
        (or (getenv "ZIG_ANALYZER") "zig-analyzer"))
  (setq zig-analyzer-settings
        `(:log (:level "debug" :file ,log)
          :inlay_hints (:types :json-false :field_types :json-false
            :parameters :json-false)))
  (setq zig-analyzer-client 'lsp-mode
        zig-analyzer-request-timeout 120
        lsp-auto-guess-root t
        lsp-auto-configure nil
        lsp-session-file nil
        lsp-response-timeout 120)
  (zig-analyzer-setup)
  (let ((enable-local-variables nil))
    (find-file (expand-file-name "src/main.zig" dir)))
  (let ((main-buffer (current-buffer)))
    (lsp)
    (unless (zig-analyzer-lsp-smoke--wait
             (lambda ()
               (when-let* ((workspace (zig-analyzer--lsp-workspace)))
                 (eq (lsp--workspace-status workspace) 'initialized)))
             30)
      (error "the lsp-mode workspace did not start"))
    (with-current-buffer main-buffer
      (let ((workspace (zig-analyzer--lsp-workspace)))
        (zig-analyzer-lsp-smoke--check
         (and workspace
              (eq (lsp--client-server-id (lsp--workspace-client workspace))
                  'zig-analyzer))
         "lsp-mode started the zig-analyzer client")
        (zig-analyzer-lsp-smoke--check
         (zig-analyzer-lsp-smoke--wait (lambda () (file-exists-p log)) 10)
         "the configuration from zig-analyzer-settings reached the server")
        (zig-analyzer--request :zig-analyzer/waitIdle nil)

        (let* ((main (expand-file-name "src/main.zig" dir))
               (doc `(:textDocument (:uri ,(zig-analyzer--path-to-uri main))))
               (status (zig-analyzer--request :zig-analyzer/fileStatus doc))
               (projects (gethash "projects" status))
               (project (and (vectorp projects) (> (length projects) 0)
                             (aref projects 0))))
          (zig-analyzer-lsp-smoke--check
           (and project
                (equal (gethash "root" project) dir)
                (> (length (gethash "modules" status)) 0))
           "the file belongs to the build.zig project"))

        (let* ((hints (zig-analyzer-lsp-smoke--request
                       "textDocument/inlayHint"
                       (append `(:textDocument (:uri ,(zig-analyzer--path-to-uri
                                                      (expand-file-name "src/main.zig" dir))))
                               '(:range (:start (:line 0 :character 0)
                                   :end (:line 999 :character 0)))))))
          (zig-analyzer-lsp-smoke--check
           (zerop (length (or hints [])))
           "inlay_hints.types false from zig-analyzer-settings applies"))

        (let* ((call (zig-analyzer-lsp-smoke--pos
                      (expand-file-name "src/main.zig" dir)
                      "shapes.area(square)" 7))
               (doc `(:textDocument (:uri ,(zig-analyzer--path-to-uri
                                            (expand-file-name "src/main.zig" dir)))))
               (hover (zig-analyzer-lsp-smoke--request
                       "textDocument/hover" (append doc (list :position call))))
               (contents (gethash "contents" hover))
               (text (or (gethash "value" contents) "")))
          (zig-analyzer-lsp-smoke--check
           (and (string-match-p "fn area(s: Square) u32" text)
                (string-match-p "The area of a square\\." text))
           "hover shows the signature and the doc comment")

          (let* ((definitions (zig-analyzer-lsp-smoke--request
                               "textDocument/definition"
                               (append doc (list :position call))))
                 (definition (zig-analyzer-lsp-smoke--first definitions))
                 (uri (and definition
                           (or (gethash "uri" definition)
                               (gethash "targetUri" definition))))
                 (range (and definition
                             (or (gethash "range" definition)
                                 (gethash "targetSelectionRange" definition))))
                 (start (and range (gethash "start" range))))
            (zig-analyzer-lsp-smoke--check
             (and uri
                  (string-match-p "src/shapes\\.zig\\'" uri)
                  start
                  (= (gethash "line" start)
                     (plist-get (zig-analyzer-lsp-smoke--pos
                                 (expand-file-name "src/shapes.zig" dir)
                                 "pub fn area" 0)
                                :line)))
             "definition in the other file"))

          (let ((references (zig-analyzer-lsp-smoke--request
                             "textDocument/references"
                             (append doc (list :position call
                                               :context '(:includeDeclaration t))))))
            (zig-analyzer-lsp-smoke--check
             (= 3 (length references))
             "references: declaration and two calls")))

        (zig-analyzer-file-status)
        (with-current-buffer "*zig-analyzer file status*"
          (zig-analyzer-lsp-smoke--check
           (and (string-match-p "\"projects\"" (buffer-string))
                (string-match-p (regexp-quote dir) (buffer-string)))
           "file status view"))

        (lsp-workspace-shutdown workspace)
        (let ((proc (lsp--workspace-cmd-proc workspace)))
          (zig-analyzer-lsp-smoke--wait
           (lambda () (not (process-live-p proc))) 10)))
      (kill-buffer main-buffer)))
  (delete-directory dir t)
  (kill-emacs (if (> zig-analyzer-lsp-smoke-failures 0) 1 0)))

;;; smoke-lsp.el ends here
