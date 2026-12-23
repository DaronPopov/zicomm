# Bounded batch contract

[Native.run](native.ts) invokes [run_rows](bridge.c) through one private FFI call. No additions to the installed header. Only ordinary disjoint local buffers are supported. Pass session or null, operation number, count, uniform payload length N, payload slab, wire slab, descriptor array and progress array. Use a real Native session for operation 3.

| Op | Inputs | Output |
|---|---|---|
| 0 | N-byte rows and ID/sequence descriptors | canonical DATA frames, stride N+24 |
| 1 | exact wire rows | validated descriptors, payload remains in caller slab |
| 2 | op 0 inputs | op 0 then op 1 per row |
| 3 | registered IDs and N-byte rows | committed and admitted metadata after local consumption |

Count is 1–128. N is 0–65,536. At most 8 MiB of payload and 8,391,680 wire bytes per call. Each row has four BigUint64Array words in order ID, sequence, length, kind. Operation 3 assigns the sequence through the real stream authority. For codec ops the caller assigns it. A Uint32Array of four words reports completed prefix, stage, committed count and admitted count. Return zero means success. JS preflight rejection throws before native work and leaves progress untouched. Native capacity rejection returns status 1 before row work. Stage zero indicates no row in failure. Otherwise completed is the zero-based failing index.

Stages 1–7 mean row validation or preparation, commit, feed, outgoing settlement, admission, metadata consumption or receive settlement, and decode. Row outputs beyond the completed prefix may be partial. A committed count larger than completed means an irrevocable assignment occurred in the failing row. Inspect its sequence and close on terminal errors. Never replay the whole batch blindly. [Sequence failure test](test.ts) retains two commits, one admission and one completion. [Exhaustion fixture](exhaust.sh) seeds both counters at UINT64_MAX in a temporary build. The second commitment fails with status 15 and no wrap.

Local operation 3 is deliberately restricted to a synchronous metadata consumer. It forwards the immutable committed frame straight into ingress. Outbound settlement follows complete feed, then admission, consumption and explicit inbound settlement precede the next row. No reference escapes. Existing obligations or partial assembly reject a new batch. TCP never uses this local shortcut. A single coordinator cannot promise multiple unsettled sends. Socket handoff stays granular, with bounded pipelining after local handoff. No batch holds JS pointers or waits for I/O.

## Timing

[Main matrix](summary.csv) includes separate encoding, decoding, two-call batches, fused codec and local session batches. The two-call mode encodes the slab then decodes it. Fused codec processes each row immediately, so cache locality can change. Preparation time includes filling ID and sequence words in a preallocated slab. The paired test fills IDs only and compares both runtimes returning identical descriptor fields. Payload generation is outside the timer.

[Queue experiment](queued-summary.csv) uses eight streams and one ready frame per setImmediate turn after the first. Oldest wait includes descriptor writing. Fill counts only row construction. Processing starts after formation. At 64 B, 16 rows waited 12.47 µs and took 4.57 µs to process at median. At 64 KiB, 128 rows waited 82.94 µs and took 240.35 µs. These synthetic arrivals are separate from already-ready throughput. There is no production queue or implied arrival-rate guarantee.

[Responsiveness](soak.csv) yields after every bounded call for five 300 ms periods per case. The largest per-period p99 overshoot of a 1 ms timer was 0.497 ms. Sustained synchronous loops in the matrix can delay timers for several milliseconds. Bound the number of consecutive calls as well as the number of rows.
