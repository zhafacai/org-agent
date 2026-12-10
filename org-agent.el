;;; org-agent.el --- Drive agent-shell from Org TODO entries -*- lexical-binding: t; -*-

;; Copyright (C) 2026

;; Author: zfc
;; Version: 0.1.0
;; Package-Requires: ((emacs "29.1") (org "9.6") (agent-shell "0.89.1"))
;; Keywords: org, tools, ai
;; URL: https://cnb.cool/

;;; Commentary:

;; org-agent turns Org entries marked with a TODO keyword into
;; agent-shell proposals.
;;
;; The agent never writes to your Org files on its own.  Running
;; `org-agent-run' scans the files returned by
;; `org-agent-files-function' (your agenda files by default), collects
;; every entry carrying `org-agent-todo-keyword'.  By default all of
;; them are processed; with one prefix argument you get a marking
;; buffer to choose a subset.  It then starts one background agent-shell
;; and, for each entry, asks the agent to judge the task and propose
;; what it would do.  `org-agent-run-at-point' processes just the entry
;; at point instead.
;;
;; Every entry then goes through two separate, independent decisions
;; that only you can make:
;;
;;   1. Write decision: `org-agent-write-confirm-function' shows a
;;      preview buffer with the exact text that would be written and
;;      asks whether to write it.  It also lets you converse with the
;;      same agent in a chat buffer to refine the generated content;
;;      the accepted final reply becomes the Result section and returns
;;      to this same decision, so nothing is written until you approve it.
;;   2. Execute decision: for entries the agent considers simple,
;;      `org-agent-execute-confirm-function' shows what the agent
;;      would be asked to do and asks whether it may act at all.
;;
;; Nothing is written to an Org file unless a confirm function
;; returned `apply'.  Failures and timeouts are only reported in the
;; log buffer.  The result drawer, the processed tag and the done
;; TODO state are written after an execution you approved; they are
;; not asked about separately.
;;
;; The command works from any buffer; it does not require Org mode.
;;
;; Quick start:
;;
;;   (require 'org-agent)
;;   ;; with "#+TODO: WISH TODO | AIDO DONE" in your Org files
;;   (setq org-agent-todo-keyword "WISH"
;;         org-agent-done-keyword "AIDO")
;;   ;; M-x org-agent-run
;;
;; Entry points:
;;   `org-agent-run'           - process the agenda files
;;   `org-agent-run-at-point'  - process only the entry at point
;;   `org-agent-select-entries'- marking buffer for choosing entries
;;   `org-agent-abort'         - stop the current run
;;   `org-agent-log'           - show the progress log
;;
;; The run is driven entirely by agent-shell events, so Emacs stays
;; responsive and you can keep editing while the agent works.
;;
;; Customization: see the `org-agent' customization group.  The
;; variables that matter most are `org-agent-todo-keyword',
;; `org-agent-done-keyword', `org-agent-files-function',
;; `org-agent-agent-config', `org-agent-write-confirm-function' and
;; `org-agent-execute-confirm-function'.

;;; Code:

(require 'org)
(require 'org-element)
(require 'cl-lib)
(require 'map)
(require 'seq)
(require 'subr-x)
(require 'diff-mode)

(require 'agent-shell)

(defgroup org-agent nil
  "Drive agent-shell from Org TODO entries."
  :group 'org
  :prefix "org-agent-")

;;;; Customization

(defcustom org-agent-todo-keyword "WISH"
  "TODO keyword marking entries for org-agent to process.
Entries whose TODO state equals this keyword are collected by
`org-agent-run'.  The keyword must be a valid state in the buffer,
for example through a \"#+TODO:\" line."
  :type 'string
  :group 'org-agent)

