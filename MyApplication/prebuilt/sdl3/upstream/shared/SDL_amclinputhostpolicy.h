/* 只核严格ABI/PID/session文本，供线程安全查询与dynapi内部选取使用。
 * Init/Pump的线程资格由实际SDK单独核验，不能因库查询线程不同回落到外部SDK。 */
#ifndef SDL_amclinputhostpolicy_h_
#define SDL_amclinputhostpolicy_h_
#include "SDL_amclhostruntime.h"
#ifdef _WIN32
#include <windows.h>
#include <process.h>
#else
#include <unistd.h>
#include <sys/syscall.h>
#include <stdlib.h>
#endif
static inline int AMCL_SdlInputHostIdentityV1(void)
{
    AMCL_SdlHostDescriptor parsed = { 0 };
#ifdef _WIN32
    char descriptor[128];
    const DWORD length=GetEnvironmentVariableA("AMCL_SDL_HOST_RUNTIME",descriptor,sizeof(descriptor));
    if (!length) return AMCL_SDL_HOST_STANDALONE;
    if (length>=sizeof(descriptor)) return AMCL_SDL_HOST_MALFORMED;
    return AMCL_SdlHostReadDescriptor(descriptor,(uint64_t)_getpid(),&parsed);
#else
    return AMCL_SdlHostReadDescriptor(getenv("AMCL_SDL_HOST_RUNTIME"),(uint64_t)getpid(),&parsed);
#endif
}
#endif
