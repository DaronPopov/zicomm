# Performance methodology

Run the serial benchmark in ReleaseFast on a quiet machine. Each row uses a warmup of one tenth of the stated sample iterations and five measured samples by default. Reported rates derive from the median batch duration. Pass 10 adds the throughput range and median absolute deviation (MAD) of duration. The operation count is per sample. Each encode or decode counts as one frame. Coalesced receive counts two frames per iteration and includes settlement. Independent stream progression counts one commit on each of two distinct streams. Registry retire/reuse counts a whole close, retire, and replacement admission as one operation.

Fixture initialization and data preparation occur outside timed loops. Registry admission times batches of 32 from an empty fixed-capacity registry, with cleanup outside each timed batch. Lookup and sequencing use capacity 32 and occupancy 24, targeting the last live ID for wire lookup. The retire/reuse cycle varies occupancy from 23 to 24. Workload results feed checksums or compiler observation barriers. Timing includes loop and observation costs. Decode borrows the payload, so its reported payload MiB/s describes bytes represented by decoded frames, not bytes copied or read.

The clock is Zig 0.16.0's monotonic `std.Io.Clock.awake`. Its nominal platform resolution is printed at startup. Clock calls, OS scheduling, compiler optimization, CPU frequency, and warm-cache effects can affect reported rates. Registry admission includes clock overhead per batch. Decimal digits show the reporting format, not timer accuracy. Serial ns/op is a median batch average, not a distribution of individual request latencies. These sample counts do not support useful tail percentiles.

Stress measures aggregate frame pipelines from event release through the last join, including worker-local setup, validation, retirement, and join overhead. Post-join reference verification is outside the measured interval. A stress operation is one frame pipeline. Its rate does not estimate parallel per-operation latency. All throughput columns use payload bytes, excluding the 24-byte header.

Record a baseline with compiler, revision, platform, CPU, workload settings, and optimization mode. Compare on the same host and repeat if results vary. Machine-specific thresholds and automatic regression gates remain deferred.

## Pass 09 baseline

Measured on Linux x86_64, Intel Core i7-11700, 16 logical CPUs, Zig 0.16.0 ReleaseFast. Base revision `44942de1d88573a497255e995d375618c01d71b4` with the Pass 09 harness. The seed was `0x5a1c0900`, the nominal clock resolution was 1 ns, and workloads used the commands in [Qualification harness](test-harness.md). The default serial smoke and the extended serial run both completed all 20 workloads.

### Serial extended run

One worker, five samples per row. Zero payload on stream and registry rows indicates a metadata operation. Registry capacity was 32. Lookup, sequencing, and reuse ran at 24 live streams outside temporary retirement steps.

| Workload | Payload B/op | Ops/sample | Median ms/sample | Million ops/s | Payload MiB/s | ns/op |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `encode` | 0 | 1,600,000 | 1.73 | 926.09 | 0 | 1.1 |
| `decode` | 0 | 1,600,000 | 2.05 | 779.53 | 0 | 1.3 |
| `encode` | 64 | 1,600,000 | 6.16 | 259.58 | 15,843 | 3.9 |
| `decode` | 64 | 1,600,000 | 2.01 | 794.34 | 48,482 | 1.3 |
| `encode` | 4,096 | 65,536 | 3.47 | 18.87 | 73,694 | 53.0 |
| `decode` | 4,096 | 1,600,000 | 2.08 | 770.34 | 3,009,151 | 1.3 |
| `encode` | 65,536 | 65,536 | 79.56 | 0.82 | 51,482 | 1214.0 |
| `decode` | 65,536 | 1,600,000 | 2.02 | 790.95 | 49,434,128 | 1.3 |
| `receive_complete` | 64 | 800,000 | 7.97 | 100.32 | 6,123 | 10.0 |
| `receive_fragmented` | 64 | 400,000 | 11.14 | 35.89 | 2,191 | 27.9 |
| `receive_bytewise` | 64 | 80,000 | 27.19 | 2.94 | 180 | 339.8 |
| `receive_coalesced` | 64 | 800,000 | 7.75 | 103.22 | 6,300 | 9.7 |
| `stream_commit` | 0 | 1,600,000 | 8.22 | 194.74 | 0 | 5.1 |
| `stream_admit` | 0 | 1,600,000 | 1.15 | 1395.16 | 0 | 0.7 |
| `stream_independent` | 0 | 1,600,000 | 7.40 | 216.27 | 0 | 4.6 |
| `registry_admit` | 0 | 256,000 | 4.49 | 57.02 | 0 | 17.5 |
| `registry_handle` | 0 | 1,600,000 | 1.31 | 1219.96 | 0 | 0.8 |
| `registry_wire` | 0 | 1,600,000 | 14.07 | 113.75 | 0 | 8.8 |
| `registry_commit` | 0 | 1,600,000 | 8.21 | 194.77 | 0 | 5.1 |
| `registry_retire_reuse` | 0 | 400,000 | 9.18 | 43.59 | 0 | 22.9 |

