# Ownership and lifetime

Every live mutable resource has one semantic owner. The owner authorizes changes and is accountable for retirement. A single host executor may serve several owners. The host controls physical execution and I/O, and may schedule independent work in parallel.

| Domain | Mutable state and authority | Requests from other domains |
| --- | --- | --- |
| Application | The application owns agent tasks, application state, and mutable message inputs. | Streams dispatch admitted immutable messages. Producers submit bounded requests and snapshots. |
| Session | The session owner controls negotiated state, the stream directory, and session lifecycle. | Application, streams, transport, and security report events or request lifecycle changes. The session issues close requests to the owners it coordinates. |
| Stream | Each stream owner controls its ordering positions, committed sequence, receive admission, and stream lifecycle. | Producers offer prepared messages for commit. Receive processing offers authenticated, validated candidates. Session requests closure. |
| Codec | The assigned workspace owner controls temporary buffers, local encode/decode state, and receive assembly scratch used by framing. | Streams and the host submit bounded work with admitted inputs. Results leave as immutable snapshots or explicitly transferred buffers. |
| Security | The security owner controls key state, key epochs, nonce allocation, and security acceptance state under the eventual profile. | Session requests lifecycle changes. Send and receive processing submit bounded protection or verification work. |
| Transport | The host transport coordinator owns adapter state, pending I/O, and write progress. | Streams and security supply eligible output. Completion and failure return as bounded events. The adapter accesses buffers only for the authorized I/O lifetime. |

## Operations and transitions

| Operation | Required transition |
| --- | --- |
| ADMIT | Validate authority and reserve the bounded capacity needed for a use before access begins. A reservation alone grants only the use it covers. |
| OWN | Associate a live mutable resource with one authority. That owner alone may authorize and order its state transitions. |
| CAST | Submit a bounded request to the owner. The recipient controls admission and mutation. Submission grants neither access nor ownership. |
| PROPAGATE | Publish immutable information with a defined validity and release condition. The recipient can act on it under its own admission. |
| MIGRATE | Admit the destination and fence source access. After incompatible uses settle, transfer authority at one explicit handoff. Until it commits, the source retains authority. After it commits, source permissions cannot mutate or reclaim the resource. Any surviving immutable views retain their lifetime guarantees. |
| RETIRE | Close admission and let outstanding permitted uses settle. Invalidate old access before reclaiming or reusing storage. |

The conceptual resource lifetime is reserved → live under one owner → closing → retired → reclaimed or reused. A migration changes the owner of a live resource. A close fences new admissions, including concurrent requests racing the close. Previously admitted work must complete or be explicitly settled before retirement. A cancellation request or timeout alone cannot establish that an executor or adapter released its use.

## Identities and closure

A session handle identifies the session scope and lifetime, slot, and generation. Resolution requires a matching live admission and valid authority. Reusing a slot under a fresh generation makes old references fail before they can reach the new resource. An admitted use must retain its lifetime or be checked at the access boundary so a successful lookup alone cannot race reclamation. Remote stream IDs identify protocol streams within a session and must be resolved through the session's local authority. The wire identity carries no local access authority.

The stream owner closes stream admission and settles its pending work. The session owner fences new session and stream admissions and coordinates closure with stream, codec, security, and transport owners. Each owner confirms settlement of its own outstanding uses. Already committed sends retain their sequence position even if they fail during shutdown. Exact close, drain, cancellation, and peer notification semantics remain open.

## Bounded admission

Unadmitted work must not consume unbounded resources. Admission covers retained bytes, work items, and relevant resource lifetimes. It applies before retaining requests, accepting payloads into workspaces, or reserving output ahead of ordered release.

| Outcome | Meaning |
| --- | --- |
| Accepted | The owner grants a bounded use under the relevant authority and lifetime. |
| Deferred | Work may be offered later. Any retained descriptor or retry state must be covered by an existing bounded reservation. |
| Rejected | The owner grants no work or resource use. The submitter retains responsibility for its data. |

Queue structures, credits, limits, and retry schedules are deferred.

