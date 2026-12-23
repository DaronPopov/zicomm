# Performance methodology

Run the serial benchmark in ReleaseFast on a quiet machine. Each row uses a warmup of one tenth of the stated sample iterations and five measured samples by default. Reported rates derive from the median batch duration. The harness reports the throughput range and median absolute deviation (MAD) of duration. The operation count is per sample. Each encode or decode counts as one frame. Coalesced receive counts two frames per iteration and includes settlement. Independent stream progression counts one commit on each of two distinct streams. Registry retire/reuse counts a whole close, retire, and replacement admission as one operation.

Fixture initialization and data preparation occur outside timed loops. Registry admission times batches of 32 from an empty fixed-capacity registry, with cleanup outside each timed batch. Lookup and sequencing use capacity 32 and occupancy 24, targeting the last live ID for wire lookup. The retire/reuse cycle varies occupancy from 23 to 24. Workload results feed checksums or compiler observation barriers. Timing includes loop and observation costs. Decode borrows the payload, so its reported payload MiB/s describes bytes represented by decoded frames, not bytes copied or read.

The clock is Zig 0.16.0's monotonic `std.Io.Clock.awake`. Its nominal platform resolution is printed at startup. Clock calls, OS scheduling, compiler optimization, CPU frequency, and warm-cache effects can affect reported rates. Registry admission includes clock overhead per batch. Decimal digits show the reporting format, not timer accuracy. Serial ns/op is a median batch average, not a distribution of individual request latencies. These sample counts do not support useful tail percentiles.

Stress measures aggregate frame pipelines from event release through the last join, including worker-local setup, validation, retirement, and join overhead. Post-join reference verification is outside the measured interval. A stress operation is one frame pipeline. Its rate does not estimate parallel per-operation latency. All throughput columns use payload bytes, excluding the 24-byte header.

Record a baseline with compiler, revision, platform, CPU, workload settings, and optimization mode. Compare on the same host and repeat if results vary. Machine-specific thresholds and automatic regression gates remain deferred.

## Python TCP scaling and backpressure

Linux x86_64, kernel 7.0.0-38, glibc 2.43, Intel Core i7-11700 with 8 physical cores, 16 logical CPUs, SMT enabled, and about 61.6 GiB RAM. The available affinity mask was CPUs 0–15, with siblings `n` and `n+8`. The frequency governor was `powersave`. Chrome and the desktop session remained active. Both CPython builds were 3.15.0, the free-threaded GIL stayed disabled, and all models used the same Zig 0.16.0 ReleaseFast core. uv was 0.13.1.


### Scaling and affinity

The primary matrix used 1–64 connections in powers of two, 256 exchanges per connection, one warmup and three samples. All four models ran 1 KiB mixed and 4 KiB framed and unframed traffic. The 64 B and 64 KiB controls ran at eight and 32 connections. Client and server share one process and any imposed CPU budget. The raw control uses the same endpoint ownership, sockets, options and pacing and bypasses framing during transfer. It retains comparable endpoint setup. RTT includes both socket paths, framing and, in mixed runs, deterministic Python calculation on both peers. p99 pools at least 1,000 observations. The data also contain p95, maxima, measured sample counts and throughput ranges.

| Mixed 1 KiB, free-threaded threads | Frames/s | Gain over one connection | Frames per CPU-second | CPU cores | Median / p99 RTT |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 8 | 140,196 | 5.1× | 17,173 | 8.1 | 109 / 174 µs |
| 16 | 160,483 | 5.9× | 14,859 | 10.9 | 138 / 569 µs |
| 32 | 186,421 | 6.8× | 14,480 | 12.9 | 142 / 1,226 µs |
| 64 | 192,643 | 7.1× | 14,201 | 13.6 | 353 / 1,912 µs |

Throughput per CPU-second was already falling at eight connections. Doubling from 32 to 64 added just 6,223 frames/s while p99 rose 56%. Conventional threads stayed near 25,000 frames/s from eight to 64, and both asyncio loops remained near one CPU core. At 64 connections conventional threaded p99 was 14.3 ms while its median throughput declined.

A five-sample, 1,024-exchange repeat of the free-threaded 4 KiB network case peaked at **870,204 frames/s at 16 connections**, then reached **846,520 at 32** and **506,999 at 64**. The unframed control also peaked at 16, at 1.28M payload blocks/s, and fell to 1.07M at 64. Framed p99 rose from 56 to 778 µs and raw p99 rose from 34 to 365 µs. The shared peak implicates the socket and thread execution path in the saturation. The larger framed drop leaves additional overhead unresolved.

