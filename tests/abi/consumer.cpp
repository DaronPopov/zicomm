#include <zicomm/zicomm.h>
#include <cassert>
#include <type_traits>

static_assert(std::is_same<decltype(zicomm_session_release), zicomm_status(zicomm_session *)>::value,
              "session release signature");
static_assert(std::is_standard_layout<zicomm_header>::value, "standard layout");

int main() {
    assert(zicomm_abi_version() == ZICOMM_ABI_VERSION);
    zicomm_identity identity{};
    const zicomm_evidence evidence{ZICOMM_UNVERIFIED, ZICOMM_EVIDENCE_UNAVAILABLE, {nullptr, 0}};
    assert(zicomm_identity_evaluate(&evidence, &identity) == ZICOMM_TRANSPORT_NOT_AUTHENTICATED);
    zicomm_session *empty = nullptr;
    uint32_t state = 42;
    assert(zicomm_session_state(empty, &state) == ZICOMM_INVALID_ARGUMENT && state == 42);
    zicomm_requirements requirements{};
    assert(zicomm_session_requirements(2, &requirements) == ZICOMM_OK);
    alignas(64) unsigned char storage[4096];
    assert(requirements.alignment <= 64 && requirements.size <= sizeof(storage));
    assert(zicomm_session_init(storage, sizeof(storage), 2, 1, &empty) == ZICOMM_OK);
    zicomm_stream key{};
    assert(zicomm_stream_open(empty, 1, &key) == ZICOMM_OK);
    assert(zicomm_stream_fail(empty, &key) == ZICOMM_OK);
    assert(zicomm_stream_retire(empty, &key) == ZICOMM_OK);
    assert(zicomm_session_fail(empty) == ZICOMM_OK);
    assert(zicomm_session_release(empty) == ZICOMM_OK);
}
