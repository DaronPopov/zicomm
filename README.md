# Zicomm

Zicomm is a Zig project for a planned transport-agnostic, binary, encrypted communication protocol for AI agents and other applications. The project currently defines the module layout and foundational type contracts. Protocol behavior is reserved for later passes.

## Build

Use Zig 0.16.0. The project has no third-party dependencies.

```sh
zig build
zig build test
```

Both commands compile and execute the same baseline suite using one test artifact and configuration. The suite checks module imports, public exports, and type representations. Its assertions are structural and compile-time.

## Design

- [Architecture](docs/architecture.md)
- [Module boundaries](docs/module-boundaries.md)
- [Foundational types](docs/types.md)
- [ABI](docs/abi.md)
- [Roadmap](docs/roadmap.md)
