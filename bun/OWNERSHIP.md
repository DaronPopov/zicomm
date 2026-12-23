# Bun host contract

Run from this directory with Bun 1.5.0 on Linux x86-64, glibc, Zig 0.16.0 and GCC.

```sh
sh build.sh
python3 generate.py | cmp - signatures.ts
bun check.ts
bun workers.ts
bun tcp.ts server 41100 8 frag &
server=$!
bun tcp.ts client 41100 8 frag
wait "$server"
```

For cross-runtime tests, prepare the repository's Python environment as in the root README, then run
`sh native.sh` and `"$(realpath ..)/.venv/bin/python" interop.py`.
The Python harness launches **peers**. All protocol calls execute inside the calling runtime.
Use trusted loopback only. Neither framing nor this demo authenticates the peer.

## ABI and storage

The binding imports [bun:ffi](https://bun.com/docs/runtime/ffi) directly.
The generated signatures cover the unguarded codec and session subset.
The build compiles C assertions over the host layouts used in index.ts.
ABI 1.1.0 already supplies all protocol operations. The host supplies allocations,
as required by the [ABI](../docs/abi.md). No adapter or core modification is needed.
Use an absolute trusted ZICOMM_LIB path to override the development library.
The module retains the loaded library for process lifetime.

* Encode accepts disjoint input and output Uint8Arrays. Decode returns a borrowed
  payload subarray. Keep the backing buffer immutable and attached while reading.
  Sequence numbers are bigint. Only wire headers use network byte order.
* Each Session privately owns five aligned libc allocations for the session,
  ingress, egress and their two scratch areas. No JavaScript address persists in
  these regions across calls. Stream tokens stay private. Use increasing positive
  IDs, up to 128 live streams. Calls on one session must be serialized.
* Use `using s = new Session(n)` or close in finally. GC cannot free the native
  allocations. A forgotten close leaks. Close settles accepted input, releases
  pending input, fails outstanding commitments, releases coordinators, retires
  streams and releases the session before freeing memory. Repeated close is safe.
  Call finish on clean input EOF to detect truncation, and close(true) after failure.
* Commit copies the committed bytes into a JS-owned array. Keep the write offset
  until Bun accepts the last byte, then call sent exactly once. This records local
  handoff. Remote delivery requires an application acknowledgement.
* Feed at most 65,560 bytes per call. Preserve the unused suffix. On pending,
  accept once, consume the returned independent copy and call settle before
  feeding again. Admission checks stream and sequence inside Zicomm.

## Scheduling

[tcp.ts](tcp.ts) uses [Bun TCP](https://bun.com/docs/runtime/networking/tcp).
One connection carries a predetermined number of frames. The receiver closes
after validating the expected final frame. The sender observes EOF. The receiver
checks any extra bytes in that last callback only. A short write pauses until
drain. A full write budget yields via setImmediate. Each native call processes
at most one frame. The 997-byte send limit and 113-byte feed limit in frag mode
are independent of actual TCP packet boundaries.

The worker test holds two independent commitments across a rendezvous, then
checks 2,000 exchanges per worker. Only worker threads wait on the test barrier.
No session pointer or token crosses an isolate boundary.
