"""Socket-free controls and bounded streaming diagnostics for the scaling pass."""

import argparse
import asyncio
import json
import os
import socket
import sys
from threading import Barrier, Thread
from time import perf_counter, process_time
from zlib import crc32

import zicomm

from network import compute, listener, native_components, peak_rss, summary


MIB = 1 << 20
FRAME = 65536


def compute_sample(workers, operations):
    payload = bytes(range(256)) * 4
    expected = compute(payload)
    values = [None] * workers
    mark = []
    start = Barrier(workers + 1, action=lambda: mark.extend((perf_counter(), process_time())))

    def run(index):
        start.wait()
        total = 0
        for _ in range(operations):
            total += compute(payload)
        values[index] = total

    threads = [Thread(target=run, args=(i,)) for i in range(workers)]
    for thread in threads:
        thread.start()
    start.wait()
    for thread in threads:
        thread.join()
    elapsed, cpu = perf_counter() - mark[0], process_time() - mark[1]
    if any(total != expected * operations for total in values):
        raise ValueError("incorrect pure Python result")
    return workers * operations / elapsed, cpu / elapsed


def controls(samples):
    for workers in (1, 2, 4, 8, 16, 32, 64):
        compute_sample(workers, 300)
        rows = [compute_sample(workers, 1500) for _ in range(samples)]
        print(json.dumps({"workers": workers, "operations_per_worker": 1500, "samples": samples,
                          "ops_per_second": summary([x[0] for x in rows]),
                          "cpu_cores": summary([x[1] for x in rows])}), flush=True)


def native(samples):
    payload = bytes(64)
    wire = zicomm.encode(1, 0, payload)

    def lifecycle():
        session = zicomm.Session(1)
        stream = session.open_stream()
        stream.close()
        session.close()

    def time_call(call):
        began = perf_counter()
        for _ in range(20000):
            call()
        return (perf_counter() - began) * 1e6 / 20000

    for name, call in (
        ("encode", lambda: zicomm.encode(1, 0, payload)),
        ("decode", lambda: zicomm.decode(wire)),
        ("session_stream_lifecycle", lifecycle),
        ("ingress_egress_settlement", lambda: native_components(payload, 20000) * 1e6),
    ):
        run = call if name == "ingress_egress_settlement" else lambda: time_call(call)
        run()
        print(json.dumps({"work": name, "payload_bytes": 64, "samples": samples,
                          "us_per_operation": summary([run() for _ in range(samples)])}), flush=True)


class ObservedSocket(socket.socket):
    def __init__(self, blocked):
        super().__init__()
        self.blocked = blocked
        self.short = 0
        self.eagain = 0
        self.written = 0
        self.max_remaining = 0

    def send(self, data):
        try:
            used = super().send(data)
        except BlockingIOError:
            self.eagain += 1
            self.max_remaining = max(self.max_remaining, len(data))
            self.blocked.set()
            raise
        self.written += used
        if used < len(data):
            self.short += 1
            self.max_remaining = max(self.max_remaining, len(data) - used)
            self.blocked.set()
        return used


