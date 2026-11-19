"""Compare threads and asyncio using the same bounded Zicomm loopback traffic."""

import argparse
import asyncio
from concurrent.futures import Future
import json
import os
import platform
import resource
import socket
from statistics import median
import sys
from threading import Barrier, Thread
from time import perf_counter, process_time

import zicomm


def compute(data):
    result = 2166136261
    size = len(data)
    for i in range(256):
        result = ((result ^ data[i % size]) * 16777619) & 0xFFFFFFFF
    return result


def check(received, payload, expected):
    if received != payload or (expected is not None and compute(received) != expected):
        raise ValueError("incorrect measured payload or checksum")


def listener(count):
    sock = socket.socket()
    sock.bind(("127.0.0.1", 0))
    sock.listen(count)
    return sock


def tune(conn, streaming):
    sock = conn._socket
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    if streaming:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 32768)


def summary(values):
    return {"median": median(values), "min": min(values), "max": max(values)}


def peak_rss():
    if sys.platform == "linux":
        with open("/proc/self/status", encoding="ascii") as status:
            for line in status:
                if line.startswith("VmHWM:"):
                    return int(line.split()[1])
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    return peak // 1024 if sys.platform == "darwin" else peak


def native_components(payload, count):
    """Measure the Python/C/native frame lifecycle in isolation from sockets."""
    tx, rx = zicomm.Session(1), zicomm.Session(1)
    try:
        tx._network_start()
        rx._network_start()
        send = tx.open_stream()
        rx.open_stream()
        start = perf_counter()
        for _ in range(count):
            wire = send._commit(payload)
            used, stream_id, length = rx._feed(wire, 0)
            if used != len(wire) or stream_id != 1 or rx._take(length) != payload:
                raise ValueError("incorrect native pipeline result")
            tx._finish_send(True)
        return (perf_counter() - start) / count
    finally:
        tx.close()
        rx.close()


def raw_loopback(payload, count):
    """TCP-only reference in the calling thread, without framing or scheduling."""
    def read(sock):
        remaining = len(payload)
        while remaining:
            chunk = sock.recv(remaining)
            if not chunk:
                raise EOFError("TCP reference disconnected")
            remaining -= len(chunk)

    with listener(1) as server, socket.socket() as sender:
        sender.settimeout(10)
        sender.connect(server.getsockname())
        peer, _ = server.accept()
        with peer:
            peer.settimeout(10)
            for sock in (sender, peer):
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            start = perf_counter()
            for _ in range(count):
                sender.sendall(payload)
                read(peer)
                peer.sendall(payload)
                read(sender)
            return (perf_counter() - start) / count


def read_exact(sock, size):
    data = bytearray(size)
    offset = 0
    with memoryview(data) as view:
        while offset < size:
            n = sock.recv_into(view[offset:])
            if not n:
                raise EOFError("unframed TCP endpoint disconnected")
            offset += n
    return data


async def read_exact_async(loop, sock, size):
    data = bytearray(size)
    offset = 0
    with memoryview(data) as view:
        while offset < size:
            n = await loop.sock_recv_into(sock, view[offset:])
            if not n:
                raise EOFError("unframed TCP endpoint disconnected")
            offset += n
    return data


def handshake_time(conn):
    channel = getattr(conn, "_channel", conn._socket)
    return getattr(channel, "handshake_seconds", None)


