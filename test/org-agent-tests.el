;;; org-agent-tests.el --- ERT tests for org-agent -*- lexical-binding: t; -*-

;; Author: zfc
;; Package-Requires: ((emacs "29.1") (org "9.6") (agent-shell "0.89.1"))

;;; Commentary:

;; ERT tests for org-agent.  They exercise the pure logic and the
;; interactive flows with the command loop stubbed out, so they need
;; neither a real agent nor a real Org file.
;;
;; Run them from the repository root:
;;
;;   emacs -Q --batch -L . -l test/org-agent-tests.el \
;;         -f ert-run-tests-batch-and-exit
;;
;; Or interactively: M-x load-file RET test/org-agent-tests.el RET, then
;; M-x ert RET t RET.
;;
;; Every test resets `org-agent--run' and kills the buffers it created,
;; so tests are independent and can run in any order.

;;; Code:

(require 'ert)
(require 'org)
(require 'org-agent)

(defmacro org-agent-tests--with-clean-state (&rest body)
  "Run BODY with org-agent globals reset and test buffers cleaned up."
  (declare (indent 0) (debug t))
  `(let ((org-agent--run nil))
     (unwind-protect
         (progn ,@body)
       (setq org-agent--run nil)
       (dolist (name (list org-agent-chat-buffer-name
                           org-agent-select-buffer-name
                           org-agent-preview-buffer-name
                           "*org-agent edit*"))
         (when-let* ((buffer (get-buffer name)))
           (kill-buffer buffer))))))

;;;; Prompt construction

