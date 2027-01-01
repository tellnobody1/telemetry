package telemetry

import (
	"bytes"
	"errors"
	"net"
	"os/exec"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"
)

func loopback(t *testing.T) (*Client, *net.UDPConn) {
	t.Helper()
	receiver, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1)})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { receiver.Close() })
	client, err := New("checkout", "127.0.0.1", receiver.LocalAddr().(*net.UDPAddr).Port)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(client.Close)
	return client, receiver
}

func TestReports(t *testing.T) {
	client, receiver := loopback(t)
	client.Timing("bad label", time.Second)
	client.Timing("pay", -1)
	client.Gauge("bad label", 1)
	client.Gauge("negative", -1)
	client.Gauge("overflow", 1<<32)
	client.Failure(strings.Repeat("x", 97), errors.New("invalid group"))
	client.Failure("pay", nil)
	client.Timing("pay", 999*time.Nanosecond)
	client.Timing("pay", 24*time.Hour)
	client.Gauge("workers.active", 0)
	client.Gauge("workers.active", 1<<32-1)
	client.Failure("pay.failed", errors.New("private data"))
	client.Close()
	client.Timing("late", time.Second)
	client.Close()

	for _, expected := range [][]string{
		{`operation: "pay"`, "duration_us: 0"},
		{`operation: "pay"`, "duration_us: 4294967295"},
		{`name: "workers.active"`, "value: 0"},
		{`name: "workers.active"`, "value: 4294967295"},
		{`group_id: "pay.failed"`, `exception_type: "*errors.errorString"`, `exception_message: ""`, "TestReports:"},
	} {
		var buf [1201]byte
		receiver.SetReadDeadline(time.Now().Add(time.Second))
		n, err := receiver.Read(buf[:])
		if err != nil || n > 1200 {
			t.Fatalf("read %d bytes: %v", n, err)
		}
		cmd := exec.Command("protoc", "-I../../proto", "--decode=telemetry.v1.Report", "telemetry.proto")
		cmd.Stdin = bytes.NewReader(buf[:n])
		output, err := cmd.CombinedOutput()
		if err != nil || bytes.Contains(output, []byte("private")) || bytes.Count(output, []byte("frames:")) > 3 {
			t.Fatalf("invalid report: %s (%v)", output, err)
		}
		for _, want := range append(expected, `service: "checkout"`) {
			if !bytes.Contains(output, []byte(want)) {
				t.Fatalf("missing %s in %s", want, output)
			}
		}
	}
}

func TestLimits(t *testing.T) {
	for _, name := range []string{"", "bad service", strings.Repeat("x", 97)} {
		if _, err := New(name, "localhost", 8125); err == nil {
			t.Fatalf("accepted service %q", name)
		}
	}
	if value := sample(strings.Repeat("x", 239) + "…"); len(value) != 239 || !utf8.ValidString(value) {
		t.Fatalf("invalid sample %q", value)
	}
	client := &Client{service: "checkout", queue: make(chan []byte, 1)}
	client.Timing("first", time.Second)
	client.Timing("dropped", time.Second)
	if !bytes.Contains(<-client.queue, []byte("first")) {
		t.Fatal("queue did not retain the first report")
	}
}

func TestConcurrentClose(t *testing.T) {
	client, _ := loopback(t)
	var workers sync.WaitGroup
	for range 8 {
		workers.Add(1)
		go func() {
			defer workers.Done()
			client.Timing("pay", time.Second)
			client.Close()
		}()
	}
	workers.Wait()
}
