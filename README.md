# Zicomm

Zicomm is a Zig project for a planned transport-agnostic, binary, encrypted communication protocol for AI agents and other applications. The Zig library encodes and decodes complete binary frames and assembles frames incrementally in caller-provided storage. Frames are neither encrypted nor authenticated.

## Build

Use Zig 0.16.0. The project has no third-party dependencies.

```sh
zig build
zig build test
```

Both commands compile and execute the same baseline suite using one test artifact and configuration. The suite covers module imports, public type contracts, exact wire vectors, round trips, receive chunk boundaries, settlement, bounds, and malformed inputs.

## Design

- [Wire format](docs/wire-format.md)
- [Architecture](docs/architecture.md)
- [Module boundaries](docs/module-boundaries.md)
- [Foundational types](docs/types.md)
- [ABI](docs/abi.md)
- [Roadmap](docs/roadmap.md)