| CPU placement, 16 mixed connections | Free-threaded frames/s | Conventional frames/s |
| --- | ---: | ---: |
| One logical CPU | 31,400 | 32,900 |
| Two SMT siblings | 29,400 | 21,000 |
| Two physical cores | 59,900 | 26,400 |
| Four physical cores | 112,100 | 27,200 |
| Eight physical cores, one thread each | 202,900 | 25,800 |
| Full 16 logical CPUs | 151,100 | 23,200 |

The physical-core comparison supports a CPU-capacity limit for mixed execution. In the socket-free control, free-threaded Python peaked at 309,000 verified calculations/s with eight workers, below which four workers delivered 165,000. Sixteen workers used 15.7 core equivalents and delivered 292,000. Conventional Python stayed around 44,000–47,000/s at roughly one core. SMT placement and contention matter here, with exact kernel and frequency effects unresolved.

CPython all-thread sampling at 16 mixed connections found the calculation loop and the socket send/receive call sites most often. The free-threaded capture had a high sampling error rate of about 72%, versus about 21% conventional. These samples identify hot paths with limited precision. Kernel counters were unavailable because `perf_event_paranoid=4` denied access. The profiles could not separate kernel scheduling, copying, allocation and native locking reliably.

### Socket-free protocol controls

Median ns/op at 64 B. Zig and C ABI reuse caller storage, while Python includes object conversion, copies of decoded payloads and allocation for new sessions. Ingress/egress includes prepare, commit, admission and both settlements.

| Operation | Zig direct | C ABI | Conventional Python | Free-threaded Python |
| --- | ---: | ---: | ---: | ---: |
| Encode | 5.3 | 6.9 | 94 | 117 |
| Decode | 1.7 | 3.8 | 300 | 346 |
| Session and stream lifecycle | 4.0 | 20.1 | 223 | 251 |
| Ingress and egress | 32.0 | 41.6 | 312 | 356 |

Changing registry capacity from one to eight still allows one active frame per direction. It did not remove the mixed scaling knee. The experiment cannot measure the effect of multiple committed frames, which would require a different ownership contract. Production code and its frame window were left unchanged.

### Pressure, large transfers and memory

The one-connection pressure case transfers 4 MiB of indexed 64 KiB frames with CRC verification. The receiver observes one full native pending frame by requesting the other stream, then accepts it. Three runs per case followed a warmup. The table reports elapsed send time only for frames that encountered a short write or would-block. It includes work around those syscalls.

| Consumer or socket control | Payload MiB/s | Time in pressured sends | Longest pressured send |
| --- | ---: | ---: | ---: |
| Immediate, 32 KiB requested send buffer | 1.74 | 2.30 s | 42 ms |
| 1 ms delay per frame | 51.94 | 76 ms | 2.5 ms |
| 10 ms delay per frame | 6.08 | 657 ms | 20.6 ms |
| Stall 50 ms, then resume | 1.67 | 2.40 s | 42 ms |
| Immediate, 64 KiB requested send buffer | 688.26 | 1.0 ms | 0.1 ms |

Linux reported 65,536 bytes for the smaller socket setting, below a 65,560-byte wire frame. It reported 131,072 bytes for the larger setting. The repeat isolated a major socket-configuration effect. Consumer pacing also changed progress, so the fast-consumer row does not establish a general speed limit. The stall observed up to 16,360 bytes of retained suffix and one 65,536-byte pending native payload. A pressured send first completed about 0.3 ms after releasing the stall. Reset tests delivered an error during a pressured send and a blocked receive. An independent connection remained usable. A pending stream could not be retired until its frame was consumed or the session closed.

| Bulk transfer | Median time | Median payload rate | Process peak RSS |
| --- | ---: | ---: | ---: |
| 1 MiB | 1.8 ms | 561 MiB/s | 30.0 MiB |
| 64 MiB | 77 ms | 828 MiB/s | 29.9 MiB |
| 1 GiB | 1.08 s | 949 MiB/s | 30.0 MiB |