### Concurrent stress

Each worker used 64-byte payloads and registry capacity 2. Each row is one elapsed run. All worker results passed the count and checksum checks. A separate one-worker run reproduced the default one-worker count and checksum. The observed throughput varies with worker count and scheduling. These runs establish bounded independent execution on this host.

| Workers | Cycles/worker | Total pipeline ops | Elapsed ms | Million pipeline ops/s | Payload MiB/s | Checksum |
| ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 1 | 15,000 | 30,000 | 1.71 | 17.52 | 1,069 | `0x462938907943601e` |
| 2 | 15,000 | 60,000 | 3.66 | 16.41 | 1,001 | `0xd966eabffcf6e432` |
| 4 | 15,000 | 120,000 | 4.84 | 24.81 | 1,514 | `0x7a95b0bff46ea06` |
| 8 | 15,000 | 240,000 | 5.06 | 47.41 | 2,894 | `0x5d5686ec9bb2d632` |
| 1 | 150,000 | 300,000 | 17.72 | 16.93 | 1,034 | `0xda0216e1f6b6bf1c` |
| 2 | 150,000 | 600,000 | 40.05 | 14.98 | 914 | `0xcc7b1e6806d67376` |
| 4 | 150,000 | 1,200,000 | 49.01 | 24.49 | 1,494 | `0x349f32fbf352d6e` |
| 8 | 150,000 | 2,400,000 | 51.83 | 46.31 | 2,826 | `0x3e5a0d27099d0bf8` |

## Pass 10 investigation

Zig 0.16.0 ReleaseFast on the same Linux x86_64 i7-11700 host. Linux exposed eight physical cores, two logical CPUs per core, 48 KiB L1D and 512 KiB L2 per core, and 16 MiB shared L3. Affinity was unrestricted except in the listed `taskset` runs. The reported CPU governor was `powersave`. Hardware event collection was denied by the host, so cache misses, migrations, actual frequencies, and memory bandwidth were not measured. [Raw samples and per-worker results](performance-pass10.jsonl)

### Scaling and the Pass 09 regression

Five reruns of the original extended Pass 09 harness reproduced the two-worker regression three times. Two-worker aggregate throughput ranged from 14.66 to 33.94 million pipelines/s. One-worker rates ranged from 15.70 to 17.26 million/s. Four and eight varied from 24.54 to 62.48 and 43.70 to 82.60 million/s respectively. All checksums matched the original report. The slowdown was real in some runs and unstable across identical commands.

Pass 10 keeps the pipeline workload and adds per-worker timing, separate spawn timing, and repeated runs. The first final sweep used nine samples per configuration, 150,000 cycles per worker, and a 408-byte fixture per worker. The production source is identical to Pass 09.

| Workers | Ops/sample | Median ms | MAD ms | Million ops/s (range) | Median worker million ops/s | Completion spread ms | Scaling |
| ---: | ---: | ---: | ---: | --- | ---: | ---: | ---: |
| 1 | 300,000 | 16.83 | 0.19 | 17.83 (17.31–18.09) | 17.93 | 0.00 | 1.00× |
| 2 | 600,000 | 17.32 | 0.17 | 34.64 (33.43–35.19) | 17.48 | 0.14 | 1.94× |
| 4 | 1,200,000 | 17.96 | 0.22 | 66.81 (65.21–67.68) | 17.14 | 0.46 | 3.75× |
| 8 | 2,400,000 | 25.58 | 0.44 | 93.82 (91.82–113.99) | 16.24 | 7.40 | 5.26× |

The median worker column takes the median worker-local rate within each sample and then across samples. Completion spread is the median difference between first and last worker completion timestamps. Aggregate timing includes release and joining. The second final sweep measured 17.74, 34.80, 66.02, and 110.61 million/s. Thus the final harness did not reproduce the two-worker regression in either sweep, while eight-worker results remained variable and sublinear.

### Scheduling and fixture layout

| Shared CPU mask | Workers | Million pipelines/s |
| --- | ---: | ---: |
| 0,1 (two cores) | 2 | 27.15 (18.29–35.43) |
| 0,8 (one core, two siblings) | 2 | 21.09 (17.97–21.54) |
| 0–7 (eight cores) | 8 | 89.08 (69.49–112.69) |
| 0–3,8–11 (four cores, both siblings) | 8 | 81.99 (63.63–82.55) |
| 0–15 (unrestricted) | 16 | 138.62 (110.44–145.53) |

