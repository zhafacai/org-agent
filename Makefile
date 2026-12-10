# Makefile for org-agent
#
#   make test    run the ERT suite in batch (default target)
#   make clean   remove byte-compiled files
#
# Override the Emacs to use with e.g. `make test EMACS=/path/to/emacs'.

EMACS ?= emacs
# -Q ignores your init file so the run is reproducible; -L . makes the
# repository copy of org-agent win over any installed one.
EMACSFLAGS ?= -Q --batch -L .
TESTS := test/org-agent-tests.el

.PHONY: check
check:
	$(EMACS) $(EMACSFLAGS) -l $(TESTS) -f ert-run-tests-batch-and-exit

.PHONY: clean
clean:
	rm -f *.elc test/*.elc