The bulk runner generates and verifies one frame at a time. Three fresh processes per size after warmup validated the complete CRC and frame order. Process high-water RSS stayed near 30 MiB across these sizes. Dedicated 4 KiB threaded runs at 1, 8, 32 and 64 connections used **33, 44, 78 and 120 MiB** free-threaded, and **24, 26, 35 and 46 MiB** conventional. Each connection has two endpoints. Each capacity-one endpoint accounts for 131,824 native bytes, up to 16 KiB retained input, and up to 65,560 bytes of outbound Python copy. Total RSS also includes allocator overhead, thread stacks, timing samples and Python objects. Kernel socket memory is outside process RSS.

### Reproduction

[Saved measurements](../python/benchmarks/results/pass21.json) contain the compact summaries, affinity masks, and wheel digest. For example:

```sh
python -I python/benchmarks/network.py threads --family mixed --payloads 1024 --frames 256
taskset -c 0-7 python -I python/benchmarks/network.py threads --family mixed --connections 16 --payloads 1024 --frames 256
python -B python/benchmarks/scaling.py transfer --mib 1024
uv run --no-project --with matplotlib python/benchmarks/plot_scaling.py \
  python/benchmarks/results/pass21.json mixed-scaling.png
```

Linux native qualification passed. The macOS arm64 core cross-built, with networking measurements and native execution unverified.

## Python mutual TLS

Linux x86_64 on an Intel Core i7-11700 with 8 physical cores, 16 logical CPUs, Zig 0.16.0 ReleaseFast, and CPython 3.15.0 with OpenSSL 3.5.9. Free-threaded CPython ran with the GIL disabled. Plain and TLS fixtures used the same native framing path, socket ownership, payloads and deterministic checks. Runs covered 1, 2, 4, 8 and 16 connections at 64 B, 1 KiB, 4 KiB and 64 KiB. Mixed used 1 KiB plus 256 Python integer steps on each received frame. Each case used one warmup and three measured samples of 128 exchanges per connection in each direction. The TLS timer covers the standard-library handshake from its first attempt to local completion, excluding DNS, TCP connect and native registration. The JSON contains aggregate setup, min/max, pooled p99 where at least 1,000 samples were available, CPU and process peak RSS.

| Eight connections, frames/s | Conventional threads plain / TLS | Free-threaded threads plain / TLS | Conventional asyncio plain / TLS | Free-threaded asyncio plain / TLS |
| --- | ---: | ---: | ---: | ---: |
| 64 B | 77,740 / 62,763 | 650,519 / 416,681 | 61,625 / 55,965 | 57,314 / 51,509 |
| 1 KiB | 76,898 / 60,624 | 595,744 / 386,606 | 59,436 / 51,079 | 56,806 / 48,532 |
| 4 KiB | 73,619 / 58,171 | 537,882 / 343,306 | 55,702 / 46,589 | 52,454 / 44,198 |
| 64 KiB | 25,205 / 21,704 | 158,939 / 97,067 | 23,538 / 12,732 | 22,305 / 11,795 |
| Mixed 1 KiB | 25,827 / 23,512 | 157,041 / 138,613 | 25,073 / 23,908 | 25,071 / 23,177 |

| Eight TLS connections, 1 KiB | Median handshake | RTT median / p95 / p99 | CPU cores | Process peak RSS |
| --- | ---: | ---: | ---: | ---: |
| Conventional threads | 1.51 ms | 245 / 437 / 566 µs | 2.41 | 33.1 MiB |
| Free-threaded threads | 1.31 ms | 38 / 46 / 71 µs | 10.09 | 55.2 MiB |
| Conventional asyncio | 6.40 ms | 295 / 401 / 570 µs | 1.00 | 36.4 MiB |
| Free-threaded asyncio | 6.74 ms | 313 / 407 / 593 µs | 1.00 | 45.6 MiB |

One connection completed the TLS handshake in approximately 1.0–1.1 ms across all four modes. The free-threaded threaded 1 KiB TLS rate increased from 87,002 at one connection to 549,358 at 16, using 13.18 CPU cores and reaching 73.4 MiB high-water RSS. Conventional threads peaked at two connections in this matrix. Single-loop asyncio stayed near one core. At eight connections, TLS reduced free-threaded threaded network throughput by 35% and mixed throughput by 12%. These are whole-path costs, with no attribution to a particular cryptographic primitive. RSS is cumulative within a benchmark process.