The host scheduled workers within each shared mask. The experiment did not pin individual workers. The sibling mask reduced throughput at the same worker count. The unrestricted 16-worker test processed 4.8 million verified pipelines per sample at 138.62 million/s, or 7.78× the first one-worker median. These results demonstrate topology sensitivity on this host. They leave the cause of individual Pass 09 outliers unresolved.

The original harness wrote each result once; its worker fixture had hot mutable buffers. Packed Pass 10 jobs can share boundary cache lines. A temporary 64-byte-aligned candidate changed the job stride from 496 to 512 bytes. It improved the first two-worker run from 31.52 to 34.68 million/s, then reduced the repeat from 34.82 to 32.22 million/s. At eight workers, packed and isolated medians were 91–93 million/s in both comparisons. The temporary padding was removed. The comparison does not isolate hardware false sharing as a cause.

### Startup, bookkeeping, and working set

Startup-only controls separated thread creation from release through final join. The ready mode used the same one-shot event after all workers reported readiness.

| Workers | Event spawn µs | Event release-to-join µs | Ready release-to-join µs | Event join tail µs |
| ---: | ---: | ---: | ---: | ---: |
| 1 | 85.1 | 15.6 | 15.0 | 12.2 |
| 2 | 175.3 | 26.8 | 24.3 | 23.3 |
| 4 | 350.8 | 46.1 | 42.9 | 40.9 |
| 8 | 718.0 | 84.1 | 85.1 | 76.4 |

For the 300-cycle test, waiting for readiness changed the one-worker median from 52.3 to 49.2 µs and the eight-worker median from 155.9 to 142.4 µs, excluding the separate readiness wait. The eight-worker long pipeline took 25.6 ms with the baseline event and 25.5 ms with readiness. Readiness can affect short measurements. The measured startup and join intervals are too small to explain the original tens-of-milliseconds outliers on their own.

Worker-local controls and wire workloads use different operation units. Scaling below compares each row with its own one-worker baseline. Wire verifies payload bytes as well as framing. Its buffer footprint is three touched payload ranges plus the 24-byte header, excluding stack and registry metadata.

| Work | Active bytes/worker | Active bytes at 8 workers | 1 worker Mops/s | 2 | 4 | 8 | 8-worker scaling |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Integer | 0 | 0 | 2935.25 | 5076.14 | 7747.13 | 10207.47 | 3.48× |
| Private read/write | 65,536 | 524,288 | 1046.52 | 1974.67 | 3378.57 | 3742.60 | 3.58× |
| Wire 64 B | 216 | 1,728 | 33.81 | 70.40 | 133.58 | 164.76 | 4.87× |
| Wire 4 KiB | 12,312 | 98,496 | 3.81 | 7.44 | 14.50 | 20.44 | 5.37× |
| Wire 64 KiB | 196,632 | 1,573,056 | 0.18 | 0.36 | 0.70 | 1.16 | 6.31× |

The memory control and every wire size scaled sublinearly despite isolated worker state. The larger wire cases do more copy and verification work and touch more private storage. The data show working-set sensitivity and do not identify a cache level or bandwidth ceiling. Serial last-ID lookup also depends on the search length. At capacity/occupancy 32/24 the registry backing was 1,832 bytes. At 128/96 it was 7,208 bytes. Neither control is subtracted from pipeline timing.

### Serial and platform qualification

Timed loops keep compiler observation barriers where memory escapes and publish stable checksums across samples. Encode varies the sequence and consumes emitted bytes. Stream admission verifies its final receive position. The ReleaseFast binary contains wire-header loads and stores, and receiver feed calls in the exercised paths. These checks establish observability for the qualified loops. Optimized inlining and hot fixtures still make the measurements specific to this harness.

| Selected workload | Payload B | Ops/sample | Median ms | MAD ms | Median ns/op | Million ops/s (range) |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `encode` | 64 | 1,600,000 | 6.57 | 0.06 | 4.1 | 243.50 (238.73–245.82) |
| `decode` | 64 | 1,600,000 | 2.00 | 0.01 | 1.3 | 798.29 (791.67–811.32) |
| `encode` | 65,536 | 65,536 | 79.22 | 0.09 | 1208.8 | 0.83 (0.82–0.83) |
| `decode` | 65,536 | 1,600,000 | 1.99 | 0.01 | 1.2 | 803.79 (781.14–808.36) |
| `receive_complete` | 64 | 800,000 | 8.40 | 0.01 | 10.5 | 95.25 (94.52–95.31) |
| `receive_bytewise` | 64 | 80,000 | 26.19 | 0.06 | 327.4 | 3.05 (3.04–3.07) |
| `stream_commit` | 0 | 1,600,000 | 8.20 | 0.01 | 5.1 | 195.09 (192.72–195.30) |
| `registry_wire` | 0 | 1,600,000 | 16.94 | 0.18 | 10.6 | 94.46 (93.38–95.61) |
| `registry_wire_large` | 0 | 1,600,000 | 73.68 | 0.10 | 46.1 | 21.72 (21.36–21.74) |

