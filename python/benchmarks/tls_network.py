"""Compare plaintext and authenticated TLS on the PASS 21 network fixtures."""

import argparse
import asyncio
import json
import os
from pathlib import Path
import platform
import ssl
import socket
import sys
import tempfile
from time import perf_counter

import zicomm

from network import listener, peak_rss, run_case

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "tests"))
from tls_fixtures import context, generate


class TimedSocket(ssl.SSLSocket):
    def do_handshake(self, block=False):
        began = perf_counter()
        super().do_handshake(block)
        self.handshake_seconds = perf_counter() - began


class TimedChannel(ssl.SSLObject):
    def do_handshake(self):
        if not hasattr(self, "_handshake_start"):
            self._handshake_start = perf_counter()
        super().do_handshake()
        self.handshake_seconds = perf_counter() - self._handshake_start


async def pressure(tls):
    """Sample Python buffers with a receiver held until drain sees pressure."""
    loop = asyncio.get_running_loop()
    queued = asyncio.Event()
    receiver_ready = asyncio.Event()
    samples = dict(reader_bytes=0, wrapper_suffix_bytes=0, outbound_copy_bytes=0,
                   tls_transport_pending_bytes=0)
    payload = b"x" * 65536

    async def accept(listener_socket):
        raw, _ = await loop.sock_accept(listener_socket)
        raw.setblocking(False)
        async with await zicomm.adopt_tls_socket_async(raw, ssl_context=tls[0], capacity=1) as conn:
            stream = await conn.open_stream()
            reader = conn._reader
            feed = reader.feed_data

            def measured_feed(data):
                feed(data)
                samples["reader_bytes"] = max(samples["reader_bytes"], len(reader._buffer))

            reader.feed_data = measured_feed
            receiver_ready.set()
            await queued.wait()
            for _ in range(16):
                if await stream.recv() != payload:
                    raise ValueError("incorrect payload under TLS backpressure")
                samples["wrapper_suffix_bytes"] = max(
                    samples["wrapper_suffix_bytes"], len(conn._chunk) - conn._offset,
                )

    with listener(1) as server:
        server.setblocking(False)
        async with asyncio.timeout(20), asyncio.TaskGroup() as peers:
            peers.create_task(accept(server))
            async with zicomm.connect_tls_async(*server.getsockname(), ssl_context=tls[1],
                                                 capacity=1) as conn:
                await receiver_ready.wait()
                stream = await conn.open_stream()
                conn._socket.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
                samples["reported_socket_send_capacity"] = conn._socket.getsockopt(
                    socket.SOL_SOCKET, socket.SO_SNDBUF,
                )
                writer = conn._writer
                write = writer.write

                def measured_write(data):
                    write(data)
                    size = writer.transport.get_write_buffer_size()
                    if size:
                        queued.set()
                    samples["tls_transport_pending_bytes"] = max(
                        samples["tls_transport_pending_bytes"], size,
                    )
                    samples["outbound_copy_bytes"] = max(samples["outbound_copy_bytes"], len(data))

                writer.write = measured_write
                for _ in range(16):
                    await stream.send(payload)
                samples["native_bytes_per_endpoint"] = conn._native_bytes
    samples["peak_rss_kib"] = peak_rss()
    return samples


def suite(args, tls):
    print(json.dumps({
        "python": sys.version, "gil": sys._is_gil_enabled(), "mode": args.mode,
        "secure": tls is not None, "ssl": ssl.OPENSSL_VERSION, "system": platform.platform(),
        "affinity": sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else None,
    }), flush=True)
    sizes = args.payloads or ((1024,) if args.family == "mixed" else (64, 1024, 4096, 65536))
    for count in args.connections:
        for size in sizes:
            print(json.dumps(run_case(args.mode, count, args.family, size, args.samples,
                                      args.frames, tls=tls)), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("threads", "asyncio"))
    parser.add_argument("--family", choices=("network", "mixed"), default="network")
    parser.add_argument("--secure", action="store_true")
    parser.add_argument("--pressure", action="store_true")
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--frames", type=int, default=128)
    parser.add_argument("--connections", type=int, nargs="+", default=(1, 2, 4, 8, 16))
    parser.add_argument("--payloads", type=int, nargs="+")
    args = parser.parse_args()
    if (args.samples < 2 or args.frames < 1 or any(not 1 <= count <= 16 for count in args.connections)
            or any(not 1 <= size <= 65536 for size in (args.payloads or ()))):
        parser.error("invalid workload size, frames, sampling or connection count")
    if args.pressure and (not args.secure or args.mode != "asyncio"):
        parser.error("--pressure requires asyncio --secure")
    if not args.secure:
        suite(args, None)
        return
    with tempfile.TemporaryDirectory(prefix="zicomm-tls-bench-") as directory:
        root = generate(directory)
        tls = (context(root, True, "server"), context(root, False, "client"))
        for ctx in tls:
            ctx.sslsocket_class = TimedSocket
            ctx.sslobject_class = TimedChannel
        if args.pressure:
            print(json.dumps(asyncio.run(pressure(tls))))
        else:
            suite(args, tls)


if __name__ == "__main__":
    main()
