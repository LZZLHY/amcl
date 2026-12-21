#ifndef AMCL_ENV_SLOT_WIRE_H
#define AMCL_ENV_SLOT_WIRE_H
#include <stdint.h>
#include <stdlib.h>

// 进程内只有 AMCL 的登记表可写环境槽；C 和 C++ 消费者在解引用前核对同一份布局。
#define AMCL_ENV_REGISTRY_NAME "AMCL_ENV_SLOT_REGISTRY_V1"
#define AMCL_RENDERER_RESTART_NAME "AMCL_RENDERER_REQUIRES_PROCESS_RESTART"
#define AMCL_ENV_WIRE_MAGIC UINT64_C(0x31564E454C434D41)
#define AMCL_ENV_WIRE_ABI 1u
enum { AMCL_ENV_CONFLICT = -4, AMCL_ENV_UNAVAILABLE = -5, AMCL_ENV_WRONG_PROCESS = -7 };

typedef struct AmclEnvWireV1 {
    uint64_t magic;
    uint32_t abi;
    uint32_t structSize;
    uint64_t pid;
    const struct AmclEnvWireV1* self;
    int (*store)(const char* name, const char* value);
} AmclEnvWireV1;

static inline const AmclEnvWireV1* AmclParseEnvWire(const char* text, uint64_t currentPid, int* status) {
    if (status) *status = AMCL_ENV_UNAVAILABLE;
    if (!text || !*text) return NULL;
    char* end = NULL;
    const unsigned long long pid = strtoull(text, &end, 10);
    if (end == text || !end || *end != ':') { if (status) *status = AMCL_ENV_CONFLICT; return NULL; }
    const char* addressText = end + 1;
    char* addressEnd = NULL;
    const unsigned long long address = strtoull(addressText, &addressEnd, 16);
    if (addressEnd == addressText || !addressEnd || *addressEnd || address == 0ULL) {
        if (status) *status = AMCL_ENV_CONFLICT;
        return NULL;
    }
    if (pid != currentPid) { if (status) *status = AMCL_ENV_WRONG_PROCESS; return NULL; }
    const AmclEnvWireV1 *wire = (const AmclEnvWireV1 *)(uintptr_t)address;
    if (wire->magic != AMCL_ENV_WIRE_MAGIC || wire->abi != AMCL_ENV_WIRE_ABI || wire->structSize < sizeof(AmclEnvWireV1) ||
        wire->pid != currentPid || wire->self != wire || !wire->store) {
        if (status) *status = AMCL_ENV_CONFLICT;
        return NULL;
    }
    if (status) *status = 0;
    return wire;
}
#endif