def threaded_sample(count, payload, frames, family, capacity=1, tls=None):
    streaming = family == "stream"
    expected = compute(payload) if family == "mixed" else None
    started, finished = [], []
    start = Barrier(count * 2 + 1, timeout=30,
                    action=lambda: started.extend((perf_counter(), process_time())))
    finish = Barrier(count * 2 + 1, timeout=30,
                     action=lambda: finished.extend((perf_counter(), process_time())))
    results = []

    def actor(connect, sender, result):
        try:
            with connect() as conn:
                tune(conn, streaming)
                stream = conn.open_stream()
                if family == "raw":
                    send = conn._socket.sendall

                    def recv():
                        return read_exact(conn._socket, len(payload))
                else:
                    send, recv = stream.send, stream.recv
                start.wait()
                began = perf_counter()
                latencies = []
                if streaming:
                    for sending in (sender, not sender):
                        for _ in range(frames):
                            stamp = perf_counter()
                            if sending:
                                send(payload)
                            else:
                                check(recv(), payload, expected)
                            if sending:
                                latencies.append(perf_counter() - stamp)
                else:
                    for _ in range(frames):
                        stamp = perf_counter()
                        if sender:
                            send(payload)
                        check(recv(), payload, expected)
                        if not sender:
                            send(payload)
                        else:
                            latencies.append(perf_counter() - stamp)
                result.set_result((latencies, perf_counter() - began, conn._native_bytes, handshake_time(conn)))
                finish.wait()
        except BaseException as exc:
            if not result.done():
                result.set_exception(exc)
            start.abort()
            finish.abort()

    def spawn(connect, sender):
        result = Future()
        thread = Thread(target=actor, args=(connect, sender, result))
        thread.start()
        results.append((thread, result))

    began = perf_counter()
    with listener(count) as address:
        address.settimeout(30)
        host, port = address.getsockname()
        try:
            def client():
                if tls is not None:
                    return zicomm.connect_tls(host, port, ssl_context=tls[1], capacity=capacity)
                return zicomm.connect(host, port, capacity=capacity, timeout=30)

            def adopt(sock):
                if tls is not None:
                    return zicomm.adopt_tls_socket(sock, ssl_context=tls[0], capacity=capacity)
                return zicomm.adopt_socket(sock, capacity=capacity)

            for _ in range(count):
                spawn(client, True)
            for _ in range(count):
                sock, _ = address.accept()
                sock.settimeout(30)
                spawn(lambda sock=sock: adopt(sock), False)
            start.wait()
            finish.wait()
        except BaseException:
            start.abort()
            finish.abort()
            raise
        finally:
            for thread, _ in results:
                thread.join()
    return (started[0] - began, finished[0] - started[0], finished[1] - started[1],
            [result.result() for _, result in results])


async def asynchronous_sample(count, payload, frames, family, capacity=1, tls=None):
    streaming = family == "stream"
    expected = compute(payload) if family == "mixed" else None
    loop = asyncio.get_running_loop()
    readiness = asyncio.Queue(maxsize=count * 2)
    start = asyncio.Event()
    done = asyncio.Queue(maxsize=count * 2)

    async def actor(connection, sender):
        async with connection as conn:
            tune(conn, streaming)
            stream = await conn.open_stream()
            if family == "raw":
                async def send(data):
                    await asyncio.sleep(0)
                    await loop.sock_sendall(conn._socket, data)

                async def recv():
                    return await read_exact_async(loop, conn._socket, len(payload))
            else:
                send, recv = stream.send, stream.recv
            readiness.put_nowait(None)
            await start.wait()
            began = perf_counter()
            latencies = []
            if streaming:
                for sending in (sender, not sender):
                    for _ in range(frames):
                        stamp = perf_counter()
                        if sending:
                            await send(payload)
                        else:
                            check(await recv(), payload, expected)
                        if sending:
                            latencies.append(perf_counter() - stamp)
            else:
                for _ in range(frames):
                    stamp = perf_counter()
                    if sender:
                        await send(payload)
                    check(await recv(), payload, expected)
                    if not sender:
                        await send(payload)
                    else:
                        latencies.append(perf_counter() - stamp)
            done.put_nowait((latencies, perf_counter() - began, conn._native_bytes, handshake_time(conn)))

    async def server_endpoint(sock):
        with sock:
            sock.setblocking(False)
            conn = (await zicomm.adopt_tls_socket_async(sock, ssl_context=tls[0], capacity=capacity)
                    if tls is not None else zicomm.adopt_socket_async(sock, capacity=capacity))
            await actor(conn, False)

    began = perf_counter()
    with listener(count) as address:
        address.setblocking(False)
        host, port = address.getsockname()
        async with asyncio.timeout(30), asyncio.TaskGroup() as workers:
            for _ in range(count):
                conn = (zicomm.connect_tls_async(host, port, ssl_context=tls[1], capacity=capacity)
                        if tls is not None else zicomm.connect_async(host, port, capacity=capacity))
                workers.create_task(actor(conn, True))
            for _ in range(count):
                sock, _ = await loop.sock_accept(address)
                workers.create_task(server_endpoint(sock))
            for _ in range(count * 2):
                await readiness.get()
            setup = perf_counter() - began
            cpu_start = process_time()
            run_start = perf_counter()
            start.set()
            results = [await done.get() for _ in range(count * 2)]
            elapsed = perf_counter() - run_start
            cpu = process_time() - cpu_start
    return setup, elapsed, cpu, results