(defcustom org-agent-done-keyword "AIDO"
  "TODO keyword set on entries org-agent handled automatically.
Set to nil to leave the TODO state untouched.  The keyword must be a
valid state in the scanned files."
  :type '(choice (const :tag "Do not change" nil) string)
  :group 'org-agent)

(defcustom org-agent-agent-config nil
  "Agent configuration used for the background shell.
Accepts anything `agent-shell-preferred-agent-config' accepts: an
agent identifier symbol, a full configuration alist, or nil.

When nil (the default) org-agent follows agent-shell itself: it uses
`agent-shell-preferred-agent-config', and prompts with
`agent-shell-select-config' when that is unset."
  :type '(choice (const :tag "Follow agent-shell" nil)
                 symbol
                 (repeat (cons symbol sexp)))
  :group 'org-agent)

(defcustom org-agent-permission-function nil
  "Function deciding agent tool permissions in the background shell.

When nil (the default) permission requests fall through to
agent-shell's interactive dialog, which means you approve each tool
call yourself.

When non-nil it is used as `agent-shell-permission-responder-function'
in the background shell buffer only, so your interactive shells are
unaffected.  Return non-nil when the request was handled.  For a fully
automatic run use:

  (setq org-agent-permission-function
        #\='agent-shell-permission-allow-always)

Note that this lets the agent read and write files unattended."
  :type '(choice (const :tag "Ask me (interactive)" nil) function)
  :group 'org-agent)

(defcustom org-agent-files-function #'org-agenda-files
  "Function returning the list of Org files to scan.
Called with no arguments.  Defaults to `org-agenda-files', so the
entries come from your agenda.  Narrow it to a specific set of files,
or to a single file, with:

  (setq org-agent-files-function
        (lambda () (list \"/home/me/notes/inbox.org\")))"
  :type 'function
  :group 'org-agent)

(defcustom org-agent-working-directory nil
  "Working directory for the agent shell, or nil to derive it.
When nil, `org-agent-default-working-directory' uses the directory of
the first file returned by `org-agent-files-function' (your agenda
files by default).  Set this to an existing directory to use it for
every run; it then takes precedence over
`org-agent-working-directory-function'."
  :type '(choice (const :tag "From agenda files" nil) directory)
  :group 'org-agent)

(defcustom org-agent-working-directory-function
  #'org-agent-default-working-directory
  "Function returning the working directory for the agent shell.
Called with no arguments and should return an existing directory.
Defaults to `org-agent-default-working-directory', which derives the
directory from the agenda files.  Ignored when
`org-agent-working-directory' is non-nil."
  :type 'function
  :group 'org-agent)

(defcustom org-agent-display-shell nil
  "Whether to display the background agent shell buffer.
When nil the shell runs hidden, which is what \"background\" means
here.  When non-nil the shell buffer is shown so you can watch the
agent work."
  :type 'boolean
  :group 'org-agent)

(defcustom org-agent-skip-function nil
  "Predicate skipping entries, called with the entry data alist.
Return non-nil to skip.  The alist has the keys described in
`org-agent-entry-data'.  Entries carrying the tag
`org-agent-processed-tag' and entries inside archived subtrees are
skipped regardless of this function."
  :type '(choice (const :tag "Default" nil) function)
  :group 'org-agent)

(defcustom org-agent-processed-tag "agent_done"
  "Tag added to entries org-agent handled automatically.
Such entries are skipped on later runs.  Set to nil to disable both
tagging and tag-based skipping.

Org tags may only contain alphanumerics and `_@#%`, so no hyphens."
  :type '(choice (const :tag "Disabled" nil) string)
  :group 'org-agent)

(defcustom org-agent-result-drawer "ORG_AGENT"
  "Name of the Org drawer holding suggestions and results.
Set to nil to write results nowhere."
  :type '(choice (const :tag "Disabled" nil) string)
  :group 'org-agent)

(defcustom org-agent-timeout 600
  "Seconds to wait for one agent turn before giving up on it.
Applies per turn (assessment and execution separately)."
  :type 'number
  :group 'org-agent)

(defcustom org-agent-write-confirm-function #'org-agent-confirm-write-default
  "Function deciding whether a proposed change may be written to Org.
Called with one argument, a change plist as produced by
`org-agent--make-change', and must return one of the symbols:

  `apply'  write the change as previewed
  `skip'   write nothing for this entry
  `quit'   write nothing and stop the run

The default shows `org-agent-preview-buffer-name' with the exact
text that would be written and reads a single key.  Set it to a
function of your own to change the interaction; keep the return
contract, since it is the only thing standing between a proposal
and your files."
  :type 'function
  :group 'org-agent)

(defcustom org-agent-execute-confirm-function
  #'org-agent-confirm-execute-default
  "Function deciding whether the agent may act on a simple entry.
Called with one argument, a change plist, and must return one of the
symbols `apply', `skip' or `quit', with the same meaning as in
`org-agent-write-confirm-function'.

This is a separate decision from writing: an entry may get its
suggestion written without the agent ever touching anything, and an
entry may be executed without the suggestion being written first.
Only called for entries the agent judged simple."
  :type 'function
  :group 'org-agent)

(defcustom org-agent-preview-buffer-name "*org-agent preview*"
  "Name of the buffer showing a change before it is written."
  :type 'string
  :group 'org-agent)

(defcustom org-agent-chat-buffer-name "*org-agent chat*"
  "Name of the buffer showing the refinement conversation with the agent."
  :type 'string
  :group 'org-agent)

(defcustom org-agent-select-buffer-name "*org-agent select*"
  "Name of the buffer listing entries to choose from."
  :type 'string
  :group 'org-agent)

(defcustom org-agent-assessment-prompt
  "You are triaging a task from an Org file.  Do NOT do the work yet.

Task: %title%
File: %file%
Outline path: %path%

Properties:
%properties%

Body:
%body%

Judge whether this task is simple: something you can complete in one
short step without design decisions, ambiguity, or risk of damaging
anything (for example a rename, a small edit, a lookup, a one-line fix).

Answer with exactly two parts:

1. A single line, verbatim, one of:
ORG-AGENT-SIMPLE: yes
ORG-AGENT-SIMPLE: no

2. Below it, a short suggestion: what you would do, and any caveat.
If the task is not simple, say what makes it hard and what you would
need from a human."
  "Prompt template asking the agent to judge an entry.
Placeholders: %title%, %body%, %properties%, %file%, %path%."
  :type 'string
  :group 'org-agent)

(defcustom org-agent-execution-prompt
  "Carry out the following task from an Org file.  You already judged it
simple; the user confirmed.  Do the work now, then report what you did.

Task: %title%
File: %file%
Outline path: %path%

Properties:
%properties%

Body:
%body%

Your earlier suggestion:
%suggestion%

Do not modify the Org file itself; report the outcome instead, in a few
plain sentences.  If you find the task is not actually simple, stop and
say so instead of guessing."
  "Prompt template asking the agent to handle an entry.
Placeholders: %title%, %body%, %properties%, %file%, %path%,
%suggestion%."
  :type 'string
  :group 'org-agent)

(defcustom org-agent-refine-prompt
  "You are refining a suggestion you wrote for an Org task.

Task: %title%
File: %file%
Outline path: %path%

Properties:
%properties%

Body:
%body%

Current suggestion:
%current%

The user reviewed your suggestion and gave the feedback below.  Write
a revised suggestion that takes the feedback into account.  Output only
the revised suggestion text, with no preamble, explanation, or
machine-readable verdict line.

User feedback:
%feedback%"
  "Prompt template asking the agent to revise its generated content.
Used by the chat/refine option of the write decision.  Placeholders:
%title%, %body%, %properties%, %file%, %path%, %current% (the current
generated text) and %feedback% (the user's message).  The final reply
is written as the Result section once you accept the conversation;
nothing is written until the write decision approves it."
  :type 'string
  :group 'org-agent)

(defcustom org-agent-simple-regexp
  "ORG-AGENT-SIMPLE:[ \t]*\\(yes\\|no\\)"
  "Regexp matching the agent's simplicity verdict.
The first capture group must be \"yes\" or \"no\".  When the regexp
does not match, org-agent treats the entry as not simple, which only
means the execute decision is never offered for it."
  :type 'string
  :group 'org-agent)

(defcustom org-agent-notify-function #'message
  "Function called with a message when a run finishes.
Called with one string argument.  Set to nil to stay quiet."
  :type '(choice (const :tag "Quiet" nil) function)
  :group 'org-agent)

(defcustom org-agent-log-buffer-name "*org-agent*"
  "Name of the buffer collecting progress output."
  :type 'string
  :group 'org-agent)

;;;; Faces

(defface org-agent-verdict-simple '((t :inherit success))
  "Face for a simple verdict in the log buffer."
  :group 'org-agent)

(defface org-agent-verdict-hard '((t :inherit warning))
  "Face for a not-simple verdict in the log buffer."
  :group 'org-agent)

(defface org-agent-entry-title '((t :inherit bold))
  "Face for entry titles in the log buffer."
  :group 'org-agent)

;;;; Run state

(cl-defstruct (org-agent--run (:constructor org-agent--run-make))
  "State of one `org-agent-run' invocation."
  (entries nil)
  (index 0)
  (directory nil)
  (shell nil)
  (subscription nil)
  (config nil)
  (text nil)
  (phase nil)
  (timer nil)
  (current nil)
  (suggestion nil)
  (simple-p nil)
  (aborted nil)
  (started-p nil)
  ;; Callback for the active refinement conversation, called with each
  ;; agent's reply text or nil on failure/timeout.
  (refine-callback nil))

(defvar org-agent--run nil
  "The active run, or nil.  Only one run at a time.")

(defvar org-agent--select-entries-function nil
  "Internal selection hook for the current `org-agent-run'.
Called with the collected entries and expected to return the subset to
process.  Non-nil only while a run with the selection prefix is active;
normally nil, meaning every collected entry is processed.  Set by
`org-agent-run' with a prefix argument; not a customization option.")

(defvar org-agent--timer-buffer nil)

;;;; Logging

(defun org-agent--log-buffer ()
  "Return the log buffer, creating it when needed."
  (get-buffer-create org-agent-log-buffer-name))

(defun org-agent--log (format &rest args)
  "Append a line to the log buffer and echo it."
  (let ((line (apply #'format-message format args))
        (buffer (org-agent--log-buffer)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (insert (format-time-string "%H:%M:%S ") line "\n")))
    (message "org-agent: %s" line)))

;;;###autoload
(defun org-agent-log ()
  "Show the org-agent progress log."
  (interactive)
  (pop-to-buffer (org-agent--log-buffer)))

;;;; Entry collection

(defun org-agent-default-working-directory ()
  "Return the directory to run the agent in.
Prefers the directory of the first file returned by
`org-agent-files-function' (your agenda files by default), then the
directory of the file the current buffer visits, then `org-directory'
when it is a directory, and finally `default-directory'."
  (let* ((files (funcall org-agent-files-function))
         (first-file (car files))
         (agenda-dir (and first-file
                          (file-name-directory
                           (expand-file-name first-file))))
         (buffer-dir (and (buffer-file-name)
                          (file-name-directory
                           (expand-file-name (buffer-file-name))))))
    (cond
     ((and agenda-dir (file-directory-p agenda-dir)) agenda-dir)
     ((and buffer-dir (file-directory-p buffer-dir)) buffer-dir)
     ((and (boundp 'org-directory)
           org-directory
           (file-directory-p (expand-file-name org-directory)))
      (expand-file-name org-directory))
     (t default-directory))))

(defun org-agent-entry-data ()
  "Return an alist describing the Org entry at point.

Keys:
  :marker     marker at the entry heading
  :title      heading text without TODO keyword, tags and priority
  :todo       current TODO state, or nil
  :level      outline level
  :path       outline path, a list of strings
  :properties alist of entry properties
  :body       entry body text, properties excluded
  :tags       list of tags local to the heading
  :file       file name of the buffer"
  (save-excursion
    (org-back-to-heading t)
    (let* ((marker (point-marker))
           (title (org-get-heading t t t))
           (todo (org-get-todo-state))
           (level (org-outline-level))
           (path (or (org-get-outline-path) (list title)))
           (properties (org-entry-properties))
           ;; LOCAL so an entry is not skipped just because a parent
           ;; was processed.
           (tags (org-get-tags nil t))
           (body-beg (progn (org-end-of-meta-data t) (point)))
           (body-end (org-entry-end-position))
           (body (string-trim
                  (buffer-substring-no-properties body-beg body-end))))
      (list (cons :marker marker)
            (cons :title title)
            (cons :todo todo)
            (cons :level level)
            (cons :path path)
            (cons :properties properties)
            (cons :body body)
            (cons :tags tags)
            (cons :file (or (buffer-file-name) (buffer-name)))))))

(defun org-agent--archived-p ()
  "Return non-nil when the entry at point sits in an archived subtree.
`org-map-entries' still visits archived headings, so this is checked
explicitly through the inherited ARCHIVE property."
  (and (org-entry-get nil "ARCHIVE" t) t))

(defun org-agent--skip-p (entry)
  "Return non-nil when ENTRY should be skipped."
  (or (and org-agent-processed-tag
           (member org-agent-processed-tag (map-elt entry :tags)))
      (and org-agent-skip-function
           (funcall org-agent-skip-function entry))))

(defun org-agent--collect-from-buffer ()
  "Return the matching entries of the current Org buffer."
  (let (entries)
    (save-excursion
      (goto-char (point-min))
      (org-map-entries
       (lambda ()
         (when (and (equal (org-get-todo-state) org-agent-todo-keyword)
                    (not (org-agent--archived-p)))
           (let ((entry (org-agent-entry-data)))
             (unless (org-agent--skip-p entry)
               (push entry entries)))))
       nil nil))
    (nreverse entries)))

(defun org-agent--collect-entries (files)
  "Return the entries matching `org-agent-todo-keyword' in FILES.
FILES is a list of file names.  Files that do not exist are reported
and skipped; files not currently visited are opened with
`find-file-noselect'.  Entries are returned in file order, then in
buffer order."
  (let (entries)
    (dolist (file files)
      (let ((path (expand-file-name file)))
        (cond
         ((not (file-exists-p path))
          (org-agent--log "skipping missing file %s" path))
         (t
          (let ((buffer (or (get-file-buffer path)
                            (find-file-noselect path))))
            (with-current-buffer buffer
              (setq entries (nconc entries
                                   (org-agent--collect-from-buffer)))))))))
    entries))

;;;; Prompt construction

(defun org-agent--format-properties (properties)
  "Render PROPERTIES alist as an indented list, hiding Org internals."
  (let (lines)
    (dolist (cell properties)
      (unless (member (car cell) '("CATEGORY" "BLOCKED" "ALLTAGS" "FILE" "ITEM"))
        (push (format "  %s: %s" (car cell) (or (cdr cell) "")) lines)))
    (if lines
        (mapconcat #'identity (nreverse lines) "\n")
      "  (none)")))

(defun org-agent--expand (template entry &optional suggestion extra-replacements)
  "Expand TEMPLATE placeholders from ENTRY and SUGGESTION.
EXTRA-REPLACEMENTS is an optional alist of (PLACEHOLDER . VALUE) pairs
applied after the standard placeholders; it lets a caller add template
specific placeholders such as %current% and %feedback%."
  (let ((replacements
         (append
          (list (cons "%title%" (or (map-elt entry :title) ""))
                (cons "%body%" (or (map-elt entry :body) ""))
                (cons "%properties%" (org-agent--format-properties
                                      (map-elt entry :properties)))
                (cons "%file%" (or (map-elt entry :file) ""))
                (cons "%path%" (mapconcat #'identity
                                          (or (map-elt entry :path) '(""))
                                          " / "))
                (cons "%suggestion%" (or suggestion "")))
          extra-replacements)))
    (seq-reduce
     (lambda (string cell)
       (replace-regexp-in-string (regexp-quote (car cell))
                                 (replace-regexp-in-string "\\\\" "\\\\\\\\"
                                                           (cdr cell))
                                 string t t))
     replacements
     template)))

(defun org-agent--simple-verdict (text)
  "Return non-nil when TEXT says the task is simple.
Returns nil when the verdict is missing or negative."
  (when (string-match org-agent-simple-regexp text)
    (equal (downcase (match-string 1 text)) "yes")))

(defun org-agent--clean-suggestion (text)
  "Return TEXT without the machine-readable verdict line."
  (string-trim
   (replace-regexp-in-string
    (concat "^[ \t]*" org-agent-simple-regexp "[ \t]*\n?")
    "" text)))

;;;; Result write-back

(defun org-agent--drawer-bounds (name limit)
  "Return (BEG . END) of drawer NAME before LIMIT, or nil.
BEG is the start of the \":NAME:\" line, END just past \":END:\"."
  (save-excursion
    (let ((case-fold-search t))
      (when (re-search-forward
             (format "^[ \t]*:%s:[ \t]*$" (regexp-quote name)) limit t)
        (let ((beg (line-beginning-position)))
          (if (re-search-forward "^[ \t]*:END:[ \t]*$" limit t)
              (cons beg (min (point-max) (1+ (point))))
            nil))))))

(defun org-agent--sanitize-drawer-line (line name)
  "Return LINE made safe to place inside drawer NAME.
A line that would close the drawer or open a nested one is defanged,
since Org allows indentation before \":END:\"."
  (if (string-match-p (concat "^[ \t]*:\\(?:END\\|"
                              (regexp-quote name)
                              "\\):[ \t]*$")
                      line)
      (replace-regexp-in-string ":" " :" line t t)
    line))

(defun org-agent--drawer-body (sections indent name)
  "Render SECTIONS as drawer content, each line prefixed with INDENT.
NAME is the drawer name, used to keep content from closing the drawer."
  (let (lines)
    (dolist (section sections)
      (unless (null (cdr section))
        (push (format "%s%s:" indent (car section)) lines)
        (dolist (line (split-string (string-trim (cdr section)) "\n"))
          (push (if (string-empty-p line)
                    ""
                  (concat indent "  "
                          (org-agent--sanitize-drawer-line line name)))
                lines))
        (push "" lines)))
    (mapconcat #'identity (nreverse lines) "\n")))

(defun org-agent--drawer-text (entry name sections)
  "Return the complete drawer text SECTIONS would produce for ENTRY.
This is the single source of truth for both the preview and the actual
write, so what you approve is exactly what lands in the file."
  (let ((indent (make-string (or (map-elt entry :level) 1) ?\s)))
    (format "%s:%s:\n%s%s:END:\n"
            indent name
            (org-agent--drawer-body sections indent name)
            indent)))

(defun org-agent--current-drawer-text (entry name)
  "Return the text of the existing drawer NAME of ENTRY, or nil."
  (let ((marker (and entry (map-elt entry :marker))))
    (when (and name (markerp marker) (marker-buffer marker))
      (with-current-buffer (marker-buffer marker)
        (save-excursion
          (goto-char marker)
          (org-back-to-heading t)
          (let ((bounds (org-agent--drawer-bounds
                         name (org-entry-end-position))))
            (when bounds
              (buffer-substring-no-properties (car bounds) (cdr bounds)))))))))

(defun org-agent--write-drawer (entry name sections)
  "Write SECTIONS into drawer NAME of ENTRY.
SECTIONS is a list of (HEADING . TEXT); sections whose text is nil are
skipped.  An existing drawer of the same name is replaced.

Only `org-agent--apply' calls this."
  (let ((marker (and entry (map-elt entry :marker))))
    (when (and name (markerp marker) (marker-buffer marker))
      (with-current-buffer (marker-buffer marker)
        (save-excursion
          (goto-char marker)
          (org-back-to-heading t)
          (let ((existing (org-agent--drawer-bounds
                           name (org-entry-end-position))))
            (if existing
                (progn
                  (delete-region (car existing) (cdr existing))
                  (goto-char (car existing)))
              ;; `org-end-of-meta-data' moves point and returns t, so
              ;; read the position back from point.
              (org-end-of-meta-data t)
              (unless (bolp) (insert "\n")))
            (insert (org-agent--drawer-text entry name sections))))))))

(defun org-agent--mark-processed (entry)
  "Tag ENTRY as handled by org-agent.
Only `org-agent--apply' calls this."
  (let ((marker (and entry (map-elt entry :marker))))
    (when (and org-agent-processed-tag
               (markerp marker)
               (marker-buffer marker))
      (with-current-buffer (marker-buffer marker)
        (save-excursion
          (goto-char marker)
          (org-back-to-heading t)
          (let ((tags (org-get-tags nil t)))
            (unless (member org-agent-processed-tag tags)
              (org-set-tags (cons org-agent-processed-tag tags)))))))))

(defun org-agent--set-todo (entry keyword)
  "Set the TODO state of ENTRY to KEYWORD.
Only `org-agent--apply' calls this."
  (let ((marker (and entry (map-elt entry :marker))))
    (when (and keyword (markerp marker) (marker-buffer marker))
      (with-current-buffer (marker-buffer marker)
        (save-excursion
          (goto-char marker)
          (org-back-to-heading t)
          (condition-case err
              (org-todo keyword)
            (user-error
             (org-agent--log "cannot set %s on \"%s\": %s"
                             keyword (map-elt entry :title)
                             (error-message-string err)))))))))

;;;; Changes

(cl-defun org-agent--make-change (entry &key suggestion result prompt
                                        (processed-p nil) todo)
  "Return a change plist describing what could be written for ENTRY.

Keys:
  :entry       entry data alist
  :suggestion  agent suggestion text, or nil
  :result      agent result text, or nil
  :sections    drawer sections derived from :suggestion and :result
  :processed-p non-nil to add `org-agent-processed-tag'
  :todo        TODO keyword to set, or nil
  :prompt      prompt that would be sent for an execution, or nil

A change is inert: it describes writes, it does not perform them.
Only `org-agent--apply' turns a change into file modifications, and
only after a confirm function returned `apply'."
  (list :entry entry
        :suggestion suggestion
        :result result
        :sections (list (cons "Suggestion" suggestion)
                        (cons "Result" result))
        :processed-p processed-p
        :todo todo
        :prompt prompt))

(defun org-agent--apply (change &optional sections-only-p)
  "Write CHANGE to the Org file.
This is the only function in org-agent that modifies an Org file, and
it is only ever called after a confirm function returned `apply'.

When SECTIONS-ONLY-P is non-nil only the drawer is written; the
processed tag and the TODO state are left alone."
  (let* ((entry (map-elt change :entry))
         (sections (map-elt change :sections)))
    (org-agent--write-drawer entry org-agent-result-drawer sections)
    (unless sections-only-p
      (when (map-elt change :processed-p)
        (org-agent--mark-processed entry))
      (org-agent--set-todo entry (map-elt change :todo)))))

(defun org-agent--diff-status (old new)
  "Return a list of (STATUS . LINE) comparing OLD and NEW text.
STATUS is `removed' for lines only in OLD, `added' for lines only in
NEW, and `same' for lines present in both.  Removed lines come first
so the new, org-syntax text follows them in one readable block."
  (let ((old-lines (and old (split-string old "\n")))
        (new-lines (and new (split-string new "\n")))
        (result nil))
    (dolist (line old-lines)
      (unless (member line new-lines)
        (push (cons 'removed line) result)))
    (dolist (line new-lines)
      (push (cons (if (member line old-lines) 'same 'added) line) result))
    (nreverse result)))

(defun org-agent--diff-structural-line-p (line)
  "Return non-nil when LINE is an Org drawer delimiter.
Drawer delimiters keep Org's own font lock; only other added or
removed lines get the diff faces."
  (string-match-p "^[ \t]*:\\(?:END\\|[A-Za-z0-9_]+\\):[ \t]*$" line))

(defun org-agent--insert-diff (old new)
  "Insert a diff of OLD and NEW into the current buffer.
The text is inserted verbatim as Org syntax, so Org font lock still
applies.  Added lines get the `diff-added' face and removed lines the
`diff-removed' face, applied as overlays so the underlying text is
untouched."
  (dolist (item (org-agent--diff-status old new))
    (let* ((status (car item))
           (line (cdr item))
           (beg (point)))
      (insert line "\n")
      (when (and (memq status '(added removed))
                 (not (org-agent--diff-structural-line-p line)))
        (let ((overlay (make-overlay beg (point))))
          (overlay-put overlay 'face
                       (if (eq status 'added) 'diff-added 'diff-removed))
          (overlay-put overlay 'evaporate t))))))

(defun org-agent--render-preview (change kind)
  "Render CHANGE of KIND as Org text in the current buffer.
KIND is `write' for a write decision or `execute' for an execute
decision.  The current buffer is expected to be in
`org-agent-preview-mode'."
  (let* ((entry (map-elt change :entry))
         (title (or (map-elt entry :title) ""))
         (file (or (map-elt entry :file) ""))
         (path (mapconcat #'identity (or (map-elt entry :path) '("")) " / "))
         (todo (or (map-elt entry :todo) "(none)"))
         (tags (map-elt entry :tags))
         (sections (map-elt change :sections))
         (new (and org-agent-result-drawer
                   (org-agent--drawer-text entry org-agent-result-drawer
                                           sections))))
    (insert (format "* org-agent %s decision\n\n"
                    (if (eq kind 'execute) "EXECUTE" "WRITE")))
    (insert (format "- Entry:  %s\n" title))
    (insert (format "- File:   %s\n" file))
    (insert (format "- Path:   %s\n" path))
    (insert (format "- TODO:   %s\n" todo))
    (insert (format "- Tags:   %s\n\n"
                    (if tags (mapconcat #'identity tags ":") "(none)")))
    (pcase kind
      ('write
       (insert (format "** Would be written into drawer %s\n\n"
                       (or org-agent-result-drawer "(disabled)")))
       (if org-agent-result-drawer
           (org-agent--insert-diff
            (org-agent--current-drawer-text entry org-agent-result-drawer)
            new)
         (insert "org-agent-result-drawer is nil: nothing would be written.\n"))
       (insert
        (format
         "\n- Tag change:  %s\n"
         (if (and (map-elt change :processed-p) org-agent-processed-tag)
             (format "+%s" org-agent-processed-tag)
           "(none)")))
       (insert
        (format
         "- TODO change: %s\n"
         (if (map-elt change :todo)
             (format "%s -> %s" todo (map-elt change :todo))
           "(none)"))))
      ('execute
       (insert "The agent would be asked to act on this entry.\n")
       (insert "It may read and write files in its working directory.\n\n")
       (insert "** Prompt that would be sent\n\n")
       (insert "#+begin_example\n")
       (let ((prompt (or (map-elt change :prompt) "")))
         (insert prompt)
         (unless (string-suffix-p "\n" prompt)
           (insert "\n")))
       (insert "#+end_example\n\n")
       (insert "Afterwards you are asked again before anything is written.\n")))))

;;;; Confirmation

(defun org-agent-preview-quit-window ()
  "Quit the window displaying the org-agent preview buffer, if any.
Bound to \\[org-agent-preview-quit-window] in `org-agent-preview-mode'."
  (interactive)
  (let* ((buffer (if (eq major-mode 'org-agent-preview-mode)
                     (current-buffer)
                   (get-buffer org-agent-preview-buffer-name)))
         (window (and buffer (get-buffer-window buffer t))))
    (when (window-live-p window)
      (quit-window nil window))))

(defvar org-agent-preview-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map org-mode-map)
    (define-key map (kbd "q") #'org-agent-preview-quit-window)
    map)
  "Keymap for `org-agent-preview-mode'.")

(define-derived-mode org-agent-preview-mode org-mode "Org-Agent Preview"
  "Major mode for the org-agent preview buffer.

Derived from `org-mode' so the drawer, headline and example block are
font-locked as Org syntax.  The buffer is read-only; added and removed
lines are marked with the `diff-added' and `diff-removed' faces.  Long
lines wrap at word boundaries, and \\[org-agent-preview-quit-window]
quits the preview window."
  (font-lock-mode 1)
  (setq-local truncate-lines nil)
  (setq-local word-wrap t)
  (setq buffer-read-only t))

(defun org-agent--show-preview (change kind)
  "Display CHANGE of KIND in the preview buffer and return that buffer."
  (let ((buffer (get-buffer-create org-agent-preview-buffer-name)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (org-agent-preview-mode)
        (org-agent--render-preview change kind)
        (goto-char (point-min))
        (font-lock-flush)))
    (pop-to-buffer buffer)
    buffer))

(defun org-agent--edit-text (text)
  "Let the user edit TEXT in a buffer and return the result.
Returns nil when the user cancelled.  Accept with \\`C-c C-c', cancel
with \\`C-c C-k'."
  (let* ((buffer (get-buffer-create "*org-agent edit*"))
         (map (make-sparse-keymap))
         (result nil)
         (cancelled nil))
    (define-key map (kbd "C-c C-c")
                (lambda ()
                  (interactive)
                  (setq result (buffer-substring-no-properties
                                (point-min) (point-max)))
                  (exit-recursive-edit)))
    (define-key map (kbd "C-c C-k")
                (lambda ()
                  (interactive)
                  (setq cancelled t)
                  (exit-recursive-edit)))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (or text ""))
        (goto-char (point-min)))
      (setq buffer-read-only nil)
      (use-local-map (make-composed-keymap map (current-local-map))))
    (pop-to-buffer buffer)
    (message "org-agent: edit the text, C-c C-c to accept, C-c C-k to cancel")
    (unwind-protect
        (progn
          (recursive-edit)
          (unless cancelled result))
      (with-current-buffer buffer
        (use-local-map nil)
        (setq buffer-read-only t)))))

(defun org-agent--edit-change (change)
  "Return CHANGE with its section texts edited, or nil when cancelled."
  (catch 'org-agent-edit-cancelled
    (let (sections)
      (dolist (section (map-elt change :sections))
        (if (null (cdr section))
            (push section sections)
          (let ((edited (org-agent--edit-text (cdr section))))
            (unless edited
              (throw 'org-agent-edit-cancelled nil))
            (push (cons (car section) edited) sections))))
      (let* ((sections (nreverse sections))
             (suggestion (cdr (assoc "Suggestion" sections)))
             (result (cdr (assoc "Result" sections))))
        (list :entry (map-elt change :entry)
              :suggestion suggestion
              :result result
              :sections sections
              :processed-p (map-elt change :processed-p)
              :todo (map-elt change :todo)
              :prompt (map-elt change :prompt))))))

;;;; Conversational refinement

(defvar-local org-agent--chat-input-marker nil
  "Marker at the start of the editable message area of a chat buffer.")

(defvar-local org-agent--chat-change nil
  "Change being refined in the current chat buffer.")
(defvar-local org-agent--chat-entry nil
  "Entry data alist of the current chat buffer.")
(defvar-local org-agent--chat-current nil
  "Current generated text of the current chat buffer.")
(defvar-local org-agent--chat-history nil
  "Completed exchanges of the current chat, oldest first.")
(defvar-local org-agent--chat-run nil
  "Run whose shell answers the current chat.")
(defvar-local org-agent--chat-callback nil
  "Callback installed on the run for the current chat.")
(defvar-local org-agent--chat-saved-phase nil
  "Run phase to restore when the current chat finishes.")
(defvar-local org-agent--chat-pending nil
  "Non-nil while waiting for the agent's reply in the current chat.")
(defvar-local org-agent--chat-pending-feedback nil
  "Feedback of the turn currently waiting for a reply.")
(defvar-local org-agent--chat-result nil
  "Change accepted by the current chat, or nil when cancelled.")

(defun org-agent--chat-input-text ()
  "Return the text currently typed in the chat composer."
  (let ((marker org-agent--chat-input-marker))
    (if (and marker (marker-buffer marker))
        (with-current-buffer (marker-buffer marker)
          (buffer-substring-no-properties marker (point-max)))
      "")))

(defun org-agent--render-chat (buffer entry current history
                                      &optional input pending)
  "Render a refinement conversation in BUFFER.
ENTRY is the entry data alist, CURRENT the current generated text and
HISTORY a list of (USER-MESSAGE . AGENT-REPLY) exchanges, oldest first.
When INPUT is non-nil it becomes the composer text; otherwise text
already typed in the composer is preserved.  PENDING is a message
awaiting a reply; when non-nil it is shown as a waiting turn."
  (let ((composer (or input (with-current-buffer buffer
                              (org-agent--chat-input-text))))
        (title (or (map-elt entry :title) ""))
        (file (or (map-elt entry :file) "")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (unless (eq major-mode 'org-agent-chat-mode)
          (org-agent-chat-mode))
        (erase-buffer)
        (insert
         (propertize
          (concat (format "* org-agent refinement: %s\n\n" title)
                  (format "File: %s\n\n" file)
                  (mapconcat
                   (lambda (exchange)
                     (concat "** You\n\n" (car exchange)
                             "\n\n** Agent\n\n"
                             (or (cdr exchange) "") "\n\n"))
                   history "")
                  (if pending
                      (concat "** You (waiting)\n\n" pending "\n\n")
                    "")
                  "** Current content\n\n"
                  (or current "") "\n\n"
                  "** Your message\n\n"
                  "RET send, C-c C-c accept, C-c C-k cancel\n\n")
          'read-only t))
        ;; Keep the final newline writable so the composer after it can
        ;; accept input; only the transcript above it is read-only.
        (put-text-property (1- (point)) (point) 'read-only nil)
        (setq org-agent--chat-input-marker (point-marker))
        (let ((start (point)))
          (insert (propertize composer 'read-only nil))
          (remove-text-properties start (point) '(read-only nil)))
        (goto-char (point-max))
        (font-lock-flush)))))

(defun org-agent--chat-on-reply (buffer run text)
  "Handle refine reply TEXT for the conversation in BUFFER.
The reply becomes the new current content; the conversation stays open
so the user can send more messages or accept the result."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when org-agent--chat-pending
        (if (org-agent--run-aborted run)
            (progn
              (setq org-agent--chat-result nil)
              (exit-recursive-edit))
          (let ((feedback org-agent--chat-pending-feedback)
                (current org-agent--chat-current))
            (setq org-agent--chat-pending nil
                  org-agent--chat-pending-feedback nil)
            (setf (org-agent--run-phase run) org-agent--chat-saved-phase)
            (if text
                (progn
                  (setq text (string-trim text)
                        current text)
                  (push (cons feedback text) org-agent--chat-history)
                  (setq org-agent--chat-current text))
              (org-agent--log "refinement failed; keeping previous content"))
            (org-agent--render-chat buffer org-agent--chat-entry current
                                    (nreverse org-agent--chat-history))
            (message "org-agent: %s"
                     (if text
                         "refined; RET to send more, C-c C-c to accept"
                       "refinement failed; previous content kept"))))))))

(defun org-agent-chat-send ()
  "Send the composer text as a refinement turn.
An empty message accepts the current content, as in the previous
minibuffer-based flow.  While waiting for a reply, sending again is
ignored; you may still accept or cancel."
  (interactive)
  (let ((run org-agent--chat-run)
        (feedback (string-trim (org-agent--chat-input-text))))
    (cond
     ((not (and run (not (org-agent--run-aborted run))))
      (user-error "org-agent: no active run to refine with"))
     (org-agent--chat-pending
      (user-error "org-agent: waiting for the agent's reply"))
     ((string-empty-p feedback)
      (org-agent-chat-accept))
     (t
      (setq org-agent--chat-pending-feedback feedback
            org-agent--chat-pending t)
      (org-agent--render-chat (current-buffer) org-agent--chat-entry
                              org-agent--chat-current
                              (nreverse org-agent--chat-history) "" feedback)
      (setf (org-agent--run-phase run) 'refine)
      (org-agent--send
       run
       (org-agent--expand org-agent-refine-prompt org-agent--chat-entry nil
                          (list (cons "%current%" org-agent--chat-current)
                                (cons "%feedback%" feedback))))
      (message "org-agent: sent; waiting for the agent...")))))

(defun org-agent-chat-accept ()
  "Accept the current content as the result and finish the conversation."
  (interactive)
  (setq org-agent--chat-result
        (org-agent--refine-apply org-agent--chat-change
                                 org-agent--chat-current))
  (org-agent-chat-finish))

(defun org-agent-chat-cancel ()
  "Cancel the conversation without changing the generated content."
  (interactive)
  (setq org-agent--chat-result nil)
  (org-agent-chat-finish))

(defun org-agent-chat-finish ()
  "Return from the chat's recursive edit and restore the run's phase.
A reply still in flight is consumed without acting on it, so it cannot
be mistaken for the assessment or execution turn that resumes next."
  (interactive)
  (let ((run org-agent--chat-run)
        (callback org-agent--chat-callback)
        (saved-phase org-agent--chat-saved-phase)
        (pending org-agent--chat-pending))
    (when run
      (cond
       ((and pending (eq (org-agent--run-refine-callback run) callback))
        (setf (org-agent--run-refine-callback run)
              (lambda (_text)
                (setf (org-agent--run-refine-callback run) nil
                      (org-agent--run-phase run) saved-phase))))
       ((eq (org-agent--run-refine-callback run) callback)
        (setf (org-agent--run-refine-callback run) nil
              (org-agent--run-phase run) saved-phase))))
    (exit-recursive-edit)))

(defvar org-agent-chat-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map org-mode-map)
    (define-key map (kbd "RET") #'org-agent-chat-send)
    (define-key map (kbd "C-c C-c") #'org-agent-chat-accept)
    (define-key map (kbd "C-c C-k") #'org-agent-chat-cancel)
    (define-key map (kbd "C-g") #'org-agent-chat-cancel)
    map)
  "Keymap for `org-agent-chat-mode'.")

(define-derived-mode org-agent-chat-mode org-mode "Org-Agent Chat"
  "Major mode for the org-agent refinement conversation.
The transcript is read-only Org text; the final \"Your message\"
section is editable.  \\[org-agent-chat-send] sends a message,
\\[org-agent-chat-accept] accepts the current content as the result,
and \\[org-agent-chat-cancel] cancels without changing anything.
Long lines wrap at word boundaries."
  (font-lock-mode 1)
  (setq-local truncate-lines nil)
  (setq-local word-wrap t))

(defun org-agent--refine-apply (change current)
  "Return CHANGE with CURRENT written as its Result section.
The Suggestion section and every other change key are preserved, so
the TODO and tag changes stay exactly as previewed.  A Result section
is added when CHANGE does not have one yet."
  (let* ((sections (map-elt change :sections))
         (sections (if (assoc "Result" sections)
                       (mapcar (lambda (section)
                                 (if (equal (car section) "Result")
                                     (cons "Result" current)
                                   section))
                               sections)
                     (append sections (list (cons "Result" current))))))
    (list :entry (map-elt change :entry)
          :suggestion (cdr (assoc "Suggestion" sections))
          :result current
          :sections sections
          :processed-p (map-elt change :processed-p)
          :todo (map-elt change :todo)
          :prompt (map-elt change :prompt))))

(defun org-agent--refine-change (change)
  "Converse with the agent to refine CHANGE's generated content.
The conversation happens in `org-agent-chat-buffer-name' instead of
the minibuffer, and agent turns are asynchronous: Emacs stays
responsive while the agent replies.  Returns a new change whose Result
section holds the accepted final reply, or nil when the user cancels
or the run is aborted.  The returned change is still subject to the
normal write decision; this function never writes to an Org file."
  (let* ((run org-agent--run)
         (buffer (get-buffer-create org-agent-chat-buffer-name))
         (sections (map-elt change :sections))
         (focus (if (cdr (assoc "Result" sections)) "Result" "Suggestion"))
         (current (or (cdr (assoc focus sections)) ""))
         (entry (map-elt change :entry))
         (saved-phase (and run (org-agent--run-phase run)))
         (callback (and run
                        (lambda (text)
                          (org-agent--chat-on-reply buffer run text))))
         (result nil))
    (unless run
      (user-error "org-agent: no active run to refine with"))
    (org-agent--render-chat buffer entry current nil "")
    (with-current-buffer buffer
      (setq org-agent--chat-change change
            org-agent--chat-entry entry
            org-agent--chat-current current
            org-agent--chat-history nil
            org-agent--chat-run run
            org-agent--chat-callback callback
            org-agent--chat-saved-phase saved-phase
            org-agent--chat-pending nil
            org-agent--chat-pending-feedback nil
            org-agent--chat-result nil))
    (setf (org-agent--run-refine-callback run) callback)
    (pop-to-buffer buffer)
    (unwind-protect
        (recursive-edit)
      (with-current-buffer buffer
        (when (eq (org-agent--run-refine-callback run) callback)
          (if org-agent--chat-pending
              (setf (org-agent--run-refine-callback run)
                    (lambda (_text)
                      (setf (org-agent--run-refine-callback run) nil
                            (org-agent--run-phase run) saved-phase)))
            (setf (org-agent--run-refine-callback run) nil
                  (org-agent--run-phase run) saved-phase)))
        (setq result org-agent--chat-result)))
    (unless (org-agent--run-aborted run)
      result)))

(defun org-agent-confirm-write-default (change)
  "Ask whether CHANGE may be written, showing exactly what would change.
Returns a cons (DECISION . CHANGE) so an edited or refined change can
travel with the decision.  DECISION is `apply', `apply-sections',
`skip' or `quit'.  The `c' choice refines the generated content through
a conversation with the agent before asking again."
  (let ((current change)
        decision)
    (while (not decision)
      (org-agent--show-preview current 'write)
      (pcase (read-char-choice
              (concat "org-agent WRITE: [y] write  [e] edit  "
                      "[c] chat to refine  [s] drawer only  "
                      "[n] write nothing  [q] quit run  ")
              '(?y ?e ?c ?s ?n ?q))
        (?y (setq decision 'apply))
        (?e (let ((edited (org-agent--edit-change current)))
              (if edited
                  (setq current edited)
                (org-agent--log "edit cancelled"))))
        (?c (let ((refined (org-agent--refine-change current)))
              (if (and org-agent--run
                       (org-agent--run-aborted org-agent--run))
                  (setq decision 'quit)
                (if refined
                    (setq current refined)
                  (org-agent--log "refinement cancelled")))))
        (?s (setq decision 'apply-sections))
        (?n (setq decision 'skip))
        (?q (org-agent-preview-quit-window)
            (setq decision 'quit))))
    (cons decision current)))

(defun org-agent-confirm-execute-default (change)
  "Ask whether the agent may act on CHANGE's entry.
Returns `apply', `skip' or `quit'."
  (org-agent--show-preview change 'execute)
  (pcase (read-char-choice
          (concat "org-agent EXECUTE: [y] let the agent act  "
                  "[n] do not act  [q] quit run  ")
          '(?y ?n ?q))
    (?y 'apply)
    (?n 'skip)
    (?q (org-agent-preview-quit-window)
        'quit)))

(defun org-agent--decide (function change kind)
  "Call confirm FUNCTION with CHANGE of KIND and normalize the answer.
KIND is `write' or `execute' and is only used for logging.

Returns a cons (DECISION . CHANGE), where DECISION is one of the
symbols `apply', `apply-sections', `skip' or `quit'.  Anything a
confirm function returns that is not one of those counts as `skip',
so a broken or careless confirm function can never cause a write."
  (let ((answer (condition-case err
                    (funcall function change)
                  (error
                   (org-agent--log "%s confirm function failed: %s"
                                   kind (error-message-string err))
                   nil)))
        decision edited)
    (cond
     ((and (consp answer) (symbolp (car answer)))
      (setq decision (car answer)
            edited (cdr answer)))
     ((symbolp answer) (setq decision answer))
     (t (setq decision nil)))
    (unless (memq decision '(apply apply-sections skip quit))
      (org-agent--log "%s confirm function returned %S; treating as skip"
                      kind answer)
      (setq decision 'skip))
    (cons decision (or edited change))))


;;;; Shell plumbing

(defun org-agent--resolve-config ()
  "Resolve the agent configuration for the background shell."
  (let ((designator (or org-agent-agent-config
                        agent-shell-preferred-agent-config)))
    (cond
     ((null designator) nil)
     ((and (consp designator) (memq (car designator) '(preselect auto)))
      (agent-shell--resolve-config-designator (cdr designator)))
     ((functionp designator) (funcall designator))
     (t (agent-shell--resolve-config-designator designator)))))

(defun org-agent--send-prompt (prompt)
  "Send PROMPT to the current agent shell buffer."
  (if (fboundp 'agent-shell--send-command)
      (agent-shell--send-command :prompt prompt)
    (agent-shell--insert-to-shell-buffer :text prompt :submit t :no-focus t)))

(defun org-agent--start-shell (run)
  "Create the background shell for RUN and subscribe to its events."
  (let* ((directory (org-agent--run-directory run))
         (config (org-agent--resolve-config)))
    (unless (file-directory-p directory)
      (error "org-agent: not a directory: %s" directory))
    (let ((shell (condition-case err
                     (agent-shell--new-shell
                      :location directory
                      :config config
                      :no-display (not org-agent-display-shell))
                   (error
                    (org-agent--log "could not start agent shell: %s"
                                    (error-message-string err))
                    nil))))
      (unless (and shell (buffer-live-p shell))
        (error "org-agent: no agent shell available"))
      (setf (org-agent--run-shell run) shell)
      (with-current-buffer shell
        (setq-local agent-shell-permission-responder-function
                    org-agent-permission-function))
      (setf (org-agent--run-subscription run)
            (agent-shell-subscribe-to
             :shell-buffer shell
             :on-event (lambda (event) (org-agent--on-event run event))))
      (org-agent--log "started shell %s in %s" (buffer-name shell) directory)
      shell)))

(defun org-agent--cancel-timer (run)
  "Cancel the pending turn timer of RUN."
  (when (org-agent--run-timer run)
    (cancel-timer (org-agent--run-timer run))
    (setf (org-agent--run-timer run) nil)))

(defun org-agent--arm-timer (run)
  "Arm the turn timeout timer for RUN."
  (org-agent--cancel-timer run)
  (setf (org-agent--run-timer run)
        (run-at-time org-agent-timeout nil
                     (lambda ()
                       (org-agent--turn-failed
                        run (format "timed out after %s seconds"
                                    org-agent-timeout))))))

(defun org-agent--send (run prompt)
  "Send PROMPT as a new turn for RUN."
  (setf (org-agent--run-text run) nil)
  (org-agent--arm-timer run)
  (with-current-buffer (org-agent--run-shell run)
    (org-agent--send-prompt prompt)))

(defun org-agent--on-event (run event)
  "Dispatch agent-shell EVENT for RUN."
  (let ((name (map-elt event :event))
        (data (map-elt event :data)))
    (pcase name
      ('agent-message-chunk
       (when-let* ((chunk (map-elt data :text-chunk)))
         (push chunk (org-agent--run-text run))))
      ('turn-complete
       (org-agent--turn-finished run))
      ('error
       (org-agent--turn-failed
        run (format "%s (code %s)"
                    (or (map-elt data :message) "agent error")
                    (or (map-elt data :code) "?"))))
      ('permission-request
       (unless org-agent-permission-function
         (org-agent--log "permission requested; approve it in %s"
                         (buffer-name (org-agent--run-shell run)))))
      ((or 'init-finished 'prompt-ready)
       (org-agent--maybe-begin run))
      ('clean-up
       (org-agent--turn-failed run "shell buffer was killed")))))

(defun org-agent--turn-text (run)
  "Return the accumulated agent text for RUN."
  (apply #'concat (nreverse (org-agent--run-text run))))

(defun org-agent--turn-finished (run)
  "Handle a completed turn for RUN."
  (org-agent--cancel-timer run)
  (unless (org-agent--run-aborted run)
    (pcase (org-agent--run-phase run)
      ('assess (org-agent--after-assessment run (org-agent--turn-text run)))
      ('execute (org-agent--after-execution run (org-agent--turn-text run)))
      ('refine
       (when-let* ((callback (org-agent--run-refine-callback run)))
         (setf (org-agent--run-refine-callback run) nil)
         (funcall callback (org-agent--turn-text run))))
      (_ nil))))

(defun org-agent--turn-failed (run reason)
  "Handle a failed turn for RUN because of REASON.
Nothing is written to the Org file: a failure is reported in the log
buffer.  A failed assess/execute turn moves the run on; a failed refine
turn is delivered to its callback so the refinement can be cancelled."
  (org-agent--cancel-timer run)
  (unless (org-agent--run-aborted run)
    (if (eq (org-agent--run-phase run) 'refine)
        (progn
          (org-agent--log "refine turn failed: %s" reason)
          (when-let* ((callback (org-agent--run-refine-callback run)))
            (setf (org-agent--run-refine-callback run) nil)
            (funcall callback nil)))
      (org-agent--log "turn failed: %s (nothing written)" reason)
      (org-agent--advance run))))

;;;; Phases

(defun org-agent--maybe-begin (run)
  "Start processing the first entry once the shell of RUN is ready."
  (unless (or (org-agent--run-started-p run)
              (org-agent--run-aborted run))
    (when (and (buffer-live-p (org-agent--run-shell run))
               (ignore-errors
                 (agent-shell-initialized-p
                  :shell-buffer (org-agent--run-shell run))))
      (setf (org-agent--run-started-p run) t)
      (org-agent--process-next run))))

(defun org-agent--process-next (run)
  "Assess the next entry of RUN, or finish the run."
  (if (or (org-agent--run-aborted run)
          (>= (org-agent--run-index run)
              (length (org-agent--run-entries run))))
      (org-agent--finish run)
    (let* ((entry (nth (org-agent--run-index run) (org-agent--run-entries run)))
           (buffer (marker-buffer (map-elt entry :marker))))
      (unless buffer
        (cl-incf (org-agent--run-index run))
        (org-agent--process-next run))
      (setf (org-agent--run-current run) entry
            (org-agent--run-phase run) 'assess
            (org-agent--run-suggestion run) nil
            (org-agent--run-simple-p run) nil)
      (org-agent--log "assessing \"%s\"" (map-elt entry :title))
      (org-agent--send run (org-agent--expand org-agent-assessment-prompt
                                              entry)))))

(defun org-agent--decide-write (run change)
  "Ask for a write decision on CHANGE and apply it only when approved.
Returns the decision, one of `apply', `apply-sections', `skip' or
`quit'.  On `quit' the run is finished, so callers must check
`org-agent--run-aborted' before continuing."
  (let* ((answer (org-agent--decide org-agent-write-confirm-function
                                    change 'write))
         (decision (car answer))
         (final (cdr answer)))
    (pcase decision
      ('apply
       (org-agent--apply final)
       (org-agent--log "wrote drawer for \"%s\""
                       (map-elt (map-elt final :entry) :title)))
      ('apply-sections
       (org-agent--apply final t)
       (org-agent--log "wrote drawer only for \"%s\""
                       (map-elt (map-elt final :entry) :title)))
      ('skip
       (org-agent--log "nothing written for \"%s\""
                       (map-elt (map-elt change :entry) :title)))
      ('quit
       (org-agent--log "run stopped by user")
       (org-agent--finish run)))
    ;; Carry an edited suggestion forward, so a later execution and the
    ;; result write-back use the text the user actually approved.
    (when (map-elt final :suggestion)
      (setf (org-agent--run-suggestion run) (map-elt final :suggestion)))
    decision))

(defun org-agent--after-assessment (run text)
  "Handle assessment TEXT for the current entry of RUN.
The agent has only produced a proposal; nothing is written until the
write decision approves it."
  (let* ((entry (org-agent--run-current run))
         (simple (org-agent--simple-verdict text))
         (suggestion (org-agent--clean-suggestion text))
         (change (org-agent--make-change entry :suggestion suggestion)))
    (setf (org-agent--run-simple-p run) simple
          (org-agent--run-suggestion run) suggestion)
    (org-agent--log "%s \"%s\""
                    (if simple "simple" "not simple")
                    (map-elt entry :title))
    (org-agent--decide-write run change)
    (unless (org-agent--run-aborted run)
      (if simple
          (org-agent--confirm-and-execute run)
        (org-agent--advance run)))))

(defun org-agent--confirm-and-execute (run)
  "Ask whether the agent may act on the current entry of RUN.
This is a separate decision from writing: nothing is written here, and
declining leaves the file untouched."
  (let* ((entry (org-agent--run-current run))
         (suggestion (org-agent--run-suggestion run))
         (prompt (org-agent--expand org-agent-execution-prompt
                                    entry suggestion))
         (change (org-agent--make-change entry
                                         :suggestion suggestion
                                         :prompt prompt))
         (answer (org-agent--decide org-agent-execute-confirm-function
                                    change 'execute))
         (decision (car answer)))
    (pcase decision
      ('apply
       (org-agent--log "executing \"%s\"" (map-elt entry :title))
       (setf (org-agent--run-phase run) 'execute)
       (org-agent--send run prompt))
      ('skip
       (org-agent--log "agent not allowed to act on \"%s\""
                       (map-elt entry :title))
       (org-agent--advance run))
      ('quit
       (org-agent--log "run stopped by user")
       (org-agent--finish run)))))

(defun org-agent--after-execution (run text)
  "Handle execution TEXT for the current entry of RUN.
The result is a proposal like any other: it is written only after the
write decision approves it.  The processed tag and the done TODO state
ride along with that approved write and are not asked about again."
  (let* ((entry (org-agent--run-current run))
         (change (org-agent--make-change
                  entry
                  :suggestion (org-agent--run-suggestion run)
                  :result (string-trim text)
                  :processed-p t
                  :todo org-agent-done-keyword))
         (decision (org-agent--decide-write run change)))
    (unless (eq decision 'quit)
      (org-agent--log "done \"%s\"" (map-elt entry :title))
      (org-agent--advance run))))

(defun org-agent--advance (run)
  "Move RUN on to the next entry."
  (setf (org-agent--run-current run) nil
        (org-agent--run-phase run) nil
        (org-agent--run-text run) nil)
  (cl-incf (org-agent--run-index run))
  (org-agent--process-next run))

(defun org-agent--finish (run)
  "Finish RUN and clean up."
  (org-agent--cancel-timer run)
  (setf (org-agent--run-aborted run) t)
  (when (org-agent--run-subscription run)
    (ignore-errors
      (agent-shell-unsubscribe
       :subscription (org-agent--run-subscription run))))
  (let ((shell (org-agent--run-shell run))
        (total (length (org-agent--run-entries run)))
        (done (org-agent--run-index run)))
    (when (buffer-live-p shell)
      (unless org-agent-display-shell
        (ignore-errors (kill-buffer shell))))
    (org-agent--log "finished: %d of %d entries processed" done total)
    (when org-agent-notify-function
      (funcall org-agent-notify-function
               (format "org-agent finished (%d/%d entries)" done total))))
  (setq org-agent--run nil))

;;;; Entry selection

(defvar-local org-agent--select-entries nil
  "Entries displayed in the current `org-agent-select-mode' buffer.")

(defvar-local org-agent--select-marked nil
  "Indices of the entries marked in the current selection buffer.")

(defvar-local org-agent--select-result nil
  "Chosen entries, set when the selection buffer finishes.")

(defun org-agent--select-index-at-point ()
  "Return the index of the entry on the current line, or nil."
  (or (get-text-property (point) 'org-agent--select-index)
      (get-text-property (line-beginning-position)
                         'org-agent--select-index)))

(defun org-agent--select-render ()
  "Redraw the selection buffer from its entries and marks."
  (let ((index (org-agent--select-index-at-point))
        (inhibit-read-only t))
    (erase-buffer)
    (insert "* org-agent: select entries\n\n")
    (insert "  m mark  u unmark  SPC toggle  a toggle all  "
            "C-c C-c confirm  q abort\n\n")
    (cl-loop for entry in org-agent--select-entries
             for i from 0
             for marked = (memq i org-agent--select-marked)
             do
             (let* ((tags (map-elt entry :tags))
                    (line
                     (format "[%s] %s  %s: %s%s\n"
                             (if marked "X" " ")
                             (or (map-elt entry :file) "")
                             (or (map-elt entry :todo) "-")
                             (or (map-elt entry :title) "")
                             (if tags
                                 (format "  :%s:" (mapconcat #'identity tags ":"))
                               ""))))
               (insert (propertize line
                                   'org-agent--select-index i
                                   'face (if marked
                                             'org-agent-verdict-simple
                                           'default)))))
    (goto-char (point-min))
    (when index
      (org-agent--select-goto-index index))))

(defun org-agent--select-goto-index (index)
  "Move point to the line of entry INDEX."
  (goto-char (point-min))
  (while (and (not (eobp))
              (not (eq (org-agent--select-index-at-point) index)))
    (forward-line 1)))

(defun org-agent--select-next ()
  "Move point to the next entry line, if any."
  (forward-line 1)
  (while (and (not (eobp))
              (null (org-agent--select-index-at-point)))
    (forward-line 1)))

(defun org-agent--select-indices-in-region (beg end)
  "Return indices of entries whose lines overlap region BEG to END."
  (let (indices)
    (dotimes (i (length org-agent--select-entries))
      (save-excursion
        (org-agent--select-goto-index i)
        (let ((start (line-beginning-position))
              (finish (line-end-position)))
          (when (and (< start end) (> finish beg))
            (push i indices)))))
    (nreverse indices)))

(defun org-agent-select-mark ()
  "Mark the entry at point, or every entry in the active region."
  (interactive)
  (if (use-region-p)
      (let ((indices (org-agent--select-indices-in-region
                      (region-beginning) (region-end))))
        (dolist (index indices)
          (cl-pushnew index org-agent--select-marked :test #'=))
        (org-agent--select-render)
        (deactivate-mark))
    (let ((index (org-agent--select-index-at-point)))
      (when index
        (cl-pushnew index org-agent--select-marked :test #'=)
        (org-agent--select-render)
        (org-agent--select-next)))))

(defun org-agent-select-unmark ()
  "Unmark the entry at point, or every entry in the active region."
  (interactive)
  (if (use-region-p)
      (let ((indices (org-agent--select-indices-in-region
                      (region-beginning) (region-end))))
        (dolist (index indices)
          (setq org-agent--select-marked
                (cl-remove-if (lambda (i) (= i index))
                              org-agent--select-marked)))
        (org-agent--select-render)
        (deactivate-mark))
    (let ((index (org-agent--select-index-at-point)))
      (when index
        (setq org-agent--select-marked
              (cl-remove-if (lambda (i) (= i index))
                            org-agent--select-marked))
        (org-agent--select-render)
        (org-agent--select-next)))))

(defun org-agent-select-toggle-and-next ()
  "Toggle the mark of the entry at point and move to the next entry."
  (interactive)
  (let ((index (org-agent--select-index-at-point)))
    (when index
      (if (memq index org-agent--select-marked)
          (org-agent-select-unmark)
        (org-agent-select-mark)))))

(defun org-agent-select-toggle-mark-all ()
  "Toggle marks on every entry in the selection buffer.
Mark all entries when not all are marked; clear all marks when all
entries are marked."
  (interactive)
  (let ((total (length org-agent--select-entries)))
    (if (and (> total 0)
             (= (length org-agent--select-marked) total))
        (setq org-agent--select-marked nil)
      (setq org-agent--select-marked (number-sequence 0 (1- total))))
    (org-agent--select-render)))

(defun org-agent--select-finish ()
  "Leave the recursive edit driving the selection buffer."
  (exit-recursive-edit))

(defun org-agent-select-confirm ()
  "Confirm the marked entries and finish the selection."
  (interactive)
  (setq org-agent--select-result
        (mapcar (lambda (i) (nth i org-agent--select-entries))
                (sort (copy-sequence org-agent--select-marked) #'<)))
  (org-agent--select-finish))

(defun org-agent-select-abort ()
  "Abort the selection and choose no entries."
  (interactive)
  (setq org-agent--select-result nil)
  (org-agent--select-finish))

(defvar org-agent-select-mode-map
  (let ((map (make-sparse-keymap)))
    (set-keymap-parent map special-mode-map)
    (define-key map (kbd "m") #'org-agent-select-mark)
    (define-key map (kbd "u") #'org-agent-select-unmark)
    (define-key map (kbd "SPC") #'org-agent-select-toggle-and-next)
    (define-key map (kbd "a") #'org-agent-select-toggle-mark-all)
    (define-key map (kbd "C-c C-c") #'org-agent-select-confirm)
    (define-key map (kbd "q") #'org-agent-select-abort)
    (define-key map (kbd "C-g") #'org-agent-select-abort)
    map)
  "Keymap for `org-agent-select-mode'.")

(define-derived-mode org-agent-select-mode special-mode "Org-Agent Select"
  "Major mode for choosing which Org entries a run processes.

Each line lists one entry: its file, TODO keyword, title and tags.
\\[org-agent-select-mark] marks the entry at point,
\\[org-agent-select-unmark] unmarks it; with an active region both act on
every entry in the region.  \\[org-agent-select-toggle-and-next] toggles
one entry and moves on, \\[org-agent-select-toggle-mark-all] toggles all
marks, \\[org-agent-select-confirm] confirms the marked entries and
\\[org-agent-select-abort] aborts the selection."
  (setq-local truncate-lines t))

(defun org-agent-select-entries (entries)
  "Let the user choose a subset of ENTRIES in a marking buffer.
ENTRIES are the alists returned by `org-agent--collect-entries'.
Return the chosen entries in their original order, or nil when the
user aborts with \\[org-agent-select-abort].  The entries themselves
are returned unchanged, including their Org markers."
  (let ((buffer (get-buffer-create org-agent-select-buffer-name))
        result)
    (with-current-buffer buffer
      (org-agent-select-mode)
      (setq org-agent--select-entries entries
            org-agent--select-marked nil
            org-agent--select-result nil)
      (org-agent--select-render))
    (pop-to-buffer buffer)
    (message "org-agent: mark entries with m, C-c C-c to confirm, q to abort")
    (unwind-protect
        (recursive-edit)
      (setq result org-agent--select-result)
      (let ((window (get-buffer-window buffer t)))
        (when (window-live-p window)
          (quit-window nil window)))
      (kill-buffer buffer))
    result))

;;;; Commands

(defun org-agent--resolve-directory (&optional file)
  "Return the working directory for the agent shell.
When FILE is non-nil, prefer its directory over the derived one;
`org-agent-working-directory' still takes precedence over everything."
  (cond
   (org-agent-working-directory
    (expand-file-name org-agent-working-directory))
   (file
    (file-name-directory (expand-file-name file)))
   (t
    (funcall org-agent-working-directory-function))))

(defun org-agent--start-with-entries (entries &optional directory)
  "Start a run over ENTRIES, a list of entry data alists.
When DIRECTORY is nil, derive it with `org-agent--resolve-directory'.
This is the common entry point for both the file-scanning commands and
`org-agent-run-at-point'; it never selects or filters ENTRIES."
  (when org-agent--run
    (user-error "org-agent: a run is already in progress; use org-agent-abort"))
  (if (null entries)
      (message "org-agent: no entries to process")
    (let ((run (org-agent--run-make
                :entries entries
                :directory (or directory (org-agent--resolve-directory)))))
      (setq org-agent--run run)
      (org-agent--log "%d %s entries queued"
                      (length entries) org-agent-todo-keyword)
      (condition-case err
          (org-agent--start-shell run)
        (error
         (setq org-agent--run nil)
         (signal (car err) (cdr err))))
      ;; The shell may already be initialized by the time we subscribe.
      (org-agent--maybe-begin run)
      run)))

(defun org-agent--start (files)
  "Start a run over entries found in FILES, a list of Org file names.
Collect all matching entries first, then let the internal
`org-agent--select-entries-function' choose the subset to process."
  (when org-agent--run
    (user-error "org-agent: a run is already in progress; use org-agent-abort"))
  (let* ((entries (org-agent--collect-entries files))
         (selected (if org-agent--select-entries-function
                       (funcall org-agent--select-entries-function entries)
                     entries)))
    (cond
     ((null entries)
      (message "org-agent: no %s entries found in %d file(s)"
               org-agent-todo-keyword (length files)))
     ((not (and (listp selected) selected))
      (message "org-agent: no entries selected"))
     (t
      (org-agent--start-with-entries selected)))))

;;;###autoload
(defun org-agent-run (&optional files select)
  "Process `org-agent-todo-keyword' entries found in FILES.

When FILES is nil, scan `org-agent-files-function', which defaults to
`org-agenda-files'.  This works from any buffer; the current buffer
does not have to be in Org mode.

With one \\[universal-argument] prefix, list every collected entry in a
marking buffer and process only the ones you choose.  With two prefixes
(\\[universal-argument] \\[universal-argument]), prompt for an agent
configuration before starting instead."
  (interactive
   (let* ((choose-agent (>= (prefix-numeric-value current-prefix-arg) 16))
          (select (and current-prefix-arg (not choose-agent))))
     (when choose-agent
       (let ((designator (agent-shell-select-config
                          :prompt "org-agent agent: ")))
         (setq org-agent-agent-config
               (map-elt designator :identifier))))
     (list nil select)))
  (let ((org-agent--select-entries-function
         (and select #'org-agent-select-entries)))
    (org-agent--start (or files (funcall org-agent-files-function)))))

;;;###autoload
(defun org-agent-run-at-point ()
  "Process only the Org entry at point.
Point may be anywhere in the entry; it is moved to the enclosing heading
to read the data.  Unlike `org-agent-run', this ignores
`org-agent-todo-keyword', `org-agent-files-function' and the selection
buffer: the entry at point is the one that gets processed.  The agent
shell uses that entry's file directory unless `org-agent-working-directory'
is set."
  (interactive)
  (unless (derived-mode-p 'org-mode)
    (user-error "org-agent: this command needs an Org buffer"))
  (when (org-before-first-heading-p)
    (user-error "org-agent: point is before the first heading"))
  (let* ((entry (org-agent-entry-data))
         (file (map-elt entry :file))
         (directory (and (file-name-absolute-p file) file)))
    (org-agent--start-with-entries
     (list entry)
     (org-agent--resolve-directory directory))))

;;;###autoload
(defun org-agent-abort ()
  "Stop the active org-agent run."
  (interactive)
  (unless org-agent--run
    (user-error "org-agent: no run in progress"))
  (setf (org-agent--run-aborted org-agent--run) t)
  (org-agent--finish org-agent--run)
  (message "org-agent: aborted"))

(provide 'org-agent)

;;; org-agent.el ends here