## Receive buffer ownership

One owner operates each `frame.Receiver` and grants it exclusive access to caller-provided payload storage. The receiver is single-owner state and must never be used through independent copies sharing storage. While a frame is published, consumers have read-only views. The owner calls settlement only after all consumers release their views. The payload allocation remains live throughout the borrow. EOF and reset preserve the outstanding frame until settlement. See [Incremental receive](wire-format.md#incremental-receive).

## Stream authority

The host gives each stream authority exclusive, stable backing storage. Commit and ordered admission change only stream metadata. The receiver and downstream consumers keep their own payload lifetimes. Closing fences new work. The owner confirms settlement of previously committed or admitted work before closing, and failure leaves outstanding resource settlement with the respective owners. See [Stream lifecycle](stream-lifecycle.md).

## Registry ownership

The session owner exclusively controls slot admission and retirement. Registry operations scope stream access to a single call and return values rather than storage references. Stream backing storage remains bound until a terminal stream has settled and the session owner retires it. Session failure preserves live handles for inspection and explicit drain. See [Session lifecycle](session-lifecycle.md).

## Ingress borrows

The host keeps the ingress storage, session lifetime, and writable payload workspace stable and exclusive. Input slices are disjoint from ingress backing and its payload workspace. The host must preserve the captured stream registration until pending acceptance resolves, and preserve accepted external uses until settlement before authorizing stream retirement. Session and stream lifetime operations can reject pending acceptance. A captured handle cannot access a replacement slot or session lifetime.

Initialize the coordinator only in unused or retired storage. Only an accepted view lends the payload. The consumer releases every borrow before the owner calls `settle`. Failed ingress publishes no borrowed view and holds its final receiver state until retirement. Settlement releases receive storage and says nothing about stream retirement or application completion. See [Trusted-input ingress](architecture.md#trusted-input-ingress).

## Egress borrows and obligations

The owner initializes `Egress.init(&storage, session, output)` in unused or retired storage. Coordinator, session and registry backing, and output storage remain live, stable, and disjoint. The owner grants egress exclusive output mutation and prevents callers from accessing prepared bytes through other aliases. The producer's payload must be readable through preparation and obey the codec overlap policy. Preparation retains a copy, so the producer can reuse its input after the call.

The owner captures a local handle by value and keeps the session live throughout coordinator use. The owner preserves the stream registration through any committed obligation and releases all readers before handoff settlement or explicit failure. Session or stream transition attempts during preparation can reject a later commit. The host coordinates stream retirement and session closure with outstanding egress work. Reinitializing the backing while a committed obligation remains violates its ownership contract. See [Ordered outbound egress](architecture.md#ordered-outbound-egress).

## Transport buffers

The host owns the adapter lifecycle and runs callbacks synchronously under one owner. Callback slices are temporary borrows. The reference adapter copies accepted prefixes into its caller-backed bounded rings. The read cursor retains bytes until ingress reports consumption. The write cursor borrows the committed egress view until complete handoff or explicit failure. Drop cursor borrows before authorizing egress settlement or retirement. Transport close does not authorize either. See [Transport adapter contract](architecture.md#transport-adapter-contract).

## Native connection ownership

Successful adoption transfers the descriptor to the selected engine. The owner releases an unbound connection through engine deinit or a bound connection through adapter close. TLS retains only its private staging buffers across OpenSSL retries. The host drives pending ciphertext and settles or fails protocol obligations separately. See [Native transports](native-transports.md).

The [HTTP/2 driver](http2.md) owns the TLS connection after adoption and copies accepted writes into bounded transport storage. Unread and host-held receive bytes both count against its window. The host returns credit after the related ingress storage has settled and retains responsibility for outstanding committed egress obligations on transport failure.

A [WebSocket connection](websocket.md) owns one bounded outbound prefix and one inbound callback buffer. Write progress waits for the library's writable confirmation and buffered-tail drain. On receive, the host retains any cursor suffix and returns credit after it releases those bytes under the ingress contract.
