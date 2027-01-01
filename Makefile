.DEFAULT_GOAL := help
.PHONY: help setup backend web build dev start run stores stop status demo test integration benchmark check-deploy
.PHONY: java test-java test-go test-python test-browser
.PHONY: proto purs
export PATH := $(CURDIR)/node_modules/.bin:$(PATH)
PROTO := proto/telemetry.proto

help:
	@printf '%s\n' \
	  'make dev          Build and run locally with both native stores' \
	  'make start        Run on loopback in the background' \
	  'make demo         Send errors, a gauge and timings to the local collector' \
	  'make stop         Drain the background collector and stop native stores' \
	  'make status       Check background collector and native stores' \
	  'make build        Compile both backend and frontend' \
	  'make backend      Bundle the PureScript collector for Bun' \
	  'make web          Bundle the dashboard and static assets' \
	  'make run          Start the backend with configured store URLs' \
	  'make test         Collector and dashboard tests with protoc fixtures' \
	  'make java         Build the Java UDP client JAR' \
	  'make test-java    Test the Java client over loopback UDP' \
	  'make test-go      Test the Go client over loopback UDP' \
	  'make test-python  Test the Python client over loopback UDP' \
	  'make test-browser Test the TypeScript browser client with Bun' \
	  'make integration  Exercise storage, rolling windows, collector loss and streaming' \
	  'make benchmark    Measure the running local dev service' \
	  'make check-deploy Render optional deployment configs'

setup:
	bun install --frozen-lockfile
	bun node_modules/.bin/spago fetch

proto: setup
	mkdir -p .build
	protoc -Iproto --fatal_warnings --include_imports --descriptor_set_out=.build/telemetry.pb $(PROTO)
	bun scripts/generate.mjs

purs: proto
	bun node_modules/.bin/spago build
	bun node_modules/.bin/purs-backend-es build --int-tags

backend: purs
	bun build backend/main.js --target=bun --loader .lua:text --outfile=.build/collector.mjs

web: purs
	./node_modules/.bin/esbuild web/app.js --bundle --format=esm --target=es2022 --minify --outdir=web/dist
	cp web/index.html web/dist/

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

test: purs
	protoc -Iproto --encode=telemetry.v1.Report $(PROTO) < backend/test/report.textproto > .build/report.bin
	protoc -Iproto --encode=telemetry.v1.Report $(PROTO) < backend/test/gauge.textproto > .build/gauge.bin
	protoc -Iproto --encode=telemetry.v1.Snapshot $(PROTO) < web/test/snapshot.textproto > .build/snapshot.bin
	@set -e; for dir in output output-es; do \
	  bun --loader .lua:text -e '(await import("./'$$dir'/Test.Backend/index.js")).verify(await Bun.file(".build/report.bin").bytes())(await Bun.file(".build/gauge.bin").bytes())()'; \
	  bun -e '(await import("./'$$dir'/Test.Main/index.js")).verify(await Bun.file(".build/snapshot.bin").bytes())()'; \
	done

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

check-deploy:
	./deploy/check.sh
