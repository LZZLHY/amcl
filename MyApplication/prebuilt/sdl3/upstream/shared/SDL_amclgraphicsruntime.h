/* AMCL冻结图形运行时的纯C消费者，按SDL zlib许可分发。不管理context或窗口资源。 */
#ifndef SDL_amclgraphicsruntime_h_
#define SDL_amclgraphicsruntime_h_
#include "graphics_runtime_abi.h"
#include <unistd.h>
#include <stddef.h>
/* 宿主存在但表损坏必须拒绝；只有独立SDL程序可沿用上游库发现流程。 */
static bool AMCL_GraphicsRuntimeRequired(void) {
    return SDL_getenv_unsafe(AMCL_GRAPHICS_RUNTIME_ENV) || SDL_getenv_unsafe("AMCL_GRAPHICS_PROFILE");
}
static const AmclGraphicsRuntimeV1 *AMCL_GraphicsRuntime(void) {
    static void *cached;
    const AmclGraphicsRuntimeV1 *value = (const AmclGraphicsRuntimeV1 *)SDL_GetAtomicPointer(&cached);
    const uint64_t pid = (uint64_t)getpid();
    if (value && value->processId == pid) return value;
    const char *encoded = SDL_getenv_unsafe(AMCL_GRAPHICS_RUNTIME_ENV);
    unsigned long long owner = 0; void *address = NULL; int consumed = 0;
    if (!encoded || SDL_sscanf(encoded, "1:%llu:%p%n", &owner, &address, &consumed) != 2 ||
        encoded[consumed] || owner != pid || !address) return NULL;
    value = (const AmclGraphicsRuntimeV1 *)address;
    if (value->structSize < offsetof(AmclGraphicsRuntimeV1, inspectContext) || value->abiVersion != 1 || value->processId != pid ||
        !value->profile || !value->api || !value->contextApi || !value->glProc || !value->eglProc) return NULL;
    SDL_SetAtomicPointer(&cached, address); return value;
}
#endif