All 21 workloads ran in Debug and ReleaseFast. The raw data include every row and sample. The Windows x86_64 ReleaseFast harness and correctness executable cross-compiled. Native Windows execution was unavailable and remains unverified. No emulation was installed.

The evidence supports a host- and harness-sensitive scaling result, with topology effects demonstrated under constrained affinity. Cache-line traffic, frequency changes, migration, and competing activity remain unresolved explanations for specific outliers. Throughput is for in-memory workloads with independent ownership. Production transport and shared-session concurrency remain outside the qualification.

## Pass 11 ingress qualification

ReleaseFast on the same Linux x86_64 i7-11700 host with Zig 0.16.0. The benchmark uses one 64-byte payload per 88-byte wire frame and five measured samples after warmup. Each sample processes batches of up to 128 prepared frames. Timed work includes the receiver, checked session lookup, explicit ordered acceptance, view verification, and settlement. Registry setup, fixture encoding, EOF, and teardown are outside each timed batch. The backpressure row also probes a blocked feed before and after acceptance. The interleaved rows target the last four registered IDs.

| Workload | Chunk B | Capacity / occupancy | Frames/sample | Million frames/s | Payload MiB/s | Framed MiB/s | Batch ns/frame |
| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| Complete | 88 | 32 / 1 | 32,768 | 34.58 | 2,111 | 2,902 | 28.9 |
| Fragmented | 17 | 32 / 1 | 16,384 | 17.27 | 1,054 | 1,449 | 57.9 |
| Bytewise | 1 | 32 / 1 | 8,192 | 1.70 | 104 | 143 | 587.0 |
| Interleaved | 352 | 32 / 24 | 32,768 | 30.22 | 1,844 | 2,536 | 33.1 |
| Backpressure | 352 | 32 / 24 | 32,768 | 27.18 | 1,659 | 2,281 | 36.8 |

The separate ingress stress sweep used the interleaved backpressure fixture with 150,000 accepted frames per worker and five samples. Each worker owned independent session, registry, receiver, and wire buffers. This timing includes fixture generation, setup, teardown, and thread release and join. All accepted counts, payload bytes, and checksums matched the seeded reference.

| Workers | Accepted frames/sample | Median million frames/s |
| ---: | ---: | ---: |
| 1 | 150,000 | 22.61 |
| 2 | 300,000 | 44.88 |
| 4 | 600,000 | 86.57 |
| 8 | 1,200,000 | 108.15 |

The existing 21 serial workloads and default independent pipeline sweep also completed. These measurements describe trusted in-memory input and caller-owned fixtures. Transport I/O, security, application execution, and shared-session concurrency are outside the measurement.

## Pass 12 egress qualification

ReleaseFast on Linux x86_64, Intel Core i7-11700, Zig 0.16.0. Each row used five samples after warmup. The phase rows time batches of 64 distinct egress buffers under one session, with the other phases and full decoded-byte verification outside that phase's timing. Preparation timing includes construction of the small test payload. Phase medians are independent measurements. Their throughput columns express equivalent frame volume and do not measure actual copying during commit or settlement.

Complete production uses one reusable egress buffer, checks the result, and settles each handoff. The interleaved and round-trip rows target four streams among 24 registered IDs. Round trips use separate sender and receiver sessions, feed 17-byte chunks, verify the accepted payload, and settle both sides. Session setup and teardown are outside the serial timed region.

| Workload | Payload B | Capacity / occupancy | Frames/sample | Million frames/s | Payload MiB/s | Encoded MiB/s | Batch ns/frame |
| --- | ---: | --- | ---: | ---: | ---: | ---: | ---: |
| Prepare | 64 | 32 / 1 | 32,768 | 318.79 | 19,457 | 26,754 | 3.1 |
| Commit | 64 | 32 / 1 | 32,768 | 88.90 | 5,426 | 7,461 | 11.2 |
| Settle | 64 | 32 / 1 | 32,768 | 1280.35 | 78,146 | 107,451 | 0.8 |
| Complete | 64 | 32 / 1 | 32,768 | 72.80 | 4,443 | 6,110 | 13.7 |
| Maximum payload | 65,536 | 32 / 1 | 8,192 | 1.11 | 69,366 | 69,391 | 901.0 |
| Interleaved | 64 | 32 / 24 | 32,768 | 72.70 | 4,437 | 6,101 | 13.8 |
| Round trip | 64 | 32 / 24 | 16,384 | 9.73 | 594 | 816 | 102.8 |

