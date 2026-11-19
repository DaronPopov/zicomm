# Architecture

```text
Application → ABI → Protocol Core → Transport Contract → Existing Transport
```

The application supplies agent or application logic. The ABI will provide a stable entry point for foreign-language callers. The protocol core will own message semantics, binary encoding, framing, session lifecycle, authentication, encryption, and logical stream multiplexing.

The transport contract will describe the I/O the protocol core needs from a reliable transport. Adapters will connect that contract to existing reliable transports. The underlying networking mechanisms will own connectivity and delivery, while Zicomm will own the meaning and protection of the messages carried over them.

## Foundational types

Zicomm modules can use `types` for fixed-width integer aliases. This shared layer sits below the protocol and ABI modules and has no Zicomm dependencies. Each domain owns its semantic types, and the future ABI and wire specifications own their boundary representations.

## Execution and ownership

The host controls physical execution and transport I/O. Application, session, stream, codec, security, and transport authorities control their own mutable state. Work is admitted before use. Successful stream commit establishes canonical message order, and independent streams can progress concurrently.

- [Ownership and lifetime](ownership.md)
- [Concurrency and stream order](concurrency.md)
- [Serialization boundaries](serialization-boundaries.md)
- [Decision 0001](decisions/0001-ebu-stream-ownership.md)

## Binary frames

The protocol defines wire kinds and the supported version. Framing owns the canonical header and length checks. The codec writes into admitted caller storage and returns validated views of complete frames. Encoding never commits a message. The stream owner retains authority over sequence and commit. The frame receiver assembles arbitrary chunks in bounded caller storage and exposes one validated frame at a time. Its owner explicitly settles the borrowed payload before storage can be reused. Frames are neither encrypted nor authenticated. Security, session execution, and transport I/O remain future layers. See [Wire format](wire-format.md).

## Stream authority

Each stream owns separate send and receive sequence positions and an explicit lifecycle. Outbound commit assigns the sequence used in the wire header. Inbound admission verifies the sequence in a validated header. Neither operation retains payload storage. The host supplies exclusive storage and confirms settlement before closing. See [Stream lifecycle](stream-lifecycle.md).

## Session authority

The session admits streams into a fixed caller-provided registry. Local handles identify a session lifetime, slot, and generation. Registry operations validate identity and delegate sequence or stream lifecycle changes to the registered authority. The host confirms external settlement before retirement. See [Session lifecycle](session-lifecycle.md).

## Qualification

Correctness, serial benchmarking, and concurrent independent stress are test-layer concerns. Thread and timing primitives live in the harness. Session and stream ownership stays with the caller. See [Qualification harness](test-harness.md).
