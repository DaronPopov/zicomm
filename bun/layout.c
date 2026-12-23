#include <zicomm/zicomm.h>
#define CHECK(t, f, n) _Static_assert(offsetof(zicomm_##t, f) == n, #f)
_Static_assert(sizeof(void *) == 8 && sizeof(size_t) == 8 && __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__,
               "LP64 LE");
#define SIZE(t, n) _Static_assert(sizeof(zicomm_##t) == n && _Alignof(zicomm_##t) <= 8, #t)
SIZE(header, 24);
SIZE(frame, 40);
SIZE(commit, 24);
SIZE(stream, 32);
SIZE(requirements, 16);
SIZE(stream_info, 8);
CHECK(header, sequence, 0);
CHECK(header, stream_id, 8);
CHECK(header, payload_len, 12);
CHECK(header, version, 16);
CHECK(header, kind, 18);
CHECK(header, flags, 19);
CHECK(frame, header, 0);
CHECK(frame, payload, 24);
CHECK(commit, sequence, 0);
CHECK(commit, bytes, 8);
CHECK(bytes, data, 0);
CHECK(bytes, len, 8);
CHECK(requirements, size, 0);
CHECK(requirements, alignment, 8);
CHECK(stream_info, state, 4);
