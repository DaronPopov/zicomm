/* Developer-only qualification of the ABI ownership boundaries. */
#include <Python.h>
#include <zicomm/zicomm.h>
#include <stdlib.h>
#include <string.h>

static void *storage(zicomm_requirements req) {
    void *p = NULL;
    if (posix_memalign(&p, req.alignment < sizeof(void *) ? sizeof(void *) : req.alignment, req.size))
        return NULL;
    return p;
}

static int release_session(zicomm_session *session, const zicomm_stream *key) {
    uint32_t state;
    if (key && (zicomm_stream_begin_close(session, key) != ZICOMM_OK ||
                zicomm_stream_finish_close(session, key) != ZICOMM_OK ||
                zicomm_stream_retire(session, key) != ZICOMM_OK)) return 0;
    if (zicomm_session_state(session, &state) != ZICOMM_OK) return 0;
    if (state == ZICOMM_OPEN && (zicomm_session_begin_close(session) != ZICOMM_OK ||
                                 zicomm_session_finish_close(session) != ZICOMM_OK)) return 0;
    return zicomm_session_release(session) == ZICOMM_OK;
}

#define CHECK(expr) do { if (!(expr)) { problem = #expr; goto cleanup; } } while (0)

PyObject *zicomm_lifecycle_probe(PyObject *module, PyObject *args) {
    (void)module;
    PyObject *body;
    int fail_delivery;
    if (!PyArg_ParseTuple(args, "Op:_lifecycle_probe", &body, &fail_delivery)) return NULL;
    char *payload;
    Py_ssize_t length;
    if (PyBytes_AsStringAndSize(body, &payload, &length) < 0) return NULL;
    if (length > ZICOMM_MAX_PAYLOAD) {
        PyErr_SetString(PyExc_ValueError, "payload exceeds maximum frame size");
        return NULL;
    }

    const char *problem = NULL;
    zicomm_requirements sr, ir, er;
    void *tx_mem = NULL, *rx_mem = NULL, *in_mem = NULL, *out_mem = NULL;
    uint8_t *frame_storage = NULL, *payload_storage = NULL;
    char *encoded_data, *received_data;
    zicomm_session *tx = NULL, *rx = NULL;
    zicomm_ingress *in = NULL;
    zicomm_egress *out = NULL;
    zicomm_stream send_key, recv_key;
    const zicomm_stream *send_live = NULL, *recv_live = NULL;
    int committed = 0, accepted = 0;
    size_t frame_size, used;
    uint32_t event;
    zicomm_commit sent;
    zicomm_frame frame;
    zicomm_header pending;
    PyObject *encoded = NULL, *received = NULL;
    CHECK(zicomm_frame_size((uint32_t)length, &frame_size) == ZICOMM_OK);
    CHECK(zicomm_session_requirements(1, &sr) == ZICOMM_OK);
    CHECK(zicomm_ingress_requirements(&ir) == ZICOMM_OK);
    CHECK(zicomm_egress_requirements(&er) == ZICOMM_OK);

    tx_mem = storage(sr);
    rx_mem = storage(sr);
    in_mem = storage(ir);
    out_mem = storage(er);
    frame_storage = malloc(frame_size);
    payload_storage = malloc(length == 0 ? 1 : (size_t)length);
    if (!tx_mem || !rx_mem || !in_mem || !out_mem || !frame_storage || !payload_storage) {
        PyErr_NoMemory();
        goto cleanup;
    }
    /* Reserve Python copies before sequence commitment. */
    encoded = PyBytes_FromStringAndSize(NULL, (Py_ssize_t)frame_size);
    if (!encoded) goto cleanup;
    received = PyBytes_FromStringAndSize(NULL, length);
    if (!received) goto cleanup;
    encoded_data = PyBytes_AsString(encoded);
    received_data = PyBytes_AsString(received);
    if (!encoded_data || !received_data) goto cleanup;

    CHECK(zicomm_session_init(tx_mem, sr.size, 1, 1, &tx) == ZICOMM_OK);
    CHECK(zicomm_session_init(rx_mem, sr.size, 1, 1, &rx) == ZICOMM_OK);
    CHECK(zicomm_stream_open(tx, 1, &send_key) == ZICOMM_OK);
    send_live = &send_key;
    CHECK(zicomm_stream_open(rx, 1, &recv_key) == ZICOMM_OK);
    recv_live = &recv_key;
    CHECK(zicomm_ingress_init(rx, in_mem, ir.size, payload_storage, (size_t)length, &in) == ZICOMM_OK);
    CHECK(zicomm_egress_init(tx, out_mem, er.size, frame_storage, frame_size, &out) == ZICOMM_OK);

    CHECK(zicomm_egress_prepare(out, &send_key, ZICOMM_KIND_DATA, 0, (uint8_t *)payload, (size_t)length) == ZICOMM_OK);
    CHECK(zicomm_egress_cancel(out) == ZICOMM_OK);
    CHECK(zicomm_egress_prepare(out, &send_key, ZICOMM_KIND_DATA, 0, (uint8_t *)payload, (size_t)length) == ZICOMM_OK);
    CHECK(zicomm_egress_commit(out, &sent) == ZICOMM_OK);
    committed = 1;
    CHECK(sent.sequence == 0 && sent.bytes.data == frame_storage && sent.bytes.len == frame_size);
    memcpy(encoded_data, sent.bytes.data, frame_size);
    CHECK(zicomm_egress_cancel(out) == ZICOMM_INVALID_STATE);
    CHECK(zicomm_egress_release(out) == ZICOMM_INVALID_STATE);
    CHECK(memcmp(encoded_data, sent.bytes.data, frame_size) == 0);
    if (fail_delivery) {
        CHECK(zicomm_egress_fail(out) == ZICOMM_OK);
        committed = 0;
        CHECK(zicomm_session_state(tx, &event) == ZICOMM_OK && event == ZICOMM_FAILED);
        CHECK(zicomm_egress_prepare(out, &send_key, ZICOMM_KIND_DATA, 0, NULL, 0) == ZICOMM_INVALID_STATE);
        Py_CLEAR(received);
    } else {
        CHECK(zicomm_ingress_feed(in, sent.bytes.data, 11, &used, &event) == ZICOMM_OK);
        CHECK(used == 11 && event == ZICOMM_RECEIVING);
        CHECK(zicomm_ingress_feed(in, sent.bytes.data + 11, frame_size - 11, &used, &event) == ZICOMM_OK);
        CHECK(used == frame_size - 11 && event == ZICOMM_PENDING);
        CHECK(zicomm_ingress_inspect(in, &pending) == ZICOMM_OK && pending.sequence == 0);
        CHECK(zicomm_ingress_accept(in, &frame) == ZICOMM_OK);
        accepted = 1;
        CHECK(frame.header.sequence == 0 && frame.payload.len == (size_t)length);
        if (length) {
            CHECK(frame.payload.data == payload_storage);
            memcpy(received_data, frame.payload.data, (size_t)length);
        }
        CHECK(zicomm_ingress_feed(in, NULL, 0, &used, &event) == ZICOMM_WOULD_BLOCK);
        CHECK(used == 0 && event == ZICOMM_ACCEPTED);
        CHECK(zicomm_ingress_release(in) == ZICOMM_INVALID_STATE);
        CHECK(zicomm_ingress_settle(in) == ZICOMM_OK);
        accepted = 0;
        CHECK(zicomm_egress_settle(out) == ZICOMM_OK);
        committed = 0;
        CHECK(zicomm_ingress_finish(in) == ZICOMM_OK);
        CHECK(zicomm_ingress_feed(in, NULL, 0, &used, &event) == ZICOMM_EOF);
    }

cleanup:
    /* A diagnostic assertion failure aborts this isolated exchange explicitly. */
    if (accepted && zicomm_ingress_settle(in) != ZICOMM_OK) problem = "ingress settlement";
    if (committed && zicomm_egress_fail(out) != ZICOMM_OK) problem = "committed frame failure";
    if (in && zicomm_ingress_release(in) != ZICOMM_OK) problem = "ingress release";
    if (out && zicomm_egress_release(out) != ZICOMM_OK) {
        if (zicomm_egress_cancel(out) != ZICOMM_OK ||
            zicomm_egress_release(out) != ZICOMM_OK) problem = "egress release";
    }
    if (tx && !release_session(tx, send_live)) problem = "sender release";
    if (rx && !release_session(rx, recv_live)) problem = "receiver release";
    free(tx_mem);
    free(rx_mem);
    free(in_mem);
    free(out_mem);
    free(frame_storage);
    free(payload_storage);
    if (problem || PyErr_Occurred()) {
        Py_XDECREF(encoded);
        Py_XDECREF(received);
        if (problem) PyErr_Format(PyExc_AssertionError, "ABI lifecycle probe failed: %s", problem);
        return NULL;
    }
    PyObject *result = PyTuple_Pack(2, encoded, received ? received : Py_None);
    Py_DECREF(encoded);
    Py_XDECREF(received);
    return result;
}
