# Bounded active-set qualification

This pass tests whether admitting multiple frame obligations improves verified payload throughput on one ordered carrier. It uses the existing Zig coordinators under one serial owner. The wire payload limit is 64 KiB per frame.

## Architecture and matrix

Each admitted frame occupies one harness slot from preparation through cancellation, receive settlement, or explicit failure cleanup. Each slot has a separate egress coordinator and output buffer and a separate ingress coordinator and receive workspace. All egress coordinators share one TX session and all ingress coordinators share one RX session. Preparation copies the source without taking a sequence position. Commitment assigns the next position, and the write cursor retains the immutable output until complete synchronous handoff or explicit abandonment. Ingress acceptance advances the receive sequence and holds the accepted payload until settlement. Transport acceptance, peer receipt, and receive settlement have separate counters.

The sweep crosses capacities **1, 4, 16, 64, 256** with payloads **4, 16, 64 KiB** and these workloads:

| Workload | Streams | Schedule |
| --- | ---: | --- |
| Single | 1 | Greedy admission, one write and one read attempt per tick. |
| Interleaved | 4 | Round-robin frame order. Hold one stream 1 borrow every 16 frames for eight ticks. Count acceptance on other streams during the hold. Retire in FIFO order. |
| Slow receiver | 4 | Block reads on the first 12 of every 16 ticks, then allow recovery. |
| Partial I/O | 1 | Cap writes at 1,021 bytes and reads at 509 bytes. Force both directions to would-block on every sixteenth tick. |
| Failure | 4 | After 64 MiB of complete payload, fault the shared carrier after reading half of the next wire frame. Hold the last accepted borrow for up to eight ticks so it can span failure when capacity permits. |
| Cancellation | 4 | Cancel each prepared frame and verify its handle is stale. Reprepare and deliver the same ordinal with its original sequence position. |

Every configuration uses the same 32 KiB memory pipe and 32 KiB read buffer. The scheduler fills available active slots, advances the FIFO write frontier, advances the read frontier while preserving any coalesced suffix, then retires settled slots. The scheduler counts each frame once as an active obligation, even when bytes exist in multiple buffers. The benchmark deliberately drives the active set to capacity.

## Reproduction and measurements

```sh
zig version
zig build test
zig build test -Doptimize=ReleaseFast
zig build active-set -Doptimize=ReleaseFast -- --json > active-set.jsonl
zig build stress -Doptimize=ReleaseFast -- --work transport --workers 1 --cycles 15000 --json
```

Linux x86-64, Ubuntu 26.04.1 LTS, kernel 7.0.0-38-generic, Zig 0.16.0, Intel Core i7-11700 (8 cores, 16 logical CPUs, 16 MiB L3, approximately 62 GiB usable RAM). Debug and ReleaseFast baselines both passed 81 tests at starting commit `fb134d3d4dc2a62cdfa9909b16f82b37edece03c`. Baseline performance used ReleaseFast. The existing bench reported 70,819 MiB/s for 4 KiB encode, 45,829 MiB/s for 64 KiB encode, and 875 MiB/s for its 64-byte transport round trip. Existing fragmented, multistream, and backpressure transport rows yielded 349, 833, and 313 MiB/s respectively. Single-worker transport stress yielded 298 MiB/s (4.88 million frames/s), with a 4,016-byte working-set estimate. The registry benchmarks estimated 1,832 bytes for the regular registry and 7,208 bytes for the large wire-ID lookup. A zero working-set field in other legacy rows means the workload supplied no estimate. The baseline commands completed without failures. Putting the experiment in the legacy executable lowered transport stress to about 244 MiB/s in paired runs with identical checksums. A separate executable with the legacy report layout returned to 285.5–295.2 MiB/s across the final gate and an isolation check, against the 297.8 MiB/s starting baseline. Both executables use the same metrics and reporting code.

Each active-set row uses one full warmup followed by five measured samples with 64 MiB settled payload per sample. The throughput denominator is median monotonic wall time. Timing includes preparation, per-frame timestamps, full payload comparisons, cursor and scheduler work, settlement, and explicit failure cleanup when applicable. Allocation, prefaulting, fixture setup, final session retirement, and latency sorting are outside that interval. Frame latency is measured from immediately before preparation to receive settlement. JSON carries nearest-rank p50 and p99 for each sample. The latency tables and examples use the median of those sample percentiles. CPU time comes from Zig's thread CPU clock. The `data.active_set.timing` array follows the order of `data.record.samples`. Measurements were serial and unpinned. Short samples and host variation limit the resolution of small differences.