Concurrent egress stress used the round-trip fixture with 150,000 frames per worker and five samples. It included worker setup and teardown. Each worker independently owned both endpoints. All operation counts, payload bytes, and checksums matched the seeded reference.

| Workers | Verified frames/sample | Median million round trips/s |
| ---: | ---: | ---: |
| 1 | 150,000 | 12.85 |
| 2 | 300,000 | 24.82 |
| 4 | 600,000 | 47.54 |
| 8 | 1,200,000 | 66.59 |

All 26 prior serial workloads and both prior pipeline and ingress stress sweeps completed. These results measure hot in-memory workloads and fixture overhead. Transport I/O, acknowledgment, security, and shared-authority concurrency remain outside the measurement.

## Pass 13 reference transport qualification

ReleaseFast on Linux x86_64, Intel Core i7-11700, Zig 0.16.0. Each row used five measured samples after warmup and 16,384 units per sample. Each unit represents 88 wire bytes and a 64-byte equivalent payload. Raw rows time one direction only, with the opposite copy and verification outside timed batches of 64. The write rows include the write cursor. Read/write chunk sizes are upper bounds. The memory ring can split a call at wraparound.

Exchange rows include egress preparation and commit, adapter and cursor steps, ingress acceptance, payload verification, and both settlements. Registry initialization and teardown are outside the serial timing. Backpressure injects one blocked read and write before each exchange and probes unsettled ingress.

| Workload | Read / write cap B | Forward ring B | Registry cap / occupancy | Million units/s | Payload MiB/s | Framed MiB/s | Batch ns/unit |
| --- | --- | ---: | --- | ---: | ---: | ---: | ---: |
| Adapter write | 88 / 88 | 5,632 | — | 100.68 | 6,145 | 8,450 | 9.9 |
| Adapter read | 88 / 88 | 5,632 | — | 209.76 | 12,803 | 17,603 | 4.8 |
| Partial write | 88 / 17 | 5,632 | — | 17.57 | 1,072 | 1,474 | 56.9 |
| Partial read | 11 / 88 | 5,632 | — | 41.85 | 2,554 | 3,512 | 23.9 |
| Complete exchange | 88 / 88 | 128 | 32 / 1 | 15.09 | 921 | 1,267 | 66.3 |
| Fragmented exchange | 11 / 17 | 128 | 32 / 1 | 5.70 | 348 | 478 | 175.5 |
| Four-stream exchange | 88 / 88 | 128 | 32 / 24 | 13.82 | 844 | 1,160 | 72.4 |
| Four streams with backpressure | 11 / 17 | 128 | 32 / 24 | 5.21 | 318 | 437 | 191.9 |

The extended stress sweep used the backpressure fixture, with 150,000 verified exchanges per worker and five samples. Setup, teardown, release, and thread joining were included. Each worker owned separate adapter buffers and endpoint sessions.

| Workers | Verified frames/sample | Median million exchanges/s |
| ---: | ---: | ---: |
| 1 | 150,000 | 5.13 |
| 2 | 300,000 | 10.06 |
| 4 | 600,000 | 19.62 |
| 8 | 1,200,000 | 26.06 |

All 33 prior serial workloads and the three prior stress sweeps also completed. These are in-memory copy and protocol measurements. Production networking, kernel and library buffering, acknowledgments, and security are outside the measurement.

## Pass 14 native transport qualification

Linux x86_64, Intel Core i7-11700, Zig 0.16.0 ReleaseFast. TLS uses mutual certificate verification and system OpenSSL 3.5.5 (Ubuntu build `3.5.5-1ubuntu3.7`). Results below are medians of five samples. Small runs repeat 4,096 verified transfers. Maximum-frame runs repeat 128 verified transfers. Setup timing covers listener/connect/accept and adoption, plus certificate loading and handshake for TLS. Established transfer timing excludes setup and alternates host I/O between endpoints.

Raw tests carry 64 bytes through the adapter and verify the bytes. They include adapter and scheduling overhead. They do not isolate kernel or library internals. Frame tests add egress, ingress, ordering, settlement, and payload verification over two registered streams. Fragmented tests cap each host read at 17 bytes. Pressure tests request a 4 KiB send buffer and delay application reads until the first blocked write or completion. Linux applies its own socket buffer accounting. TCP receive-window settings in the fixture also affect the measurements. These are specific localhost workloads rather than wide-area network or pipelined throughput estimates.

