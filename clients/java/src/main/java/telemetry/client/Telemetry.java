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
import java.util.concurrent.Semaphore;
import java.util.regex.Pattern;

/** Thread-safe, best-effort UDP sender. Share one instance per service. */
public final class Telemetry implements AutoCloseable {
    private static final Pattern LABEL = Pattern.compile("[A-Za-z0-9./:_-]{1,96}");
    private static final int MAX_SENDS = 128;

    private final String service;
    private final String packagePrefix;
    private final String host;
    private final int port;
    private final DatagramSocket socket;
    private final Semaphore available = new Semaphore(MAX_SENDS);
    private volatile boolean closing;

    public Telemetry(String service, String host, int port) throws SocketException {
        this(service, host, port, "");
    }

    /** Supply an application package prefix such as "com.example." to filter stack frames. */
    public Telemetry(String service, String host, int port, String packagePrefix) throws SocketException {
        if (!LABEL.matcher(service).matches()) throw new IllegalArgumentException("Invalid telemetry service");
        if (host.isBlank() || port < 1 || port > 65535) throw new IllegalArgumentException("Invalid telemetry address");
        this.service = service;
        this.packagePrefix = packagePrefix;
        this.host = host;
        this.port = port;
        this.socket = new DatagramSocket();
    }

    /** Pass a stable operation name and an elapsed duration measured with System.nanoTime(). */
    public void timing(String operation, long elapsedNanos) {
        if (elapsedNanos < 0 || !LABEL.matcher(operation).matches()) return;
        long micros = Math.min(elapsedNanos / 1000, 0xffff_ffffL);
        var timing = Timing.newBuilder().setOperation(operation).setDurationUs((int) micros);
        send(Report.newBuilder().setTiming(timing));
    }

    /** Only the supplied group, exception type and up to three class/method/line frames are sent. */
    public void failure(String group, Throwable error) {
        if (!LABEL.matcher(group).matches()) return;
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
        send(Report.newBuilder().setFailure(failure));
    }

    // Four 240-byte samples, two 96-byte labels and Protobuf framing fit in 1,200 bytes.
    private static ByteString sample(String text) {
        var bytes = ByteString.copyFromUtf8(text);
        if (bytes.size() <= 240) return bytes;
        int end = 240;
        while ((bytes.byteAt(end) & 0xc0) == 0x80) end--;
        return bytes.substring(0, end);
    }

    private void send(Report.Builder report) {
        if (closing || !available.tryAcquire()) return;
        Thread.startVirtualThread(() -> {
            try {
                var data = report.setService(service).build().toByteArray();
                // Use the JVM DNS cache so a replaced collector can move to another address.
                var address = InetAddress.getByName(host);
                socket.send(new DatagramPacket(data, data.length, address, port));
            } catch (IOException ignored) {
                // Drop the report without retrying or disrupting the application.
            } finally {
                available.release();
            }
        });
    }

    /** Stop accepting reports and wait for all accepted sends, preserving interrupt status. */
    @Override
    public synchronized void close() {
        if (closing) return;
        closing = true;
        available.acquireUninterruptibly(MAX_SENDS);
        socket.close();
    }
}
