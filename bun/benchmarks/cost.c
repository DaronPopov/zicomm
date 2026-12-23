#define _POSIX_C_SOURCE 200809L
#include <zicomm/zicomm.h>
#include <stdlib.h>
#include <string.h>
void noop(void) {}
unsigned scalar(unsigned i) { return i; }
unsigned byte(const unsigned char *p) { return *p; }
unsigned pair(const unsigned char *p, unsigned n) { return n ? p[n - 1] : 0; }
unsigned inspect(const zicomm_header *h) { return h->stream_id; }
void *allocate(unsigned n) { return malloc(n); }
void discard(void *p) { free(p); }
