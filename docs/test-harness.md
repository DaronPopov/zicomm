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

## Ingress qualification

Correctness tests include all two-chunk splits of a fixture, settlement and generation boundaries, and seeded schedules with three interleaved streams and varying readiness and settlement delays. A failing seeded schedule prints its seed.

The serial suite includes complete, 17-byte fragmented, bytewise, coalesced interleaved, and backpressure ingress workloads. Stress can run ingress with one independently owned coordinator and session per worker.

```sh
zig build bench -Doptimize=ReleaseFast -- --json
zig build stress -Doptimize=ReleaseFast -- --work ingress --json
```

## Egress qualification

Correctness tests cover preparation atomicity, stream and session lifecycle errors, committed-view stability, partial writes, seeded schedules, and round trips through separate sending and receiving sessions. The serial benchmark measures isolated phases, complete production, and fragmented in-memory round trips. Egress stress uses a distinct sender and receiver per worker and checks sequence, payload, and checksum.

```sh
zig build bench -Doptimize=ReleaseFast -- --json
zig build stress -Doptimize=ReleaseFast -- --work egress --extended --json
```

## Transport qualification

Correctness uses bounded memory links to exercise duplex ordering, wraparound, one-byte I/O, coalesced reads, retained suffixes, half-close, injected failures, and explicit egress failure. Seeded schedules vary write and read limits across independently registered streams.

Serial workloads time raw reference adapter copies, partial I/O, full in-memory frame exchanges, and backpressure probes. Each stress worker owns a separate reference link and sender and receiver sessions. This is in-memory transport qualification.

```sh
zig build bench -Doptimize=ReleaseFast -- --json
zig build stress -Doptimize=ReleaseFast -- --work transport --extended --json
```

## Native transports

Use `zig build native-test -Dnative=true -Dtls=true` for real Linux TCP, filesystem IPC, and TLS 1.3 qualification. Use the same options with `zig build test` to include the baseline suite. Native tests use loopback or restricted temporary paths and generate local test credentials. The `native-bench` step uses independent serial processes. Run it with `-Doptimize=ReleaseFast -j1` to avoid concurrent benchmark runs. The ordinary `bench` and `stress` steps continue to exercise the existing in-memory workloads. See [Native transports](native-transports.md).

Pass 15 adds `zig build native-test -Dhttp2=true` and `zig build native-bench -Dhttp2=true -Doptimize=ReleaseFast -j1`. The fixture drives two independently authenticated endpoints over loopback. It exercises CONNECT, frame sequencing, flow-control credit exhaustion and resumption, directional END_STREAM, stream reset, premature TCP closure, and endpoint or TLS identity rejection. Certificate generation is shared by TLS and HTTP/2 suites in a combined build.

Pass 16 adds `zig build native-test -Dwebsocket=true` and the matching `native-bench` selector. It uses actual libwebsockets client and server contexts, a loopback listener and ephemeral certificates for WSS. The same build certificate step supports the TLS, HTTP/2 and WSS suites. See [WebSocket qualification](websocket.md).
