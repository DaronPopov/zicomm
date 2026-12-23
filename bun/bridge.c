#define _POSIX_C_SOURCE 200809L
#include <zicomm/zicomm.h>
#include <stdlib.h>
#include <string.h>
#define TRY(expr)                                                                                            \
    do {                                                                                                     \
        int status = (expr);                                                                                 \
        if (status)                                                                                          \
            return status;                                                                                   \
    } while (0)
#define CHECK(expr)                                                                                          \
    do {                                                                                                     \
        if (!(expr))                                                                                         \
            return ZICOMM_INVALID_ARGUMENT;                                                                  \
    } while (0)
typedef struct {
    zicomm_session *s;
    zicomm_ingress *i;
    zicomm_egress *o;
    void *mem[3];
    zicomm_stream keys[128];
    unsigned count, prepared, sending, accepted, failed, partial;
    zicomm_commit m;
    zicomm_frame f;
    unsigned char tx[65560], rx[65536];
} host;
static void destroy(host *h) {
    for (int j = 0; j < 3; j++)
        free(h->mem[j]);
    free(h);
}
host *create(unsigned n, uint64_t lifetime) {
    if (!n || n > 128)
        return NULL;
    host *h = calloc(1, sizeof *h);
    if (!h)
        return NULL;
    zicomm_requirements r[3];
    if (zicomm_session_requirements(n, r) || zicomm_ingress_requirements(r + 1) ||
        zicomm_egress_requirements(r + 2))
        goto bad;
    for (int j = 0; j < 3; j++) {
        size_t a = r[j].alignment;
        if (posix_memalign(h->mem + j, a < 8 ? 8 : a, r[j].size) || (uintptr_t)h->mem[j] % a)
            goto bad;
    }
    if (zicomm_session_init(h->mem[0], r[0].size, n, lifetime, &h->s) ||
        zicomm_ingress_init(h->s, h->mem[1], r[1].size, h->rx, sizeof h->rx, &h->i) ||
        zicomm_egress_init(h->s, h->mem[2], r[2].size, h->tx, sizeof h->tx, &h->o))
        goto bad;
    for (unsigned j = 0; j < n; j++)
        if (zicomm_stream_open(h->s, j + 1, h->keys + j))
            goto bad;
    h->count = n;
    return h;
bad:
    destroy(h);
    return NULL;
}
int cancel_tx(host *h) {
    CHECK(h->prepared);
    TRY(zicomm_egress_cancel(h->o));
    h->prepared = 0;
    return 0;
}
int release_host(host *h, unsigned failed) {
    if (h->prepared)
        TRY(cancel_tx(h));
    if (h->sending)
        TRY(zicomm_egress_fail(h->o));
    if (h->accepted)
        TRY(zicomm_ingress_settle(h->i));
    if (h->o)
        TRY(zicomm_egress_release(h->o));
    TRY(zicomm_ingress_release(h->i));
    for (unsigned j = 0; j < h->count; j++) {
        zicomm_stream *k = h->keys + j;
        zicomm_stream_info info;
        TRY(zicomm_stream_lookup(h->s, k, &info));
        if (info.state == 0)
            TRY(zicomm_stream_begin_close(h->s, k));
        if (info.state <= 1)
            TRY(zicomm_stream_finish_close(h->s, k));
        TRY(zicomm_stream_retire(h->s, k));
        CHECK(zicomm_stream_lookup(h->s, k, &info) == ZICOMM_STALE_HANDLE);
    }
    uint32_t state;
    TRY(zicomm_session_state(h->s, &state));
    if (!state) {
        if (failed || h->failed || h->sending || h->partial)
            TRY(zicomm_session_fail(h->s));
        else {
            TRY(zicomm_session_begin_close(h->s));
            TRY(zicomm_session_finish_close(h->s));
        }
    }
    TRY(zicomm_session_release(h->s));
    destroy(h);
    return 0;
}
int stage(host *h, unsigned id, const unsigned char *p, unsigned n) {
    CHECK(!h->failed && id && id <= h->count && n <= 65536);
    TRY(zicomm_egress_prepare(h->o, h->keys + id - 1, 2, 0, p, n));
    h->prepared = 1;
    return 0;
}
int commit_tx(host *h, uint64_t *seq) {
    CHECK(h->prepared);
    int r = zicomm_egress_commit(h->o, &h->m);
    if (r) {
        h->failed = 1;
        TRY(cancel_tx(h));
        return r;
    }
    h->sending = 1;
    h->prepared = 0;
    *seq = h->m.sequence;
    return 0;
}
int send_one(host *h, unsigned id, const unsigned char *p, unsigned n, uint64_t *seq) {
    TRY(stage(h, id, p, n));
    return commit_tx(h, seq);
}
int export_tx(host *h, unsigned char *dest, unsigned cap) {
    CHECK(h->sending && cap >= h->m.bytes.len);
    memcpy(dest, h->m.bytes.data, h->m.bytes.len);
    return 0;
}
int sent(host *h) {
    CHECK(h->sending);
    TRY(zicomm_egress_settle(h->o));
    h->sending = 0;
    return 0;
}
// Metadata words: consumed, event, id, sequence, payload length, kind.
int ingest(host *h, const unsigned char *p, unsigned n, uint64_t *meta) {
    CHECK(!h->failed && !h->accepted && n <= 65560);
    size_t used = 0;
    uint32_t event = 0;
    int r = zicomm_ingress_feed(h->i, p, n, &used, &event);
    meta[0] = used;
    meta[1] = event;
    if (r)
        h->failed = 1;
    if (used)
        h->partial = 1;
    return r;
}
int admit(host *h, uint64_t *meta) {
    CHECK(!h->accepted);
    int r = zicomm_ingress_accept(h->i, &h->f);
    if (r) {
        h->failed = 1;
        return r;
    }
    h->accepted = 1;
    h->partial = 0;
    meta[2] = h->f.header.stream_id;
    meta[3] = h->f.header.sequence;
    meta[4] = h->f.payload.len;
    meta[5] = h->f.header.kind;
    return 0;
}
int receive_one(host *h, const unsigned char *p, unsigned n, uint64_t *meta) {
    TRY(ingest(h, p, n, meta));
    return meta[1] == 1 ? admit(h, meta) : 0;
}
int forward_local(host *h, uint64_t *meta, unsigned fused) {
    CHECK(h->sending && !h->partial);
    if (fused)
        return receive_one(h, h->m.bytes.data, h->m.bytes.len, meta);
    return ingest(h, h->m.bytes.data, h->m.bytes.len, meta);
}
int read_rx(host *h, unsigned char *p, unsigned cap) {
    CHECK(h->accepted && cap >= h->f.payload.len);
    if (h->f.payload.len)
        memcpy(p, h->f.payload.data, h->f.payload.len);
    return 0;
}
int settled(host *h) {
    CHECK(h->accepted);
    TRY(zicomm_ingress_settle(h->i));
    h->accepted = 0;
    return 0;
}
int eof_rx(host *h) {
    CHECK(!h->accepted);
    int r = zicomm_ingress_finish(h->i);
    if (r)
        h->failed = 1;
    return r;
}

