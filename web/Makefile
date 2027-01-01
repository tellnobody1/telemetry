.DEFAULT_GOAL := build
.PHONY: install proto purs build test

build:
	$(MAKE) -C .. web

install:
	$(MAKE) -C .. setup

proto purs test:
	$(MAKE) -C .. $@