| Engine | Setup µs | Raw 64 B transfers/s | Complete 64 B frames/s | Fragmented 64 B frames/s | Max payload MiB/s | Pressure payload MiB/s | Blocked writes across pressure samples |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| TCP loopback | 20.3 | 314,745 | 306,838 | 223,864 | 982.01 | 718.51 | 640 |
| Unix stream socket | 12.9 | 1,772,440 | 1,626,652 | 626,429 | 5,531.88 | 3,313.76 | 640 |
| TLS 1.3 mTLS over loopback TCP | 1,598.5 | 66,878 | 66,883 | 56,811 | 644.00 | 474.75 | 4,475 |

Complete small frame batch averages were 3.26 µs for TCP, 0.61 µs for Unix sockets, and 14.95 µs for TLS. The executable prints min and max sample duration, checksum, and observed write stalls. The 64 KiB payload figures exclude the Zicomm header and TLS overhead. Separate process-level observation with `/usr/bin/time` reported 0.04 s user, 0.37 s system, and 2,476 KiB peak RSS for the combined TCP/IPC benchmark. The TLS benchmark reported 0.23 s user, 0.35 s system, and 10,404 KiB peak RSS. These are process totals and include setup, warmup, test buffers, and runtime state. They do not isolate per-connection memory.

Both default build entry points passed 81/81 in Debug and ReleaseFast. Both entry points with native sockets and TLS selected passed 95/95 in each mode. The 14 native tests include security negatives, recovery of the correct failure distinction, and independent joined workers. All 41 prior serial workloads and the pipeline, ingress, egress, and reference transport stress sweeps passed. Windows x86_64 core tests and harness cross-compiled in ReleaseFast. Native Windows execution and native Windows engines have no qualification in this pass. See [Native transports](native-transports.md).

### Pass 15 HTTP/2 loopback

Zig 0.16.0 ReleaseFast on Linux x86_64 with an Intel Core i7-11700, mutually authenticated TLS 1.3 with ALPN `h2`, two logical streams for framed workloads. Five samples per workload, 4,096 operations per small sample and 128 per max-payload sample. Setup median was 1.86 ms and includes TCP, TLS and CONNECT. Raw small sends bypass Zicomm framing while keeping the HTTP/2 adapter and TLS in the path. Framed exchange measures one-way egress to ingress on the same host. These results do not measure WAN throughput or raw nghttp2 in isolation.

| Workload | Median ops/s | Payload MiB/s | Batch time min–max |
| --- | ---: | ---: | ---: |
| Raw 64 B | 168,001 | 10.25 | 23.34–25.90 ms |
| Framed 64 B | 171,044 | 10.44 | 23.22–24.67 ms |
| Fragmented 64 B | 71,446 | 4.36 | 56.19–59.05 ms |
| Framed 64 KiB | 6,176 | 385.97 | 19.20–22.12 ms |
| Backpressured 64 KiB | 1,999 | 124.93 | 63.34–65.00 ms |

The pressure case gates application reads until the sender sees backpressure. It recorded 5,775 would-block results over five samples. CPU attribution and native library heap overhead were not isolated in this run.

The Pass 14 native benchmarks also ran successfully. The HTTP/2 fixture uses TCP_NODELAY and its own staging and credit policy. These differences prevent a direct estimate of HTTP/2 overhead from the Pass 14 measurements.

### Pass 16 WebSocket and WSS loopback

Linux x86_64, Intel Core i7-11700, Zig 0.16.0 ReleaseFast. Each entry uses five measured samples after warmup. Small samples exchange 4,096 operations with 64-byte payloads and large samples exchange 128 with 64 KiB payloads. WSS uses mutual TLS 1.3. Framed workloads use two interleaved logical streams. The raw workload runs through the same WebSocket adapter without Zicomm framing or sequencing. Setup measures both local contexts through WebSocket readiness, including the TLS handshake where enabled.

| Workload | Median ops/s | Payload MiB/s | Batch min–max |
| --- | ---: | ---: | ---: |
| WS raw 64 B | 117,020 | 7.14 | 34.79–36.10 ms |
| WS framed 64 B | 115,501 | 7.05 | 35.28–35.96 ms |
| WS framed 64 KiB | 4,696 | 293.50 | 23.84–27.33 ms |
| WS pressure 64 KiB | 2,805 | 175.33 | 45.19–49.10 ms |
| WSS raw 64 B | 90,365 | 5.52 | 44.84–46.06 ms |
| WSS framed 64 B | 86,873 | 5.30 | 45.78–50.02 ms |
| WSS framed 64 KiB | 3,677 | 229.84 | 34.43–35.50 ms |
| WSS pressure 64 KiB | 2,408 | 150.51 | 52.35–56.34 ms |
| WSS 64 B with native continuation fragments | 50,849 | 3.10 | 79.58–84.29 ms |
| WSS 64 KiB with native continuation fragments | 2,414 | 150.86 | 50.08–53.79 ms |