// Private trusted ABI. Each row has four u64 words (id, seq, length, kind).
// Progress: completed prefix, stage, committed count, admitted count.
int run_rows(host *h, unsigned op, unsigned count, unsigned n, const unsigned char *payload,
             unsigned payload_cap, unsigned char *wire, unsigned wire_cap, uint64_t *rows, unsigned words,
             uint32_t *progress) {
    memset(progress, 0, 4 * sizeof *progress);
    CHECK(count && count <= 128 && n <= 65536 && words >= count * 4 && op <= 3);
    unsigned stride = n + 24;
    CHECK((op == 1 || payload_cap >= n * count) && (op == 3 || wire_cap >= stride * count));
    if (op == 3)
        CHECK(h && !h->sending && !h->accepted && !h->prepared && !h->partial && !h->failed);
    for (unsigned j = 0; j < count; j++, rows += 4) {
        progress[1] = 1;
        if (op != 1)
            CHECK(rows[0] && rows[0] <= UINT32_MAX);
        if (op == 3) {
            uint64_t m[6];
            TRY(stage(h, rows[0], n ? payload + j * n : NULL, n));
            progress[1] = 2;
            TRY(commit_tx(h, rows + 1));
            progress[2]++;
            progress[1] = 3;
            TRY(forward_local(h, m, 0));
            CHECK(m[0] == stride && m[1] == 1);
            progress[1] = 4;
            TRY(sent(h));
            progress[1] = 5;
            TRY(admit(h, m));
            progress[3]++;
            // Local metadata consumer finishes before releasing the borrow.
            progress[1] = 6;
            CHECK(m[2] == rows[0] && m[3] == rows[1] && m[4] == n && m[5] == 2);
            rows[2] = m[4];
            rows[3] = m[5];
            TRY(settled(h));
        } else {
            unsigned char *w = wire + j * stride;
            if (op != 1) {
                zicomm_header hd = {
                    .stream_id = rows[0], .sequence = rows[1], .payload_len = n, .version = 1, .kind = 2};
                size_t written;
                TRY(zicomm_frame_encode(&hd, n ? payload + j * n : NULL, n, w, stride, &written));
                CHECK(written == stride);
            }
            if (op != 0) {
                progress[1] = 7;
                zicomm_frame f;
                TRY(zicomm_frame_decode(w, stride, &f));
                rows[0] = f.header.stream_id;
                rows[1] = f.header.sequence;
                rows[2] = f.payload.len;
                rows[3] = f.header.kind;
            }
        }
        progress[0]++;
    }
    progress[1] = 0;
    return 0;
}

