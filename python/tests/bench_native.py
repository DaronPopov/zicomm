"""Measure local Python call and independent session throughput."""

from statistics import median
import sys
import threading
from time import perf_counter_ns

import zicomm


SAMPLES = 5
ITERATIONS = 50_000
PAYLOAD = bytes(range(64))
FRAME = zicomm.encode(1, 0, PAYLOAD)


def initialize():
    zicomm.Session(capacity=8).close()


def sample(call):
    for _ in range(2_000):
        call()
    values = []
    for _ in range(SAMPLES):
        start = perf_counter_ns()
        for _ in range(ITERATIONS):
            call()
        values.append((perf_counter_ns() - start) / ITERATIONS)
    return sorted(values)


def concurrent(count):
    barrier = threading.Barrier(count + 1)
    ops = [0] * count

    def worker(i):
        barrier.wait()
        for _ in range(ITERATIONS):
            session = zicomm.Session(capacity=8)
            stream = session.open_stream()
            stream.close()
            session.close()
        ops[i] = ITERATIONS

    workers = [threading.Thread(target=worker, args=(i,)) for i in range(count)]
    for thread in workers:
        thread.start()
    start = perf_counter_ns()
    barrier.wait()
    for thread in workers:
        thread.join()
    assert sum(ops) == ITERATIONS * count
    return sum(ops) * 1e9 / (perf_counter_ns() - start)


def main():
    print(sys.version.splitlines()[0], "GIL", sys._is_gil_enabled(), "samples", SAMPLES)
    for name, operation in (
        ("encode 64 B", lambda: zicomm.encode(1, 0, PAYLOAD)),
        ("decode 64 B", lambda: zicomm.decode(FRAME)),
        ("Session(8) init and close", initialize),
    ):
        values = sample(operation)
        print(f"{name}: {median(values):.1f} ns/op ({values[0]:.1f}–{values[-1]:.1f})")
    for workers in (1, 2, 4):
        concurrent(workers)
        values = sorted(concurrent(workers) for _ in range(SAMPLES))
        print(f"{workers} threads: {median(values):,.0f} sessions/s ({values[0]:,.0f}–{values[-1]:,.0f})")


if __name__ == "__main__":
    main()
