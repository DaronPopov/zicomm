# Zicomm

Zicomm is a Zig project for a planned transport-agnostic, binary, encrypted communication protocol for AI agents and other applications. The project currently defines the module layout and foundational type contracts. Protocol behavior is reserved for later passes.

## Build

Use Zig 0.16.0. The project has no third-party dependencies.

```sh
zig build
zig build test
```

The default build compiles the structural checks. The test step runs checks for module imports and foundational type representations.

## Design

- [Architecture](docs/architecture.md)
- [Module boundaries](docs/module-boundaries.md)
- [ABI](docs/abi.md)
- [Roadmap](docs/roadmap.md)
