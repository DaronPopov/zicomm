# Boundary cost on the B01 desktop

The [first experiment](cost.ts) preceded the workspace and protocol bridge. [Raw observations](cost.csv) use trial −1 for first invocation in the loaded process. Trial 0 warmed the loop, then trials 1–5 supplied [median ns/op](cost-summary.csv). Each trial called through the same JS loop with 50,000 iterations at 64 bytes and 3,000 at 64 KiB. A global sink retained the last result. The single first invocation includes timing and dispatch noise, JIT state and lazy setup. The second size shares the process. These are not cold process startup times.

| Operation | First, 64 B | Warm, 64 B | Warm, 64 KiB |
|---|---:|---:|---:|
| Empty JS | 10,195 | 2.8 | 12.9 |
| Native no-op | 18,721 | 4.9 | 10.5 |
| u32 round trip | 16,162 | 5.7 | 6.5 |
| Cached pointer and byte read | 36,415 | 5.8 | 8.6 |
| TypedArray and byte read | 23,742 | 6.9 | 8.5 |
| Explicit ptr conversion | 52,661 | 13.9 | 13.7 |
| Pointer plus length | 47,751 | 8.6 | 8.1 |
| Native header member | 22,325 | 8.5 | 9.1 |
| Success status check including call | 39,879 | 4.9 | 7.0 |
| Result object | 23,358 | 7.6 | 10.2 |
| New zeroed Uint8Array | 113,583 | 15.4 | 3,692 |
| New array plus fill | 79,474 | 21.9 | 4,971 |
| Native malloc/free via two calls | 60,019 | 12.8 | 39.8 |
| Copy into existing array | 48,627 | 7.3 | 1,156 |
| B01 encode + decode | 272,937 | 831.9 | 7,725 |

The native allocator case does not touch pages. The status probe measures the success path only. The empty JS result can exceed the native no-op because the harness, optimizer and call sites contribute. Subtracting or summing rows would imply a precision the experiment does not provide. In particular, the two B01 codec transitions cannot by themselves explain the observed cost.

## Ablations

Median frames/s from [the matched matrix](summary.csv), one stream. The same inputs, checks, sample sizes and instrumentation apply within each group. Rates include loop overhead. Session variants differ in result ownership as specified in [copy accounting](COPY_ACCOUNTING.md).

| Path | 64 B | 64 KiB |
|---|---:|---:|
| B01 codec | 1,169,064 | 213,912 |
| Reuse codec header, result and output | 4,431,717 | 697,650 |
| Four-slot pool with checkout and return | 3,414,281 | 684,682 |
| B01 session | 1,281,318 | 83,462 |
| Persistent storage, granular calls, four copies | 2,655,848 | 190,572 |
| Same, fused calls | 2,552,563 | 204,690 |
| Granular with native forward and borrowed metadata | 3,990,499 | 410,649 |
| Fused with native forward and borrowed metadata | 3,954,639 | 438,892 |
| Batch 16, separate codec calls | 9,692,147 | 717,877 |
| Batch 16, fused codec | 12,155,222 | 701,376 |
| Batch 16, full local protocol | 6,957,604 | 506,517 |

Reuse delivers the clearest independent codec gain. The persistent session also changes marshalling and uses the private C host. Removing exports eliminates two calls along with the data movement. Fusion alone regressed slightly at 64 B and improved at 64 KiB. The largest codec batch result does not predict network throughput. Repeated hot cache accesses, especially to one 64 KiB payload, are logical payload rates.
