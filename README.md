# org-agent

Hands Org TODO entries to [agent-shell](https://github.com/xenodium/agent-shell). Scans your agenda files, asks the agent per entry to judge the task and propose what it would do, then asks **you** twice: once whether the proposal may be written into the Org file, and once whether the agent may act on it at all. Nothing is ever written to your files without your approval.

Works from any buffer. Requires Emacs 29.1+, Org 9.6+, agent-shell 0.89.1+.

## How a run goes

For every entry carrying `org-agent-todo-keyword`:

1. **Assess.** The agent is asked to judge the task and write a suggestion. It is told not to do the work. Nothing is written to your file.
2. **Write decision.** A preview buffer shows the exact drawer text that would be written, as a diff against what is there now, plus any TODO and tag change. You choose:
   |Key|Effect                                                    |
   |---|----------------------------------------------------------|
   |`y`|Write everything shown                                    |
   |`e`|Edit the text first (`C-c C-c` accept, `C-c C-k` cancel), then write|
   |`s`|Write the drawer only, leave TODO and tags alone          |
   |`n`|Write nothing for this entry                              |
   |`q`|Write nothing and stop the run                            |
3. **Execute decision.** Only for entries the agent judged simple. A preview shows the exact prompt that would be sent. You choose `y` (let it act), `n` (do not act) or `q` (stop the run). Declining leaves the file untouched.
4. **Result write decision.** After an approved execution, the result goes through the same write preview as step 2. The `agent_done` tag and the `AIDO` state are applied along with that approved write; they are not asked about separately.

Failures and timeouts are reported in `*org-agent*` only. Nothing is written for them.

## Commands

|Command          |Description                                                                                                                                |
|-----------------|-------------------------------------------------------------------------------------------------------------------------------------------|
|`org-agent-run`  |Process every entry carrying `org-agent-todo-keyword` in the files returned by `org-agent-files-function`. With `C-u`, pick an agent first.|
|`org-agent-abort`|Stop the active run.                                                                                                                       |
|`org-agent-log`  |Show the `*org-agent*` progress buffer.                                                                                                    |

One run at a time, processed sequentially.

## Setup

```elisp
(use-package org-agent
  :commands (org-agent-run org-agent-abort org-agent-log)

  :bind (("C-c a r" . org-agent-run)
         ("C-c a k" . org-agent-abort)
         ("C-c a l" . org-agent-log))

  :custom
  ;; Function of no arguments returning the Org files to scan.
  ;; #'org-agenda-files is the default; narrow it with e.g.
  ;; (lambda () (list "/home/me/notes/inbox.org"))
  (org-agent-files-function #'org-agenda-files)

  ;; TODO state marking entries to process.  Must be a valid state in the
  ;; scanned files, declared via #+TODO: or org-todo-keywords.
  (org-agent-todo-keyword "WISH")

  ;; TODO state set on entries handled automatically.  nil = leave untouched.
  (org-agent-done-keyword "AIDO")

  ;; Agent to use.  nil follows agent-shell-preferred-agent-config; also accepts
  ;; an identifier symbol such as 'claude-code, a full config alist, or a
  ;; function returning one.
  (org-agent-agent-config nil)

  ;; Tool permission policy for the background shell.  nil asks for every tool
  ;; call.  #'agent-shell-permission-allow-always runs unattended, letting the
  ;; agent read and write your files.
  (org-agent-permission-function nil)

  ;; Called with a change plist; must return 'apply, 'apply-sections, 'skip or
  ;; 'quit.  Anything else counts as 'skip, so a broken confirm function can
  ;; never cause a write.
  (org-agent-write-confirm-function #'org-agent-confirm-write-default)

  ;; Same contract, for the separate "may the agent act" decision.
  (org-agent-execute-confirm-function #'org-agent-confirm-execute-default)

  ;; Seconds to wait for one agent turn, applied per turn.
  (org-agent-timeout 600)

  ;; non-nil shows the background shell buffer instead of hiding it.
  (org-agent-display-shell nil)

  ;; Tag added to entries handled automatically; tagged entries are skipped on
  ;; later runs.  nil disables both.  Org tags cannot contain hyphens.
  (org-agent-processed-tag "agent_done")

  ;; Org drawer holding suggestions and results.  nil disables write-back.
  (org-agent-result-drawer "ORG_AGENT")

  ;; Called with a message string when a run finishes.  nil stays quiet.
  (org-agent-notify-function #'message)

  ;; Name of the progress buffer.
  (org-agent-log-buffer-name "*org-agent*")

  ;; Name of the buffer showing a change before it is written.
  (org-agent-preview-buffer-name "*org-agent preview*")

  :config
  ;; Functions cannot be set through :custom.
  ;; org-agent-skip-function takes the entry data alist (:marker :title :todo
  ;; :level :path :properties :body :tags :file) and returns non-nil to skip.
  (setq org-agent-skip-function
        (lambda (entry)
          (member "noagent" (map-elt entry :tags))))

  ;; Function returning the agent's working directory.
  (setq org-agent-working-directory-function
        #'org-agent-default-working-directory)

  ;; org-agent-assessment-prompt and org-agent-execution-prompt accept the
  ;; placeholders %title% %body% %properties% %file% %path% %suggestion%.
  ;; Keep the "ORG-AGENT-SIMPLE: yes|no" line when editing them: when
  ;; org-agent-simple-regexp does not match, the entry counts as not simple and
  ;; the execute decision is never offered for it.
  ;; (setq org-todo-keywords
  ;;       '((sequence "WISH" "TODO" "|" "AIDO" "DONE" "CANCELED")))
  )
```
