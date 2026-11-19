#include <zicomm/zicomm.h>
#include <assert.h>
#include <stdlib.h>
#include <string.h>

_Static_assert(sizeof(zicomm_status) == 4, "status width");
_Static_assert(ZICOMM_OK == 0 && ZICOMM_SEQUENCE == 6 && ZICOMM_CONFLICT == 16, "status values");
_Static_assert(sizeof(zicomm_stream) == 32 && _Alignof(zicomm_stream) == _Alignof(uint64_t), "stream ABI");
_Static_assert(sizeof(zicomm_header) == 24 && _Alignof(zicomm_header) == _Alignof(uint64_t), "header ABI");
_Static_assert(offsetof(zicomm_header, stream_id) == 8 && offsetof(zicomm_header, version) == 16 &&
    offsetof(zicomm_header, reserved) == 20, "header offsets");
_Static_assert(sizeof(zicomm_stream_info) == 8, "stream info ABI");
_Static_assert(sizeof(zicomm_bytes) == sizeof(void *) + sizeof(size_t), "byte span ABI");
_Static_assert(offsetof(zicomm_frame, payload) == 24 && offsetof(zicomm_commit, bytes) == 8, "view offsets");
_Static_assert(sizeof(zicomm_requirements) == 2 * sizeof(size_t), "requirements ABI");
_Static_assert(_Generic(&zicomm_frame_decode,
    zicomm_status (*)(const uint8_t *, size_t, zicomm_frame *): 1, default: 0), "decode signature");

static void *allocate(zicomm_requirements r) {
    const size_t n = (r.size + r.alignment - 1) / r.alignment * r.alignment;
    void *p = aligned_alloc(r.alignment, n);
    assert(p != NULL);
    return p;
}

static void close_stream(zicomm_session *s, const zicomm_stream *key) {
    assert(zicomm_stream_begin_close(s, key) == ZICOMM_OK);
    assert(zicomm_stream_finish_close(s, key) == ZICOMM_OK);
    assert(zicomm_stream_retire(s, key) == ZICOMM_OK);
}

static void finish_session(zicomm_session *s) {
    assert(zicomm_session_begin_close(s) == ZICOMM_OK);
    assert(zicomm_session_finish_close(s) == ZICOMM_OK);
    assert(zicomm_session_release(s) == ZICOMM_OK);
}

