"""Thread-safe, standard-library UDP sender for telemetry.v1.Report."""

from __future__ import annotations

import re
import socket
import threading
import traceback
from collections import deque
from contextlib import contextmanager
from time import monotonic_ns
from typing import Iterator


_LABEL = re.compile(r"[A-Za-z0-9./:_-]{1,96}")


# Report uses only Protobuf varints and length-delimited fields.
def _varint(value: int) -> bytes:
    result = bytearray()
    while value >= 128:
        result.append(128 | (value & 127))
        value >>= 7
    result.append(value)
    return bytes(result)


def _block(number: int, data: bytes) -> bytes:
    return _varint(number * 8 + 2) + _varint(len(data)) + data


def _sample(text: str, limit: int = 240) -> bytes:
    data = text[:limit].encode(errors="replace")
    return data if len(data) <= limit else data[:limit].decode(errors="ignore").encode()


class Telemetry:
    def __init__(self, service: str, host: str, port: int = 8125, package_prefix: str = "") -> None:
        if not _LABEL.fullmatch(service):
            raise ValueError("Invalid telemetry service")
        if not host.strip() or not 1 <= port <= 65535:
            raise ValueError("Invalid telemetry address")
        self._service = _block(1, service.encode())
        self._prefix = package_prefix
        self._address = (host, port)
        self._pending: deque[bytes] = deque()
        self._ready = threading.Condition()
        self._closed = False
        self._socket = socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET, socket.SOCK_DGRAM)
        self._socket.setblocking(False)
        self._worker = threading.Thread(target=self._send, name="telemetry", daemon=True)
        self._worker.start()

    def timing(self, operation: str, elapsed_ns: int) -> None:
        if elapsed_ns < 0 or not _LABEL.fullmatch(operation):
            return
        micros = min(elapsed_ns // 1000, 0xFFFFFFFF)
        self._submit(_block(2, _block(1, operation.encode()) + b"\x10" + _varint(micros)))

    def gauge(self, name: str, value: int) -> None:
        """Report the current value of an unsigned 32-bit gauge, including zero."""
        if type(value) is not int or not 0 <= value <= 0xFFFFFFFF or not _LABEL.fullmatch(name):
            return
        self._submit(_block(4, _block(1, name.encode()) + b"\x10" + _varint(value)))

    @contextmanager
    def time(self, operation: str) -> Iterator[None]:
        """Record the elapsed time of successful and failed attempts."""
        start = monotonic_ns()
        try:
            yield
        finally:
            self.timing(operation, monotonic_ns() - start)

    def failure(self, group: str, error: BaseException, message: str = "") -> None:
        """Only pass a message if it has already been redacted."""
        if not _LABEL.fullmatch(group):
            return
        kind = _sample(f"{type(error).__module__}.{type(error).__qualname__}")
        detail = _sample(message)
        # Reserve space for two full labels and Protobuf framing.
        limit = min(240, (960 - len(kind) - len(detail)) // 3)
        frames: deque[bytes] = deque(maxlen=3)
        for frame, line in traceback.walk_tb(error.__traceback__):
            module = getattr(frame.f_globals.get("__spec__"), "name", frame.f_globals.get("__name__", ""))
            if module.startswith(self._prefix):
                frames.appendleft(_block(4, _sample(f"{module}.{frame.f_code.co_name}:{line}", limit)))
        failure = _block(1, group.encode()) + _block(2, kind) + _block(3, detail) + b"".join(frames)
        self._submit(_block(3, failure))

    def _submit(self, payload: bytes) -> None:
        with self._ready:
            if not self._closed and len(self._pending) < 128:
                self._pending.append(self._service + payload)
                self._ready.notify()

    def _send(self) -> None:
        with self._socket:
            while True:
                with self._ready:
                    self._ready.wait_for(lambda: self._pending or self._closed)
                    if not self._pending:
                        return
                    packet = self._pending.popleft()
                try:
                    self._socket.sendto(packet, self._address)
                except (OSError, ValueError):
                    pass  # DNS and UDP failures never reach the caller.

    def close(self) -> None:
        """Drain accepted reports, allowing up to one second for DNS."""
        with self._ready:
            self._closed = True
            self._ready.notify()
        self._worker.join(timeout=1)

    def __enter__(self) -> Telemetry:
        return self

    def __exit__(self, *args) -> None:
        self.close()
