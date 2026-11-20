#ifndef ZICOMM_ZICOMM_H
#define ZICOMM_ZICOMM_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define ZICOMM_ABI_MAJOR 1u
#define ZICOMM_ABI_MINOR 1u
#define ZICOMM_ABI_PATCH 0u
#define ZICOMM_ABI_VERSION ((uint32_t)0x01010000u)
#define ZICOMM_WIRE_VERSION 1u
#define ZICOMM_WIRE_HEADER_SIZE 24u
#define ZICOMM_MAX_PAYLOAD 65536u
#define ZICOMM_MAX_FRAME 65560u
#define ZICOMM_KIND_HELLO 1u
#define ZICOMM_KIND_DATA 2u
#define ZICOMM_KIND_ERROR 3u

typedef int32_t zicomm_status;
enum {
    ZICOMM_OK = 0, ZICOMM_INVALID_ARGUMENT = 1, ZICOMM_INVALID_STATE = 2,
    ZICOMM_CAPACITY = 3, ZICOMM_STALE_HANDLE = 4, ZICOMM_FOREIGN_HANDLE = 5,
    ZICOMM_SEQUENCE = 6, ZICOMM_FRAME = 7, ZICOMM_UNSUPPORTED = 8,
    ZICOMM_WOULD_BLOCK = 9, ZICOMM_EOF = 10, ZICOMM_TRANSPORT = 11,
    ZICOMM_AUTHENTICATION = 12, ZICOMM_INTERNAL = 13, ZICOMM_NOT_FOUND = 14,
    ZICOMM_EXHAUSTED = 15, ZICOMM_CONFLICT = 16,
    ZICOMM_MISSING_POLICY = 17, ZICOMM_TRANSPORT_NOT_AUTHENTICATED = 18,
    ZICOMM_IDENTITY_UNAVAILABLE = 19, ZICOMM_IDENTITY_INVALID = 20,
    ZICOMM_NO_MATCHING_RULE = 21, ZICOMM_EXPLICIT_DENY = 22
};

enum { ZICOMM_OPEN = 0, ZICOMM_CLOSING = 1, ZICOMM_CLOSED = 2, ZICOMM_FAILED = 3 };
enum {
    ZICOMM_RECEIVING = 0, ZICOMM_PENDING = 1, ZICOMM_ACCEPTED = 2,
    ZICOMM_INGRESS_FAILED = 3, ZICOMM_ENDED = 4
};

typedef struct zicomm_session zicomm_session;
typedef struct zicomm_ingress zicomm_ingress;
typedef struct zicomm_egress zicomm_egress;
typedef struct { uint64_t opaque_words[4]; } zicomm_stream;
typedef struct { size_t size, alignment; } zicomm_requirements;
typedef struct { uint32_t id, state; } zicomm_stream_info;
typedef struct {
    uint64_t sequence;
    uint32_t stream_id, payload_len;
    uint16_t version;
    uint8_t kind, flags;
    uint32_t reserved;
} zicomm_header;
typedef struct { const uint8_t *data; size_t len; } zicomm_bytes;
typedef struct { zicomm_header header; zicomm_bytes payload; } zicomm_frame;
typedef struct { uint64_t sequence; zicomm_bytes bytes; } zicomm_commit;

/*
 * One owner serializes each session and its coordinators. Pointers refer to
 * valid, aligned objects and to accessible, stable backing memory. Distinct
 * live objects, workspaces and output parameters use disjoint storage.
 * Byte pointers may be NULL only with length zero. Other pointers are required.
 * Calls leave output values unchanged on failure except documented feed results.
 */
uint32_t zicomm_abi_version(void);

/* Header fields use host representation. Set reserved to zero. Decode borrows
 * the input buffer until the caller changes or releases it. */
zicomm_status zicomm_frame_size(uint32_t payload_len, size_t *out);
zicomm_status zicomm_frame_validate(const zicomm_header *header);
zicomm_status zicomm_frame_encode(const zicomm_header *header, const uint8_t *payload,
    size_t len, uint8_t *dest, size_t capacity, size_t *written);
