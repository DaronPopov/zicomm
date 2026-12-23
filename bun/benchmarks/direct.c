#include "../bridge.c"
#include <assert.h>
#include <stdio.h>
#include <time.h>
#include <sys/resource.h>
#define OK(x) assert((x) == 0)
static long ns(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000000000L + t.tv_nsec;
}
static int cmp(const void *a, const void *b) {
    long x = *(const long *)a, y = *(const long *)b;
    return (x > y) - (x < y);
}
static unsigned char data[65536], wire[65560];
static long times[10000];
static void measure(unsigned n, unsigned m, unsigned mode, uint64_t lifetime) {
    host *h = create(m, lifetime);
    assert(h);
    unsigned count = n > 4096 ? 1000 : 10000;
    for (int r = -1; r < 5; r++) {
        long cpu = clock(), start = ns();
        for (unsigned j = 0; j < count; j++) {
            long t = ns();
            unsigned id = j % m + 1;
            size_t used;
            zicomm_frame f;
            if (mode) {
                zicomm_commit c;
                uint32_t event;
                OK(zicomm_egress_prepare(h->o, h->keys + id - 1, 2, 0, data, n));
                OK(zicomm_egress_commit(h->o, &c));
                OK(zicomm_ingress_feed(h->i, c.bytes.data, c.bytes.len, &used, &event));
                OK(zicomm_egress_settle(h->o));
                OK(zicomm_ingress_accept(h->i, &f));
                assert(f.header.sequence == c.sequence && f.header.stream_id == id);
                OK(zicomm_ingress_settle(h->i));
            } else {
                zicomm_header hd = {
                    .sequence = j / m, .stream_id = id, .version = 1, .kind = 2, .payload_len = n};
                OK(zicomm_frame_encode(&hd, data, n, wire, sizeof wire, &used));
                OK(zicomm_frame_decode(wire, used, &f));
                assert(f.header.sequence == j / m);
            }
            times[j] = ns() - t;
        }
        long dt = ns() - start;
        double pct = (clock() - cpu) * 1e11 / CLOCKS_PER_SEC / dt;
        qsort(times, count, sizeof(long), cmp);
        struct rusage u;
        getrusage(RUSAGE_SELF, &u);
        if (r >= 0)
            printf("c-%s,%u,%u,1,%d,%u,%ld,%ld,%ld,%ld,%.3f,%ld,,0\n", mode ? "session" : "codec", n, m, r,
                   count, dt, times[count / 2], times[count * 95 / 100], times[count * 99 / 100], pct,
                   u.ru_maxrss);
    }
    OK(release_host(h, 0));
}
int main(int argc, char **argv) {
    (void)argv;
    uint64_t life = 0;
    if (argc == 1) {
        puts("mode,bytes,streams,batch,trial,N,elapsed_ns,p50_ns,p95_ns,p99_ns,cpu_pct,rss_KiB,lag_ns,form_"
             "ns");
        unsigned sizes[] = {0, 1, 64, 256, 1024, 4096, 16384, 65536}, streams[] = {1, 8, 32, 128};
        for (int i = 0; i < 8; i++)
            for (int j = 0; j < 4; j++)
                for (int k = 0; k < 2; k++)
                    measure(sizes[i], streams[j], k, ++life);
    } else {
        uint64_t rows[512] = {0}, meta[6];
        uint32_t status[4];
        for (int j = 0; j < 128; j++)
            rows[4 * j] = j + 1;
        for (int i = 0; i < 1000; i++) {
            host *h = create(128, ++life);
            assert(h);
            OK(run_rows(h, 3, 128, 512, data, sizeof data, NULL, 0, rows, 512, status));
            assert(status[0] == 128);
            uint32_t plan[] = {1, 0, 3, 2, 3, 3}, progress[12];
            OK(pack_frames(h, data, 6, plan, 2, wire, 54, progress));
            assert(progress[0] == 54 && progress[1] == 2);
            OK(consume_frames(h, wire, 54, 2, progress));
            assert(progress[0] == 54 && progress[1] == 2);
            OK(send_one(h, 1, data, 65536, meta));
            OK(export_tx(h, wire, sizeof wire));
            OK(receive_one(h, wire, 65560, meta));
            OK(read_rx(h, data, sizeof data));
            OK(release_host(h, 1));
        }
        puts("1000 native cycles passed");
    }
}