async def transfer(total, pacing, send_buffer=None):
    loop = asyncio.get_running_loop()
    blocked = asyncio.Event()
    pattern = bytes(range(256)) * (FRAME // 256)
    max_pending = max_retained = 0
    wait_total = wait_max = 0.0
    release = first_recovered = None

    async def sender(raw):
        nonlocal wait_total, wait_max, first_recovered
        async with zicomm.adopt_socket_async(raw, capacity=2) as conn:
            stream = await conn.open_stream()
            await conn.open_stream()
            checksum = 0
            for index in range(total // FRAME):
                payload = index.to_bytes(8, "little") + pattern[8:]
                checksum = crc32(payload, checksum)
                before = raw.short + raw.eagain
                began = perf_counter()
                await stream.send(payload)
                finished = perf_counter()
                if raw.short + raw.eagain != before:
                    wait_total += finished - began
                    wait_max = max(wait_max, finished - began)
                    if release is not None and first_recovered is None:
                        first_recovered = finished - release
            return checksum

    with listener(1) as server, ObservedSocket(blocked) as outgoing:
        server.setblocking(False)
        outgoing.setblocking(False)
        if send_buffer is None and pacing != "bulk":
            send_buffer = 32768
        if send_buffer is not None:
            outgoing.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, send_buffer)
        actual_send_buffer = outgoing.getsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF)
        outgoing.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        await loop.sock_connect(outgoing, server.getsockname())
        raw, _ = await loop.sock_accept(server)
        with raw:
            raw.setblocking(False)
            start = perf_counter()
            cpu_start = process_time()
            async with asyncio.timeout(60), asyncio.TaskGroup() as tasks:
                sent = tasks.create_task(sender(outgoing))
                async with zicomm.adopt_socket_async(raw, capacity=2) as conn:
                    stream = await conn.open_stream()
                    other = await conn.open_stream()
                    if pacing == "stall":
                        await blocked.wait()
                        await asyncio.sleep(0.05)
                        release = perf_counter()
                    if pacing != "bulk":
                        try:
                            await other.recv()
                        except zicomm.BackpressureError as exc:
                            if exc.stream_id != stream.id:
                                raise
                            max_pending = conn._pending[1]
                            max_retained = len(conn._chunk) - conn._offset
                        else:
                            raise ValueError("missing pending-frame backpressure")
                    checksum = 0
                    for index in range(total // FRAME):
                        if pacing in ("moderate", "severe"):
                            await asyncio.sleep(0.001 if pacing == "moderate" else 0.01)
                        payload = await stream.recv()
                        if len(payload) != FRAME or int.from_bytes(payload[:8], "little") != index:
                            raise ValueError("incorrect frame order or length")
                        checksum = crc32(payload, checksum)
                    if await stream.recv() is not None:
                        raise ValueError("unexpected trailing frame")
                    native_bytes = conn._native_bytes
            elapsed = perf_counter() - start
            if sent.result() != checksum or outgoing.written != total + 24 * (total // FRAME):
                raise ValueError("transfer checksum or written byte count disagrees")
            return {
                "mode": pacing, "payload_bytes": total, "frames": total // FRAME,
                "configured_send_buffer_bytes": send_buffer,
                "reported_send_buffer_bytes": actual_send_buffer,
                "crc32": checksum, "seconds": elapsed, "mib_per_second": total / MIB / elapsed,
                "cpu_cores": (process_time() - cpu_start) / elapsed,
                "socket_short_writes": outgoing.short, "socket_eagain": outgoing.eagain,
                "socket_bytes_accepted": outgoing.written, "max_write_suffix_bytes": outgoing.max_remaining,
                "max_pending_frames_observed": int(max_pending != 0),
                "native_pending_payload_bytes_observed": max_pending,
                "retained_input_suffix_bytes_at_pending": max_retained,
                "native_bytes_per_endpoint": native_bytes,
                "pressure_send_seconds": wait_total, "max_pressure_send_seconds": wait_max,
                "first_send_completion_after_release_seconds": first_recovered,
                "peak_rss_kib": peak_rss(),
            }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("work", choices=("compute", "native", "transfer"))
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--mib", type=int, default=4)
    parser.add_argument("--send-buffer", type=int)
    parser.add_argument("--pacing", choices=("fast", "moderate", "severe", "stall", "bulk"), default="bulk")
    args = parser.parse_args()
    if args.samples < 2 or args.mib < 1 or (args.send_buffer is not None and args.send_buffer < 1):
        parser.error("positive size and at least two samples are required")
    print(json.dumps({"python": sys.version, "gil": sys._is_gil_enabled(),
                      "affinity": sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else None}))
    if args.work == "compute":
        controls(args.samples)
    elif args.work == "native":
        native(args.samples)
    else:
        print(json.dumps(asyncio.run(transfer(args.mib * MIB, args.pacing, args.send_buffer))))


if __name__ == "__main__":
    main()