The active-set executable uses the shared JSON Lines reporter for sample durations, rates, checksums, totals, and deterministic progress per configuration. `data.record.counts.payload_bytes` and `data.active_set.total_framed_bytes` describe completely delivered frames. `written_bytes` and `read_bytes` include partial wire progress. `producer_stall_count` and `receiver_stall_count` count would-block calls. `capacity_stalls` counts ticks that started with more work available and all slots occupied. Productive call counts and peak pipe occupancy describe carrier use in this memory adapter. `working_set_bytes_per_worker` adds the latency array to fixture bytes. Fixture bytes count the fixed struct and explicit slot and buffer allocations. Allocator metadata and process RSS were outside this accounting.

## Correctness

Debug and ReleaseFast ran 84 tests each, including a deterministic test that exercises all 90 active-set combinations under explicit step bounds. The tests verify full payloads, per-stream sequences, slot generations, capacity limits, ordered handoff and acceptance, pause recovery, and fault accounting. Adversarial tests cover settlement before commitment or acceptance, duplicate settlement, cancellation and repeated commitment after commitment, reuse attempts before settlement, cancellation before sequence assignment, and retirement with stale handles. A separate write-failure test leaves three committed slots and one accepted borrow live on the same carrier, then explicitly abandons each commitment and settles the accepted borrow. It verifies that failure fences both sessions and stream handles retire only after resolution.

In the measured 64 KiB failure case at capacity 256, 1,279 frames committed, 1,024 completed carrier handoff and settled at ingress, and 255 were explicitly failed while committed. One of the 1,024 accepted borrows was held at failure and settled afterward. At 4 KiB and capacity 256, two fully handed-off frames were undelivered and accounted for separately from the 253 commitments explicitly abandoned. Across failure samples, the same complete prefix arrived and the bytes written reconciled with bytes read plus bytes still buffered at fault.

The core checks coordinator states and session handle identity. The host remains responsible for confirming the write cursor and all downstream readers have released their views, for preserving stream handles until resolution, and for propagating a shared carrier failure to affected sessions. The core cannot detect a false settlement acknowledgment or a hidden borrower.

## Throughput results

Cells show median useful MiB/s and the ratio to capacity 1 for that workload and payload. Each peak of 1, 4, 16, 64, or 256 obligations was observed. Peak active payload bytes for a row equal the column capacity multiplied by the row payload size.

| Workload | Payload | 1 | 4 | 16 | 64 | 256 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| single | 4 KiB | 10,625 (1.000×) | 9,716 (0.914×) | 9,891 (0.931×) | 9,272 (0.873×) | 8,790 (0.827×) |
| single | 16 KiB | 11,712 (1.000×) | 10,598 (0.905×) | 9,865 (0.842×) | 9,519 (0.813×) | 9,333 (0.797×) |
| single | 64 KiB | 11,891 (1.000×) | 9,399 (0.790×) | 9,106 (0.766×) | 9,127 (0.768×) | 5,478 (0.461×) |
| interleaved | 4 KiB | 10,841 (1.000×) | 9,223 (0.851×) | 9,307 (0.858×) | 8,898 (0.821×) | 8,343 (0.770×) |
| interleaved | 16 KiB | 11,856 (1.000×) | 10,409 (0.878×) | 9,841 (0.830×) | 9,497 (0.801×) | 9,151 (0.772×) |
| interleaved | 64 KiB | 11,927 (1.000×) | 9,550 (0.801×) | 9,042 (0.758×) | 9,000 (0.755×) | 5,693 (0.477×) |
| slow receiver | 4 KiB | 10,413 (1.000×) | 8,950 (0.859×) | 8,830 (0.848×) | 8,267 (0.794×) | 7,769 (0.746×) |
| slow receiver | 16 KiB | 11,680 (1.000×) | 10,265 (0.879×) | 9,429 (0.807×) | 9,069 (0.776×) | 8,908 (0.763×) |
| slow receiver | 64 KiB | 11,781 (1.000×) | 9,455 (0.803×) | 8,959 (0.760×) | 9,034 (0.767×) | 5,544 (0.471×) |
| partial | 4 KiB | 7,796 (1.000×) | 6,695 (0.859×) | 6,573 (0.843×) | 6,447 (0.827×) | 6,240 (0.800×) |
| partial | 16 KiB | 8,041 (1.000×) | 7,068 (0.879×) | 6,485 (0.806×) | 6,424 (0.799×) | 4,919 (0.612×) |
| partial | 64 KiB | 7,326 (1.000×) | 6,408 (0.875×) | 6,366 (0.869×) | 5,336 (0.728×) | 4,085 (0.558×) |
| failure | 4 KiB | 10,725 (1.000×) | 9,595 (0.895×) | 9,709 (0.905×) | 8,774 (0.818×) | 8,687 (0.810×) |
| failure | 16 KiB | 11,851 (1.000×) | 10,343 (0.873×) | 9,567 (0.807×) | 9,464 (0.799×) | 9,202 (0.776×) |
| failure | 64 KiB | 11,458 (1.000×) | 9,564 (0.835×) | 9,121 (0.796×) | 8,926 (0.779×) | 4,523 (0.395×) |
| cancellation | 4 KiB | 9,566 (1.000×) | 7,973 (0.833×) | 8,277 (0.865×) | 7,948 (0.831×) | 7,526 (0.787×) |
| cancellation | 16 KiB | 10,638 (1.000×) | 9,019 (0.848×) | 8,561 (0.805×) | 8,202 (0.771×) | 7,381 (0.694×) |
| cancellation | 64 KiB | 9,449 (1.000×) | 7,841 (0.830×) | 7,489 (0.792×) | 7,144 (0.756×) | 4,332 (0.458×) |

