# Zicomm wire format v1

A frame contains a 24-byte header followed by exactly the declared number of payload bytes. All multibyte integers are unsigned and big-endian. The layout is independent of Zig struct layout, padding, and host byte order.

| Offset (bytes) | Width (bytes) | Field | Canonical value |
| ---: | ---: | --- | --- |
| 0 | 4 | Magic | ASCII `ZCOM`, bytes `5a 43 4f 4d`. |
| 4 | 2 | Version | `1`. All other values are unsupported. |
| 6 | 1 | Kind | `1` hello, `2` data, `3` error. All other values are reserved and rejected. |
| 7 | 1 | Flags | `0`. All bits are reserved and nonzero values are rejected. |
| 8 | 4 | Stream ID | `1` through `2^32 − 1`. Zero is reserved and rejected. |
| 12 | 8 | Sequence | `0` through `2^64 − 1`. |
| 20 | 4 | Length | Payload byte count from `0` through `65,536` inclusive. |
| 24 | Length | Payload | Uninterpreted bytes. An empty payload is valid for every kind. |

The maximum payload is **65,536 bytes (64 KiB)** and the largest complete frame is **65,560 bytes**. Header validation rejects an oversized declaration before payload processing. The codec checks integer conversion and total size, rejects incomplete headers and payloads, and rejects trailing bytes. There is no padding. Message kinds identify wire categories. Their application semantics are deferred.

## Zig API and ownership

- `frame.Header` stores typed metadata. `frame.encode_header` writes exactly 24 bytes into caller storage, and `frame.decode_header` validates the header prefix independently of any bytes that follow it. `frame.total_len` checks a declared length and computes the complete frame size.
- `codec.encode(out, value)` checks that the length matches the supplied payload and that the output fits. It returns the written portion of `out`, copies the payload once, leaves the rest of `out` unchanged, and leaves the entire buffer unchanged on error. The written range and the input payload must be disjoint. Overlap is rejected before any write.
- `codec.decode(buf)` consumes exactly one full frame, copies the header fields by value, and borrows the payload as a read-only slice. The caller holds the allocation live and the borrowed bytes immutable for the lifetime of the view.
- Callers provide admitted storage and retain responsibility for lifetimes. The codec allocates no memory, retains no state, and exercises no session or stream authority.

Successful stream commit establishes canonical message order. The codec reads and writes the supplied stream ID and sequence values without assigning a position, resolving an ID, checking sequence progression, or committing work. Initial sequence policy, rollover, fragmentation, and loss or shutdown handling are deferred.

**Pass 05 frames are neither encrypted nor authenticated.** Structural validation only establishes that bytes match this layout. Peer identity, operation authorization, and handling of untrusted operations require later protocol layers. Incremental assembly, transport, session execution, and application dispatch are deferred.

## Golden vectors

An empty hello on stream 1 at sequence 0.

```text
5a 43 4f 4d 00 01 01 00 00 00 00 01 00 00 00 00
00 00 00 00 00 00 00 00
```

Data on stream `0x01234567` at sequence `0x0123456789abcdef` with payload `00 ff 42`.

```text
5a 43 4f 4d 00 01 02 00 01 23 45 67 01 23 45 67
89 ab cd ef 00 00 00 03 00 ff 42
```
