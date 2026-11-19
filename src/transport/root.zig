//! Byte delivery boundary for reliable, ordered, full-duplex streams.
const adapter = @import("adapter.zig");
const cursor = @import("cursor.zig");

pub const Adapter = adapter.Adapter;
pub const Ops = adapter.Ops;
pub const State = adapter.State;
pub const ReadResult = adapter.ReadResult;
pub const WriteResult = adapter.WriteResult;
pub const ShutdownResult = adapter.ShutdownResult;
pub const ReadCursor = cursor.ReadCursor;
pub const WriteCursor = cursor.WriteCursor;
pub const memory = @import("memory.zig");

/// Snapshot of the configured connection's transport-level verification.
/// Host policy still decides whether plaintext is eligible for ingress.
pub const PeerSecurity = enum { unverified, handshaking, authenticated_integrity, failed };
