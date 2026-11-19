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

Successful stream commit establishes canonical message order. The codec reads and writes the supplied stream ID and sequence values without assigning a position, resolving an ID, checking sequence progression, or committing work. The stream authority starts each direction at sequence zero, advances by one on success, and forbids rollover. Fragmentation and delivery recovery are deferred. See [Stream lifecycle](architecture.md#streams).

**Frames are neither encrypted nor authenticated.** Structural validation only establishes that bytes match this layout. Peer identity, operation authorization, and handling of untrusted operations require later protocol layers. Transport, session execution, and application dispatch are deferred.

## Incremental receive

`frame.Receiver.init(storage)` borrows caller-provided writable payload storage. The receiver holds its own 24-byte header scratch. Provide up to 65,536 bytes of payload storage to accept the full v1 range. Smaller storage accepts frames whose payload fits, including empty payloads with zero storage. Input chunks must be disjoint from the receiver and its payload storage.

| State | Transition |
| --- | --- |
| Header | Collect 24 bytes and validate with `frame.decode_header`. A valid header moves to payload assembly or completes immediately for length zero. |
| Payload | Collect exactly the validated payload length, then emit one complete frame. |
| Complete | Hold the published payload stable until `settle()` succeeds. Settlement opens the next header. |

`feed(input)` returns a consumed byte count and an event. `incomplete` consumes the whole chunk and needs more bytes. `complete` carries a `frame.Frame` and may consume only a prefix. Preserve `input[result.consumed..]` and offer it again after settlement. `awaiting_settlement` consumes zero and leaves the prior frame intact. Empty chunks at an open boundary or during assembly produce `incomplete` with zero consumption.

The returned header is a value. The read-only payload borrows the caller's storage until settlement. The owner must wait for all borrowers to release the view before calling `settle()`. The storage may be reused immediately afterward. `settle()` outside the complete state returns `NoFrame`.

A malformed header, length overflow, or `InsufficientStorage` produces `failed` after consuming only through the header. The receiver retains the error and consumes zero on further feeds. It performs no resynchronization. `reset(storage)` abandons an incomplete, failed, or ended sequence and starts at a caller-established frame boundary, optionally with different storage. Replay must begin at the header if retrying a frame. Reset returns `FramePending` while a complete frame is outstanding.

Call `finish()` after offering all stream bytes, including any unconsumed suffix. At an empty header boundary it closes the receiver. Subsequent feeds return `ended` with zero consumption. A partial header or payload returns `TruncatedHeader` or `TruncatedPayload` and records that error. A prior failure is returned unchanged. An outstanding frame returns `FramePending` without changing state. Settle the frame and retry EOF after feeding any remaining bytes.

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
