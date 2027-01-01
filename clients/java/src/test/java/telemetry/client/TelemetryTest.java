package telemetry.client;

import telemetry.v1.Report;

import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetAddress;
import java.net.SocketTimeoutException;
import java.util.HashSet;

public final class TelemetryTest {
    private static Report receive(DatagramSocket socket) throws Exception {
        var packet = new DatagramPacket(new byte[1201], 1201);
        socket.receive(packet);
        assert packet.getLength() <= 1200;
        return Report.parser().parseFrom(packet.getData(), 0, packet.getLength());
    }

    public static void main(String[] args) throws Exception {
        var loopback = InetAddress.getLoopbackAddress();
        try (var socket = new DatagramSocket(0, loopback)) {
            socket.setSoTimeout(2000);
            var service = "s".repeat(96);
            var client = new Telemetry(service, loopback.getHostAddress(), socket.getLocalPort(), "app.");
            try (client) {
                client.timing("invalid label", 1000);
                client.timing("negative", -1);
                client.failure("g".repeat(97), new Exception());
                client.timing("http.GET:/files_v1-2", 999);
                var report = receive(socket);
                assert report.getService().equals(service);
                assert report.hasTiming() && !report.hasFailure();
                assert report.getTiming().getOperation().equals("http.GET:/files_v1-2");
                assert report.getTiming().hasDurationUs() && report.getTiming().getDurationUs() == 0;

                client.timing("read", 2_345_678);
                assert receive(socket).getTiming().getDurationUs() == 2345;
                client.timing("read", Long.MAX_VALUE);
                assert Integer.toUnsignedLong(receive(socket).getTiming().getDurationUs()) == 0xffff_ffffL;

                client.gauge("invalid label", 1);
                client.gauge("negative", -1);
                client.gauge("overflow", 0x1_0000_0000L);
                client.gauge("workers.active", 0);
                var gauge = receive(socket).getGauge();
                assert gauge.getName().equals("workers.active");
                assert gauge.hasValue() && gauge.getValue() == 0;
                client.gauge("workers.active", 0xffff_ffffL);
                assert Integer.toUnsignedLong(receive(socket).getGauge().getValue()) == 0xffff_ffffL;

                client.failure("invalid group", "Error");
                client.failure("read", "sensitive detail");
                client.failure("read", "TypeError");
                var remote = receive(socket).getFailure();
                assert remote.getGroupId().equals("read") && remote.getExceptionType().equals("TypeError");
                assert remote.hasExceptionMessage() && remote.getExceptionMessage().isEmpty();
                assert remote.getFramesCount() == 0;

                var error = new IllegalStateException("sensitive", new Exception("sensitive cause"));
                var longFrame = new StackTraceElement("app.A", "🧪".repeat(200), "sensitive", 1);
                error.setStackTrace(new StackTraceElement[] {
                        new StackTraceElement("third.party", "hidden", "sensitive", 1),
                        new StackTraceElement("app.Store", "read", "sensitive", 42),
                        longFrame, longFrame, longFrame
                });
                client.failure("g".repeat(96), error);
                var failure = receive(socket).getFailure();
                assert failure.getGroupId().equals("g".repeat(96));
                assert failure.getExceptionType().equals("java.lang.IllegalStateException");
                assert failure.hasExceptionMessage() && failure.getExceptionMessage().isEmpty();
                assert failure.getFramesCount() == 3;
                assert failure.getFrames(0).equals("app.Store.read:42");
                assert failure.getFrames(1).equals("app.A." + "🧪".repeat(58));

                var message = "Caller-supplied message";
                client.failure("read", error, message);
                assert receive(socket).getFailure().getExceptionMessage().equals(message);

                error.setStackTrace(new StackTraceElement[] {longFrame, longFrame, longFrame});
                client.failure("g".repeat(96), error, "Error: " + "🧪".repeat(200));
                var bounded = receive(socket).getFailure();
                assert bounded.getExceptionMessage().equals("Error: " + "🧪".repeat(58));
                assert bounded.getFramesCount() == 3;
                for (var frame : bounded.getFramesList()) assert frame.matches("app\\.A\\.🧪+");

                // A startup failure can be followed immediately by process shutdown.
                client.failure("startup", new Exception("sensitive"));
            }
            var startup = receive(socket).getFailure();
            assert startup.getGroupId().equals("startup") && startup.getFramesCount() == 0;
            client.timing("closed", 1234);
            socket.setSoTimeout(100);
            try {
                receive(socket);
                throw new AssertionError("Unexpected report after close");
            } catch (SocketTimeoutException expected) {
                // No report.
            }

            // Shutdown must finish the burst even if the closing thread is interrupted.
            socket.setSoTimeout(2000);
            var burst = new Telemetry("test", loopback.getHostAddress(), socket.getLocalPort());
            try (burst) {
                for (int i = 0; i < 16; i++) burst.timing("burst", i * 1000L);
                Thread.currentThread().interrupt();
            }
            assert Thread.interrupted();
            burst.close();
            var durations = new HashSet<Integer>();
            for (int i = 0; i < 16; i++) {
                var timing = receive(socket).getTiming();
                assert timing.getOperation().equals("burst");
                assert durations.add(timing.getDurationUs());
            }
        }
        try (var offline = new Telemetry("test", "[invalid]", 8125)) {
            for (int i = 0; i < 4096; i++) offline.timing("work", i);
        }
        System.out.println("Java UDP telemetry tests passed");
    }
}
