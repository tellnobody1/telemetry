import json
import socket
import subprocess
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

from telemetry_client import Telemetry


def encode(fields):
    return subprocess.check_output(
        ["protoc", "--encode=telemetry.v1.Report", "proto/telemetry.proto"],
        input=fields.encode(),
        cwd=Path(__file__).resolve().parents[2],
    )


class TelemetryTest(unittest.TestCase):
    def setUp(self):
        self.socket = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.addCleanup(self.socket.close)
        self.socket.bind(("127.0.0.1", 0))
        self.socket.settimeout(2)
        self.service = "s" * 96
        self.client = Telemetry(self.service, *self.socket.getsockname(), package_prefix=__name__)
        self.addCleanup(self.client.close)

    def assertReport(self, payload):
        packet = self.socket.recv(1201)
        self.assertLessEqual(len(packet), 1200)
        self.assertEqual(packet, encode(f'service: "{self.service}" {payload}'))

    def test_durations_labels_and_close(self):
        with self.client as client:
            client.timing("bad label", 1)
            client.timing("negative", -1)
            client.failure("x" * 97, RuntimeError())
            client.timing("pay", 999)
            client.timing("pay", 2345678)
            client.timing("pay", 10**18)
        for micros in [0, 2345, 4294967295]:
            self.assertReport(f'timing {{ operation: "pay" duration_us: {micros} }}')
        client.timing("closed", 0)
        self.socket.settimeout(0.05)
        with self.assertRaises(socket.timeout):
            self.socket.recv(1201)

    def test_gauge_bounds_and_explicit_zero(self):
        self.client.gauge("bad label", 1)
        for invalid in [-1, 2**32, 1.5, True]:
            self.client.gauge("invalid", invalid)
        for value in [0, 4294967295]:
            self.client.gauge("workers.active", value)
            self.assertReport(f'gauge {{ name: "workers.active" value: {value} }}')

    def test_failures_exclude_library_frames_and_raw_messages(self):
        def parse(depth):
            return parse(depth - 1) if depth else json.loads("secret input")

        with patch("telemetry_client.monotonic_ns", side_effect=[100, 1100]):
            try:
                with self.client.time("parse"):
                    parse(4)
            except ValueError as error:
                self.client.failure("parse", error)
                self.client.failure("g" * 96, error, "🧪" * 100)
        self.assertReport('timing { operation: "parse" duration_us: 1 }')
        frame = f'frames: "{__name__}.parse:{parse.__code__.co_firstlineno + 1}" '
        for group, message in [("parse", ""), ("g" * 96, "🧪" * 60)]:
            self.assertReport(
                f'failure {{ group_id: "{group}" exception_type: "json.decoder.JSONDecodeError" '
                f'exception_message: "{message}" {frame * 3}}}'
            )

    def test_full_queue_drops_new_reports_and_send_failures_are_isolated(self):
        started, release = threading.Event(), threading.Event()

        def stalled_send(*args):
            started.set()
            release.wait(2)
            raise OSError()

        with patch("telemetry_client.socket.socket") as udp:
            udp.return_value.sendto.side_effect = stalled_send
            with Telemetry("checkout", "localhost") as client:
                client.timing("first", 0)
                self.assertTrue(started.wait(2))
                for i in range(512):
                    client.timing("more", i)
                release.set()
            self.assertEqual(udp.return_value.sendto.call_count, 129)