def run_case(mode, sessions, family, size, samples, frames=None, capacity=1, tls=None):
    if frames is None:
        frames = 16 if family == "stream" else 64
    payload = bytes(range(256)) * (size // 256) + bytes(range(size % 256))
    run = threaded_sample if mode == "threads" else lambda *args: asyncio.run(asynchronous_sample(*args))
    run(sessions, payload, frames, family, capacity, tls)
    observations = [run(sessions, payload, frames, family, capacity, tls) for _ in range(samples)]
    rates, bandwidth, cpu_use, setups, progress, latency, tail = [], [], [], [], [], [], []
    latency_samples = []
    handshakes = []
    for setup, elapsed, cpu, endpoints in observations:
        count = sessions * frames * 2
        rates.append(count / elapsed)
        bandwidth.append(count * size / elapsed / 1048576)
        cpu_use.append(cpu / elapsed * 100)
        setups.append(setup * 1000)
        progress.append(max(row[1] for row in endpoints) * 1000)
        if tls is not None:
            handshakes.append(median(row[3] for row in endpoints) * 1000)
        times = sorted(t for row in endpoints for t in row[0])
        latency_samples.extend(times)
        latency.append(median(times) * 1e6)
        tail.append(times[(len(times) - 1) * 95 // 100] * 1e6)
    latency_samples.sort()
    return {
        "family": family, "sessions": sessions, "payload_bytes": size, "samples": samples,
        "frames_per_session_each_direction": frames,
        "frames_per_second": summary(rates), "payload_mib_per_second": summary(bandwidth),
        "setup_ms": summary(setups), "cpu_percent_one_core": summary(cpu_use),
        "tls_handshake_ms": summary(handshakes) if handshakes else None,
        "latency_kind": "send" if family == "stream" else "round_trip",
        "median_us": summary(latency), "p95_us": summary(tail),
        "pooled_latency_count": len(latency_samples),
        "pooled_p99_us": (latency_samples[(len(latency_samples) - 1) * 99 // 100] * 1e6
                           if len(latency_samples) >= 1000 else None),
        "observed_max_us": latency_samples[-1] * 1e6,
        "registry_capacity": capacity,
        "median_frames_per_cpu_second": median(
            sessions * frames * 2 / sample[2] for sample in observations
        ),
        "slowest_endpoint_ms": summary(progress),
        "native_bytes_per_endpoint": observations[0][3][0][2],
        "peak_rss_so_far_kib": peak_rss(),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mode", choices=("threads", "asyncio"))
    parser.add_argument("--family", choices=("network", "mixed", "stream", "raw"), required=True)
    parser.add_argument("--samples", type=int, default=3)
    parser.add_argument("--connections", type=int, nargs="+", default=(1, 2, 4, 8, 16, 32, 64))
    parser.add_argument("--payloads", type=int, nargs="+")
    parser.add_argument("--frames", type=int)
    parser.add_argument("--capacity", type=int, default=1)
    args = parser.parse_args()
    if args.samples < 2:
        parser.error("at least two measured samples are required")
    sizes = args.payloads or ((65536,) if args.family == "stream" else (64, 1024, 4096, 65536))
    if (any(not 1 <= n <= 64 for n in args.connections) or
            any(not 1 <= size <= 65536 for size in sizes) or
            not 1 <= args.capacity <= 65536 or (args.frames is not None and args.frames < 1)):
        parser.error("invalid connection count, payload size, registry capacity or frame count")
    payload = bytes(range(64))
    compute_times = []
    for _ in range(args.samples):
        start = perf_counter()
        for _ in range(1000):
            compute(payload)
        compute_times.append((perf_counter() - start) / 1000 * 1e6)
    print(json.dumps({
        "mode": args.mode, "gil": sys._is_gil_enabled(), "python": platform.python_version(),
        "platform": platform.platform(), "logical_cpus": os.cpu_count(),
        "affinity": sorted(os.sched_getaffinity(0)) if hasattr(os, "sched_getaffinity") else None,
        "python_compute_64b_us": summary(compute_times),
        "raw_loopback_64b_round_trip_us": summary([
            raw_loopback(payload, 1000) * 1e6 for _ in range(args.samples)
        ]),
        "native_lifecycle_64b_with_python_calls_us": summary([
            native_components(payload, 1000) * 1e6 for _ in range(args.samples)
        ]),
    }), flush=True)
    previous = {}
    baseline = {}
    for sessions in sorted(set(args.connections)):
        for size in sizes:
            result = run_case(args.mode, sessions, args.family, size, args.samples,
                              args.frames, args.capacity)
            rate = result["frames_per_second"]["median"]
            if sessions == 1:
                baseline[size] = rate
            result["speedup_from_one"] = rate / baseline[size] if size in baseline else None
            result["frames_per_second_added"] = rate - previous[size] if size in previous else None
            previous[size] = rate
            print(json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