(ert-deftest org-agent-test-expand-preserves-backslashes ()
  "Placeholders are inserted verbatim, without doubling backslashes."
  (let* ((entry (list :title "t" :body "C:\\path\\to x" :properties nil
                      :path '("t")))
         (out (org-agent--expand "B:%body%" entry)))
    (should (equal out (concat "B:" (map-elt entry :body))))))

(ert-deftest org-agent-test-turn-text-is-repeatable ()
  "Reading the accumulated text twice must return the same text."
  (org-agent-tests--with-clean-state
   (let ((run (org-agent--run-make :phase 'assess :inflight t)))
     (setf (org-agent--run-text run) (list "third" "second" "first"))
     (should (equal (org-agent--turn-text run) "firstsecondthird"))
     (should (equal (org-agent--turn-text run) "firstsecondthird")))))

(ert-deftest org-agent-test-debug-logging-uses-every-argument ()
  "Debug lines must format all their arguments, never signal."
  (let ((lines nil))
    (let ((org-agent-debug t))
      (cl-letf (((symbol-function 'org-agent--log)
                 (lambda (fmt &rest args)
                   (push (apply #'format-message fmt args) lines))))
        (org-agent--debug "a %s b %s c %s" 1 2 3)))
    (should (equal (car lines) "[debug] a 1 b 2 c 3"))))

(ert-deftest org-agent-test-debug-logging-does-not-break-events ()
  "Turning on debugging must not make event handling fail."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight t))
          (finished nil)
          (assessed nil))
     (let ((org-agent-debug t))
       (cl-letf (((symbol-function 'org-agent--finish)
                  (lambda (_run) (setq finished t)))
                 ((symbol-function 'org-agent--after-assessment)
                  (lambda (&rest _) (setq assessed t))))
         (org-agent--on-event run (list :event 'agent-message-chunk
                                        :data (list :text-chunk "hi")))
         (org-agent--on-event run (list :event 'turn-complete))))
     (should assessed)
     (should (null finished)))))

(ert-deftest org-agent-test-log-buffer-is-read-only ()
  "The log buffer is read-only, and logging still appends to it."
  (let ((buffer (org-agent--log-buffer)))
    (unwind-protect
        (with-current-buffer buffer
          (should buffer-read-only)
          (let ((before (point-max)))
            (org-agent--log "test line %d" 1)
            (should (> (point-max) before))))
      (kill-buffer buffer))))

(ert-deftest org-agent-test-dropped-prompt-fails-turn ()
  "A prompt the agent dropped without answering fails the turn."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'refine :inflight t))
          (request (list 'session-prompt))
          (failed nil))
     (cl-letf (((symbol-function 'org-agent--active-requests)
                (lambda (_run) (list (list 'other-request))))
               ((symbol-function 'org-agent--turn-failed)
                (lambda (_run reason) (setq failed reason))))
       (org-agent--check-prompt run request))
     (should (string-match-p "dropped the prompt" failed)))))

(ert-deftest org-agent-test-kept-prompt-does-not-fail ()
  "A prompt agent-shell still tracks, or one that already got a reply,
is left alone."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'refine :inflight t))
          (request (list 'session-prompt))
          (failed nil))
     (cl-letf (((symbol-function 'org-agent--active-requests)
                (lambda (_run) (list request)))
               ((symbol-function 'org-agent--turn-failed)
                (lambda (_run reason) (setq failed reason))))
       (org-agent--check-prompt run request)
       (setf (org-agent--run-text run) (list "chunk"))
       (cl-letf (((symbol-function 'org-agent--active-requests)
                  (lambda (_run) nil)))
         (org-agent--check-prompt run request)))
     (should (null failed)))))

;;;; Turn identity and stale events

(ert-deftest org-agent-test-stale-events-are-dropped ()
  "No event of an abandoned turn may reach a later entry."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight t))
          (called nil))
     (setf (org-agent--run-stale run) t)
     (cl-letf (((symbol-function 'org-agent--after-assessment)
                (lambda (&rest _) (setq called t))))
       (org-agent--on-event run (list :event 'agent-message-chunk
                                      :data (list :text-chunk "x")))
       (org-agent--on-event run (list :event 'turn-complete))
       (should (null called))
       (should (null (org-agent--run-text run)))))))

(ert-deftest org-agent-test-late-turn-complete-is-dropped ()
  "A turn-complete without a turn in flight is stale and ignored."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight nil))
          (called nil))
     (cl-letf (((symbol-function 'org-agent--after-assessment)
                (lambda (&rest _) (setq called t))))
       (org-agent--turn-finished run)
       (should (null called))))))

(ert-deftest org-agent-test-timeout-abandons-turn-and-restarts-shell ()
  "A failed turn is abandoned and the next send starts a fresh shell."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight t))
          (restarted nil)
          (sent nil))
     (cl-letf (((symbol-function 'org-agent--advance) (lambda (_run) nil))
               ((symbol-function 'org-agent--restart-shell)
                (lambda (r)
                  (setq restarted t)
                  (setf (org-agent--run-stale r) nil)
                  t))
               ((symbol-function 'org-agent--shell-ready-p) (lambda (_run) t))
               ((symbol-function 'org-agent--send-now)
                (lambda (_run prompt) (setq sent prompt))))
       (org-agent--turn-failed run "timed out")
       (should (org-agent--run-stale run))
       (should (null (org-agent--run-inflight run)))
       (org-agent--send run "next prompt")
       (should restarted)
       (should (equal sent "next prompt"))))))

(ert-deftest org-agent-test-deferred-prompt-drops-early-events ()
  "A prompt waiting for a fresh shell cannot be finished early, and it
cannot wait forever: the turn timer is armed while it is deferred."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight t :stale t))
          (restarted nil)
          (sent nil))
     (cl-letf (((symbol-function 'org-agent--restart-shell)
                (lambda (r)
                  (setq restarted t)
                  (setf (org-agent--run-stale r) nil
                        (org-agent--run-shell r)
                        (generate-new-buffer " *org-agent-tests-shell*"))
                  t))
               ((symbol-function 'org-agent--shell-ready-p) (lambda (_r) nil))
               ((symbol-function 'org-agent--send-prompt)
                (lambda (prompt) (push prompt sent))))
       (unwind-protect
           (progn
             (org-agent--send run "deferred")
             (should restarted)
             (should (org-agent--run-inflight run))
             (should (org-agent--run-pending-prompt run))
             (should (org-agent--run-timer run))
             (org-agent--on-event run (list :event 'turn-complete))
             (should (org-agent--run-pending-prompt run))
             (org-agent--turn-failed run "timed out")
             (should (org-agent--run-stale run)))
         (when (buffer-live-p (org-agent--run-shell run))
           (kill-buffer (org-agent--run-shell run))))))))

(ert-deftest org-agent-test-permission-request-shows-shell ()
  "A permission prompt that blocks the turn must become visible."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'execute :inflight t
                                    :shell (generate-new-buffer
                                            " *org-agent-tests-shell*")))
          (shown nil))
     (unwind-protect
         (let ((org-agent-permission-function nil))
           (cl-letf (((symbol-function 'pop-to-buffer)
                      (lambda (buffer) (setq shown (buffer-name buffer)))))
             (org-agent--on-event run (list :event 'permission-request
                                            :data nil))
             (should (equal shown (buffer-name (org-agent--run-shell run))))))
       (kill-buffer (org-agent--run-shell run))))))

(ert-deftest org-agent-test-plan-turns-deny-tools ()
  "Planning and refining turns deny tools; execution turns do not."
  (org-agent-tests--with-clean-state
   (let ((run (org-agent--run-make :phase 'assess)))
     (setf (org-agent--run-phase run) 'assess)
     (should (eq (org-agent--permission-responder run)
                 #'org-agent-deny-tools))
     (setf (org-agent--run-phase run) 'refine)
     (should (eq (org-agent--permission-responder run)
                 #'org-agent-deny-tools))
     (let ((org-agent-permission-function #'ignore))
       (setf (org-agent--run-phase run) 'execute)
       (should (eq (org-agent--permission-responder run) #'ignore))
       (setf (org-agent--run-phase run) 'assess)
       (should (eq (org-agent--permission-responder run)
                   #'org-agent-deny-tools)))
     (let ((org-agent-plan-permission-function nil)
           (org-agent-permission-function #'ignore))
       (setf (org-agent--run-phase run) 'assess)
       (should (eq (org-agent--permission-responder run) #'ignore))))))

(ert-deftest org-agent-test-deny-tools-refuses-the-call ()
  "The default plan responder picks a reject option and answers with it."
  (let ((answered nil))
    (should (org-agent-deny-tools
             (list (cons :options
                         (list (list (cons :kind "allow_once")
                                     (cons :option-id "allow"))
                               (list (cons :kind "reject_once")
                                     (cons :option-id "deny"))))
                   (cons :respond (lambda (id) (setq answered id) t)))))
    (should (equal answered "deny")))
  (let ((answered nil))
    (should-not (org-agent-deny-tools
                 (list (cons :options
                             (list (list (cons :kind "allow_once")
                                         (cons :option-id "allow"))))
                       (cons :respond (lambda (id) (setq answered id) t)))))
    (should (null answered))))

(ert-deftest org-agent-test-finish-unblocks-open-chat ()
  "Finishing a run tells an open conversation, so it stops waiting."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight t))
          (delivered :none))
     (setf (org-agent--run-refine-callback run)
           (lambda (text) (setq delivered text)))
     (cl-letf (((symbol-function 'org-agent--log) (lambda (&rest _) nil))
               (org-agent-notify-function nil))
       (org-agent--finish run))
     (should (null delivered))
     (should (null (org-agent--run-refine-callback run))))))

;;;; Event handling robustness

(ert-deftest org-agent-test-handler-error-fails-inflight-turn ()
  "A handler error fails the turn that is in flight."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight t))
          (failed nil))
     (cl-letf (((symbol-function 'org-agent--dispatch-event)
                (lambda (&rest _) (error "boom")))
               ((symbol-function 'org-agent--turn-failed)
                (lambda (_run reason) (setq failed reason))))
       (org-agent--on-event run (list :event 'turn-complete))
       (should (string-match-p "boom" failed))))))

(ert-deftest org-agent-test-handler-error-without-turn-stops-run ()
  "A handler error outside a turn stops the run instead of stalling it."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight nil))
          (finished nil))
     (cl-letf (((symbol-function 'org-agent--dispatch-event)
                (lambda (&rest _) (error "boom")))
               ((symbol-function 'org-agent--finish)
                (lambda (_run) (setq finished t))))
       (org-agent--on-event run (list :event 'turn-complete))
       (should finished)))))

(ert-deftest org-agent-test-shell-cleanup-stops-run ()
  "A killed shell buffer stops the run rather than advancing it."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess :inflight t))
          (finished nil))
     (cl-letf (((symbol-function 'org-agent--finish)
                (lambda (_run) (setq finished t))))
       (org-agent--on-event run (list :event 'clean-up))
       (should finished)))))

(ert-deftest org-agent-test-process-next-skips-dead-marker-entries ()
  "An entry whose marker has no buffer is skipped, not processed."
  (org-agent-tests--with-clean-state
   (let* ((buf (generate-new-buffer " *org-agent-tests-alive*"))
          (alive (with-current-buffer buf (point-marker)))
          (run (org-agent--run-make
                :entries (list (list :title "dead" :marker (make-marker))
                               (list :title "alive" :marker alive))
                :index 0))
          (assessed nil))
     (unwind-protect
         (cl-letf (((symbol-function 'org-agent--send)
                    (lambda (_run prompt) (setq assessed prompt))))
           (org-agent--process-next run)
           (should (equal (org-agent--run-index run) 1))
           (should (equal (map-elt (org-agent--run-current run) :title)
                          "alive")))
       (kill-buffer buf))
     (should (string-match-p "alive" assessed)))))

;;;; Phases

(ert-deftest org-agent-test-every-entry-gets-the-execute-decision ()
  "Nothing is classified as too hard: the execute decision is always offered."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess))
          (entry (list :title "T" :file "f.org" :body ""
                       :properties nil :path '("T")))
          (asked nil)
          (text nil))
     (setf (org-agent--run-current run) entry)
     (cl-letf (((symbol-function 'org-agent--decide-write)
                (lambda (_run change)
                  (setq text (map-elt change :text))
                  'skip))
               ((symbol-function 'org-agent--confirm-and-execute)
                (lambda (_run) (setq asked t))))
       (org-agent--after-assessment run "  a plan  \n"))
     (should asked)
     (should (equal text "a plan")))))

;;;; Writing

(ert-deftest org-agent-test-apply-safely-reports-failure ()
  "A failing write is logged and reported, never signaled."
  (org-agent-tests--with-clean-state
   (let ((change (list :entry (list :title "T") :sections nil)))
     (cl-letf (((symbol-function 'org-agent--apply)
                (lambda (&rest _) (error "read-only"))))
       (should (null (org-agent--apply-safely change)))))))

(ert-deftest org-agent-test-apply-calls-save-function ()
  "`org-agent-save-function' receives the buffer that was written."
  (org-agent-tests--with-clean-state
   (let* ((buffer (generate-new-buffer " *org-agent-tests-save*"))
          (saved nil))
     (unwind-protect
         (with-current-buffer buffer
           (insert "* WISH x\n")
           (org-mode)
           (let* ((entry (org-agent-entry-data))
                  (change (org-agent--make-change entry :text "s")))
             (let ((org-agent-save-function
                    (lambda (buf) (setq saved (buffer-name buf)))))
               (org-agent--apply change))
             (should (equal saved (buffer-name buffer)))))
       (kill-buffer buffer)))))

;;;; Refinement conversation

(ert-deftest org-agent-test-chat-final-reply-becomes-content ()
  "The accepted final reply becomes the drawer content."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess))
          (org-agent--run run)
          (entry (list :title "T" :file "f.org" :body ""
                       :properties nil :path '("T")))
          (change (org-agent--make-change entry :text "old suggestion"))
          (result nil))
     (let ((org-agent-chat-fresh-shell nil))
       (cl-letf (((symbol-function 'org-agent--send-now)
                  (lambda (_run _prompt) nil))
                 ((symbol-function 'recursive-edit)
                  (lambda ()
                    (with-current-buffer (get-buffer org-agent-chat-buffer-name)
                      (goto-char org-agent--chat-input-marker)
                      (insert "make it shorter")
                      (org-agent-chat-send)
                      (org-agent--chat-on-reply (current-buffer) run "revised")
                      (org-agent-chat-accept))))
                 ((symbol-function 'exit-recursive-edit) (lambda () nil)))
         (setq result (org-agent--refine-change change))))
     (should (equal (map-elt result :text) "revised"))
     (should (equal (map-elt result :sections)
                    (list (cons org-agent--section-name "revised"))))
     (should (eq (org-agent--run-phase run) 'assess))
     (should (null (org-agent--run-refine-callback run))))))

(ert-deftest org-agent-test-chat-turn-uses-fresh-shell ()
  "By default a refinement turn asks for a fresh shell."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess))
          (org-agent--run run)
          (entry (list :title "T" :file "f.org" :body ""
                       :properties nil :path '("T")))
          (change (org-agent--make-change entry :text "old"))
          (stale-at-send nil)
          (prompt nil))
     (cl-letf (((symbol-function 'org-agent--send)
                (lambda (r text)
                  (setq stale-at-send (org-agent--run-stale r)
                        prompt text)))
               ((symbol-function 'recursive-edit)
                (lambda ()
                  (with-current-buffer (get-buffer org-agent-chat-buffer-name)
                    (goto-char org-agent--chat-input-marker)
                    (insert "shorter")
                    (org-agent-chat-send)
                    (org-agent-chat-cancel))))
               ((symbol-function 'exit-recursive-edit) (lambda () nil)))
       (org-agent--refine-change change))
     (should stale-at-send)
     (should (string-match-p "shorter" prompt)))))

(ert-deftest org-agent-test-chat-buffer-is-closed-after-session ()
  "Ending a conversation leaves no chat buffer behind."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess))
          (org-agent--run run)
          (entry (list :title "T" :file "f.org" :body ""
                       :properties nil :path '("T")))
          (change (org-agent--make-change entry :text "old")))
     (cl-letf (((symbol-function 'org-agent--send) (lambda (&rest _) nil))
               ((symbol-function 'recursive-edit)
                (lambda ()
                  (with-current-buffer (get-buffer org-agent-chat-buffer-name)
                    (should (eq major-mode 'org-agent-chat-mode))
                    (org-agent-chat-cancel))))
               ((symbol-function 'exit-recursive-edit) (lambda () nil)))
       (org-agent--refine-change change))
     (should (null (get-buffer org-agent-chat-buffer-name))))))

(ert-deftest org-agent-test-reply-is-streamed-into-the-buffer ()
  "Chunks show up in the chat buffer while the turn is still pending."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make
                :phase 'assess
                :shell (generate-new-buffer " *org-agent-tests-shell*")))
          (org-agent--run run)
          (entry (list :title "T" :file "f.org" :body ""
                       :properties nil :path '("T")))
          (change (org-agent--make-change entry :text "old"))
          (streamed nil)
          (after-reply nil))
     (unwind-protect
         (let ((org-agent-chat-fresh-shell nil))
           (cl-letf (((symbol-function 'org-agent--send-prompt)
                      (lambda (_prompt) nil))
                     ((symbol-function 'recursive-edit)
                      (lambda ()
                        (with-current-buffer (get-buffer
                                              org-agent-chat-buffer-name)
                          (goto-char org-agent--chat-input-marker)
                          (insert "shorter")
                          (org-agent-chat-send)
                          (org-agent--on-event
                           run (list :event 'agent-message-chunk
                                     :data (list :text-chunk "Hel")))
                          (org-agent--on-event
                           run (list :event 'agent-message-chunk
                                     :data (list :text-chunk "lo")))
                          (setq streamed
                                (buffer-substring-no-properties
                                 (point-min) (point-max)))
                          (org-agent--on-event
                           run (list :event 'turn-complete))
                          (setq after-reply
                                (buffer-substring-no-properties
                                 (point-min) (point-max)))
                          (org-agent-chat-accept))))
                     ((symbol-function 'exit-recursive-edit) (lambda () nil)))
             (org-agent--refine-change change)))
       (when (buffer-live-p (org-agent--run-shell run))
         (kill-buffer (org-agent--run-shell run))))
     (should (string-match-p "Agent (streaming)" streamed))
     (should (string-match-p "Hello" streamed))
     ;; Once the turn is over the streaming section is gone.
     (should-not (string-match-p "Agent (streaming)" after-reply))
     (should (string-match-p "Hello" after-reply)))))

(ert-deftest org-agent-test-every-chat-turn-gets-its-reply ()
  "Every message in a conversation gets its reply, not just the first."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make
                :phase 'assess
                :shell (generate-new-buffer " *org-agent-tests-shell*")))
          (org-agent--run run)
          (entry (list :title "T" :file "f.org" :body ""
                       :properties nil :path '("T")))
          (change (org-agent--make-change entry :text "old"))
          (contents nil)
          (result nil))
     (unwind-protect
         (let ((org-agent-chat-fresh-shell nil))
           (cl-letf (((symbol-function 'org-agent--send-prompt)
                      (lambda (_prompt) nil))
                     ((symbol-function 'recursive-edit)
                      (lambda ()
                        (with-current-buffer (get-buffer
                                              org-agent-chat-buffer-name)
                          (dolist (message '("one" "two"))
                            (goto-char org-agent--chat-input-marker)
                            (insert message)
                            (org-agent-chat-send)
                            (org-agent--on-event
                             run (list :event 'agent-message-chunk
                                       :data (list :text-chunk message)))
                            (org-agent--on-event
                             run (list :event 'turn-complete))
                            (push org-agent--chat-current contents))
                          (org-agent-chat-accept))))
                     ((symbol-function 'exit-recursive-edit) (lambda () nil)))
             (setq result (org-agent--refine-change change))))
       (when (buffer-live-p (org-agent--run-shell run))
         (kill-buffer (org-agent--run-shell run))))
     (should (equal (nreverse contents) '("one" "two")))
     (should (equal (map-elt result :text) "two")))))

(ert-deftest org-agent-test-chat-finish-guards-phase-and-abandons-pending ()
  "Finishing a chat never clobbers a newer phase and abandons a reply."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'execute))
          (callback (lambda (_text) nil)))
     (with-temp-buffer
       (setq org-agent--chat-run run
             org-agent--chat-callback callback
             org-agent--chat-saved-phase 'assess
             org-agent--chat-pending t)
       (setf (org-agent--run-refine-callback run) callback)
       (cl-letf (((symbol-function 'exit-recursive-edit) (lambda () nil)))
         (org-agent-chat-finish))
       (should (eq (org-agent--run-phase run) 'execute))
       (should (org-agent--run-stale run))
       (should (null (org-agent--run-refine-callback run)))))))

(ert-deftest org-agent-test-refine-change-survives-killed-chat-buffer ()
  "Killing the chat buffer mid-conversation cancels cleanly."
  (org-agent-tests--with-clean-state
   (let* ((run (org-agent--run-make :phase 'assess))
          (org-agent--run run)
          (entry (list :title "T" :file "f.org" :body ""
                       :properties nil :path '("T")))
          (change (org-agent--make-change entry :text "s"))
          (result 'sentinel))
     (cl-letf (((symbol-function 'org-agent--send) (lambda (&rest _) nil))
               ((symbol-function 'recursive-edit)
                (lambda ()
                  (kill-buffer (get-buffer org-agent-chat-buffer-name))))
               ((symbol-function 'exit-recursive-edit) (lambda () nil)))
       (setq result (org-agent--refine-change change)))
     (should (null result))
     (should (eq (org-agent--run-phase run) 'assess))
     (should (null (org-agent--run-refine-callback run))))))

;;;; Entry selection

(ert-deftest org-agent-test-selection-confirm-keys ()
  "RET confirms the selection, and C-c C-c still does too."
  (should (eq (lookup-key org-agent-select-mode-map (kbd "RET"))
              #'org-agent-select-confirm))
  (should (eq (lookup-key org-agent-select-mode-map (kbd "C-c C-c"))
              #'org-agent-select-confirm)))

(ert-deftest org-agent-test-selection-region-marks-and-toggle-all ()
  "m marks a region, and a toggles all marks."
  (org-agent-tests--with-clean-state
   (let ((entries (list (list :file "a.org" :title "A" :tags nil)
                        (list :file "b.org" :title "B" :tags nil)
                        (list :file "c.org" :title "C" :tags nil)))
         (transient-mark-mode t))
     (with-temp-buffer
       (org-agent-select-mode)
       (setq org-agent--select-entries entries
             org-agent--select-marked nil
             org-agent--select-result nil)
       (org-agent--select-render)
       (org-agent--select-goto-index 0)
       (set-mark (point))
       (org-agent--select-goto-index 1)
       (forward-line 1)
       (setq mark-active t)
       (org-agent-select-mark)
       (should (equal (sort (copy-sequence org-agent--select-marked) #'<)
                      '(0 1)))
       (org-agent-select-toggle-mark-all)
       (should (equal (sort (copy-sequence org-agent--select-marked) #'<)
                      '(0 1 2)))
       (org-agent-select-toggle-mark-all)
       (should (null org-agent--select-marked))))))

(ert-deftest org-agent-test-run-prefix-wires-selection-hook ()
  "`org-agent-run' selects entries only when asked to."
  (org-agent-tests--with-clean-state
   (let ((seen 'unset))
     (cl-letf (((symbol-function 'org-agent--start)
                (lambda (_files)
                  (setq seen org-agent--select-entries-function)
                  nil)))
       (org-agent-run nil nil)
       (should (null seen))
       (org-agent-run nil t)
       (should (eq seen #'org-agent-select-entries))
       (org-agent-run nil nil)
       (should (null seen))))))

(ert-deftest org-agent-test-run-at-point-captures-entry ()
  "`org-agent-run-at-point' processes the entry at point only."
  (org-agent-tests--with-clean-state
   (let ((captured nil))
     (cl-letf (((symbol-function 'org-agent--start-with-entries)
                (lambda (entries &optional directory)
                  (setq captured (cons entries directory))
                  entries)))
       (with-temp-buffer
         (insert "#+TODO: WISH | AIDO\n\n* WISH First task\n  body one\n")
         (org-mode)
         (goto-char (point-min))
         (search-forward "First task")
         (org-agent-run-at-point)
         (should (= 1 (length (car captured))))
         (should (equal "First task"
                        (map-elt (car (car captured)) :title))))))))

(provide 'org-agent-tests)

;;; org-agent-tests.el ends here