int main(void) {
    assert(zicomm_abi_version() == ZICOMM_ABI_VERSION);
    uint32_t caps = 0;
    assert(zicomm_transport_capabilities(ZICOMM_MEMORY, &caps) == ZICOMM_OK);
    assert((caps & (ZICOMM_ORDERED | ZICOMM_DUPLEX | ZICOMM_WRITE_SHUTDOWN)) ==
        (ZICOMM_ORDERED | ZICOMM_DUPLEX | ZICOMM_WRITE_SHUTDOWN));
    assert(zicomm_transport_capabilities(ZICOMM_WSS, &caps) == ZICOMM_OK);
    assert((caps & (ZICOMM_AUTH_CAPABLE | ZICOMM_INTEGRITY_CAPABLE)) ==
        (ZICOMM_AUTH_CAPABLE | ZICOMM_INTEGRITY_CAPABLE));
    assert(!(caps & ZICOMM_WRITE_SHUTDOWN));
    assert(zicomm_transport_capabilities(999, &caps) == ZICOMM_UNSUPPORTED);

    const uint8_t body[] = {0, 0x52, 0xff};
    uint8_t encoded[32];
    size_t count = 0;
    const zicomm_header header = {0, 1, sizeof(body), ZICOMM_WIRE_VERSION, ZICOMM_KIND_DATA, 0, 0};
    assert(zicomm_frame_size(sizeof(body), &count) == ZICOMM_OK);
    assert(count == ZICOMM_WIRE_HEADER_SIZE + sizeof(body));
    assert(zicomm_frame_validate(&header) == ZICOMM_OK);
    memset(encoded, 0xaa, sizeof(encoded));
    assert(zicomm_frame_encode(&header, body, sizeof(body), encoded, 4, &count) == ZICOMM_CAPACITY);
    assert(encoded[0] == 0xaa);
    assert(zicomm_frame_encode(&header, body, sizeof(body), encoded, sizeof(encoded), &count) == ZICOMM_OK);
    zicomm_frame decoded;
    assert(zicomm_frame_decode(encoded, count, &decoded) == ZICOMM_OK);
    assert(decoded.header.stream_id == 1 && decoded.payload.data == encoded + ZICOMM_WIRE_HEADER_SIZE);
    assert(memcmp(decoded.payload.data, body, sizeof(body)) == 0);
    assert(zicomm_frame_decode(encoded, count - 1, &decoded) == ZICOMM_FRAME);

    zicomm_requirements sr, ir, er;
    assert(zicomm_session_requirements(1, &sr) == ZICOMM_OK);
    assert(zicomm_ingress_requirements(&ir) == ZICOMM_OK);
    assert(zicomm_egress_requirements(&er) == ZICOMM_OK);
    uint8_t *rx_mem = allocate(sr), *tx_mem = allocate(sr);
    void *in_mem = allocate(ir), *out_mem = allocate(er);
    zicomm_session *rx = NULL, *tx = NULL;
    assert(zicomm_session_init(rx_mem, sr.size - 1, 1, 1, &rx) == ZICOMM_CAPACITY && rx == NULL);
    assert(zicomm_session_init(rx_mem + 1, sr.size, 1, 1, &rx) == ZICOMM_INVALID_ARGUMENT && rx == NULL);
    assert(zicomm_session_init(rx_mem, sr.size, 1, 1, &rx) == ZICOMM_OK);
    assert(zicomm_session_init(tx_mem, sr.size, 1, 1, &tx) == ZICOMM_OK);
    zicomm_stream recv_key, send_key, unused;
    zicomm_stream_info info;
    assert(zicomm_stream_open(rx, 1, &recv_key) == ZICOMM_OK);
    assert(zicomm_stream_open(tx, 1, &send_key) == ZICOMM_OK);
    assert(zicomm_stream_open(tx, 1, &unused) == ZICOMM_CONFLICT);
    assert(zicomm_stream_open(tx, 2, &unused) == ZICOMM_CAPACITY);
    assert(zicomm_stream_find(tx, 1, &unused) == ZICOMM_OK);
    assert(zicomm_stream_lookup(tx, &unused, &info) == ZICOMM_OK && info.state == ZICOMM_OPEN);
    assert(zicomm_stream_lookup(rx, &send_key, &info) == ZICOMM_FOREIGN_HANDLE);

    uint8_t in_buf[32], out_buf[64];
    zicomm_ingress *in = NULL;
    zicomm_egress *out = NULL;
    assert(zicomm_ingress_init(rx, in_mem, ir.size, rx_mem, sr.size, &in) == ZICOMM_INVALID_ARGUMENT);
    assert(zicomm_ingress_init(rx, in_mem, ir.size, in_buf, sizeof(in_buf), &in) == ZICOMM_OK);
    assert(zicomm_egress_init(tx, out_mem, er.size, out_buf, sizeof(out_buf), &out) == ZICOMM_OK);

    uint32_t event = 0;
    for (uint64_t i = 0; i < 2; ++i) {
        assert(zicomm_egress_prepare(out, &send_key, ZICOMM_KIND_DATA, 0, body, sizeof(body)) == ZICOMM_OK);
        zicomm_commit committed;
        assert(zicomm_egress_commit(out, &committed) == ZICOMM_OK);
        assert(committed.sequence == i && committed.bytes.data == out_buf);
        assert(zicomm_egress_cancel(out) == ZICOMM_INVALID_STATE);
        assert(zicomm_egress_release(out) == ZICOMM_INVALID_STATE);
        assert(zicomm_ingress_feed(in, committed.bytes.data, 11, &count, &event) == ZICOMM_OK);
        assert(count == 11 && event == ZICOMM_RECEIVING);
        assert(zicomm_ingress_feed(in, committed.bytes.data + count, committed.bytes.len - count,
            &count, &event) == ZICOMM_OK);
        assert(count == committed.bytes.len - 11 && event == ZICOMM_PENDING);
        zicomm_header pending;
        assert(zicomm_ingress_inspect(in, &pending) == ZICOMM_OK && pending.sequence == i);
        assert(zicomm_ingress_accept(in, &decoded) == ZICOMM_OK);
        assert(decoded.header.sequence == i && decoded.payload.data == in_buf);
        assert(decoded.payload.len == sizeof(body) && memcmp(decoded.payload.data, body, sizeof(body)) == 0);
        assert(zicomm_ingress_feed(in, NULL, 0, &count, &event) == ZICOMM_WOULD_BLOCK);
        assert(count == 0 && event == ZICOMM_ACCEPTED);
        assert(zicomm_ingress_finish(in) == ZICOMM_WOULD_BLOCK);
        assert(zicomm_ingress_release(in) == ZICOMM_INVALID_STATE);
        assert(zicomm_ingress_settle(in) == ZICOMM_OK);
        assert(zicomm_egress_settle(out) == ZICOMM_OK);
    }

    assert(zicomm_ingress_feed(in, encoded, ZICOMM_WIRE_HEADER_SIZE + sizeof(body), &count, &event) == ZICOMM_OK);
    assert(zicomm_ingress_accept(in, &decoded) == ZICOMM_SEQUENCE);
    zicomm_status failure;
    assert(zicomm_ingress_state(in, &event, &failure) == ZICOMM_OK);
    assert(event == ZICOMM_INGRESS_FAILED && failure == ZICOMM_SEQUENCE);
    assert(zicomm_ingress_release(in) == ZICOMM_OK);
    assert(zicomm_egress_release(out) == ZICOMM_OK);
    assert(zicomm_stream_retire(rx, &recv_key) == ZICOMM_OK);
    close_stream(tx, &send_key);
    assert(zicomm_stream_lookup(tx, &send_key, &info) == ZICOMM_STALE_HANDLE);
    assert(zicomm_stream_open(tx, 1, &unused) == ZICOMM_CONFLICT);
    assert(zicomm_stream_open(tx, 2, &unused) == ZICOMM_OK);
    assert(zicomm_stream_lookup(tx, &send_key, &info) == ZICOMM_STALE_HANDLE);
    close_stream(tx, &unused);
    finish_session(tx);
    finish_session(rx);
    assert(zicomm_session_init(tx_mem, sr.size, 1, 2, &tx) == ZICOMM_OK);
    assert(zicomm_stream_lookup(tx, &send_key, &info) == ZICOMM_FOREIGN_HANDLE);
    assert(zicomm_stream_open(tx, 1, &send_key) == ZICOMM_OK);
    assert(zicomm_egress_init(tx, out_mem, er.size, out_buf, sizeof(out_buf), &out) == ZICOMM_OK);
    assert(zicomm_egress_prepare(out, &send_key, ZICOMM_KIND_DATA, 0, NULL, 0) == ZICOMM_OK);
    zicomm_commit committed;
    assert(zicomm_egress_commit(out, &committed) == ZICOMM_OK && committed.sequence == 0);
    assert(zicomm_stream_fail(tx, &send_key) == ZICOMM_OK);
    assert(zicomm_stream_retire(tx, &send_key) == ZICOMM_INVALID_STATE);
    assert(zicomm_egress_fail(out) == ZICOMM_OK);
    assert(zicomm_egress_release(out) == ZICOMM_OK);
    assert(zicomm_stream_retire(tx, &send_key) == ZICOMM_OK);
    assert(zicomm_session_state(tx, &event) == ZICOMM_OK && event == ZICOMM_FAILED);
    assert(zicomm_session_release(tx) == ZICOMM_OK);
    free(rx_mem);
    free(tx_mem);
    free(in_mem);
    free(out_mem);
    return 0;
}
