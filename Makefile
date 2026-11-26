# Usage: make LOAD_PATH="-L /path/to/magit/lisp -L /path/to/transient/lisp ..."
EMACS ?= emacs
LOAD_PATH ?=
BATCH = $(EMACS) -Q --batch $(LOAD_PATH) -L .

.PHONY: all compile test checkdoc clean

all: compile test

compile:
	$(BATCH) --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile magit-repotool.el

test:
	$(BATCH) -l test/magit-repotool-test.el -f ert-run-tests-batch-and-exit

checkdoc:
	$(BATCH) --eval '(checkdoc-file "magit-repotool.el")'

clean:
	rm -f *.elc test/*.elc