Single-stream, 64 KiB payloads:

| Active frames | Nominal and peak observed active payload | Allocated fixture bytes | Median p50 | Median p99 | Median thread CPU/sample |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 64 KiB | 263,728 | 5.22 µs | 5.87 µs | 5.38 ms |
| 4 | 256 KiB | 658,216 | 26.10 µs | 34.31 µs | 6.81 ms |
| 16 | 1,024 KiB | 2,236,168 | 108.74 µs | 129.50 µs | 7.03 ms |
| 64 | 4,096 KiB | 8,547,976 | 430.28 µs | 475.63 µs | 7.01 ms |
| 256 | 16,384 KiB | 33,795,208 | 2,726.48 µs | 2,929.16 µs | 11.68 ms |

## Interpretation

- One slot led all 18 groups in the final sweep. An earlier sweep measured 1.007× for four slots in 16 KiB partial I/O, with overlapping elapsed sample ranges (10.26–11.29 ms and 10.73–11.56 ms). A repeat with the integrated executable and the final isolated sweep both put four slots below capacity 1. There was no repeatable improvement or useful throughput plateau beyond one slot. All 72 larger-capacity comparisons increased the median sample p99.
- At 64 KiB per frame, raising capacity from 1 to 256 added 31.98 MiB of fixture allocation and reduced single-stream throughput by 53.9%. There was no positive throughput gain against which to amortize the added memory. The 16 MiB active payload maximum counts each obligation once. The fixture reserved separate output and receive storage, totaling about 32.23 MiB including metadata and fixed buffers.
- At 4 KiB with a slow receiver, increasing capacity from 1 to 256 cut scheduler ticks from 73,760 to 26,367 and raised peak pipe occupancy from 4,120 to 32,768 bytes. Transport write stalls rose from zero to 6,609 as the pipe filled, and throughput fell from 10,413 to 7,769 MiB/s. More buffering improved progress per tick while increasing time per useful byte.
- In the 4 KiB interleaved case each stream eventually settled 4,096 frames at every capacity. With capacity 1, holding the stream 1 borrow prevented further admission. With capacity 4, each of the other three streams accepted 1,024 frames while the FIFO head was held. Shared carrier read pauses still affected every stream. This is a FIFO scheduler with bounded overlap and periodic holds. It provides no general fairness guarantee.
- The 64 KiB clean single-stream case had exactly 3,072 productive writes, reads, and scheduler ticks at every capacity, with zero transport would-block calls. Thread CPU rose from 5.38 to 11.68 ms between 1 and 256 slots. The active-set cost therefore appears in CPU-side work even with identical transport call counts. A larger working set and reduced locality across framing, copying and verification are plausible contributors. These measurements do not isolate exclusive stage costs, cache misses, or scheduler overhead. Partial I/O deliberately increases calls and bounds progress by read size, while slow-receiver stalls come from the injected schedule. The in-memory carrier offers no evidence about physical network utilization or native adapter thread scheduling.

## Recommendation

**A — Retain single-frame coordination.** Independent coordinators already support 256 admitted frame obligations under one serial owner using the current API. Larger sets improved some progress counters and let unrelated streams advance during a held borrow, but cost memory and latency and delivered no repeatable throughput gain. The data do not support a production frame pool. If a later workload requires overlap, measure the relevant native carrier and consumption pattern before committing to an API change.
