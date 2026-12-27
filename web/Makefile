PROTO = ../proto/telemetry.proto
export PATH := $(CURDIR)/node_modules/.bin:$(PATH)

.PHONY: install proto purs build test
.DEFAULT_GOAL := build

install:
	bun install --frozen-lockfile
	bun node_modules/.bin/spago fetch

proto: install
	mkdir -p .build
	protoc -I../proto --fatal_warnings --include_imports --descriptor_set_out=.build/telemetry.pb $(PROTO)
	bun scripts/generate.mjs

purs: proto
	bun node_modules/.bin/spago build
	bun node_modules/.bin/purs-backend-es build --int-tags

build: purs
	mkdir -p dist
	./node_modules/.bin/esbuild app.js --bundle --format=esm --target=es2022 --minify --outdir=dist
	cp index.html dist/

test: purs
	protoc -I../proto --encode=telemetry.v1.Snapshot $(PROTO) < test/snapshot.textproto > .build/snapshot.bin
	bun -e '(await import("./output/Test.Main/index.js")).verify(await Bun.file(".build/snapshot.bin").bytes())()'
	bun -e '(await import("./output-es/Test.Main/index.js")).verify(await Bun.file(".build/snapshot.bin").bytes())()'