zicomm_status zicomm_frame_decode(const uint8_t *data, size_t len, zicomm_frame *out);

/* Storage queries include the session registry or coordinator metadata.
 * The caller keeps storage alive through successful release and then invalidates
 * the object pointer. Lifetime must be nonzero and unique at this address
 * while any handle from an earlier lifetime can remain. */
zicomm_status zicomm_session_requirements(uint32_t slots, zicomm_requirements *out);
zicomm_status zicomm_session_init(void *storage, size_t size, uint32_t slots,
    uint64_t lifetime, zicomm_session **out);
zicomm_status zicomm_session_state(zicomm_session *session, uint32_t *out);
zicomm_status zicomm_session_begin_close(zicomm_session *session);
zicomm_status zicomm_session_finish_close(zicomm_session *session);
zicomm_status zicomm_session_fail(zicomm_session *session);
zicomm_status zicomm_session_release(zicomm_session *session);

/* Stream tokens are copyable local values. Keep their contents opaque.
 * Finish-close and retire assert that the host has settled external uses. */
zicomm_status zicomm_stream_open(zicomm_session *session, uint32_t id, zicomm_stream *out);
zicomm_status zicomm_stream_find(zicomm_session *session, uint32_t id, zicomm_stream *out);
zicomm_status zicomm_stream_lookup(zicomm_session *session, const zicomm_stream *stream,
    zicomm_stream_info *out);
zicomm_status zicomm_stream_begin_close(zicomm_session *session, const zicomm_stream *stream);
zicomm_status zicomm_stream_finish_close(zicomm_session *session, const zicomm_stream *stream);
zicomm_status zicomm_stream_fail(zicomm_session *session, const zicomm_stream *stream);
zicomm_status zicomm_stream_retire(zicomm_session *session, const zicomm_stream *stream);

/* At most one ingress and one egress per session. Feed trusted, or externally
 * authenticated and integrity-checked bytes only. Retain the unconsumed input
 * suffix. After feed processes input, consumed and event are set even for EOF,
 * backpressure and terminal framing errors. Accept borrows payload until settle. */
zicomm_status zicomm_ingress_requirements(zicomm_requirements *out);
zicomm_status zicomm_ingress_init(zicomm_session *session, void *storage, size_t size,
    uint8_t *scratch, size_t capacity, zicomm_ingress **out);
zicomm_status zicomm_ingress_feed(zicomm_ingress *ingress, const uint8_t *data,
    size_t len, size_t *consumed, uint32_t *event);
zicomm_status zicomm_ingress_state(zicomm_ingress *ingress, uint32_t *out, zicomm_status *failure);
zicomm_status zicomm_ingress_inspect(zicomm_ingress *ingress, zicomm_header *out);
zicomm_status zicomm_ingress_accept(zicomm_ingress *ingress, zicomm_frame *out);
zicomm_status zicomm_ingress_settle(zicomm_ingress *ingress);
zicomm_status zicomm_ingress_finish(zicomm_ingress *ingress);
zicomm_status zicomm_ingress_release(zicomm_ingress *ingress);

/* Prepare copies the payload. Commit lends immutable bytes until settlement
 * or failure. The host retains partial-write offsets and releases all readers
 * before settling or failing the obligation. */
zicomm_status zicomm_egress_requirements(zicomm_requirements *out);
zicomm_status zicomm_egress_init(zicomm_session *session, void *storage, size_t size,
    uint8_t *scratch, size_t capacity, zicomm_egress **out);
zicomm_status zicomm_egress_prepare(zicomm_egress *egress, const zicomm_stream *stream,
    uint8_t kind, uint8_t flags, const uint8_t *payload, size_t len);
zicomm_status zicomm_egress_cancel(zicomm_egress *egress);
zicomm_status zicomm_egress_commit(zicomm_egress *egress, zicomm_commit *out);
zicomm_status zicomm_egress_settle(zicomm_egress *egress);
zicomm_status zicomm_egress_fail(zicomm_egress *egress);
zicomm_status zicomm_egress_release(zicomm_egress *egress);