Median setup was 0.376 ms for WS and 2.388 ms for WSS. The pressure fixture holds receive credit across four extra service turns per read. A would-block result may also reflect the normal asynchronous write completion fence. A separate fragmented-read workload limits adapter reads to 17 bytes. The continuation workload splits each outbound message into two native fragments. These are one-way local exchange measurements, with host service and copy costs included. CPU attribution, network latency and native library memory overhead were outside the measurement.

### Pass 17 native ABI

The ABI benchmark measured 64-byte payloads on Linux x86_64 with Zig 0.16.0. Each row is the median of five 100,000-operation samples after warmup. Matched checksums confirm equivalent observed results. The pipeline uses separate sender and receiver sessions and measures prepare, commit, feed, accept, and both settlements. Setup and teardown are outside the timed region.

| Workload | Debug ns/op (min–max) | ReleaseFast ns/op (min–max) |
| --- | ---: | ---: |
| Direct Zig encode | 70.6 (68.7–73.0) | 5.4 (5.1–5.5) |
| Shared C ABI encode | 128.2 (125.4–128.8) | 7.0 (6.9–7.4) |
| Direct Zig ingress/egress | 379.4 (377.5–384.6) | 32.3 (31.6–44.6) |
| Shared C ABI ingress/egress | 576.5 (566.2–589.3) | 39.3 (38.4–40.5) |

The comparison includes shared-library calls, argument and result translation, and the ABI's lifecycle checks. The native surface adds no payload copies to the existing encode and pipeline operations. ReleaseFast direct calls can inline. These batch measurements do not isolate calling convention overhead from optimization or validation.

### Pass 18 CPython boundary

Linux x86_64, Intel Core i7-11700, CPython 3.15.0, Zig 0.16.0 ReleaseFast archive and the same abi3t extension on both runtimes. Five samples used 50,000 calls per thread after warmup. Encode and decode include Python call and result construction. Session initialization includes explicit close. Each threaded iteration creates a session, opens and retires one stream, and closes the session.

| Workload | Free-threaded median (min–max) | Conventional median (min–max) |
| --- | ---: | ---: |
| Encode 64 B, ns/op | 97.9 (96.2–98.7) | 93.1 (90.1–94.7) |
| Decode 64 B, ns/op | 327.0 (323.6–332.4) | 296.7 (293.3–297.7) |
| Session(8) init and close, ns/op | 222.6 (220.2–225.3) | 215.5 (213.2–221.8) |
| One thread, sessions/s | 3,107,044 (3,013,200–3,127,508) | 3,232,663 (3,203,948–3,281,023) |
| Two threads, sessions/s | 5,170,619 (5,008,553–5,316,051) | 3,130,928 (3,067,094–3,161,445) |
| Four threads, sessions/s | 8,803,111 (8,173,843–8,856,143) | 3,197,913 (3,106,551–3,221,672) |

Free-threaded four-worker throughput was 2.83× the one-worker result. The measurements include Python allocation and thread execution costs.

### Pass 20 Python loopback

Linux x86_64 on an Intel Core i7-11700 with 8 physical cores and 16 logical CPUs. All four execution modes used CPython 3.15.0 and the same combined abi3/abi3t wheel linked against the Zig 0.16.0 ReleaseFast core. Run from an environment with the installed package:

```sh
python -I python/benchmarks/network.py threads --family mixed
python -I python/benchmarks/network.py asyncio --family network
python -I python/benchmarks/network.py threads --family stream
```

Each case uses one warmup and three measured samples. Network and mixed cases cover 1, 2, 4, 8, 16 and 32 loopback connections at 64 B, 1 KiB and 64 KiB. Each connection exchanges 64 frames in each direction. Mixed adds 256 deterministic Python integer steps after every received frame on both endpoints. The streaming case transfers 1 MiB per connection in each direction as successive 64 KiB frames, with a requested 32 KiB send buffer. Rates count both directions. Setup includes TCP connection, native endpoint initialization, and threads or tasks reaching readiness. JSONL includes min and max, CPU percent relative to one core, p95 latency, slowest endpoint time, and cumulative process peak RSS within each workload family.

| Case | Conventional threads | Free-threaded threads | Conventional asyncio | Free-threaded asyncio |
| --- | ---: | ---: | ---: | ---: |
| Network, 8 connections, 64 B, frames/s | 74,692 | 600,226 | 62,292 | 59,791 |
| Mixed, 8 connections, 1 KiB, frames/s | 24,923 | 142,442 | 24,652 | 23,944 |
| Mixed median round trip, same case | 570 µs | 105 µs | 619 µs | 644 µs |
| Mixed CPU, same case | 140% | 810% | 100% | 100% |
| Streaming, 32 connections, MiB/s | 107.4 | 86.4 | 76.3 | 89.3 |
| Streaming process peak RSS, MiB | 39.0 | 109.0 | 35.0 | 42.3 |

