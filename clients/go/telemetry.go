// Package telemetry sends best-effort Protobuf reports over UDP.
package telemetry

import (
	"encoding/binary"
	"errors"
	"fmt"
	"math"
	"net"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"
)

var label = regexp.MustCompile(`^[A-Za-z0-9./:_-]{1,96}$`)

// Client is safe for concurrent use. A nil *Client disables reporting.
type Client struct {
	service string
	queue   chan []byte
	done    chan struct{}
	mu      sync.Mutex
	closed  bool
}

// New starts a single sender. DNS lookup and socket I/O run off the caller's path.
func New(service, host string, port int) (*Client, error) {
	if !label.MatchString(service) || strings.TrimSpace(host) == "" || port < 1 || port > 65535 {
		return nil, errors.New("invalid telemetry service or destination")
	}
	c := &Client{service: service, queue: make(chan []byte, 128), done: make(chan struct{})}
	go c.run(net.JoinHostPort(host, strconv.Itoa(port)))
	return c, nil
}

// Timing reports whole microseconds, including explicit zero and saturating at uint32.
func (c *Client) Timing(operation string, elapsed time.Duration) {
	if c == nil || elapsed < 0 || !label.MatchString(operation) {
		return
	}
	timing := field(nil, 1, operation)
	timing = binary.AppendUvarint(append(timing, 2<<3), uint64(min(elapsed.Microseconds(), math.MaxUint32)))
	c.send(2, timing)
}

// Gauge reports the current value of an unsigned 32-bit gauge, including zero.
func (c *Client) Gauge(name string, value int64) {
	if c == nil || value < 0 || value > math.MaxUint32 || !label.MatchString(name) {
		return
	}
	gauge := field(nil, 1, name)
	gauge = binary.AppendUvarint(append(gauge, 2<<3), uint64(value))
	c.send(4, gauge)
}

// Failure sends only the type of the error or event and up to three reporting
// frames. It never formats the value, message, arguments or source file paths.
func (c *Client) Failure(group string, cause any) {
	if c == nil || cause == nil || !label.MatchString(group) {
		return
	}
	failure := field(nil, 1, group)
	failure = field(failure, 2, sample(fmt.Sprintf("%T", cause)))
	failure = field(failure, 3, "")
	var pcs [3]uintptr
	n := runtime.Callers(2, pcs[:])
	frames := runtime.CallersFrames(pcs[:n])
	for range 3 {
		frame, more := frames.Next()
		if frame.Function != "" && !strings.HasPrefix(frame.Function, "runtime.") {
			failure = field(failure, 4, sample(frame.Function+":"+strconv.Itoa(frame.Line)))
		}
		if !more {
			break
		}
	}
	c.send(3, failure)
}

// Two 96-byte labels, four 240-byte samples and framing fit in 1,200 bytes.
func sample(s string) string {
	if len(s) <= 240 {
		return s
	}
	end := 240
	for !utf8.RuneStart(s[end]) {
		end--
	}
	return s[:end]
}

// All length-delimited fields of telemetry.v1.Report have one-byte tags.
func field(dst []byte, number byte, s string) []byte {
	dst = binary.AppendUvarint(append(dst, number<<3|2), uint64(len(s)))
	return append(dst, s...)
}

func (c *Client) send(number byte, payload []byte) {
	report := field(field(nil, 1, c.service), number, string(payload))
	c.mu.Lock()
	defer c.mu.Unlock()
	if !c.closed {
		select {
		case c.queue <- report:
		default: // Drop on overload.
		}
	}
}

func (c *Client) run(address string) {
	defer close(c.done)
	var conn net.Conn
	var refresh time.Time
	for packet := range c.queue {
		if time.Now().After(refresh) {
			if conn != nil {
				conn.Close()
			}
			// Periodically resolve the collector again after replacement.
			conn, _ = net.DialTimeout("udp", address, time.Second)
			refresh = time.Now().Add(time.Minute)
			if conn == nil {
				refresh = time.Now().Add(time.Second)
			}
		}
		if conn != nil {
			conn.SetWriteDeadline(time.Now().Add(time.Second))
			_, _ = conn.Write(packet)
		}
	}
	if conn != nil {
		conn.Close()
	}
}

// Close rejects future reports and waits for queued sends to finish.
func (c *Client) Close() {
	if c == nil {
		return
	}
	c.mu.Lock()
	if !c.closed {
		c.closed = true
		close(c.queue)
	}
	c.mu.Unlock()
	<-c.done
}
