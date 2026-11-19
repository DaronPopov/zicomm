# Performance methodology

Run the serial benchmark in ReleaseFast on a quiet machine. Each row uses a warmup of one tenth of the stated sample iterations and five measured samples. Reported rates derive from the median batch duration. The operation count is per sample. Each encode or decode counts as one frame. Coalesced receive counts two frames per iteration and includes settlement. Independent stream progression counts one commit on each of two distinct streams. Registry retire/reuse counts a whole close, retire, and replacement admission as one operation.

Fixture initialization and data preparation occur outside timed loops. Registry admission times batches of 32 from an empty fixed-capacity registry, with cleanup outside each timed batch. Lookup and sequencing use capacity 32 and occupancy 24, targeting the last live ID for wire lookup. The retire/reuse cycle varies occupancy from 23 to 24. Workload results feed checksums or compiler observation barriers. Timing includes loop and observation costs. Decode borrows the payload, so its reported payload MiB/s describes bytes represented by decoded frames, not bytes copied or read.

The clock is Zig 0.16.0's monotonic `std.Io.Clock.awake`. Its nominal platform resolution is printed at startup. Clock calls, OS scheduling, compiler optimization, CPU frequency, and warm-cache effects can affect reported rates. Registry admission includes clock overhead per batch. Decimal digits show the reporting format, not timer accuracy. Serial ns/op is a median batch average, not a distribution of individual request latencies. Five samples do not support useful tail percentiles.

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