// Each row describes a slice of a caller payload arena: id, offset, length.
// The reserved JS transport slab owns each complete frame before egress settles.
// No JS address remains bound when this call returns.
int pack_frames(host *h, const unsigned char *data, unsigned size, const uint32_t *plan, unsigned count,
                unsigned char *slab, unsigned capacity, uint32_t *result) {
    result[0] = result[1] = 0;
    CHECK(!h->prepared && !h->sending && !h->failed && count && count <= 128 && capacity <= 1048576);
    unsigned total = 0;
    for (unsigned i = 0; i < count; i++) {
        unsigned id = plan[3 * i], offset = plan[3 * i + 1], len = plan[3 * i + 2];
        CHECK(id && id <= h->count && offset <= size && len <= size - offset && len <= 65536);
        CHECK(len + 24 <= capacity - total);
        total += len + 24;
    }
    zicomm_requirements r;
    TRY(zicomm_egress_requirements(&r));
    TRY(zicomm_egress_release(h->o));
    h->o = NULL;
    int rc = 0;
    for (unsigned i = 0; i < count; i++) {
        unsigned id = plan[3 * i], offset = plan[3 * i + 1], len = plan[3 * i + 2];
        rc = zicomm_egress_init(h->s, h->mem[2], r.size, slab + result[0], len + 24, &h->o);
        if (rc)
            break;
        uint64_t seq;
        rc = send_one(h, id, len ? data + offset : NULL, len, &seq);
        if (!rc) {
            result[2 + 2 * i] = (uint32_t)seq;
            result[3 + 2 * i] = (uint32_t)(seq >> 32);
            result[0] += len + 24;
            result[1]++;
            rc = sent(h);
            h->m = (zicomm_commit){0};
        }
        // On a teardown error forbid further work. The host still owns
        // the coordinator and the caller keeps its private slab until close.
        int release = zicomm_egress_release(h->o);
        if (release) {
            h->failed = 1;
            return release;
        }
        h->o = NULL;
        if (rc)
            break;
    }
    int restore = zicomm_egress_init(h->s, h->mem[2], r.size, h->tx, sizeof h->tx, &h->o);
    if (rc || restore)
        h->failed = 1;
    return rc ? rc : restore;
}

// A synchronous metadata consumer. Only copied scalar rows escape settlement.
int consume_frames(host *h, const unsigned char *data, unsigned size, unsigned limit, uint32_t *result) {
    result[0] = result[1] = 0;
    CHECK(!h->accepted && !h->failed && limit && limit <= 128 && size <= 1048576);
    while (result[0] < size && result[1] < limit) {
        unsigned n = size - result[0];
        uint64_t meta[6] = {0};
        int rc = receive_one(h, data + result[0], n > 65560 ? 65560 : n, meta);
        result[0] += meta[0];
        if (rc)
            return rc;
        CHECK(meta[0]);
        if (meta[1] != 1)
            continue;
        uint32_t *row = result + 2 + result[1] * 5;
        row[0] = meta[2];
        row[1] = (uint32_t)meta[3];
        row[2] = (uint32_t)(meta[3] >> 32);
        row[3] = meta[4];
        row[4] = meta[5];
        TRY(settled(h));
        result[1]++;
    }
    return 0;
}