A separate 1 MiB async pressure run observed **131,120 B** in the Python stream reader, **16,360 B** of retained Zicomm input suffix, **65,560 B** of committed Python output, and **65,670 B** in the TLS transport's pending-write metric. The kernel reported a socket send capacity of **8,192 B**. Native storage remained 131,824 B per capacity-one endpoint. The transport metric combines pending plaintext and outbound TLS data, and the snapshots do not establish OpenSSL or kernel memory bounds.

[Saved results](../python/benchmarks/results/pass22.json) include all measured cases. To reproduce a subset from an environment with Zicomm installed:

```sh
python -B python/benchmarks/tls_network.py threads --secure --family mixed
python -B python/benchmarks/tls_network.py threads --family mixed
python -B python/benchmarks/tls_network.py asyncio --secure --pressure
```

## Bun runtime

From the [Bun package](bun.md), run `bun run bench`. Each run writes a new directory under `zig-out/`. The local, TCP, direct C, paired and worker matrices have five recorded samples after warmup. The Python comparison runs when the repository environment is present. Benchmark-only native probes live outside the shipped bridge.

The historical desktop used an i7-11700, Ubuntu 26.04.1, Bun 1.5.0+9749a871a and Zig 0.16.0. The following medians describe the original experiments. Codec rows count an encode/decode pair. TCP rows count a request and response of equal wire length with one outstanding request. GB/s uses one logical application payload per operation.

| Workload | 64 B ops/s | 64 KiB ops/s |
|---|---:|---:|
| Initial C ABI codec | 28,962,086 | 1,330,119 |
| Initial TypeScript codec | 3,077,939 | 222,438 |
| Initial Bun FFI codec | 1,156,809 | 199,959 |
| Reusable Bun codec | 4,431,717 | 697,650 |
| Initial raw Bun TCP | 147,704 | 34,683 |
| Initial Bun session TCP | 102,504 | 15,700 |
| Matched TypeScript framing TCP | 131,869 | 19,243 |
| Matched native session TCP | 118,154 | 20,557 |

The original no-op FFI call took about 5 ns warmed at 64 B. The allocating codec pair took 832 ns in the same probe. Buffer and metadata reuse gave a larger gain than fusing individual transitions. The lightweight TypeScript codec allocated its output. Small-message TCP still trailed that control. The matched 64 KiB comparison varied between runs, so it does not establish a general TCP advantage.

For an in-memory exchange, preparation and ingress assembly each copy N bytes. Materializing the wire and payload adds N+24 and N bytes. Local native forwarding with a metadata consumer reduced eight crossings to four and four payload copies to two. TCP retains a third copy for the JS wire. These counts exclude socket internals and kernel copies. The fully materialized and metadata-only interfaces return different results.

With eight streams and 16 ready 64-byte rows, the native batch achieved 8.48M frames/s against 2.71M for the TypeScript session reference. The reference won at batch size one. The oldest row waited 12.47 µs at median in a separate synthetic arrival test. Queue time is excluded from ready-batch processing latency. The benchmark's batch column denotes row count, TCP window or worker count. CPU covers the process and RSS is its cumulative high-water mark. A 1 ms timer measures event-loop delay.

### Evidence and exact replay

[Raw research archive](../research/bun.tar.xz) contains the original CSV samples and logs, including the independent replay. Extract outside the checkout. Historical reports, generated medians, copy instrumentation and original harnesses remain in Git at [B01](https://github.com/DaronPopov/zicomm/tree/bea473c0f328d93676dac624667d5f65fb7f5e39/bun) and [B02](https://github.com/DaronPopov/zicomm/tree/234aeed58c1bb03d005135aba6ac1171f9cd51a0/b02). The latter includes the unchanged earlier control. Use the pinned harness for historical labels and allocation behavior.

From the repository root with uv, npm, GCC, Zig 0.16.0, GNU strip and strace available, the following reproduces both experiments in a detached worktree. The harness requires the specified Bun revision, a free-threaded Python 3.15 environment and available loopback test ports.

```sh
work=$(mktemp -d)
git worktree add --detach "$work/source" 234aeed58c1bb03d005135aba6ac1171f9cd51a0
npm install --prefix "$work/tool" @oven/bun-linux-x64@1.5.0
export PATH="$work/tool/node_modules/@oven/bun-linux-x64/bin:$PATH"
(cd "$work/source" && uv sync --python 3.15t && sh b02/run.sh)
```

Keep the output directory printed by the harness before removing the worktree. Exact rates depend on machine load, JIT and allocator state.
