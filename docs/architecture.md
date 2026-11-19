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
