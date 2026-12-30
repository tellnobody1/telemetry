build := ../../.build/java
proto := ../../proto/telemetry.proto
protobuf := $(build)/protobuf-java-4.37.1.jar
client := $(build)/telemetry-client.jar
sources := src/main/java/telemetry/client/Telemetry.java
tests := src/test/java/telemetry/client/TelemetryTest.java

.PHONY: all test
all: $(client)

$(protobuf):
	mkdir -p $(build)
	curl -fsSL --retry 3 https://repo.maven.apache.org/maven2/com/google/protobuf/protobuf-java/4.37.1/$(notdir $@) -o $@.tmp
	@printf '%s  %s\n' fd095d0dfc1823c6278def082433c7d644def7518d81f033f13592b1e3c143b3 $@.tmp | \
	  if command -v sha256sum >/dev/null; then sha256sum -c -; else shasum -a 256 -c -; fi
	mv $@.tmp $@

$(client): $(proto) $(sources) $(protobuf) Makefile
	rm -rf $(build)/generated $(build)/classes
	mkdir -p $(build)/generated $(build)/classes
	protoc -I../../proto --java_out=$(build)/generated $(proto)
	javac --release 25 -cp $(protobuf) -d $(build)/classes $(sources) $(build)/generated/telemetry/v1/*.java
	jar --create --file $@ -C $(build)/classes .

test: $(client)
	javac --release 25 -encoding UTF-8 -cp $(protobuf):$(client) -d $(build)/test $(tests)
	java -ea -cp $(build)/test:$(protobuf):$(client) telemetry.client.TelemetryTest