enum {
    ZICOMM_MEMORY = 0, ZICOMM_TCP = 1, ZICOMM_UNIX = 2, ZICOMM_TLS = 3,
    ZICOMM_HTTP2 = 4, ZICOMM_WS = 5, ZICOMM_WSS = 6
};
enum {
    ZICOMM_ORDERED = 1, ZICOMM_DUPLEX = 2, ZICOMM_WRITE_SHUTDOWN = 4,
    ZICOMM_AUTH_CAPABLE = 8, ZICOMM_INTEGRITY_CAPABLE = 16,
    ZICOMM_BACKPRESSURE = 32, ZICOMM_PLATFORM_AVAILABLE = 64,
    ZICOMM_ZIG_ENGINE_SELECTED = 128
};
/* Describes engine capabilities. Authentication readiness is per connection
 * and must be established by the host transport. The core ABI owns no sockets. */
zicomm_status zicomm_transport_capabilities(uint32_t kind, uint32_t *out);

/* ABI 1.1. State and DNS evidence are attestations by the trusted connection
 * owner. Supply fresh, same-connection evidence under serialized ownership. */
#define ZICOMM_MAX_DNS_NAME 253u
#define ZICOMM_MAX_POLICY_RULES 32u
enum { ZICOMM_UNVERIFIED = 0, ZICOMM_HANDSHAKING = 1,
       ZICOMM_AUTHENTICATED_INTEGRITY = 2, ZICOMM_SECURITY_FAILED = 3 };
enum { ZICOMM_EVIDENCE_UNAVAILABLE = 0, ZICOMM_TLS_VERIFIED_DNS = 1 };
enum { ZICOMM_OPEN_STREAM = 0, ZICOMM_SEND_FRAME = 1, ZICOMM_RECEIVE_FRAME = 2 };
enum { ZICOMM_ALLOW = 0, ZICOMM_DENY = 1 };
typedef struct zicomm_policy zicomm_policy;
typedef struct { uint32_t state, kind; zicomm_bytes dns; } zicomm_evidence;
typedef struct { uint32_t kind, len; uint8_t dns[ZICOMM_MAX_DNS_NAME]; } zicomm_identity;
typedef struct { zicomm_bytes dns; uint32_t operation, effect; } zicomm_rule;
typedef struct { zicomm_evidence evidence; const zicomm_policy *policy; } zicomm_security_context;
typedef struct { uint64_t revision; zicomm_status outcome; } zicomm_authorization;

/* Copies the bounded identity into out. Rejection leaves out unchanged. */
zicomm_status zicomm_identity_evaluate(const zicomm_evidence *evidence, zicomm_identity *out);
/* Policy init validates and copies all rules. Keep storage immutable and live
 * until its final reader returns. There is no native release operation. */
zicomm_status zicomm_policy_requirements(zicomm_requirements *out);
zicomm_status zicomm_policy_init(void *storage, size_t size, uint64_t revision,
    const zicomm_rule *rules, size_t count, const zicomm_policy **out);
/* A completed decision returns OK and sets outcome to OK or a denial status.
 * A missing policy or invalid C argument leaves out unchanged. */
zicomm_status zicomm_authorize(const zicomm_security_context *context, uint32_t operation,
    zicomm_authorization *out);
/* These three operations re-evaluate current authorization before delegating.
 * On denial no stream slot, sequence, or frame view is published. Successful
 * frame views have the same lifetime as their unguarded equivalents. */
zicomm_status zicomm_stream_open_guarded(zicomm_session *session, uint32_t id,
    const zicomm_security_context *context, zicomm_stream *out);
zicomm_status zicomm_egress_commit_guarded(zicomm_egress *egress,
    const zicomm_security_context *context, zicomm_commit *out);
zicomm_status zicomm_ingress_accept_guarded(zicomm_ingress *ingress,
    const zicomm_security_context *context, zicomm_frame *out);
/* Abandon a pending, unaccepted frame. Ingress becomes terminal and the
 * session stays unchanged. Existing accepted borrows must use settle. */
zicomm_status zicomm_ingress_abandon(zicomm_ingress *ingress);

#ifdef __cplusplus
}
#endif
#endif
