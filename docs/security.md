# Peer identity and authorization

The independent Zig `security` module evaluates transport verification state, host-attested peer identity evidence, and explicit application policy. It also exposes guarded protocol operations for the serialized session owner. It has no allocator or persistent state. The `zicomm` root exports remain unchanged.

## Transport and evidence

`transport.PeerSecurity` is a snapshot of the connection's verification state.

| State | Meaning for evaluation |
| --- | --- |
| `unverified` | Authenticated integrity has not been established. Reject. |
| `handshaking` | Verification is in progress. Reject. |
| `authenticated_integrity` | The carrier reports verified authentication and integrity. Evaluate the evidence. |
| `failed` | The transport reports failure. Reject. |

`Evidence.tls_verified_dns` carries the exact expected DNS name that the trusted TLS integration verified for the same live connection. Both roles of Zicomm's native TLS adapter require a peer certificate and verify its trust chain and configured DNS SAN. Wildcards and common-name fallback are disabled. The adapter reports verification state, so the host must retain the matching configured name and associate it with the connection it configured. Use `Evidence.unavailable` whenever that association or verification is missing.

The module accepts ASCII DNS host names of 1 to 253 bytes, composed of labels of 1 to 63 bytes. Labels contain ASCII letters, digits, and interior hyphens. The final label must contain a nondigit. Supply names without a trailing root dot or Unicode. If needed, select the ASCII spelling before configuring verification. Identity evaluation preserves the bytes and case exactly.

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

## Authorization policy

SEC-02 evaluates one application operation against current transport evidence and a validated policy snapshot. An authenticated peer starts with zero permissions.

```text
Authenticated TLS peer
        |
        v
Identity evaluation
        |
        v
Match against validated policy
        |
        v
Operation authorization
        |             |
      Allow         Deny
```

Each rule specifies a DNS selector, one operation (`open_stream`, `send_frame`, or `receive_frame`), and an effect (`allow` or `deny`). Selectors follow the same DNS syntax and 253-byte limit as identity evidence. Matching is exact over the entire name with ASCII case ignored. Identity bytes remain intact. Wildcards are rejected. A matching deny wins over every allow, regardless of rule order or duplicates. An empty policy, an unmatched identity, or an unmatched operation yields a denial.

`Policy.init(&storage, revision, rules)` validates all rules before writing to caller-owned `Policy.Storage`. It returns a read-only policy pointer, with storage for up to 32 copied rules and selectors. The source rule table and strings must remain readable and immutable through initialization. The host can reuse them after initialization returns. Keep the published backing storage live, stable, and untouched while readers use it. Validation rejects invalid DNS selectors, unknown operation or effect values, oversized tables, and zero revisions. An error leaves storage unchanged and returns no policy.

`authorize(state, evidence, policy, operation)` returns an `AuthorizationDecision` with the supplied policy revision and an `allowed` or `denied` outcome. It rejects unknown operations before evaluating evidence. Every supported operation goes through SEC-01 evaluation before rule matching. Denials distinguish transport verification, missing or invalid identity, no matching rule, and explicit denial.

A revision is a nonzero application-managed identifier. Publish a newly validated snapshot with a new revision when rules change, using a serialized owner or synchronized publication. The revision offers diagnostics and carries no integrity or freshness proof. Each decision describes a specific transport, policy and operation snapshot. Use it only in that current context and re-evaluate after transport, connection, or policy changes. An old allowed result is not a durable capability.

## Session-owned enforcement

The independent `security.guard` module checks one operation and immediately delegates to the existing protocol authority. Applications using the guard import `src/security/root.zig` as a separate Zig module wired to the same `zicomm` module instance, as the test build does.

| Guard | Authorization | Existing mutation |
| --- | --- | --- |
| `admit_stream` | `open_stream` | `Session.admit_stream` |
| `commit_prepared` | `send_frame` | `Egress.commit_prepared` |
| `accept_pending` | `receive_frame` | `Ingress.accept_pending` |

The host holds the existing serialized ownership boundary across snapshot acquisition, evaluation, and mutation. It obtains the live transport state and matching evidence for the same connection and reads the current immutable policy under that boundary. The guard calls SEC-02 on each operation and invokes the target only on allowance. There are no callbacks between check and use. A missing policy or denied check returns a typed error before any protocol mutation. Original operation errors pass through after allowance. The session owns all streams, sequences, and lifecycles. Ingress and egress retain their existing workspaces and obligations. The guard stores no session state, registry, counters, or authorization decisions.

```zig
// Under the existing serialized owner, after reserving consumer capacity.
// Ingress.feed still requires trusted or verified, integrity-checked bytes.
const frame = try security.guard.accept_pending(.{
    .state = connection.security(),
    .evidence = .{ .tls_verified_dns = verified_expected_name },
    .policy = current_policy,
}, ingress);
consume(frame.payload); // This synchronous consumer releases its view on return.
try ingress.settle();
```

Keep evidence bytes and policy storage live and unchanged through the call. The host must associate the configured DNS name with the connection that actually verified it. The guard cannot prove that association. To replace a policy, validate it in distinct storage, publish the pointer under the existing owner, and keep the old snapshot live until its readers finish. Subsequent calls must supply the new snapshot. A revision carries no freshness proof. A reconnect requires current evidence for that connection and cannot inherit an earlier decision or outstanding obligations.

Denied egress remains prepared until the owner cancels it or explicitly attempts a later commitment with current authorization. Denied ingress remains pending, blocks further feed, and publishes no payload borrow. The owner may explicitly attempt later acceptance if the carrier and stream remain valid. To abandon a pending frame, call `Ingress.abandon_pending` and terminate parsing of that ordered carrier. This operation enters terminal ingress failure without consuming sequence or failing the session. Further feed consumes zero bytes and reports failure. The owner handles carrier and session failure explicitly.

Cleanup remains available after denial or transport failure. Release accepted readers before `settle`, and release committed byte views before `settle_handoff` or `fail_committed`. Transport failure fences new guarded work when reported to the guard. It leaves existing obligations and handles live until the owner performs the established cleanup. Terminal retirement still relies on the owner's settlement confirmation.

Direct Zig session and coordinator operations and the existing C ABI and Python interfaces remain trusted-host paths. Applications requiring authorization must route the relevant operations through the guard and keep these direct entry points within the trusted host. SEC-03 adds no quota system and performs no independent certificate or application-user verification.

[Native TLS adapter](native-transports.md#ownership-and-host-scheduling)


## C ABI and CPython bridge

ABI 1.1 exposes identity evaluation, immutable caller-backed policy, standalone authorization, all three guarded mutations, and explicit pending ingress abandonment. C uses the same serialized owner and evidence contract as Zig. The CPython extension owns backing for its policy object and holds the snapshot live across each native call. The connection owner opts into guarded operations using `configure_policy`. TLS DNS evidence is derived only from a configured expected DNS name matched to an exact SAN on that verified connection. Direct application evidence remains a trusted-host assertion. Frame copies returned to Python have independent lifetime, while native settlement still follows the coordinator contract. [C interface and ownership](abi.md#identity-policy-and-guarded-operations) · [Guarded Python operations](python.md#guarded-python-operations)
