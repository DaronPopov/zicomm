# Copy and allocation accounting

[trace.sh](trace.sh) builds disposable instrumented copies of Zicomm, the C bridge and bindings. [trace.log](trace.log) records native copy lengths, wrapper exports, calls through the FFI symbol tables and explicit typed-array/DataView construction. Count only lines between start and calls. Extra encode lines before start prime the batch decoder. Each case runs once at each size. Neither instrumentation nor its proxy dispatch runs in timed samples.

| One nonempty frame | JS → native calls | Explicit JS views constructed | Bytes moved at observed sites |
|---|---:|---:|---:|
| B01 codec | 2 | 6 | N |
| Reusable codec | 2 | 0 | N |
| B01 session | 8 | 7 | 4N + 24 |
| Persistent granular session | 8 | 0 | 4N + 24 |
| Fused, materialized session | 6 | 0 | 4N + 24 |
| Granular native forwarding | 6 | 0 | 2N |
| Fused native forwarding | 4 | 0 | 2N |
| Batch local metadata consumer | 1 per batch | 0 | 2N per frame |
| Complete socket handoff and admission, unfragmented | 5 | 0 | 3N + 24 |

B01 skips the empty payload memcpy and uses seven session calls at N=0. Fragmentation adds one feed transition per extra chunk. The four-row trace confirms one call for four independent settlements. The final TCP probes also use real Bun sockets. For 64 and 65,536 bytes the socket accepted and delivered 88 and 65,560 bytes respectively. Their sixth call checks EOF. The earlier handoff probe isolates application copies without socket I/O.

## Where data moves

1. Encode reads the caller's payload and writes N bytes into caller output or native egress scratch. Session preparation must snapshot mutable input under this ABI. Commitment patches the sequence in place.
2. B01 exports N+24 committed bytes to a fresh JS wire. Persistent mode writes the same bytes into a caller-owned destination. TCP retains that destination through partial writes. Native local forwarding and the batch consumer omit this export.
3. Incremental ingress collects the header separately and copies N bytes from the offered fragments into native scratch. That storage remains stable through admission and settlement. The 24 header assembly bytes are outside the payload-site totals above.
4. B01 copies N bytes into a new payload array. Persistent read copies into a supplied destination. Metadata-only consumers omit the read. If JS needs an owned payload, add N. A validated stateless codec payload can instead be read directly from the caller's wire.

At 65,536 bytes, the fully materialized path moves 262,168 bytes at these sites. Local forwarding moves 131,072 and the modeled TCP handoff moves 196,632. Bun socket buffering, kernel copies, runtime-internal moves, header parsing and allocation initialization are unmeasured. The two local copies reflect current preparation and assembly contracts. This experiment establishes no universal lower bound.

## Allocation limits

The measured constructor counts exclude subarrays, JS objects, bigint internals and optimizer effects. B01 materializes result records and arrays. B02 reuses typed metadata, supplies destinations and returns scalars. Pool checkout still constructs a lease record and release closure. The batch guard constructs a temporary array, mapped array and Set per invocation. Fixed backing avoids allocation proportional to frame count. Source inspection gives four explicit native host allocations per B02 session and zero explicit per-frame native allocations in the bridge and caller-backed codec/session core. No allocator-wide count is claimed.
