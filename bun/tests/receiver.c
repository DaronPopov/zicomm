#define _POSIX_C_SOURCE 200809L
#include <zicomm/zicomm.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#define OK(x) assert((x) == ZICOMM_OK)
static unsigned char wire[65560], rx[65536];
static void receive_all(int fd, size_t n) {
    for (size_t i = 0; i < n;) {
        ssize_t got = read(fd, wire + i, n - i);
        assert(got > 0);
        i += got;
    }
}
int main(int argc, char **argv) {
    assert(argc == 3);
    int fd = atoi(argv[1]), N = atoi(argv[2]);
    assert(fd >= 0 && N > 0 && N <= 128);
    zicomm_requirements a, b;
    OK(zicomm_session_requirements(N, &a));
    OK(zicomm_ingress_requirements(&b));
    void *sa = malloc(a.size), *sb = malloc(b.size);
    zicomm_session *s;
    zicomm_ingress *i;
    OK(zicomm_session_init(sa, a.size, N, 1, &s));
    OK(zicomm_ingress_init(s, sb, b.size, rx, sizeof rx, &i));
    zicomm_stream k[128];
    for (int j = 0; j < N; j++)
        OK(zicomm_stream_open(s, j + 1, k + j));
    size_t used;
    uint32_t ev;
    zicomm_frame f;
    unsigned seed = 12345, sizes[] = {0, 1, 64, 256, 1024, 4096, 16384, 65536}, ids[128];
    for (unsigned r = 0; r < 8; r++) {
        for (int j = 0; j < N; j++)
            ids[j] = j + 1;
        for (int j = N - 1; j > 0; j--) {
            seed = 1664525 * seed + 1013904223;
            unsigned l = seed % (j + 1), v = ids[l];
            ids[l] = ids[j];
            ids[j] = v;
        }
        for (int j = 0; j < N; j++) {
            receive_all(fd, 24 + sizes[r]);
            OK(zicomm_ingress_feed(i, wire, 24 + sizes[r], &used, &ev));
            assert(used == 24 + sizes[r] && ev == ZICOMM_PENDING);
            OK(zicomm_ingress_accept(i, &f));
            assert(f.header.sequence == r && f.header.stream_id == ids[j] && f.payload.len == sizes[r] &&
                   f.header.kind == 2);
            for (unsigned l = 0; l < sizes[r]; l++)
                assert(f.payload.data[l] == (unsigned char)(ids[j] * 31 + r + l));
            OK(zicomm_ingress_settle(i));
        }
    }
    OK(zicomm_ingress_finish(i));
    OK(zicomm_ingress_release(i));
    for (int j = 0; j < N; j++) {
        OK(zicomm_stream_begin_close(s, k + j));
        OK(zicomm_stream_finish_close(s, k + j));
        OK(zicomm_stream_retire(s, k + j));
    }
    OK(zicomm_session_begin_close(s));
    OK(zicomm_session_finish_close(s));
    OK(zicomm_session_release(s));
    free(sa);
    free(sb);
}
