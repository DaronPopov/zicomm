# Qualification harness

`tests/root.zig` runs the deterministic correctness suite, including bounded harness self-tests. `tests/qualify.zig` provides the entry point for the benchmark and stress executable and for the separate active-set executable. Shared fixtures and metrics live under `tests/harness/`. Workloads live under `tests/bench/` and `tests/stress/`.

```sh
zig build
zig build test
zig build test -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast
zig build stress -Doptimize=ReleaseFast
zig build stress -Doptimize=ReleaseFast -- --workers 2 --cycles 15000
zig build bench -Doptimize=ReleaseFast -- --extended
zig build stress -Doptimize=ReleaseFast -- --extended
```

- **Correctness** Both build entry points run the same suite, including the existing wire, receive, stream, and session tests. Harness tests use short fixed workloads and injected failures. Assertions do not use elapsed time or scheduling order.
- **Benchmark** A single worker executes each workload in series. Extended mode uses eight times the default iterations per sample.
- **Stress** The default sweep runs 1, 2, 4, and 8 workers, with 15,000 cycles per worker. Extended mode uses 150,000. Use `--workers` to select any count from 1 through 16 and `--cycles` to override the cycle count from 1 through 250,000. Each cycle initializes independent protocol state, verifies two frame pipelines, and settles and retires its resources.

## Worker start and completion

The orchestrator prepares a fixed array of jobs, each with its own backing storage, seed, and result slot. A worker waits on a one-shot `std.Io.Event` and touches only its own fixture and result. After the last successful spawn, the orchestrator sets the event. The event remains set, so a late waiter can proceed. The release does not wait for a participant count.

If spawning fails, the orchestrator publishes cancellation before setting the event and joins the successfully spawned prefix. Those workers publish cancellation without entering protocol code. On a normal start, every worker runs its finite workload and publishes one result. The orchestrator joins every thread before reading the result slots or propagating a worker error. A worker failure does not interrupt other finite jobs. No protocol operation holds a synchronization lock. Worker inputs and results are deterministic. Operating-system scheduling is nondeterministic.

Stress checks full decoded payloads, assembled metadata, sequence progression, handle resolution, and stale handle rejection. After joining, the orchestrator validates each worker's count and checksum against an independent seeded reference and aggregates the verified results. Stress shares no mutable protocol state and qualifies independent fixtures only.

## Repeated measurements and controls

Both performance modes accept `--samples N` (odd, 1 through 15, default 5) and `--json`. JSON Lines go to stdout with raw durations and per-worker timing and rates. One stress sweep compares each worker count with its own one-worker workload baseline. Use `--workers 16` for an explicit wider run.

```sh
zig build bench -Doptimize=ReleaseFast -- --extended --json
zig build stress -Doptimize=ReleaseFast -- --extended --json
zig build stress -Doptimize=ReleaseFast -- --work startup --ready --json
zig build stress -Doptimize=ReleaseFast -- --work wire --payload 65536 --cycles 12000 --json
```

Stress accepts `--work pipeline|startup|integer|memory|wire|ingress|egress|transport`. The default pipeline is the full independent correctness workload. Startup dispatches one no-work completion per worker. Integer updates one local accumulator and memory updates a 64 KiB private array. Wire encodes, decodes, assembles, verifies, and settles one frame per iteration, with payloads from 1 through 65,536 bytes. Use `--ready` to wait for explicit worker readiness before releasing the common event. Readiness is an experimental control. The host waits for readiness only after successful creation of all requested workers, so the partial-spawn cleanup path releases and joins the started prefix without waiting for missing workers.

## Bounded active-set sweep

```sh
zig build active-set -Doptimize=ReleaseFast -- --json
```

Use `--samples N` for an odd count from 5 through 15 (default 5). The target runs only the six active-set scenarios. `zig build test` runs their deterministic correctness cases. See the [active-set qualification](active-set-qualification.md) for the matrix, metrics, and results.

## Coverage and native adapters

The core suite covers wire golden vectors, every two-chunk split of an ingress fixture, seeded schedules across independent streams, preparation and commitment failure paths, and partial I/O through bounded memory links. The serial harness measures individual phases and complete exchanges. Stress selects the corresponding independent workload with `--work ingress`, `--work egress`, or `--work transport`.

```sh
zig build test -Dnative=true -Dtls=true -Dhttp2=true -Dwebsocket=true
zig build native-bench -Dnative=true -Dtls=true -Doptimize=ReleaseFast -j1
zig build abi-test
```

Use `native-test` to run only the selected native suites. Native tests use loopback or restricted temporary paths and generate ephemeral certificates. Use `-j1` so native benchmarks run serially. The core `bench` and `stress` commands measure in-memory workloads. See [native dependencies](native-transports.md) and [Python qualification](python.md#install-with-uv).

## Private release checks

Build from two clean source directories on Linux x86-64 with the same compiler versions. Set `SOURCE_DATE_EPOCH=1797984000` for the release replay. Use the [C ABI install command](abi.md#installation-and-linking), [Python source build](python.md#install-with-uv) and [Bun packaging command](bun.md#install-and-connect). Compare the static archive, shared object, dual-tag wheel, source distribution and Bun tarball byte-for-byte. Release builds strip native debug information to avoid embedding build paths. Keep development wheels with test hooks separate.

Check the [README exchange](../README.md#exchange-two-messages) outside the checkout with each Python runtime and each Bun install form. Run the [standalone examples](../examples/README.md) against the packaged libraries. Test compiled Bun binaries with both shared objects present. Linux release checks use CPython 3.15.0, pip 26.3.1, Bun 1.5.0, TypeScript 5.9.3, Zig 0.16.0 and GCC 15.2. The release is private and subject to the [rights notice](../LICENSE).
