package telemetry.client;

import com.google.protobuf.ByteString;
import telemetry.v1.Failure;
import telemetry.v1.Report;
import telemetry.v1.Timing;

import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.SocketException;
import java.util.concurrent.ArrayBlockingQueue;
import java.util.regex.Pattern;

/** Thread-safe, best-effort UDP sender. Share one instance per service. */
public final class Telemetry implements AutoCloseable {
    private static final Pattern LABEL = Pattern.compile("[A-Za-z0-9./:_-]{1,96}");
    private static final byte[] STOP = new byte[0];

    private final String service;
    private final String packagePrefix;
    private final ArrayBlockingQueue<byte[]> pending = new ArrayBlockingQueue<>(1024);
    private final Thread sender;
    private volatile boolean closed;

    public Telemetry(String service, String host, int port) {
        this(service, host, port, "");
    }

    /** Supply an application package prefix such as "com.example." to filter stack frames. */
    public Telemetry(String service, String host, int port, String packagePrefix) {
        if (!LABEL.matcher(service).matches()) throw new IllegalArgumentException("Invalid telemetry service");
        if (host.isBlank() || port < 1 || port > 65535) throw new IllegalArgumentException("Invalid telemetry address");
        this.service = service;
        this.packagePrefix = packagePrefix;
        sender = new Thread(() -> run(host, port), "telemetry-" + service);
        sender.setDaemon(true);
        sender.start();
    }

    /** Pass a stable operation name and an elapsed duration measured with System.nanoTime(). */
    public void timing(String operation, long elapsedNanos) {
        if (closed || elapsedNanos < 0 || !LABEL.matcher(operation).matches()) return;
        long micros = Math.min(elapsedNanos / 1000, 0xffff_ffffL);
        var timing = Timing.newBuilder().setOperation(operation).setDurationUs((int) micros);
        submit(Report.newBuilder().setTiming(timing));
    }

    /** Only the supplied group, exception type and up to three class/method/line frames are sent. */
    public void failure(String group, Throwable error) {
        if (closed || !LABEL.matcher(group).matches()) return;
        var failure = Failure.newBuilder()
                .setGroupId(group)
                .setExceptionTypeBytes(sample(error.getClass().getName()))
                .setExceptionMessage("");
        for (var frame : error.getStackTrace()) {
            if (!frame.getClassName().startsWith(packagePrefix)) continue;
            String name = frame.getClassName() + "." + frame.getMethodName();
            if (frame.getLineNumber() > 0) name += ":" + frame.getLineNumber();
            failure.addFramesBytes(sample(name));
            if (failure.getFramesCount() == 3) break;
        }
        submit(Report.newBuilder().setFailure(failure));
    }

    // Four 240-byte samples, two 96-byte labels and Protobuf framing fit in 1,200 bytes.
    private static ByteString sample(String text) {
        var bytes = ByteString.copyFromUtf8(text);
        if (bytes.size() <= 240) return bytes;
        int end = 240;
        while ((bytes.byteAt(end) & 0xc0) == 0x80) end--;
        return bytes.substring(0, end);
    }

    private void submit(Report.Builder report) {
        pending.offer(report.setService(service).build().toByteArray());
    }

    private void run(String host, int port) {
        try {
            do {
                try (var socket = new DatagramSocket()) {
                    drain(socket, host, port);
                    return;
                } catch (SocketException unavailable) {
                    Thread.sleep(1000);
                }
            } while (!closed);
        } catch (InterruptedException stopped) {
            Thread.currentThread().interrupt();
        }
    }

    private void drain(DatagramSocket socket, String host, int port) throws InterruptedException {
        while (!closed || !pending.isEmpty()) {
            var data = pending.take();
            if (data == STOP) return;
            try {
                // Use the JVM DNS cache so a replaced collector can move to another address.
                var address = InetAddress.getByName(host);
                socket.send(new DatagramPacket(data, data.length, address, port));
            } catch (IOException ignored) {
                // A failed report is dropped. Never retry or disrupt the application.
            }
        }
    }

    /** Allow a short drain, even when shutdown follows a startup failure. */
    @Override
    public void close() {
        if (closed) return;
        closed = true;
        pending.offer(STOP);
        try {
            sender.join(250);
        } catch (InterruptedException stopped) {
            Thread.currentThread().interrupt();
        } finally {
            sender.interrupt();
        }
    }
}
