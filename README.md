# Zicomm

Zicomm is a Zig project for a planned transport-agnostic, binary, encrypted communication protocol for AI agents and other applications. Pass 01 establishes the module layout and build. Protocol behavior is reserved for later passes.

## Build

Use Zig 0.16.0. The project has no third-party dependencies.

```sh
zig build
zig build test
```

The default build compiles the import check. The test step runs it and verifies that the package root exposes all eight modules. These checks establish structural validity only.

## Design

- [Architecture](docs/architecture.md)
- [Module boundaries](docs/module-boundaries.md)
- [Roadmap](docs/roadmap.md)
