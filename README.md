# org-agent

Hands Org TODO entries to [agent-shell](https://github.com/xenodium/agent-shell). Scans your agenda files, asks the agent per entry to judge the task and propose what it would do, then asks **you** twice: once whether the proposal may be written into the Org file, and once whether the agent may act on it at all. Nothing is ever written to your files without your approval.

Works from any buffer. Requires Emacs 29.1+, Org 9.6+, agent-shell 0.89.1+.

## How a run goes

`org-agent-run` first collects every entry carrying `org-agent-todo-keyword`
in the scanned files. By default all of them are processed. With `C-u`
(`M-x org-agent-run` with one prefix), a `*org-agent select*` buffer lists
every entry (file, TODO, title, tags) and lets you mark the ones to
process.

|Key                 |Effect                                                        |
|--------------------|--------------------------------------------------------------|
|`m`                 |Mark the entry at point, or all entries in the active region  |
|`u`                 |Unmark the entry at point, or all entries in the active region|
|`SPC`               |Toggle the mark and move to the next one                      |
|`a`                 |Toggle all marks: mark all, or clear all if all are marked    |
|`RET` (or `C-c C-c`)|Process the marked entries                                    |
|`q` / `C-g`         |Abort without processing anything                             |

`org-agent-run-at-point` skips the scan and the selection buffer: from an
Org buffer it processes only the entry at point, whatever its TODO state.

For every selected entry:

1. **Plan.** The agent is asked how it would implement the task: what it would change, what it needs from you, what could go wrong. It is told not to change anything yet. Nothing is written to your file.
2. **Write decision.** A preview buffer shows the exact drawer text that would be written in Org syntax with syntax highlighting, as a diff against what is there now (added lines green, removed lines red), plus any TODO and tag change. You choose:
   
|Key|Effect                                                              |
|---|--------------------------------------------------------------------|
|`y`|Write everything shown                                              |
|`e`|Edit the text first (`C-c C-c` accept, `C-c C-k` cancel), then write|
|`c`|Chat with the agent to refine the generated content, then decide    |
|`s`|Write the drawer only, leave TODO and tags alone                    |
|`n`|Write nothing for this entry                                        |
|`q`|Write nothing and stop the run                                      |

   The preview buffer is read-only and wraps long lines at word boundaries. Pressing `q` in it quits its window; at the decision prompt `q` also stops the run and closes the preview.
   With `c`, a `*org-agent chat*` buffer opens a conversation in place of
   the minibuffer. The transcript is read-only; type feedback in the
   editable "Your message" section at the bottom and press `RET` to send
   it to the agent. The reply is streamed into an "Agent (streaming)"
   section chunk by chunk while the agent works, so you can watch it
   arrive; when the turn ends the streaming section is replaced by the
   finished reply and the new current content.

|Key              |Effect                                                           |
|-----------------|-----------------------------------------------------------------|
|`RET`            |Send the message; on an empty message, accept the current content|
|`C-c C-c`        |Accept the current content as the final result                   |
|`C-c C-s`        |Show the agent shell buffer, to see what the agent is doing      |
|`C-c C-k` / `C-g`|Cancel the conversation                                          |

   You can keep sending messages to refine the content further. The
   accepted final reply becomes the drawer content (TODO and tags stay as
   previewed). The change returns to the preview, where you can chat
   again, edit, write, or decline. Nothing is written to the Org file
   until you approve it at this same decision.
3. **Execute decision.** Every entry gets this decision — nothing is classified as too hard, you simply decline the ones you do not want run. A preview shows the exact prompt that would be sent. You choose `y` (let it act), `n` (do not act) or `q` (stop the run). Declining leaves the file untouched.
4. **Result write decision.** After an approved execution, the outcome replaces the drawer content and goes through the same write preview as step 2. The `agent_done` tag and the `AIDO` state are applied along with that approved write; they are not asked about separately.

The drawer holds one section, `Result`: the agent's plan, the outcome of an execution and an accepted refinement are all the same thing, so there is only one piece of content per entry.

Failures and timeouts are reported in `*org-agent*` only. Nothing is written for them. A turn that times out or fails is abandoned: its late events are dropped and the next turn starts from a fresh shell, so a reply can never be attributed to the wrong entry. If the shell buffer is killed, the run stops.

Approved writes modify the Org **buffer** and leave it unsaved, so nothing reaches disk until you save it yourself. Set `org-agent-save-function` to `#'save-buffer` for an unattended run that writes to disk immediately.

## Commands

|Command                   |Description                                                                                                                               |
|--------------------------|------------------------------------------------------------------------------------------------------------------------------------------|
|`org-agent-run`           |Process matching entries in the files returned by `org-agent-files-function`. `C-u` selects which entries; `C-u C-u` picks an agent first.|
|`org-agent-select-entries`|Interactive marking buffer used by `C-u org-agent-run` to choose a subset of collected entries.                                           |
|`org-agent-run-at-point`  |Process only the Org entry at point (from an Org buffer), ignoring the TODO keyword and file scan.                                        |
|`org-agent-abort`         |Stop the active run.                                                                                                                      |
|`org-agent-log`           |Show the `*org-agent*` progress buffer.                                                                                                   |

One run at a time, processed sequentially.

## Setup

```elisp
(use-package org-agent
  :commands (org-agent-run org-agent-run-at-point org-agent-abort org-agent-log)

  :bind (("C-c a r" . org-agent-run)
         ("C-c a p" . org-agent-run-at-point)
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

  ;; Tool permission policy for execution turns.  nil asks for every tool
  ;; call: the prompt blocks the turn, so org-agent pops the shell buffer to
  ;; let you answer it.  #'agent-shell-permission-allow-always runs
  ;; unattended, letting the agent read and write your files.
  (org-agent-permission-function nil)

  ;; Tool permission policy for planning and chat turns.  The default denies
  ;; every tool call, so a plan or a refinement is written from the entry in
  ;; the prompt alone; otherwise the agent reads the Org file and drags other
  ;; entries into the conversation.  nil uses org-agent-permission-function.
  (org-agent-plan-permission-function #'org-agent-deny-tools)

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

  ;; Org drawer holding the generated content.  nil disables write-back.
  (org-agent-result-drawer "ORG_AGENT")

  ;; Called with the Org buffer after an approved write.  nil leaves the
  ;; buffer modified and unsaved; #'save-buffer writes it to disk at once.
  (org-agent-save-function nil)

  ;; Called with a message string when a run finishes.  nil stays quiet.
  (org-agent-notify-function #'message)

  ;; Log every agent-shell event and turn state change to *org-agent*.
  ;; Turn this on when a run seems stuck to see what it is waiting for.
  (org-agent-debug nil)

  ;; Seconds after sending before checking the agent kept the prompt.
  ;; agent-shell reports no failure for a rejected prompt, so this turns
  ;; a silent hang into a failed turn.  nil disables the check.
  (org-agent-response-check-delay 3)

  ;; Start a fresh agent shell for every refinement turn.  Some agents
  ;; drop a follow-up prompt on an existing session silently; the refine
  ;; prompt carries the task, content and history, so this only costs
  ;; start-up time.  nil keeps refining on the same session.
  (org-agent-chat-fresh-shell t)

  ;; Name of the progress buffer.
  (org-agent-log-buffer-name "*org-agent*")

  ;; Name of the buffer showing a change before it is written.
  (org-agent-preview-buffer-name "*org-agent preview*")

  ;; Name of the buffer showing the chat used to refine generated content.
  (org-agent-chat-buffer-name "*org-agent chat*")

  ;; Name of the buffer listing entries to choose from.
  (org-agent-select-buffer-name "*org-agent select*")

  ;; Working directory for the agent shell.  nil uses the directory of the
  ;; first file returned by org-agent-files-function (agenda files by default);
  ;; set a path to always use that directory instead.
  (org-agent-working-directory nil)

  :config
  ;; Functions cannot be set through :custom.
  ;; Entry selection is a prefix, not a setting: `C-u org-agent-run' opens
  ;; the marking buffer; `C-u C-u org-agent-run' picks an agent first.

  ;; org-agent-skip-function takes the entry data alist (:marker :title :todo
  ;; :level :path :properties :body :tags :file) and returns non-nil to skip.
  (setq org-agent-skip-function
        (lambda (entry)
          (member "noagent" (map-elt entry :tags))))

  ;; Advanced: function returning the agent's working directory.  Ignored when
  ;; org-agent-working-directory is non-nil.
  (setq org-agent-working-directory-function
        #'org-agent-default-working-directory)

  ;; org-agent-assessment-prompt and org-agent-execution-prompt accept the
  ;; placeholders %title% %body% %properties% %file% %path% %suggestion%.
  ;; org-agent-refine-prompt is used by the `c` chat option and additionally
  ;; accepts %current% (the current generated text), %history% (earlier
  ;; exchanges) and %feedback% (the user's message).  The accepted final
  ;; reply becomes the drawer content you review again before deciding to
  ;; write.
  ;; The prompts ask for a plan and then for the implementation; there is no
  ;; "simple or not" verdict to keep when editing them.
  ;; (setq org-todo-keywords
  ;;       '((sequence "WISH" "TODO" "|" "AIDO" "DONE" "CANCELED")))
  )
```
