# Peer identity evidence

The independent Zig `security` module evaluates transport verification state and host-attested peer identity evidence. It has no allocator or persistent state. The `zicomm` root exports remain unchanged.

## Transport and evidence

`transport.PeerSecurity` is a snapshot of the connection's verification state.

| State | Meaning for evaluation |
| --- | --- |
| `unverified` | Authenticated integrity has not been established. Reject. |
| `handshaking` | Verification is in progress. Reject. |
| `authenticated_integrity` | The carrier reports verified authentication and integrity. Evaluate the evidence. |
| `failed` | The transport reports failure. Reject. |

`Evidence.tls_verified_dns` carries the exact expected DNS name that the trusted TLS integration verified for the same live connection. Both roles of Zicomm's native TLS adapter require a peer certificate and verify its trust chain and configured DNS SAN. Wildcards and common-name fallback are disabled. The adapter reports verification state, so the host must retain the matching configured name and associate it with the connection it configured. Use `Evidence.unavailable` whenever that association or verification is missing.

The module accepts ASCII DNS host names of 1 to 253 bytes, composed of labels of 1 to 63 bytes. Labels contain ASCII letters, digits, and interior hyphens. The final label must contain a nondigit. Supply names without a trailing root dot or Unicode. If needed, select the ASCII spelling before configuring verification. Evaluation preserves the bytes and case exactly, so the host must choose a consistent spelling before verification if a later policy uses bytewise equality.

## Decision and ownership

`evaluate(state, evidence)` returns a typed decision with either an identity or a rejection reason. Acceptance means the supplied snapshot reported authenticated integrity and the attested DNS name met the module's shape rules. An accepted identity contains no permission or role.

The evidence slice must stay live and immutable during evaluation. Acceptance copies the name into fixed storage inside the returned identity value. The caller may release the original evidence bytes after evaluation. `Identity.dns_name()` returns a read-only view into the owning identity. Keep that value live, unchanged, and at the same address for the duration of the view.

```zig
// The serialized host obtains both values from the same live connection.
// verified_expected_name is the name the host configured for this handshake.
const decision = security.evaluate(connection.security(), .{
    .tls_verified_dns = verified_expected_name,
});
switch (decision) {
    .accepted => |*identity| observe_identity(identity.dns_name()),
    .rejected => |reason| observe_rejection(reason),
}
```

The caller controls both inputs and could forge either one. The evidence tag and decision therefore carry no cryptographic proof. Supply evidence only from the trusted verification path. A user string, a frame header, or a stream ID provides no provenance. Under the connection's serialized owner, refresh the snapshot and re-evaluate after any transport state or connection change before relying on the decision again. A previously returned value remains readable and cannot track later failure or certify that a connection is still live.

Application authorization remains a separate step. This example observes the result and installs no ingress or session gate. SEC-01 supports no Unix peer credentials, certificate fingerprints, JWT validation, channel binding, or credential revocation. TLS verification and its native tests remain in the transport layer.

SEC-02 will define application authorization policy over the conditional identity. SEC-03 will qualify admission, quota and reservation enforcement and their lifecycle integration.

[Native TLS adapter](native-transports.md#ownership-and-host-scheduling)
