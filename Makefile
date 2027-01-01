.DEFAULT_GOAL := help
.PHONY: help setup backend web build dev start run stores stop status demo test integration benchmark benchmark-month check-deploy
.PHONY: java test-java test-go test-python test-browser
SOURCES := $(wildcard backend/*.u)
RUNTIME := .build/ucm/unison/unisonrt

help:
	@printf '%s\n' \
	  'make dev          Build and run locally with both native stores' \
	  'make start        Run on loopback in the background' \
	  'make demo         Send grouped errors and timings to the local collector' \
	  'make stop         Drain the background collector and stop native stores' \
	  'make status       Check background collector and native stores' \
	  'make build        Compile both backend and frontend' \
	  'make run          Start the backend with configured store URLs' \
	  'make test         Unison unit checks and PureScript fixture tests' \
	  'make java         Build the Java UDP client JAR' \
	  'make test-java    Test the Java client over loopback UDP' \
	  'make test-go      Test the Go client over loopback UDP' \
	  'make test-python  Test the Python client over loopback UDP' \
	  'make test-browser Test the TypeScript browser client with Bun' \
	  'make integration  Exercise storage, rolling windows, collector loss and streaming' \
	  'make benchmark    Measure the running local dev service' \
	  'make benchmark-month  Time 31 days of error aggregation in disposable VictoriaLogs' \
	  'make check-deploy Render optional deployment configs'

setup: .build/code/.installed
.build/code/.installed: scripts/setup.sh scripts/ucm
	./scripts/setup.sh

backend: .build/main.uc
.build/main.uc: $(SOURCES) .build/code/.installed scripts/compile.sh
	./scripts/compile.sh

web:
	$(MAKE) -C web build

build: backend web

stores:
	./scripts/stores.sh start

dev: build stores
	@echo 'Dashboard at http://127.0.0.1:8080/ • UDP 8125 • Ctrl-C drains the collector'
	@exec ./scripts/run.sh

start: build stores
	./scripts/local.sh start

run: backend
	@exec ./scripts/run.sh

stop:
	./scripts/local.sh stop
	./scripts/stores.sh stop

status:
	./scripts/local.sh status
	./scripts/stores.sh status

demo:
	./scripts/demo.sh

.build/verify.uc .build/monthly.uc: .build/%.uc: $(SOURCES) tests/%.u .build/code/.installed scripts/compile.sh
	./scripts/compile.sh $*

test: .build/verify.uc
	$(RUNTIME) .build/verify.uc
	$(MAKE) -C web test

java:
	$(MAKE) -C clients/java

test-java:
	$(MAKE) -C clients/java test

test-go:
	go -C clients/go test ./...

test-python:
	python3 -B -m unittest discover -s clients/python

test-browser:
	bun test ./clients/browser

integration: build
	./tests/windows.sh
	./tests/distributed.sh
	./tests/stream.sh

benchmark: web
	./scripts/benchmark.sh

benchmark-month: .build/monthly.uc
	./tests/monthly.sh

check-deploy:
	./deploy/check.sh
