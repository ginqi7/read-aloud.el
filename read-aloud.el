;;; read-aloud.el --- Live speech-to-text with fuzzy search, backed by the `listen' CLI -*- lexical-binding: t; -*-

;; Copyright (C) 2025  Qiqi Jin

;; Author: Qiqi Jin <ginqi7@gmail.com>
;; Keywords:

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; `read-aloud' listens to the microphone through the `listen' CLI (Rust,
;; tinyasr) and drives `fuzzy-search' with the live transcription, so you can
;; jump to what you are talking about in the current buffer.
;;
;; The `listen' process is started with `--lines', which prints one record per
;; event on stdout:
;;
;;   PARTIAL<TAB>open sentence text       (replaces the previous PARTIAL)
;;   COMMIT<TAB>words that just became final
;;   REPLACE<TAB>text replacing the whole session (rare)
;;
;; PARTIAL records update the fuzzy-search highlights live; COMMIT records
;; recenter the window on the match.
;;
;; Configuration:
;;   (setq read-aloud-lang "zh")    ; "zh" -> models/zh.tzf, "en"/"es"/"it"/"pt" -> models/en-es-it-pt.tzf
;;   (setq read-aloud-listen-program "listen")
;;
;;; Code:
(require 'fuzzy-search)

(defgroup read-aloud nil
  "Live speech-to-text with fuzzy search."
  :group 'tools)

(defcustom read-aloud-listen-program
  (executable-find "listen")
  "Path to the `listen' CLI (tinyasr live microphone transcriber)."
  :type 'file)

(defcustom read-aloud-listen-directory nil
  "Working directory used to run `listen' in.
When nil, use the directory of `read-aloud-listen-program' (or one of
its ancestors, up to 4 levels) that contains a `models/' directory,
falling back to `default-directory'.
It must contain the models/ directory (`zh.tzf', `en-es-it-pt.tzf',
`silero_vad.onnx'); the CLI resolves its model paths relative to cwd."
  :type '(choice (const :tag "Derive from listen program" nil) directory))

(defcustom read-aloud-lang "zh"
  "Language code passed to `listen'.
Codes starting with \"zh\" load models/zh.tzf; other codes (\"en\", \"es\",
\"it\", \"pt\") load models/en-es-it-pt.tzf."
  :type 'string)

(defcustom read-aloud-log-buffer "*read-aloud-log*"
  "Buffer where every record printed by `listen' is appended.
Records are PARTIAL, COMMIT and REPLACE lines.  When nil, nothing is logged."
  :type '(choice (const :tag "Disable logging" nil) string))

(defcustom read-aloud-notify-command nil
  "Shell command used for notifications; `%s' is replaced by the message.
When nil, notifications are shown with `message'."
  :type '(choice (const :tag "Use `message'" nil) string))

(defconst read-aloud--buffer-name "*read-aloud*"
  "Buffer holding the `listen' process and its stderr.")

(defconst read-aloud--fuzzy-threshold 0.5
  "Similarity threshold passed to `fuzzy-search'.")

(defvar read-aloud--process nil
  "The running `listen' process, or nil.")

(defvar read-aloud--pending ""
  "Unprocessed partial line from the process filter.")

(defvar read-aloud--target-buffer nil
  "Buffer that fuzzy-search should operate on.")

(defvar read-aloud--stopping nil
  "Non-nil while `read-aloud-stop' is interrupting the process.")

;; Internal Functions

(defun read-aloud--listen-directory ()
  "Return the directory to run `listen' in.
When `read-aloud-listen-directory' is nil, look for a `models/'
directory next to `read-aloud-listen-program' or up to 4 levels above
it; fall back to `default-directory'."
  (or read-aloud-listen-directory
      (let* ((prog (and (stringp read-aloud-listen-program)
                        read-aloud-listen-program))
             (dir (and prog (file-name-directory
                             (let ((f (expand-file-name prog)))
                               (if (file-exists-p f) (file-truename f) f)))))
             found)
        (dotimes (_ 4)
          (when (and dir (not found)
                     (file-directory-p (expand-file-name "models/" dir)))
            (setq found dir))
          (setq dir (and dir (file-name-directory (directory-file-name dir)))))
        (or found default-directory))))

(defun read-aloud--alive-p ()
  "Return non-nil when the `listen' process is running."
  (and (processp read-aloud--process)
       (process-live-p read-aloud--process)))

(defun read-aloud--search (text &optional recenter-p)
  "Run `fuzzy-search' for TEXT in the target buffer, ignoring empty queries."
  (when (and (stringp text)
             (string-match-p "[[:alnum:]]" text))
    (let ((buf (if (buffer-live-p read-aloud--target-buffer)
                   read-aloud--target-buffer
                 (window-buffer (selected-window)))))
      (with-current-buffer buf
        (condition-case err
            (fuzzy-search text read-aloud--fuzzy-threshold recenter-p)
          (user-error nil)
          (error (message "read-aloud: %s" (error-message-string err))))))))

(defun read-aloud--log (line)
  "Append LINE to `read-aloud-log-buffer' when it is non-nil."
  (when read-aloud-log-buffer
    (with-current-buffer (get-buffer-create read-aloud-log-buffer)
      (goto-char (point-max))
      (insert line "\n"))))

(defun read-aloud--handle-line (line)
  "Handle one record LINE printed by `listen --lines'."
  (read-aloud--log line)
  (let* ((sep (string-search "\t" line))
         (kind (if sep (substring line 0 sep) line))
         (text (if sep (substring line (1+ sep)) "")))
    (pcase kind
      ("PARTIAL"
       (read-aloud--search text))
      ("COMMIT"
       (unless (string-blank-p text)
         (message "%s" text))
       (read-aloud--search text t))
      ("REPLACE"
       (unless (string-blank-p text)
         (message "%s" text))
       (read-aloud--search text t))
      (_
       (message "read-aloud: %s" line)))))

(defun read-aloud--filter (_proc chunk)
  "Collect CHUNK from `listen' and dispatch complete lines."
  (setq read-aloud--pending (concat read-aloud--pending chunk))
  (let (nl)
    (while (setq nl (string-search "\n" read-aloud--pending))
      (let ((line (substring read-aloud--pending 0 nl)))
        (setq read-aloud--pending (substring read-aloud--pending (1+ nl)))
        (unless (string-blank-p line)
          (read-aloud--handle-line line))))))

(defun read-aloud--sentinel (proc event)
  "Clean up when the `listen' process PROC exits with EVENT."
  (when (eq proc read-aloud--process)
    (setq read-aloud--process nil)
    (read-aloud-notify "Stopped...")
    (unless (or read-aloud--stopping
                (string-prefix-p "finished" event))
      (message "read-aloud: listen exited: %s" (string-trim event)))))

;; Commands

(defun read-aloud-start ()
  "Start listening: run the `listen' CLI and feed its output to `fuzzy-search'."
  (interactive)
  (when (read-aloud--alive-p)
    (user-error "read-aloud is already running"))
  (unless (file-executable-p read-aloud-listen-program)
    (user-error "read-aloud: listen program not found: %s"
                read-aloud-listen-program))
  (setq read-aloud--target-buffer
        (let ((win (if (active-minibuffer-window)
                       (minibuffer-selected-window)
                     (selected-window))))
          (window-buffer win)))
  (let ((default-directory (file-name-as-directory (read-aloud--listen-directory)))
        (buf (get-buffer-create read-aloud--buffer-name)))
    (with-current-buffer buf
      (erase-buffer))
    (setq read-aloud--pending "")
    (setq read-aloud--process
          (make-process
           :name "read-aloud"
           :buffer buf
           :command (list read-aloud-listen-program "--lines" read-aloud-lang)
           :connection-type 'pipe
           :coding 'utf-8-unix
           :noquery t
           :filter #'read-aloud--filter
           :sentinel #'read-aloud--sentinel))
    (read-aloud-notify "Listening...")))

(defun read-aloud-stop ()
  "Stop listening: interrupt `listen' so it flushes its final result."
  (interactive)
  (when (read-aloud--alive-p)
    (let ((proc read-aloud--process)
          (deadline (+ (float-time) 2.0))
          (read-aloud--stopping t))
      (interrupt-process proc)
      ;; Let the CLI print its final events before exiting.
      (while (and (process-live-p proc) (< (float-time) deadline))
        (accept-process-output proc 0.05))
      (when (process-live-p proc)
        (kill-process proc))
      (accept-process-output nil 0.05))))

(defun read-aloud-restart ()
  "Restart listening and show the *read-aloud* log buffer."
  (interactive)
  (read-aloud-stop)
  (read-aloud-start)
  (when (> (window-height) 14)
    (split-window-below -10)
    (other-window 1)
    (switch-to-buffer read-aloud--buffer-name)))

(defun read-aloud-toggle ()
  "Toggle listening; clear the previous fuzzy-search highlights first."
  (interactive)
  (fuzzy-search--clear-highlights)
  (if (read-aloud--alive-p)
      (read-aloud-stop)
    (read-aloud-start)))

(defun read-aloud-notify (msg)
  "Display MSG through `read-aloud-notify-command' when set, else `message'."
  (if read-aloud-notify-command
      (shell-command-to-string (format read-aloud-notify-command msg))
    (message "%s" msg)))

(provide 'read-aloud)
;;; read-aloud.el ends here