At eight connections the mixed free-threaded thread result ranged from about 133,000 to 163,000 frames/s, compared with about 23,800 to 25,100 frames/s on conventional threads. The mixed workload counted one Python computation per frame. Free-threaded threads used more CPU and memory. Single-loop asyncio remained near one CPU core on both runtimes. Pressure-limited streaming showed roughly 41–42 ms p95 send latency at 32 connections and no consistent free-threaded throughput advantage. Those timings describe the constrained socket configuration and do not identify a kernel cause.

The harness also times the native frame lifecycle through Python without I/O, a TCP-only 64-byte round trip without Zicomm, and the Python computation in isolation. In the conventional threaded network run their medians were 0.31 µs, 5.92 µs and 22.23 µs respectively. These controls describe distinct workloads and are not subtracted from end-to-end timings. Small-frame samples are short, and the figures are machine-local loopback measurements.

### Pass 21 multicore scaling and backpressure

Linux x86_64, kernel 7.0.0-38, glibc 2.43, Intel Core i7-11700 with 8 physical cores, 16 logical CPUs, SMT enabled, and about 61.6 GiB RAM. The available affinity mask was CPUs 0–15, with siblings `n` and `n+8`. The frequency governor was `powersave`. Chrome and the desktop session remained active. Both CPython builds were 3.15.0, the free-threaded GIL stayed disabled, and all models used the same Zig 0.16.0 ReleaseFast core. uv was 0.13.1.

The exact Pass 20 mixed workload at eight connections and 1 KiB measured **147,946 frames/s, 94 µs median RTT and 8.0 CPU cores** with free-threaded threads. Conventional threads measured **26,358 frames/s and 537 µs**. Both throughput medians were within 6% of Pass 20. The shorter RTT is consistent with run-to-run variation on this shared host.

#### Scaling and affinity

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

#### Socket-free protocol controls

Median ns/op at 64 B. Zig and C ABI reuse caller storage, while Python includes object conversion, copies of decoded payloads and allocation for new sessions. Ingress/egress includes prepare, commit, admission and both settlements.

| Operation | Zig direct | C ABI | Conventional Python | Free-threaded Python |
| --- | ---: | ---: | ---: | ---: |
| Encode | 5.3 | 6.9 | 94 | 117 |
| Decode | 1.7 | 3.8 | 300 | 346 |
| Session and stream lifecycle | 4.0 | 20.1 | 223 | 251 |
| Ingress and egress | 32.0 | 41.6 | 312 | 356 |

Changing registry capacity from one to eight still allows one active frame per direction. It did not remove the mixed scaling knee. The experiment cannot measure the effect of multiple committed frames, which would require a different ownership contract. Production code and its frame window were left unchanged.

#### Pressure, large transfers and memory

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

#### Reproduction

[Saved measurements](../python/benchmarks/results/pass21.json) contain the compact summaries, affinity masks, and wheel digest. For example:

```sh
python -I python/benchmarks/network.py threads --family mixed --payloads 1024 --frames 256
taskset -c 0-7 python -I python/benchmarks/network.py threads --family mixed --connections 16 --payloads 1024 --frames 256
python -B python/benchmarks/scaling.py transfer --mib 1024
uv run --no-project --with matplotlib python/benchmarks/plot_scaling.py \
  python/benchmarks/results/pass21.json mixed-scaling.png
```

Linux native qualification passed. The macOS arm64 core cross-built, with networking measurements and native execution unverified.

### Pass 22 Python mutual TLS

Linux x86_64 on an Intel Core i7-11700 with 8 physical cores, 16 logical CPUs, Zig 0.16.0 ReleaseFast, and CPython 3.15.0 with OpenSSL 3.5.9. Free-threaded CPython ran with the GIL disabled. Plain and TLS fixtures used the same PASS 21 native framing path, socket ownership, payloads and deterministic checks. Runs covered 1, 2, 4, 8 and 16 connections at 64 B, 1 KiB, 4 KiB and 64 KiB. Mixed used 1 KiB plus 256 Python integer steps on each received frame. Each case used one warmup and three measured samples of 128 exchanges per connection in each direction. The TLS timer covers the standard-library handshake from its first attempt to local completion, excluding DNS, TCP connect and native registration. The JSON contains aggregate setup, min/max, pooled p99 where at least 1,000 samples were available, CPU and process peak RSS.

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
