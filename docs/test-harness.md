# Qualification harness

`tests/root.zig` runs the deterministic correctness suite, including bounded harness self-tests. `tests/qualify.zig` is the separate benchmark and stress executable. Shared fixtures and metrics live under `tests/harness/`. Workloads live under `tests/bench/` and `tests/stress/`.

```sh
zig build
zig build test
zig build test -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast
zig build stress -Doptimize=ReleaseFast
zig build stress -Doptimize=ReleaseFast -- --workers 2 --cycles 15000
zig build bench -Doptimize=ReleaseFast -- --extended
zig build stress -Doptimize=ReleaseFast -- --extended
zig build harness-build -Dtarget=x86_64-windows -Doptimize=ReleaseFast
```

- **Correctness** Both build entry points run the same suite, including the existing wire, receive, stream, and session tests. Harness tests use short fixed workloads and injected failures. Assertions do not use elapsed time or scheduling order.
- **Benchmark** A single worker executes each workload in series. Extended mode uses eight times the default iterations per sample.
- **Stress** The default sweep runs 1, 2, 4, and 8 workers, with 15,000 cycles per worker. Extended mode uses 150,000. Use `--workers` to select any count from 1 through 8 and `--cycles` to override the cycle count from 1 through 250,000. Each cycle initializes independent protocol state, verifies two frame pipelines, and settles and retires its resources.

## Worker start and completion

The orchestrator prepares a fixed array of jobs, each with its own backing storage, seed, and result slot. A worker waits on a one-shot `std.Io.Event` and touches only its own fixture and result. After the last successful spawn, the orchestrator sets the event. The event remains set, so a late waiter can proceed. The release does not wait for a participant count.

If spawning fails, the orchestrator publishes cancellation before setting the event and joins the successfully spawned prefix. Those workers publish cancellation without entering protocol code. On a normal start, every worker runs its finite workload and publishes one result. The orchestrator joins every thread before reading the result slots or propagating a worker error. A worker failure does not interrupt other finite jobs. No protocol operation holds a synchronization lock. Worker inputs and results are deterministic. Operating-system scheduling is nondeterministic.

Stress checks full decoded payloads, assembled metadata, sequence progression, handle resolution, and stale handle rejection. After joining, the orchestrator validates each worker's count and checksum against an independent seeded reference and aggregates the verified results. Stress shares no mutable protocol state and qualifies independent fixtures only.
