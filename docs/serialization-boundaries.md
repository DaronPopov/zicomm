# Serialization boundaries

Encoding changes a message representation into bytes. Stream commit assigns a position in the canonical sequence. Framing describes boundaries for transmission. Security protects and verifies data under a negotiated profile. These boundaries have independent ownership and failure conditions.

## Buffer lifetime

| Phase | Authority and lifetime |
| --- | --- |
| Allocation or reservation | Reserve capacity under an identified authority and bounded budget. Raw storage has no protocol-use permission yet. |
| Admission | Establish which operation can access the storage, with which permissions and until what settlement condition. |
| Mutable construction | One owner controls writes. Codec scratch stays under its workspace owner. |
| Freeze or snapshot | The producer publishes a stable immutable image. A retained view needs a lifetime guarantee that also prevents storage reuse. |
| Propagation | A recipient gets admitted read access or an independent snapshot. A handoff of mutable authority uses explicit migration. |
| Consumption | The consumer uses data only within its admitted scope. Completion releases that use. |
| Retirement and reclamation | Close new uses and wait for all permitted uses to settle before reclaiming or reusing storage. |

An **owned buffer** has one authority for writes and reclamation. A **borrowed read-only view** grants scoped access and cannot outlive its owner or allocation. An **immutable message snapshot** gives consumers stable content for their admitted lifetimes. No domain can mutate frozen content while another domain consumes it. A **temporary codec workspace** is exclusive to its admitted operation. A **transport-owned output buffer** is under the coordinator's authority until the transport releases its use, including any pending partial write.

## Handoffs

| Boundary | Data and authority |
| --- | --- |
| Application → stream → codec | The application offers a bounded request and publishes a snapshot for admitted use. The stream owns admission and ordering decisions. The codec gets a scoped read and owns its scratch. |
| Codec/framing → stream | The workspace owner offers a frozen prepared result. Stream commit owns the sequence change. Preparation alone cannot commit or change stream state. |
| Stream → security → transport | Security consumes committed data with scoped read access and owns protection state. Transport receives frozen protected output with a retained I/O lifetime, or explicitly takes ownership of the output buffer. Only the coordinator changes pending-write state. |
| Transport → framing → security | Transport offers bounded read access or explicitly transfers receive storage. Framing owns assembly workspace and passes a bounded candidate. Security owns validation of protection state and releases authenticated data to admitted consumers. |
| Security → codec → session/stream | The codec reads verified data within admission and publishes a validated message snapshot. The session resolves the wire identity, and the stream owner alone admits it to the ordered receive sequence. |
| Stream → application | The stream dispatches the admitted immutable snapshot in sequence. Application task mutation and lifetime belong to the application. |
| Lifecycle and completions | Owners exchange bounded requests and settlement events. The owner of each resource applies the resulting transition and releases its own reservation. |

Allocation strategy, copies versus sharing, lifetime tracking, buffer layouts, framing, and authentication coverage remain open.

## Incremental assembly

`frame.Receiver` validates the header before admitting any payload bytes to its workspace. It assembles one frame, lends an immutable payload view, and leaves the rest of the input with the caller. Settlement returns write authority over the storage to the receiver. `codec.decode` remains the complete-buffer entry point and shares the same header validation. Assembly establishes structural validity. Authentication and ordered stream admission remain separate authorities. See [Incremental receive](wire-format.md#incremental-receive).

## Pending and accepted frame views

Ingress reuses the receiver's validated header and payload workspace. It records one pending frame and a generation-checked local handle. Inspection returns only header metadata. Acceptance passes the captured handle and header to the session, then immediately returns the frame view when ordered admission succeeds. No payload copy occurs at acceptance. The host retains the unconsumed input suffix and any accepted payload remains stable through settlement. This pipeline starts on the trusted side of the security boundary. See [Trusted-input ingress](architecture.md#trusted-input-ingress).

## Prepared and committed outbound bytes

Egress reuses the codec to validate and encode a private frame with a placeholder sequence. All fallible encoding precedes stream commit. A successful commit patches the existing sequence field in place and returns a read-only view without a second payload copy. The output buffer stays frozen through host partial writes. Complete handoff releases the view; abandonment explicitly fails the sending session while preserving the consumed sequence. See [Ordered outbound egress](architecture.md#ordered-outbound-egress).

## Adapter handoff

Transport accepts wire bytes. The host advances its write cursor by the accepted prefix and holds the unchanged suffix until the next permitted call. The read cursor owns a different prefix boundary. Its bytes remain live until ingress reports consumption, independently of the count returned by transport read. Neither cursor holds session state or parses frames. See [Transport adapter contract](architecture.md#transport-adapter-contract).
