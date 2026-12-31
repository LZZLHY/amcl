#include "SDL_amcldesktop.h"
/*
  Simple DirectMedia Layer
  Copyright (C) 1997-2026 Sam Lantinga <slouken@libsdl.org>

  This software is provided 'as-is', without any express or implied
  warranty.  In no event will the authors be held liable for any damages
  arising from the use of this software.

  Permission is granted to anyone to use this software for any purpose,
  including commercial applications, and to alter it and redistribute it
  freely, subject to the following restrictions:

  1. The origin of this software must not be misrepresented; you must not
     claim that you wrote the original software. If you use this software
     in a product, an acknowledgment in the product documentation would be
     appreciated but is not required.
  2. Altered source versions must be plainly marked as such, and must not be
     misrepresented as being the original software.
  3. This notice may not be removed or altered from any source distribution.
*/
#include "SDL_internal.h"

#ifdef SDL_VIDEO_DRIVER_OPENHARMONY

// ===========================================================================
// Host-driven input path for embedded use.
// ===========================================================================
//
// Why this file exists
// --------------------
// The OpenHarmony backend normally receives input through the XComponent
// callbacks that SDL_openharmony.c registers, which then call
// SDL_OpenHarmonyDispatchTouchEvent() / DispatchMouseEvent().
//
// That registration happens in SDL_Init_Native_Interfaces(), which is the
// napi module's nm_register_func (SDL_openharmony.c:523/568) -- it only runs
// when ArkTS imports the SDL module. A host application that dlopen()s
// libSDL3.so from native code never triggers it, so those Dispatch entry
// points are unreachable and SDL sees no input at all.
//
// This is the same ownership inversion that the host-provided native window
// change addresses on the video side: the host owns the surface *and* the
// input pipeline, and SDL has to adopt both rather than create them.
//
/* AMCL 宿主在唯一 neutral runtime 发布原始事件与私有版本表。此 SDK 的实际
 * Init/pump 校验本映像协议和唯一 Core/control/look owner，消费者仍沿原 ring/typed
 * 交互序号有界领取；“符号可见”不等于窗口、线程或资源已经取得交付资格。
 * 领取和 SDK mouse/keyboard 写点运行在实际 SDL 消费线程，任何同步 hook 重入后
 * 都复核原 target/ticket。普通 standalone SDL 的平台回调和标准 API 保持原合同。 */

/* 坐标与可见顺序：菜单继续使用绝对快照/有序位置记录；grabbed 虚拟视角通过
 * 原序号的不可变 prefix 更新 SDK，相对实体记录保留自己的 device MouseID。
 * SDL 不再从最新全局累计差分 world look，来源加工与 token 数据只由 neutral 保存。 */

#include "SDL_openharmonyamcl.h"
#include "env_slot_wire.h"
#include "SDL_openharmonywindow.h"
#include "SDL_openharmonyvideo.h"
#include "SDL_openharmonyopengl.h"
#include "../SDL_sysvideo.h"
#include "../../events/SDL_events_c.h"
#include "../../events/SDL_keyboard_c.h"
#include "../../events/SDL_mouse_c.h"
#include "control_delivery_client.h"
#include "input/delivery/look_execution_client.h"
#include "input/input_latency_client.h"
#include "../../SDL_amclinputcontrol_c.h"
#include "../../events/SDL_windowevents_c.h"

#include <dlfcn.h>
#include <math.h>
#include <string.h>
#include <unistd.h>

// ---------------------------------------------------------------------------
// Host event ring protocol
// ---------------------------------------------------------------------------
// Event types and payload layout mirror the GLFW callback signatures the host
// was originally built around, so i1..i4 line up with GLFW's callback
// arguments. Verified against the host's own GLFW3 dispatch:
//   KEY          -> (key, scancode, action, mods)
//   CHAR         -> (codepoint, -, -, -)
//   MOUSE_BUTTON -> (button, action, mods, -)
//   SCROLL       -> (xoffset, yoffset, -, -)
//   MENU_POINTER -> (phase, absolute x, absolute y, transaction token)
//   INPUT_RESET  -> ring overflowed or the window was recreated; drop held state
//
// Which read cursor we borrow, and why that is a deliberate compromise
// --------------------------------------------------------------------
// The host's ring supports several independent consumers, each with its own
// read cursor, and currently has two: one for callback-style dispatch and one
// for poll-style dispatch. We attach to the poll-style cursor rather than
// adding a third.
//
// AMCLSDLV:3 gives SDL a dedicated read cursor and keeps menu-pointer transactions
// intact until the SDL-specific host adapter has applied its present barrier. In
// v1 the host folded DOWN into PRESS immediately; because this backend had already
// sampled the cursor, Minecraft received PRESS(oldX, oldY) and MOTION(newX, newY)
// one pump later -- the exact reason a menu button required two physical taps.
//
// The tradeoff, stated plainly: if a build ever ran the poll-style consumer
// *and* SDL against the same ring, the two would steal events from each other.
// That cannot happen today (the poll consumer belongs to a legacy path that is
// mutually exclusive with the SDL path), but it is a real constraint rather
// than a theoretical one. If those paths ever need to coexist, the fix is to
// add a dedicated read cursor on the host side and switch the symbol looked up
// below; nothing else here changes.
#define AMCL_EVENT_CHAR         1000
#define AMCL_EVENT_CHAR_MODS    1001
#define AMCL_EVENT_KEY          1005
#define AMCL_EVENT_MOUSE_BUTTON 1006
#define AMCL_EVENT_SCROLL       1007
#define AMCL_EVENT_MENU_POINTER 1008
#define AMCL_EVENT_INPUT_RESET  1009
#define AMCL_EVENT_CURSOR_POSITION 1010
#define AMCL_EVENT_CARRIED_WARP 1018
#define AMCL_EVENT_CARRIED_MOTION 1019
#define AMCL_MENU_POINTER_MOVE   0
#define AMCL_MENU_POINTER_DOWN   1
#define AMCL_MENU_POINTER_UP     2
#define AMCL_MENU_POINTER_CANCEL 3

// GLFW action / button values (stable ABI constants, safe to hardcode).
#define AMCL_GLFW_RELEASE 0
#define AMCL_GLFW_PRESS   1

// Upper bound on events drained per pump. The ring is bounded, but a runaway
// producer should degrade frame pacing rather than wedge the main loop.
#define AMCL_PUMP_BUDGET 4096

// ---------------------------------------------------------------------------
// Preferred channel: host events that are already SDL-encoded
// ---------------------------------------------------------------------------
// The legacy channel below hands us GLFW-encoded events, which forces a second
// translation here (OPENHARMONY_ScancodeFromGlfwKey). That is lossy in a way
// that is easy to miss: the five-int payload has no room for a device id, a
// timestamp, a sequence, a repeat flag or the platform lock-latch snapshot --
// and SDL_GetModState needs the last of those. The host therefore grew a second
// channel that delivers SDL_Scancode / SDL_BUTTON_* directly, with those fields
// present. Both channels stay wired: the legacy one is the fallback for hosts
// that predate this.
//
// ⚠️ This struct mirrors the host's AmclBackendInputEvent byte for byte. The
// host asserts sizeof == 64 on its side; the SDL_COMPILE_TIME_ASSERT below is
// the matching half. A silent layout drift here would read a neighbouring field
// as a key code, so it must fail to compile rather than misbehave at runtime.
#define AMCL_BACKEND_EVENT_KEY 1u
#define AMCL_BACKEND_EVENT_BUTTON 2u
#define AMCL_BACKEND_EVENT_WHEEL 3u
#define AMCL_BACKEND_EVENT_RESET 4u
#define AMCL_BACKEND_EVENT_FOCUS 5u
#define AMCL_BACKEND_EVENT_CAPTURE 6u
#define AMCL_BACKEND_EVENT_RELATIVE 7u
#define AMCL_BACKEND_EVENT_DEVICE 8u
#define AMCL_BACKEND_EVENT_SURFACE_CONTEXT 9u
#define AMCL_BACKEND_EVENT_TEXT_SESSION 10u
#define AMCL_BACKEND_EVENT_TEXT_COMMIT 11u
#define AMCL_BACKEND_EVENT_TEXT_EDITING 12u
#define AMCL_BACKEND_EVENT_TEXT_CANDIDATES 13u
#define AMCL_BACKEND_EVENT_TEXT_SELECTION 14u
#define AMCL_BACKEND_ID_SDL3 3u
/* The AMCL_BackendInputEvent envelope remains fixed at 64 bytes; text payload
 * bytes live in the independent owned-packet descriptor below. */
#define AMCL_BACKEND_EVENT_ABI_VERSION 1u
#define AMCL_BACKEND_RELATIVE_FLAG_HARDWARE_RAW (1u << 0)
#define AMCL_BACKEND_RELATIVE_FLAG_MASK AMCL_BACKEND_RELATIVE_FLAG_HARDWARE_RAW
#define AMCL_CAPTURE_REASON_NONE 0u
#define AMCL_CAPTURE_REASON_GRANTED 1u
#define AMCL_CAPTURE_REASON_MAX 8u
#define AMCL_DEVICE_ADDED 1
#define AMCL_DEVICE_REMOVED 2
#define AMCL_DEVICE_CLASS_UNKNOWN 0u
#define AMCL_DEVICE_CLASS_MOUSE 1u
#define AMCL_DEVICE_CLASS_TOUCHPAD 2u
#define AMCL_DEVICE_CAP_MASK 0xffu
#define AMCL_SURFACE_CONTEXT_FIELD_WINDOW (1u << 0)
#define AMCL_SURFACE_CONTEXT_FIELD_DISPLAY (1u << 1)
#define AMCL_SURFACE_CONTEXT_FIELD_RECT (1u << 2)
#define AMCL_SURFACE_CONTEXT_FIELD_DENSITY (1u << 3)
#define AMCL_SURFACE_CONTEXT_FIELD_TRANSFORM (1u << 4)
#define AMCL_SURFACE_CONTEXT_FIELD_REFRESH_RATE (1u << 5)
#define AMCL_SURFACE_CONTEXT_FIELD_ALL 0x3fu
#define AMCL_RELATIVE_DISABLE_NONE 0u
#define AMCL_RELATIVE_DISABLE_FOCUS_LOST 1u
#define AMCL_RELATIVE_DISABLE_CAPTURE_LOST 2u
#define AMCL_BACKEND_ACTION_UP 3u
#define AMCL_BACKEND_ACTION_DOWN 1u
#define AMCL_BACKEND_ACTION_REPEAT 2u
#define AMCL_BACKEND_RESULT_EVENT 1
#define AMCL_BACKEND_RESULT_EMPTY 0
#define AMCL_BACKEND_RESULT_ABI_ERROR (-2)
#define AMCL_BACKEND_RESULT_UNAVAILABLE (-3)
#define AMCL_BACKEND_RESULT_NOT_READY (-4)
#define AMCL_BACKEND_RESULT_BUFFER_TOO_SMALL (-5)
#define AMCL_BACKEND_RESULT_NOT_FOUND (-6)
#define AMCL_BACKEND_RESULT_MALFORMED (-7)
#define AMCL_TEXT_SESSION_STARTED 1u
#define AMCL_TEXT_SESSION_ENDED 2u
#define AMCL_TEXT_SESSION_ABORTED 3u
#define AMCL_TEXT_SESSION_REASON_MAX 5u
#define AMCL_TEXT_MAX_SCALARS 4096u
#define AMCL_TEXT_MAX_ITEMS 64u
#define AMCL_TEXT_MAX_BLOB_BYTES 16644u

typedef struct
{
    Uint16 abiVersion;
    Uint16 structSize;
    Uint32 eventType;
    Sint32 code;
    Sint32 rawCode;
    Uint32 action;
    Uint32 modifiers;
    Uint32 lockState;
    Uint32 resetReason;
    float wheelX;
    float wheelY;
    Uint64 deviceId;
    Uint64 monotonicTimeNs;
    Uint64 sequence;
} AMCL_BackendInputEvent;

SDL_COMPILE_TIME_ASSERT(amcl_backend_event_size,
                        sizeof(AMCL_BackendInputEvent) == 64);

/* SDL reserves MouseID 1 for its compatibility/default device. OpenHarmony
 * event ids are positive signed 32-bit values, so +1 is an injective mapping
 * that reserves 0x80000001 for unknown physical input, apart from legacy default input. */
static SDL_MouseID OPENHARMONY_MouseIDFromHost(Uint64 device_id)
{
    return device_id == 0 ? (SDL_MouseID)0x80000001u
                          : (SDL_MouseID)(device_id + 1u);
}

static bool OPENHARMONY_ValidPointerIdentity(
    const AMCL_BackendInputEvent *event, bool require_device)
{
    if (event->resetReason > AMCL_DEVICE_CLASS_TOUCHPAD) {
        return false;
    }
    if (require_device && event->deviceId == 0) {
        return false;
    }
    return event->deviceId <= (Uint64)(SDL_MAX_UINT32 - 1u);
}

/* The typed function ABI has no out-buffer length parameter: the producer
 * writes the v1 envelope directly into the caller's storage.  Consequently a
 * producer with a different version/size must be rejected before any payload
 * is interpreted (and before a future producer could overrun this 64-byte
 * object).  Keep this check strict; changing the envelope is an ABI bump, not
 * an in-place optional tail. */
static Uint64 amcl_typed_malformed_events;

static bool OPENHARMONY_ValidateTypedEvent(const AMCL_BackendInputEvent *event)
{
    const char *reason = NULL;
    if (!event) {
        reason = "null";
    } else if (event->abiVersion != AMCL_BACKEND_EVENT_ABI_VERSION) {
        reason = "abi-version";
    } else if (event->structSize != sizeof(AMCL_BackendInputEvent)) {
        reason = "struct-size";
    } else {
        switch (event->eventType) {
        case AMCL_BACKEND_EVENT_KEY:
            if (event->code <= SDL_SCANCODE_UNKNOWN ||
                event->code >= SDL_SCANCODE_COUNT) {
                reason = "key-code";
            } else if (event->rawCode < 0 || event->rawCode > 0xffff) {
                /* SDL's event wire field is Uint16; reject truncation rather
                 * than silently changing the host hardware identity. */
                reason = "raw-code";
            } else if (event->action != AMCL_BACKEND_ACTION_DOWN &&
                       event->action != AMCL_BACKEND_ACTION_REPEAT &&
                       event->action != AMCL_BACKEND_ACTION_UP) {
                reason = "key-action";
            }
            break;

        case AMCL_BACKEND_EVENT_BUTTON:
            if (event->code < SDL_BUTTON_LEFT ||
                event->code > SDL_BUTTON_X2) {
                reason = "button-code";
            } else if (event->action != AMCL_BACKEND_ACTION_DOWN &&
                       event->action != AMCL_BACKEND_ACTION_UP) {
                reason = "button-action";
            } else if (!OPENHARMONY_ValidPointerIdentity(event, false)) {
                reason = "button-identity";
            }
            break;

        case AMCL_BACKEND_EVENT_WHEEL:
            if (isnan(event->wheelX) || isinf(event->wheelX) ||
                isnan(event->wheelY) || isinf(event->wheelY)) {
                reason = "wheel-nonfinite";
            } else if (!OPENHARMONY_ValidPointerIdentity(event, false)) {
                reason = "wheel-identity";
            }
            break;

        case AMCL_BACKEND_EVENT_RESET:
            /* resetReason is intentionally open-ended: a newer host may add
             * a reason while the required action (release held state) stays
             * identical. */
            break;

        case AMCL_BACKEND_EVENT_FOCUS:
            if (event->action > 1u) {
                reason = "focus-value";
            }
            break;

        case AMCL_BACKEND_EVENT_CAPTURE:
            if (event->code < 0 || event->code > 1 || event->action > 1u) {
                reason = "capture-value";
            } else if (event->action != 0u &&
                       (event->code == 0 ||
                        event->resetReason != AMCL_CAPTURE_REASON_GRANTED)) {
                reason = "capture-active-tuple";
            } else if (event->action == 0u &&
                       event->resetReason == AMCL_CAPTURE_REASON_GRANTED) {
                reason = "capture-inactive-granted";
            } else if (event->action == 0u && event->code == 0 &&
                       event->resetReason != AMCL_CAPTURE_REASON_NONE) {
                reason = "capture-release-reason";
            } else if (event->action == 0u && event->code != 0 &&
                       event->resetReason > AMCL_CAPTURE_REASON_MAX) {
                reason = "capture-loss-reason";
            }
            break;

        case AMCL_BACKEND_EVENT_RELATIVE:
            if (isnan(event->wheelX) || isinf(event->wheelX) ||
                isnan(event->wheelY) || isinf(event->wheelY)) {
                reason = "relative-nonfinite";
            } else if ((event->modifiers & ~AMCL_BACKEND_RELATIVE_FLAG_MASK) != 0u) {
                reason = "relative-flags";
            } else if (!OPENHARMONY_ValidPointerIdentity(event, false)) {
                reason = "relative-identity";
            }
            break;

        case AMCL_BACKEND_EVENT_DEVICE:
            if ((event->code != AMCL_DEVICE_ADDED &&
                 event->code != AMCL_DEVICE_REMOVED) ||
                (event->modifiers & ~AMCL_DEVICE_CAP_MASK) != 0u) {
                reason = "device-value";
            } else if (!OPENHARMONY_ValidPointerIdentity(event, true)) {
                reason = "device-identity";
            }
            break;

        case AMCL_BACKEND_EVENT_SURFACE_CONTEXT: {
            const Uint32 valid_fields = (Uint32)(event->monotonicTimeNs & 0xffffffffu);
            const Uint32 transform = (Uint32)(event->monotonicTimeNs >> 32u);
            if (event->deviceId == 0u ||
                (valid_fields & ~AMCL_SURFACE_CONTEXT_FIELD_ALL) != 0u) {
                reason = "surface-context-header";
            } else if ((valid_fields & AMCL_SURFACE_CONTEXT_FIELD_WINDOW) != 0u &&
                       event->code <= 0) {
                reason = "surface-context-window";
            } else if ((valid_fields & AMCL_SURFACE_CONTEXT_FIELD_DISPLAY) != 0u &&
                       event->rawCode < 0) {
                reason = "surface-context-display";
            } else if ((valid_fields & AMCL_SURFACE_CONTEXT_FIELD_RECT) != 0u &&
                       (event->lockState == 0u || event->resetReason == 0u)) {
                reason = "surface-context-rect";
            } else if ((valid_fields & AMCL_SURFACE_CONTEXT_FIELD_DENSITY) != 0u &&
                       (isnan(event->wheelX) || isinf(event->wheelX) ||
                        event->wheelX <= 0.0f)) {
                reason = "surface-context-density";
            } else if ((valid_fields & AMCL_SURFACE_CONTEXT_FIELD_TRANSFORM) != 0u &&
                       transform > 3u) {
                reason = "surface-context-transform";
            } else if ((valid_fields & AMCL_SURFACE_CONTEXT_FIELD_REFRESH_RATE) != 0u &&
                       (isnan(event->wheelY) || isinf(event->wheelY) ||
                        event->wheelY <= 0.0f || event->wheelY > 1000.0f)) {
                reason = "surface-context-refresh";
            }
            break;
        }

        case AMCL_BACKEND_EVENT_TEXT_SESSION:
            if (event->deviceId == 0u ||
                event->code < (Sint32)AMCL_TEXT_SESSION_STARTED ||
                event->code > (Sint32)AMCL_TEXT_SESSION_ABORTED ||
                event->action > AMCL_TEXT_SESSION_REASON_MAX) {
                reason = "text-session";
            }
            break;

        case AMCL_BACKEND_EVENT_TEXT_COMMIT:
            if (event->deviceId == 0u || event->code <= 0 ||
                event->code > (Sint32)AMCL_TEXT_MAX_BLOB_BYTES) {
                reason = "text-commit";
            }
            break;

        case AMCL_BACKEND_EVENT_TEXT_EDITING:
            if (event->deviceId == 0u || event->code < 0 ||
                event->code > (Sint32)AMCL_TEXT_MAX_BLOB_BYTES ||
                event->action > AMCL_TEXT_MAX_SCALARS ||
                event->modifiers > AMCL_TEXT_MAX_SCALARS) {
                reason = "text-editing";
            }
            break;

        case AMCL_BACKEND_EVENT_TEXT_CANDIDATES:
            if (event->deviceId == 0u || event->code < 4 ||
                event->code > (Sint32)AMCL_TEXT_MAX_BLOB_BYTES ||
                event->action >= AMCL_TEXT_MAX_ITEMS ||
                event->modifiers >= AMCL_TEXT_MAX_ITEMS ||
                event->lockState > AMCL_TEXT_MAX_ITEMS ||
                event->resetReason > AMCL_TEXT_MAX_ITEMS) {
                reason = "text-candidates";
            } else if (event->resetReason != 0u &&
                       (event->lockState == 0u ||
                        event->modifiers + event->lockState >
                            event->resetReason ||
                        event->action < event->modifiers ||
                        event->action >= event->modifiers + event->lockState)) {
                reason = "text-candidate-page";
            }
            break;

        case AMCL_BACKEND_EVENT_TEXT_SELECTION:
            if (event->deviceId == 0u || event->code < 0 ||
                event->code > (Sint32)AMCL_TEXT_MAX_SCALARS ||
                event->action > AMCL_TEXT_MAX_SCALARS ||
                event->code + event->action > (Sint32)AMCL_TEXT_MAX_SCALARS) {
                reason = "text-selection";
            }
            break;

        default:
            reason = "event-type";
            break;
        }
    }

    if (!reason) {
        return true;
    }

    ++amcl_typed_malformed_events;
    /* Host input is untrusted cross-DSO data, but a malformed producer must
     * not turn the render loop into a log loop.  Power-of-two samples retain
     * an observable diagnostic while bounding steady-state noise. */
    if ((amcl_typed_malformed_events &
         (amcl_typed_malformed_events - 1u)) == 0u) {
        SDL_LogWarn(SDL_LOG_CATEGORY_INPUT,
                    "openharmony: dropping malformed typed input event reason=%s "
                    "abi=%u size=%u type=%u action=%u count=%" SDL_PRIu64,
                    reason,
                    event ? (unsigned int)event->abiVersion : 0u,
                    event ? (unsigned int)event->structSize : 0u,
                    event ? (unsigned int)event->eventType : 0u,
                    event ? (unsigned int)event->action : 0u,
                    amcl_typed_malformed_events);
    }
    return false;
}

typedef struct
{
    int attempts;
    int (*NextEvent)(int *type, int *i1, int *i2, int *i3, int *i4);
    void (*SetActive)(int active);
    void (*NotifyFramePresented)(void);
    void (*SetGrabState)(int grabbing);
    bool (*IsGrabbing)(void);
    // Paired read of both axes under one lock. Preferred over two separate
    // per-axis getters, which can return coordinates sampled at different
    // moments and tear a single motion into two.
    void (*GetCursorSnapshot)(double *x, double *y);
    void (*SetLookCursor)(double x, double y);
    // Already-SDL-encoded channel. Resolved independently of the five above:
    // an older host provides those but not this, and a host that provides this
    // still provides those (cursor/grab stay on the legacy accessors, because
    // the host's look funnel is the single source of truth for them).
    int (*TypedNext)(Uint32 backend, AMCL_BackendInputEvent *out);
    void (*TypedSetActive)(Uint32 backend, int active);
    int (*TextRead)(Uint32 backend, Uint64 packet, Uint8 *out,
                    Uint32 capacity, Uint32 *count);
    int (*TextRelease)(Uint32 backend, Uint64 packet);
    bool typed_available;
    bool typed_activated;
    bool legacy_activated;
    /* 有序能力整体发布；pump_* 仅由 SDL 事件线程使用，不是跨线程共享状态。 */
    Uint64 (*InteractionFence)(void);
    int (*TypedNextThrough)(Uint32, AMCL_BackendInputEvent *, Uint64);
    Uint64 (*LegacyPeekOrder)(void);
    int (*LegacyNextThrough)(int *, int *, int *, int *, int *, Uint64);
    Uint64 (*MenuWarp)(Uint32, Uint64, double, double);
    Uint64 pump_order_limit;
    int pump_budget;
    bool pump_did_read;
    Uint64 pending_menu_warp_order;
    SDL_WindowID pending_menu_warp_target;
    /* 私有touch尾协议：输入发布代次与真实图形呈现代次分别交给同一neutral owner。 */
    void (*SetInputTarget)(Uint64, Uint64, Uint64);
    void (*NotifyFramePresentedForTarget)(Uint64, Uint64);
} OPENHARMONY_HostBridge;
typedef Uint64 (*OPENHARMONY_MenuWarpRequest)(Uint32, Uint64, double, double);
static OPENHARMONY_MenuWarpRequest OPENHARMONY_GetMenuWarpRequest(OPENHARMONY_HostBridge *bridge);

// Give up looking for the host after this many pumps. The bridge normally
// resolves on the first try, but library load order is not ours to control:
// if SDL is initialised before the host's own library finishes loading, a
// single attempt would cache "no host" forever and silently kill all input.
// Bounded retries fix that without turning every pump into a dlsym() storm.
#define AMCL_RESOLVE_ATTEMPTS 240

static OPENHARMONY_HostBridge host_bridge;

// Publication state for host_bridge. This replaces a plain `available` bool
// that the resolver flipped *after* writing seven function pointers, with no
// ordering between the stores: the event-pump thread and the GL swap thread
// (via NotifyFramePresented) both resolve on demand, and on a weakly-ordered
// core a reader could observe available==true while the pointer stores were
// still in flight -- a call through a half-written bridge. Readers now only
// ever obtain the bridge through an acquire that pairs with the resolver's
// release, so a visible READY implies fully visible fields.
#define AMCL_BRIDGE_UNRESOLVED 0 // nothing found yet; retry (bounded) on a later call
#define AMCL_BRIDGE_RESOLVING  1 // exactly one thread is inside a resolve attempt
#define AMCL_BRIDGE_READY      2 // bridge fields are published and final
#define AMCL_BRIDGE_ABSENT     3 // gave up for good; no host bridge in this process
static SDL_AtomicInt host_bridge_state;

/* The typed channel was added after the legacy bridge.  Keep its publication
 * state independent so a host that publishes the two environment descriptors
 * in adjacent setenv calls cannot be permanently classified as "old" by the
 * first SDL pump. */
#define AMCL_TYPED_UNRESOLVED 0
#define AMCL_TYPED_RESOLVING  1
#define AMCL_TYPED_READY      2
#define AMCL_TYPED_ABSENT     3
static SDL_AtomicInt host_typed_state;
static int host_typed_attempts;
static SDL_AtomicInt host_text_state;
#define AMCL_TEXT_UNRESOLVED 0
#define AMCL_TEXT_RESOLVING 1
#define AMCL_TEXT_READY 2
#define AMCL_TEXT_ABSENT 3

typedef int (*OPENHARMONY_TypedNextFn)(Uint32 backend,
                                       AMCL_BackendInputEvent *out);
typedef void (*OPENHARMONY_TypedSetActiveFn)(Uint32 backend, int active);
typedef int (*OPENHARMONY_TextReadFn)(Uint32 backend, Uint64 packet,
                                      Uint8 *out, Uint32 capacity,
                                      Uint32 *count);
typedef int (*OPENHARMONY_TextReleaseFn)(Uint32 backend, Uint64 packet);

static OPENHARMONY_TextReadFn OPENHARMONY_GetTextRead(
        const OPENHARMONY_HostBridge *bridge);
static OPENHARMONY_TextReleaseFn OPENHARMONY_GetTextRelease(
        const OPENHARMONY_HostBridge *bridge);

static Uint64 amcl_typed_text_degraded_editing;
static Uint64 amcl_typed_text_degraded_selection;
static Uint64 amcl_typed_text_degraded_candidates;

static void OPENHARMONY_RecordTextDegradation(
        const char *kind, Uint64 *counter) {
    ++(*counter);
    if (((*counter) & ((*counter) - 1u)) == 0u) {
        SDL_LogWarn(SDL_LOG_CATEGORY_INPUT,
                    "openharmony: typed text degradation kind=%s count=%" SDL_PRIu64,
                    kind, *counter);
    }
}

static bool OPENHARMONY_ValidUtf8Bytes(const Uint8 *bytes, Uint32 length) {
    Uint32 offset = 0u;
    while (offset < length) {
        const Uint8 first = bytes[offset++];
        Uint32 need = 0u;
        Uint32 value = 0u;
        Uint32 minimum = 0u;
        if (first <= 0x7fu) {
            continue;
        } else if (first >= 0xc2u && first <= 0xdfu) {
            need = 1u; value = first & 0x1fu; minimum = 0x80u;
        } else if (first >= 0xe0u && first <= 0xefu) {
            need = 2u; value = first & 0x0fu; minimum = 0x800u;
        } else if (first >= 0xf0u && first <= 0xf4u) {
            need = 3u; value = first & 0x07u; minimum = 0x10000u;
        } else {
            return false;
        }
        if (need > length - offset) return false;
        for (Uint32 i = 0u; i < need; ++i) {
            const Uint8 continuation = bytes[offset++];
            if ((continuation & 0xc0u) != 0x80u) return false;
            value = (value << 6u) | (continuation & 0x3fu);
        }
        if (value < minimum || (value >= 0xd800u && value <= 0xdfffu) ||
            value > 0x10ffffu) return false;
    }
    return true;
}

static bool OPENHARMONY_ReadAndReleaseText(
        OPENHARMONY_HostBridge *bridge, Uint64 packet, Uint32 expected,
        Uint8 **out_bytes) {
    if (!out_bytes) return false;
    *out_bytes = NULL;
    OPENHARMONY_TextReadFn read = OPENHARMONY_GetTextRead(bridge);
    OPENHARMONY_TextReleaseFn release = OPENHARMONY_GetTextRelease(bridge);
    if (!read || !release || packet == 0u) return false;
    Uint32 count = 0u;
    int status = read(AMCL_BACKEND_ID_SDL3, packet, NULL, 0u, &count);
    const int expected_status = expected == 0u
        ? AMCL_BACKEND_RESULT_EVENT : AMCL_BACKEND_RESULT_BUFFER_TOO_SMALL;
    if (status != expected_status || count != expected) {
        (void)release(AMCL_BACKEND_ID_SDL3, packet);
        return false;
    }
    Uint8 *bytes = (Uint8 *)SDL_malloc((size_t)expected + 1u);
    if (!bytes) {
        (void)release(AMCL_BACKEND_ID_SDL3, packet);
        return false;
    }
    if (expected != 0u) {
        status = read(AMCL_BACKEND_ID_SDL3, packet, bytes, expected, &count);
    }
    const int release_status = release(AMCL_BACKEND_ID_SDL3, packet);
    if (status != AMCL_BACKEND_RESULT_EVENT || count != expected ||
        (release_status != AMCL_BACKEND_RESULT_EVENT &&
         release_status != AMCL_BACKEND_RESULT_NOT_FOUND)) {
        SDL_free(bytes);
        return false;
    }
    bytes[expected] = '\0';
    *out_bytes = bytes;
    return true;
}

static Uint32 OPENHARMONY_ReadLe32(const Uint8 *bytes) {
    return (Uint32)bytes[0] | ((Uint32)bytes[1] << 8u) |
           ((Uint32)bytes[2] << 16u) | ((Uint32)bytes[3] << 24u);
}

static OPENHARMONY_TextReadFn OPENHARMONY_GetTextRead(
        const OPENHARMONY_HostBridge *bridge) {
    if (!bridge || SDL_GetAtomicInt(&host_text_state) != AMCL_TEXT_READY) {
        return NULL;
    }
    SDL_MemoryBarrierAcquire();
    return bridge->TextRead;
}

static OPENHARMONY_TextReleaseFn OPENHARMONY_GetTextRelease(
        const OPENHARMONY_HostBridge *bridge) {
    if (!bridge || SDL_GetAtomicInt(&host_text_state) != AMCL_TEXT_READY) {
        return NULL;
    }
    SDL_MemoryBarrierAcquire();
    return bridge->TextRelease;
}

static OPENHARMONY_TypedNextFn OPENHARMONY_GetTypedNext(
    const OPENHARMONY_HostBridge *bridge)
{
    if (!bridge || SDL_GetAtomicInt(&host_typed_state) != AMCL_TYPED_READY) {
        return NULL;
    }
    SDL_MemoryBarrierAcquire();
    return bridge->TypedNext;
}

static OPENHARMONY_TypedSetActiveFn OPENHARMONY_GetTypedSetActive(
    const OPENHARMONY_HostBridge *bridge)
{
    if (!bridge || SDL_GetAtomicInt(&host_typed_state) != AMCL_TYPED_READY) {
        return NULL;
    }
    SDL_MemoryBarrierAcquire();
    return bridge->TypedSetActive;
}

// Cursor delta baseline, plus the grab state it was captured under.
static double host_last_x;
static double host_last_y;
static bool host_last_grabbing;
static bool host_baseline_valid;
static bool host_menu_warp_dispatching;
static Uint64 host_menu_mode_epoch;
static bool host_capture_requested;
static bool host_capture_active;
/* Grabbed-motion flow evidence.  Monotonic within the process -- only a pid
 * change resets them (OPENHARMONY_ResetHostBridgeForPid); deliberately NOT
 * cleared by Init/QuitMouse, because the question they answer ("did grabbed
 * motion ever reach SDL in this process?") spans window generations. */
/* SDL只借neutral端口与不复用consumer身份；所有贡献/退休决策由共享生产实现持有。
 * 写端在首次真实pump绑定SDL消费线程；poll只观察SDK已返回的缓存，不领取事件。 */
static const AmclControlDeliveryPortV1 *host_control_port;
/* 只借同一 neutral owner 的私有 look 表；SDL 不持有来源积分或 prefix 数值。 */
static const AmclLookExecutionPortV1 *host_look_port;
/* 只在原 control/look 同 owner 冷握手成功后借一次可选表；旧/缺/foreign 只丢诊断。
 * 本 SDK 供多 product 复用，getter 缺席时不在输入热路径重试或调用诊断时钟。 */
static const AmclInputLatencyPortV2 *host_latency_port;
static bool host_latency_attempted;
static Uint64 host_control_consumer;
static SDL_WindowID host_control_target;
static SDL_ThreadID host_control_thread;
static bool host_control_thread_valid;
static unsigned host_control_dispatch_depth;

static Uint32 host_relative_disable_authority;
static bool host_presented_active;
static bool host_deactivation_draining;
static Uint64 host_surface_context_generation;
static Uint64 host_unclassified_relative_release_count;
static SDL_AtomicInt host_bridge_pid;

static SDL_VideoData *OPENHARMONY_AMCL_GetVideoData(void);
bool OPENHARMONY_AMCL_IsPresentedActive(void);

static SDL_Window *OPENHARMONY_AMCL_GetInputWindow(void)
{
    SDL_Window *window = OPENHARMONY_Window;
    SDL_VideoDevice *device = SDL_GetVideoDevice();
    SDL_VideoData *videodata = device ? (SDL_VideoData *)device->internal : NULL;
    if (!window) {
        if (host_presented_active && videodata) {
            videodata->input_without_presented++;
        }
        return NULL;
    }
    if (!window->internal ||
        window->internal->role != OPENHARMONY_WINDOW_PRESENTED) {
        if (videodata) {
            videodata->input_to_auxiliary++;
        }
        return NULL;
    }
    return window;
}

/* Event injection can synchronously run an SDL watcher.  Such a watcher is
 * allowed to destroy the presented window, so never retain a raw SDL_Window
 * pointer across two sends.  Re-fetch by object ID at each dispatch boundary
 * and stop the current pump if the identity or role disappeared. */
static SDL_Window *OPENHARMONY_AMCL_GetLiveInputWindow(SDL_WindowID window_id)
{
    SDL_Window *window = window_id ? SDL_GetWindowFromID(window_id) : NULL;
    if (!window || !window->internal ||
        window->internal->role != OPENHARMONY_WINDOW_PRESENTED ||
        !OPENHARMONY_AMCL_IsPresentedActive()) {
        return NULL;
    }
    return window;
}

/* Teardown is deliberately allowed to run after the input-active bits have
 * been cleared.  The normal event path must reject inactive input, but a
 * held-button release is the operation that makes a presented window safe to
 * deactivate in the first place.  Keep the same ID/role revalidation as the
 * normal helper (watchers may destroy the window synchronously) while omitting
 * only the activation predicate for this one cleanup path. */
static SDL_Window *OPENHARMONY_AMCL_GetLiveInputWindowForTeardown(
    SDL_WindowID window_id)
{
    SDL_Window *window = window_id ? SDL_GetWindowFromID(window_id) : NULL;
    if (!window || !window->internal ||
        window->internal->role != OPENHARMONY_WINDOW_PRESENTED) {
        return NULL;
    }
    return window;
}

/* The launcher forks a child to host the JVM.  Static bridge state copied by
 * fork is not a valid session snapshot: it may contain a cursor into the
 * parent's ring or a READY descriptor whose lifecycle belongs to the parent.
 * Reset all resolver/activation state once in the child before publishing a
 * new bridge.  No blocking lock is needed because the child has only the
 * forking thread alive at this point. */
static void OPENHARMONY_ResetHostBridgeForPid(void)
{
    const int current_pid = (int)getpid();
    const int observed_pid = SDL_GetAtomicInt(&host_bridge_pid);
    if (observed_pid == current_pid) {
        return;
    }
    if (SDL_CompareAndSwapAtomicInt(&host_bridge_pid, observed_pid,
                                    current_pid)) {
        SDL_zero(host_bridge);
        SDL_MemoryBarrierRelease();
        SDL_SetAtomicInt(&host_bridge_state, AMCL_BRIDGE_UNRESOLVED);
        SDL_SetAtomicInt(&host_text_state, AMCL_TEXT_UNRESOLVED);
        host_last_x = 0.0;
        host_last_y = 0.0;
        host_last_grabbing = false;
        host_baseline_valid = false;
        host_capture_requested = false;
        host_capture_active = false;
        /* fork不能关闭父进程借出的句柄；新进程重新经过owner描述符核验。 */
        host_control_port = NULL;
        host_control_consumer = 0;
        host_control_target = 0;
        host_control_thread_valid = false;
        host_control_dispatch_depth = 0;
        host_relative_disable_authority = AMCL_RELATIVE_DISABLE_NONE;
        host_presented_active = false;
        host_deactivation_draining = false;
        host_surface_context_generation = 0u;
        host_unclassified_relative_release_count = 0u;
        host_typed_attempts = 0;
        SDL_SetAtomicInt(&host_typed_state, AMCL_TYPED_UNRESOLVED);
        amcl_typed_malformed_events = 0;
    }
}

// Look up one host symbol.
//
// RTLD_DEFAULT first: it walks everything in the *global* scope, so a host that
// loads its library with RTLD_GLOBAL needs no cooperation from us and we do not
// have to know what it called that library.
//
// That is not enough on OpenHarmony in practice. 2026-08-04 device evidence:
// with the host library present and initialised (Minecraft was rendering
// through it), all five RTLD_DEFAULT lookups returned NULL and this backend
// reported "no host input bridge found after 240 attempts". The host library is
// pulled in as a DT_NEEDED dependency of the host's own module rather than with
// RTLD_GLOBAL, so it is reachable but not in the global scope, while SDL itself
// was dlopen()ed from a different loader (the JVM's class loader namespace).
//
// Hence the fallback: ask for the library by name, but **only with RTLD_NOLOAD**.
// This is not a stylistic choice. A plain dlopen() that actually loads the
// library would hand us a second instance with its own event ring and its own
// grab flag: `available` would go true, no input would ever arrive, and grab
// writes would land on a copy nobody reads. Failing to resolve is strictly
// better than that. RTLD_NOLOAD gives us the already-loaded instance or nothing.
static void *OPENHARMONY_HostSym(void *host_handle, const char *name)
{
    void *sym = dlsym(RTLD_DEFAULT, name);
    if (!sym && host_handle) {
        sym = dlsym(host_handle, name);
    }
    return sym;
}

#define AMCL_SDL_BRIDGE_ENV "AMCL_SDL_INPUT_BRIDGE"
#define AMCL_SDL_BRIDGE_PREFIX "AMCLSDLV:3:"
// 新宿主通过 NativeWindow broker 尾部发布前台资格，不再读可变环境快照。
/* 旧AMCLSDLV/ORDER前缀不变；新增能力整体协商，存在但损坏必须拒绝，不能猜符号地址。 */
static bool OPENHARMONY_ResolveTouchBridge(OPENHARMONY_HostBridge *bridge)
{
    const char *desc = SDL_getenv_unsafe("AMCL_SDL_TOUCH_BRIDGE");
    const char *prefix = "AMCLSDLTOUCH:1:";
    if (!desc) return true; /* 只有明确缺少尾协议时沿用旧宿主行为。 */
    if (SDL_strncmp(desc, prefix, SDL_strlen(prefix)) != 0) return false;
    const char *cursor = desc + SDL_strlen(prefix);
    uintptr_t slots[2] = {0};
    for (int i = 0; i < 2; ++i) {
        char *end = NULL;
        if (*cursor < '0' || *cursor > '9') return false;
        const unsigned long long value = SDL_strtoull(cursor, &end, 10);
        if (end == cursor || value == 0 || value >= UINTPTR_MAX) return false;
        slots[i] = (uintptr_t)value;
        cursor = end;
        if (i == 0 && *cursor++ != ',') return false;
    }
    if (*cursor != '\0') return false;
    bridge->SetInputTarget = (void (*)(Uint64, Uint64, Uint64))slots[0];
    bridge->NotifyFramePresentedForTarget = (void (*)(Uint64, Uint64))slots[1];
    return true;
}

/* 只发布已被窗口owner采纳的事实：SDL逻辑窗口ID与Native发布代次不是NativeWindow指针。
 * neutral入口不执行游戏回调；重复当前身份幂等，同窗geometry变更也会退休旧菜单事务。
 */
static void OPENHARMONY_AMCL_PublishTouchInputTarget(OPENHARMONY_HostBridge *bridge,
                                                    SDL_Window *window)
{
    if (!bridge || !bridge->SetInputTarget) return;
    if (window && window->internal &&
        window->internal->role == OPENHARMONY_WINDOW_PRESENTED &&
        !window->internal->native_xcomponent && window->internal->amcl_generation) {
        /* WSI创建入口实际使用nativeWindow高位身份域，SDL_WindowID与它不能相互替代。
         * 此公式与neutral Vulkan createOhosSurface一致，只使用本窗口已取得的真实NativeWindow。 */
        const bool vulkan = (window->flags & SDL_WINDOW_VULKAN) != 0;
        const Uint64 wsi_identity = vulkan && window->internal->native_window
            ? (Uint64)(uintptr_t)window->internal->native_window | (UINT64_C(1) << 63) : 0;
        if (vulkan && !wsi_identity) {
            bridge->SetInputTarget(0, 0, 0);
            return;
        }
        bridge->SetInputTarget((Uint64)window->id, window->internal->amcl_generation, wsi_identity);
    } else {
        bridge->SetInputTarget(0, 0, 0);
    }
}

static bool OPENHARMONY_ResolveOrderBridge(OPENHARMONY_HostBridge *bridge)
{
    const char *desc = SDL_getenv_unsafe("AMCL_INPUT_ORDER_BRIDGE");
    const char *prefix = "AMCLORDER:1:";
    if (!desc) return true; /* 明确的旧宿主路径；存在但坏格式不能当作旧版本。 */
    if (SDL_strncmp(desc, prefix, SDL_strlen(prefix)) != 0) return false;
    const char *cursor = desc + SDL_strlen(prefix);
    uintptr_t slots[4] = {0};
    for (int i = 0; i < 4; ++i) {
        char *end = NULL;
        if (*cursor < '0' || *cursor > '9') return false;
        const unsigned long long value = SDL_strtoull(cursor, &end, 10);
        if (end == cursor || value == 0 || value > UINTPTR_MAX) return false;
        slots[i] = (uintptr_t)value;
        cursor = end;
        if (i < 3) { if (*cursor++ != ',') return false; }
    }
    if (*cursor != '\0') return false;
    bridge->InteractionFence = (Uint64 (*)(void))slots[0];
    bridge->TypedNextThrough = (int (*)(Uint32, AMCL_BackendInputEvent *, Uint64))slots[1];
    bridge->LegacyPeekOrder = (Uint64 (*)(void))slots[2];
    bridge->LegacyNextThrough = (int (*)(int *, int *, int *, int *, int *, Uint64))slots[3];
    bridge->pump_order_limit = UINT64_MAX;
    return true;
}

// Parse the host's environment channel. All-or-nothing: a partially parsed
// descriptor is discarded, because a bridge that can inject events but cannot
// read the grab state produces wrong input rather than no input.
static bool OPENHARMONY_ResolveBridgeFromEnvironment(OPENHARMONY_HostBridge *bridge)
{
    // Must be the unsafe (live) getenv: the host publishes this from its own
    // init, which can happen after SDL_Init took its environment snapshot.
    const char *desc = SDL_getenv_unsafe(AMCL_SDL_BRIDGE_ENV);
    if (!desc || SDL_strncmp(desc, AMCL_SDL_BRIDGE_PREFIX, SDL_strlen(AMCL_SDL_BRIDGE_PREFIX)) != 0) {
        return false;
    }

    const char *cursor = desc + SDL_strlen(AMCL_SDL_BRIDGE_PREFIX);
    uintptr_t slots[7] = { 0, 0, 0, 0, 0, 0, 0 };
    for (int i = 0; i < 7; i++) {
        char *end = NULL;
        const unsigned long long value = SDL_strtoull(cursor, &end, 10);
        if (!end || (end == cursor) || (value == 0)) {
            return false;  // malformed or a null entry point
        }
        slots[i] = (uintptr_t)value;
        cursor = end;
        if (i < 6) {
            if (*cursor != ',') {
                return false;
            }
            cursor++;
        }
    }

    // Exact-match the *whole* string: anything after the last field means the
    // descriptor is not the format this parser believes it is, and these
    // seven values get jumped to. A descriptor that merely starts out looking
    // right must be refused outright, not resolved approximately.
    if (*cursor != '\0') {
        return false;
    }

    // 所有槽完成验证后才接受 legacy 描述符，避免半套有序能力被当成可用。
    if (!OPENHARMONY_ResolveTouchBridge(bridge) || !OPENHARMONY_ResolveOrderBridge(bridge)) return false;
    bridge->NextEvent = (int (*)(int *, int *, int *, int *, int *))slots[0];
    bridge->SetActive = (void (*)(int))slots[1];
    bridge->NotifyFramePresented = (void (*)(void))slots[2];
    bridge->SetGrabState = (void (*)(int))slots[3];
    bridge->IsGrabbing = (bool (*)(void))slots[4];
    bridge->GetCursorSnapshot = (void (*)(double *, double *))slots[5];
    bridge->SetLookCursor = (void (*)(double, double))slots[6];
    return true;
}

#define AMCL_BACKEND_BRIDGE_ENV "AMCL_BACKEND_INPUT_BRIDGE"
#define AMCL_BACKEND_BRIDGE_PREFIX "AMCLBEIV:1:"
// Parse the already-SDL-encoded channel. Independent of the legacy descriptor:
// an older host publishes only that one, and this must then stay absent rather
// than half-resolved. Same all-or-nothing rule, same strict magic/version check
// -- guessing at a different field order would call an arbitrary address.
static bool OPENHARMONY_ResolveTypedBridgeFromEnvironment(OPENHARMONY_HostBridge *bridge)
{
    const char *desc = SDL_getenv_unsafe(AMCL_BACKEND_BRIDGE_ENV);
    if (!desc || SDL_strncmp(desc, AMCL_BACKEND_BRIDGE_PREFIX, SDL_strlen(AMCL_BACKEND_BRIDGE_PREFIX)) != 0) {
        return false;
    }

    const char *cursor = desc + SDL_strlen(AMCL_BACKEND_BRIDGE_PREFIX);
    uintptr_t slots[2] = { 0, 0 };
    for (int i = 0; i < 2; i++) {
        char *end = NULL;
        const unsigned long long value = SDL_strtoull(cursor, &end, 10);
        if (!end || (end == cursor) || (value == 0)) {
            return false;
        }
        slots[i] = (uintptr_t)value;
        cursor = end;
        if (i == 0) {
            if (*cursor != ',') {
                return false;
            }
            cursor++;
        }
    }

    // Same full-string rule as the legacy descriptor above, for the same
    // reason: these two values are call targets.
    if (*cursor != '\0') {
        return false;
    }

    bridge->TypedNext = (int (*)(Uint32, AMCL_BackendInputEvent *))slots[0];
    bridge->TypedSetActive = (void (*)(Uint32, int))slots[1];
    return true;
}

#define AMCL_TEXT_BRIDGE_ENV "AMCL_BACKEND_TEXT_BRIDGE"
#define AMCL_TEXT_BRIDGE_PREFIX "AMCLBETV:1:"

/* Text blobs have their own descriptor so the frozen AMCLBEIV:1 two-slot
 * descriptor remains source-compatible with existing SDL builds.  The middle
 * scalar-reader slot is intentionally parsed and ignored by SDL; LWJGL2 uses
 * it directly.  Exact whole-string matching keeps a truncated/shifted pointer
 * list fail-closed. */
static bool OPENHARMONY_ResolveTextBridgeFromEnvironment(
        OPENHARMONY_HostBridge *bridge) {
    if (!bridge) return false;
    const char *desc = SDL_getenv_unsafe(AMCL_TEXT_BRIDGE_ENV);
    if (!desc || SDL_strncmp(desc, AMCL_TEXT_BRIDGE_PREFIX,
                             SDL_strlen(AMCL_TEXT_BRIDGE_PREFIX)) != 0) {
        return false;
    }
    const char *cursor = desc + SDL_strlen(AMCL_TEXT_BRIDGE_PREFIX);
    uintptr_t slots[3] = {0, 0, 0};
    for (int i = 0; i < 3; ++i) {
        char *end = NULL;
        const unsigned long long value = SDL_strtoull(cursor, &end, 10);
        if (!end || end == cursor || value == 0u) return false;
        slots[i] = (uintptr_t)value;
        cursor = end;
        if (i != 2) {
            if (*cursor != ',') return false;
            ++cursor;
        }
    }
    if (*cursor != '\0') return false;
    bridge->TextRead = (int (*)(Uint32, Uint64, Uint8 *, Uint32, Uint32 *))
        slots[0];
    bridge->TextRelease = (int (*)(Uint32, Uint64))slots[2];
    return true;
}

// Returns the bridge when it is ready and NULL while it is not. NULL doubles
// as the null-pointer defence for every caller: the only bridge pointer they
// can ever see is handed out after the acquire below, so its fields are
// complete by construction.
/* 环境解析失败以后，symbol fallback不能把损坏的新touch/legacy描述符当成旧宿主。
 * 用临时表完成整体协商后才复制两个尾槽；失败零正式写入，不遗留一半能力。
 * 新tail明确缺失保留旧行为；新tail完整但legacy env尚未发布，才允许已有符号路径。
 */
static bool OPENHARMONY_ValidateTouchFallback(OPENHARMONY_HostBridge *bridge)
{
    if (!SDL_getenv_unsafe("AMCL_SDL_TOUCH_BRIDGE")) {
        bridge->SetInputTarget = NULL;
        bridge->NotifyFramePresentedForTarget = NULL;
        return true;
    }
    OPENHARMONY_HostBridge candidate;
    SDL_zero(candidate);
    if (!OPENHARMONY_ResolveTouchBridge(&candidate) ||
        !OPENHARMONY_ResolveOrderBridge(&candidate) ||
        SDL_getenv_unsafe(AMCL_SDL_BRIDGE_ENV)) return false;
    bridge->SetInputTarget = candidate.SetInputTarget;
    bridge->NotifyFramePresentedForTarget = candidate.NotifyFramePresentedForTarget;
    bridge->InteractionFence = candidate.InteractionFence;
    bridge->TypedNextThrough = candidate.TypedNextThrough;
    bridge->LegacyPeekOrder = candidate.LegacyPeekOrder;
    bridge->LegacyNextThrough = candidate.LegacyNextThrough;
    bridge->pump_order_limit = UINT64_MAX;
    return true;
}

static OPENHARMONY_HostBridge *OPENHARMONY_GetHostBridge(void)
{
    OPENHARMONY_ResetHostBridgeForPid();
    OPENHARMONY_HostBridge *bridge = &host_bridge;

    for (;;) {
        const int state = SDL_GetAtomicInt(&host_bridge_state);
        if (state == AMCL_BRIDGE_READY) {
            // Pairs with SDL_MemoryBarrierRelease() in the publish paths
            // below: every bridge field written before publication is
            // visible after this point.
            SDL_MemoryBarrierAcquire();
            /* Resolve the optional typed descriptor independently.  The host
             * may publish the legacy descriptor first; retrying the typed
             * parse here keeps that benign ordering from becoming a permanent
             * input downgrade.  Function pointers are committed before the
             * typed READY store, so readers never call a partial pair. */
            if (SDL_GetAtomicInt(&host_typed_state) == AMCL_TYPED_UNRESOLVED &&
                SDL_CompareAndSwapAtomicInt(&host_typed_state,
                                             AMCL_TYPED_UNRESOLVED,
                                             AMCL_TYPED_RESOLVING)) {
                OPENHARMONY_HostBridge typed;
                SDL_zero(typed);
                if (OPENHARMONY_ResolveTypedBridgeFromEnvironment(&typed)) {
                    bridge->TypedNext = typed.TypedNext;
                    bridge->TypedSetActive = typed.TypedSetActive;
                    bridge->typed_available = true;
                    SDL_MemoryBarrierRelease();
                    SDL_SetAtomicInt(&host_typed_state, AMCL_TYPED_READY);
                    SDL_Log("openharmony: typed input channel became available after legacy bridge resolution");
                } else {
                    ++host_typed_attempts;
                    SDL_SetAtomicInt(&host_typed_state,
                                     host_typed_attempts >= AMCL_RESOLVE_ATTEMPTS
                                         ? AMCL_TYPED_ABSENT
                                         : AMCL_TYPED_UNRESOLVED);
                }
            }
            if (SDL_GetAtomicInt(&host_text_state) == AMCL_TEXT_UNRESOLVED &&
                SDL_CompareAndSwapAtomicInt(&host_text_state,
                                             AMCL_TEXT_UNRESOLVED,
                                             AMCL_TEXT_RESOLVING)) {
                OPENHARMONY_HostBridge text_bridge;
                SDL_zero(text_bridge);
                if (OPENHARMONY_ResolveTextBridgeFromEnvironment(
                        &text_bridge)) {
                    bridge->TextRead = text_bridge.TextRead;
                    bridge->TextRelease = text_bridge.TextRelease;
                    SDL_MemoryBarrierRelease();
                    SDL_SetAtomicInt(&host_text_state, AMCL_TEXT_READY);
                } else {
                    SDL_SetAtomicInt(&host_text_state, AMCL_TEXT_ABSENT);
                }
            }
            SDL_MemoryBarrierAcquire();
            return bridge;
        }
        if (state == AMCL_BRIDGE_ABSENT) {
            return NULL; // we stopped looking for good
        }
        if (state == AMCL_BRIDGE_RESOLVING) {
            // Another thread is mid-attempt. Do not wait for it: every caller
            // treats "no bridge" as a no-op and will simply ask again.
            return NULL;
        }
        if (SDL_CompareAndSwapAtomicInt(&host_bridge_state, AMCL_BRIDGE_UNRESOLVED, AMCL_BRIDGE_RESOLVING)) {
            break; // this thread owns the resolve attempt
        }
        // Lost the race to another thread; re-read the state it left behind.
    }

    bridge->attempts++;

    // Preferred channel: the host hands us the entry points through the
    // environment. On OpenHarmony this is the only thing that actually works
    // when SDL and the host module were loaded by different loaders -- see the
    // measurements in OPENHARMONY_HostSym(). Format, published by the host as
    // AMCL_SDL_INPUT_BRIDGE:
    //
    //   AMCLSDLV:3:<next>,<setActive>,<notifyPresent>,<setGrab>,<isGrab>,<getCursor>,<setLookCursor>
    //
    // decimal uintptr_t values. Magic and version are checked strictly: a
    // mismatch means the host is newer or older than this backend, and guessing
    // at a different field order would call arbitrary code.
    if (OPENHARMONY_ResolveBridgeFromEnvironment(bridge)) {
        // Second, independent channel: already-SDL-encoded events. Resolved
        // here rather than in its own retry loop because the host publishes
        // both from the same place, so if the legacy one is up and this one is
        // not, the host is simply older -- retrying would never change that.
        bridge->typed_available = OPENHARMONY_ResolveTypedBridgeFromEnvironment(bridge);
        {
            OPENHARMONY_HostBridge text_bridge;
            SDL_zero(text_bridge);
            if (OPENHARMONY_ResolveTextBridgeFromEnvironment(&text_bridge)) {
                bridge->TextRead = text_bridge.TextRead;
                bridge->TextRelease = text_bridge.TextRelease;
                SDL_MemoryBarrierRelease();
                SDL_SetAtomicInt(&host_text_state, AMCL_TEXT_READY);
            } else {
                SDL_SetAtomicInt(&host_text_state, AMCL_TEXT_ABSENT);
            }
        }
        if (bridge->typed_available) {
            host_typed_attempts = 0;
            SDL_SetAtomicInt(&host_typed_state, AMCL_TYPED_READY);
        } else {
            host_typed_attempts = 1;
            SDL_SetAtomicInt(&host_typed_state, AMCL_TYPED_UNRESOLVED);
        }
        SDL_Log("openharmony: using host-provided input bridge (environment channel, attempt %d, typed=%s)",
                bridge->attempts, bridge->typed_available ? "yes" : "no");
        // Publish: all bridge stores above must be visible before any thread
        // can observe READY.
        SDL_MemoryBarrierRelease();
        SDL_SetAtomicInt(&host_bridge_state, AMCL_BRIDGE_READY);
        return bridge;
    }

    /* 新协议存在但损坏必须在真正调用者拒绝；不能只让parser返回false又走dlsym绕过。 */
    if (!OPENHARMONY_ValidateTouchFallback(bridge)) {
        SDL_LogError(SDL_LOG_CATEGORY_INPUT, "openharmony: malformed touch input descriptor; symbol fallback refused");
        SDL_SetAtomicInt(&host_bridge_state, AMCL_BRIDGE_ABSENT);
        return NULL;
    }

    // Fallbacks, kept for hosts that put their symbols in the global scope.
    // Never RTLD_NOW without RTLD_NOLOAD here -- see OPENHARMONY_HostSym().
    void *host_handle = dlopen("libglfw.so", RTLD_NOLOAD | RTLD_NOW);

    // Prefer the consumer cursor the host maintains for SDL. Falling back to the
    // LWJGL 2 cursor keeps older hosts working, but it is a fallback only: the
    // two consumers would then share overflow and reset state, and a version
    // switch could inherit the other backend's read position.
    bridge->NextEvent = (int (*)(int *, int *, int *, int *, int *))OPENHARMONY_HostSym(host_handle, "inputBridge_sdlNextEvent");
    if (!bridge->NextEvent) {
        bridge->NextEvent = (int (*)(int *, int *, int *, int *, int *))OPENHARMONY_HostSym(host_handle, "inputBridge_l2NextEvent");
    }
    bridge->SetActive = (void (*)(int))OPENHARMONY_HostSym(host_handle, "inputBridge_sdlSetActive");
    bridge->NotifyFramePresented = (void (*)(void))OPENHARMONY_HostSym(host_handle, "inputBridge_sdlNotifyFramePresented");
    bridge->SetGrabState = (void (*)(int))OPENHARMONY_HostSym(host_handle, "inputBridge_setGrabState");
    bridge->IsGrabbing = (bool (*)(void))OPENHARMONY_HostSym(host_handle, "inputBridge_isGrabbing");
    bridge->GetCursorSnapshot = (void (*)(double *, double *))OPENHARMONY_HostSym(host_handle, "inputBridge_sdlGetNonPhysicalCursorSnapshot");
    bridge->SetLookCursor = (void (*)(double, double))OPENHARMONY_HostSym(host_handle, "inputBridge_setLookCursor");

    if (host_handle) {
        // Drop our reference: RTLD_NOLOAD did not load anything, so this only
        // undoes the refcount bump. The resolved pointers stay valid because the
        // library is kept alive by whoever really loaded it.
        dlclose(host_handle);
    }

    // Require the full set. A partial bridge would inject input while getting
    // grab state wrong, which is worse than staying out of the way entirely.
    const bool resolved = (bridge->NextEvent != NULL) &&
                          (bridge->SetActive != NULL) &&
                          (bridge->NotifyFramePresented != NULL) &&
                          (bridge->SetGrabState != NULL) &&
                          (bridge->IsGrabbing != NULL) &&
                          (bridge->GetCursorSnapshot != NULL) &&
                          (bridge->SetLookCursor != NULL);

    if (resolved) {
        SDL_Log("openharmony: using host-provided input bridge (resolved on attempt %d, host module %s)",
                bridge->attempts, host_handle ? "found by name" : "in global scope");
        // Publish: same release/acquire pairing as the environment channel.
        SDL_MemoryBarrierRelease();
        SDL_SetAtomicInt(&host_bridge_state, AMCL_BRIDGE_READY);
        return bridge;
    }

    if (bridge->attempts >= AMCL_RESOLVE_ATTEMPTS) {
        // Say which parts were missing: "no bridge" and "a host that exports
        // four of the five" need different fixes.
        SDL_Log("openharmony: no host input bridge after %d attempts; input will come from XComponent callbacks only "
                "(handle=%s next=%s grab=%s isgrab=%s cursor=%s warp=%s)",
                bridge->attempts, host_handle ? "yes" : "no",
                bridge->NextEvent ? "ok" : "MISSING",
                bridge->SetGrabState ? "ok" : "MISSING",
                bridge->IsGrabbing ? "ok" : "MISSING",
                bridge->GetCursorSnapshot ? "ok" : "MISSING",
                bridge->SetLookCursor ? "ok" : "MISSING");
        SDL_SetAtomicInt(&host_bridge_state, AMCL_BRIDGE_ABSENT);
    } else {
        // Not this time; hand the UNRESOLVED state back so a later pump
        // (possibly on another thread) can try again.
        SDL_SetAtomicInt(&host_bridge_state, AMCL_BRIDGE_UNRESOLVED);
    }
    return NULL;
}

// ---------------------------------------------------------------------------
// GLFW key -> SDL_Scancode
// ---------------------------------------------------------------------------
// The host persists user-defined key bindings as GLFW key codes, so the
// mapping has to happen here rather than by changing the host's stored data.
// GLFW's key codes are a fixed part of its ABI, so a static table is safe.
static SDL_Scancode OPENHARMONY_ScancodeFromGlfwKey(int key)
{
    switch (key) {
    // Printable ASCII block (GLFW uses the ASCII value for these).
    case 32: return SDL_SCANCODE_SPACE;
    case 39: return SDL_SCANCODE_APOSTROPHE;
    case 44: return SDL_SCANCODE_COMMA;
    case 45: return SDL_SCANCODE_MINUS;
    case 46: return SDL_SCANCODE_PERIOD;
    case 47: return SDL_SCANCODE_SLASH;
    case 48: return SDL_SCANCODE_0;
    case 49: return SDL_SCANCODE_1;
    case 50: return SDL_SCANCODE_2;
    case 51: return SDL_SCANCODE_3;
    case 52: return SDL_SCANCODE_4;
    case 53: return SDL_SCANCODE_5;
    case 54: return SDL_SCANCODE_6;
    case 55: return SDL_SCANCODE_7;
    case 56: return SDL_SCANCODE_8;
    case 57: return SDL_SCANCODE_9;
    case 59: return SDL_SCANCODE_SEMICOLON;
    case 61: return SDL_SCANCODE_EQUALS;
    case 65: return SDL_SCANCODE_A;
    case 66: return SDL_SCANCODE_B;
    case 67: return SDL_SCANCODE_C;
    case 68: return SDL_SCANCODE_D;
    case 69: return SDL_SCANCODE_E;
    case 70: return SDL_SCANCODE_F;
    case 71: return SDL_SCANCODE_G;
    case 72: return SDL_SCANCODE_H;
    case 73: return SDL_SCANCODE_I;
    case 74: return SDL_SCANCODE_J;
    case 75: return SDL_SCANCODE_K;
    case 76: return SDL_SCANCODE_L;
    case 77: return SDL_SCANCODE_M;
    case 78: return SDL_SCANCODE_N;
    case 79: return SDL_SCANCODE_O;
    case 80: return SDL_SCANCODE_P;
    case 81: return SDL_SCANCODE_Q;
    case 82: return SDL_SCANCODE_R;
    case 83: return SDL_SCANCODE_S;
    case 84: return SDL_SCANCODE_T;
    case 85: return SDL_SCANCODE_U;
    case 86: return SDL_SCANCODE_V;
    case 87: return SDL_SCANCODE_W;
    case 88: return SDL_SCANCODE_X;
    case 89: return SDL_SCANCODE_Y;
    case 90: return SDL_SCANCODE_Z;
    case 91: return SDL_SCANCODE_LEFTBRACKET;
    case 92: return SDL_SCANCODE_BACKSLASH;
    case 93: return SDL_SCANCODE_RIGHTBRACKET;
    case 96: return SDL_SCANCODE_GRAVE;

    // Function / navigation block (GLFW_KEY_ESCAPE == 256 onward).
    case 256: return SDL_SCANCODE_ESCAPE;
    case 257: return SDL_SCANCODE_RETURN;
    case 258: return SDL_SCANCODE_TAB;
    case 259: return SDL_SCANCODE_BACKSPACE;
    case 260: return SDL_SCANCODE_INSERT;
    case 261: return SDL_SCANCODE_DELETE;
    case 262: return SDL_SCANCODE_RIGHT;
    case 263: return SDL_SCANCODE_LEFT;
    case 264: return SDL_SCANCODE_DOWN;
    case 265: return SDL_SCANCODE_UP;
    case 266: return SDL_SCANCODE_PAGEUP;
    case 267: return SDL_SCANCODE_PAGEDOWN;
    case 268: return SDL_SCANCODE_HOME;
    case 269: return SDL_SCANCODE_END;
    case 280: return SDL_SCANCODE_CAPSLOCK;
    case 281: return SDL_SCANCODE_SCROLLLOCK;
    case 282: return SDL_SCANCODE_NUMLOCKCLEAR;
    case 283: return SDL_SCANCODE_PRINTSCREEN;
    case 284: return SDL_SCANCODE_PAUSE;
    case 290: return SDL_SCANCODE_F1;
    case 291: return SDL_SCANCODE_F2;
    case 292: return SDL_SCANCODE_F3;
    case 293: return SDL_SCANCODE_F4;
    case 294: return SDL_SCANCODE_F5;
    case 295: return SDL_SCANCODE_F6;
    case 296: return SDL_SCANCODE_F7;
    case 297: return SDL_SCANCODE_F8;
    case 298: return SDL_SCANCODE_F9;
    case 299: return SDL_SCANCODE_F10;
    case 300: return SDL_SCANCODE_F11;
    case 301: return SDL_SCANCODE_F12;

    // Keypad.
    case 320: return SDL_SCANCODE_KP_0;
    case 321: return SDL_SCANCODE_KP_1;
    case 322: return SDL_SCANCODE_KP_2;
    case 323: return SDL_SCANCODE_KP_3;
    case 324: return SDL_SCANCODE_KP_4;
    case 325: return SDL_SCANCODE_KP_5;
    case 326: return SDL_SCANCODE_KP_6;
    case 327: return SDL_SCANCODE_KP_7;
    case 328: return SDL_SCANCODE_KP_8;
    case 329: return SDL_SCANCODE_KP_9;
    case 330: return SDL_SCANCODE_KP_PERIOD;
    case 331: return SDL_SCANCODE_KP_DIVIDE;
    case 332: return SDL_SCANCODE_KP_MULTIPLY;
    case 333: return SDL_SCANCODE_KP_MINUS;
    case 334: return SDL_SCANCODE_KP_PLUS;
    case 335: return SDL_SCANCODE_KP_ENTER;
    case 336: return SDL_SCANCODE_KP_EQUALS;

    // Modifiers.
    case 340: return SDL_SCANCODE_LSHIFT;
    case 341: return SDL_SCANCODE_LCTRL;
    case 342: return SDL_SCANCODE_LALT;
    case 343: return SDL_SCANCODE_LGUI;
    case 344: return SDL_SCANCODE_RSHIFT;
    case 345: return SDL_SCANCODE_RCTRL;
    case 346: return SDL_SCANCODE_RALT;
    case 347: return SDL_SCANCODE_RGUI;
    case 348: return SDL_SCANCODE_APPLICATION;

    default: return SDL_SCANCODE_UNKNOWN;
    }
}

static Uint8 OPENHARMONY_ButtonFromGlfwButton(int button)
{
    switch (button) {
    case 0: return SDL_BUTTON_LEFT;
    case 1: return SDL_BUTTON_RIGHT;
    case 2: return SDL_BUTTON_MIDDLE;
    case 3: return SDL_BUTTON_X1;
    case 4: return SDL_BUTTON_X2;
    default: return (Uint8)(button + 1);
    }
}

// ---------------------------------------------------------------------------
// Cursor / look forwarding
// ---------------------------------------------------------------------------
/* 实体 typed relative 仍须真实 capture 授予；这不是触控/手柄虚拟 look 的资格代理，
 * 后者由不可变 prefix 的实际 Core/resource/逻辑模式验证。 */
static bool OPENHARMONY_TypedRelativeCaptureGranted(void)
{
    return host_capture_requested && host_capture_active;
}

/* 菜单绝对快照仍由宿主拥有；grabbed 的视角只来自原序号处不可变 1020 prefix。
 * 模式翻转只清菜单 baseline，不把未来累计视角混入动作前缀，也不重复发一次运动。 */
static void OPENHARMONY_PumpHostCursor(OPENHARMONY_HostBridge *bridge, bool typed_relative_owner)
{
    if (!bridge || !bridge->GetCursorSnapshot || !bridge->IsGrabbing) return;
    SDL_Window *input_window = OPENHARMONY_AMCL_GetInputWindow();
    if (!input_window) return;
    const SDL_WindowID input_window_id = input_window->id;
    const bool grabbing = bridge->IsGrabbing();
    if (grabbing != host_last_grabbing) {
        host_last_grabbing = grabbing;
        host_baseline_valid = false;
    }
    (void)typed_relative_owner;
    if (grabbing) return;
    /* 成对读取菜单位置，翻转后第一份只建基线。SDK 绝对坐标、focus 与约束仍走原入口。 */
    double x = 0.0, y = 0.0;
    bridge->GetCursorSnapshot(&x, &y);
    if (!host_baseline_valid) {
        host_baseline_valid = true;
        host_last_x = x;
        host_last_y = y;
        return;
    }
    if ((x != host_last_x) || (y != host_last_y)) {
        host_last_x = x;
        host_last_y = y;
        input_window = OPENHARMONY_AMCL_GetLiveInputWindow(input_window_id);
        if (!input_window) return;
        SDL_SendMouseMotion(0, input_window, SDL_DEFAULT_MOUSE_ID, false, (float)x, (float)y);
    }
}

// Send a release for every mouse button SDL currently believes is down.
//
// Note for anyone looking for SDL_ResetMouse(): it exists in SDL_mouse.c but is
// wrapped in `#if 0` with an explicit request from upstream to leave it alone
// until Wayland needs it, so it is unavailable here. Walking the public button
// mask does the same job for our purposes without touching core SDL.
static void OPENHARMONY_ReleaseHeldMouseButtons(bool teardown,
                                                 SDL_WindowID requested_id, Uint8 plane_mask)
{
    SDL_Window *input_window = requested_id
                                   ? SDL_GetWindowFromID(requested_id)
                                   : OPENHARMONY_AMCL_GetInputWindow();
    if (input_window && (!input_window->internal ||
                         input_window->internal->role !=
                             OPENHARMONY_WINDOW_PRESENTED)) {
        input_window = NULL;
    }
    if (!input_window) {
        // 没有合法事件目标时不能回调旧窗口，但已注入的轮询位不能跨代残留。
        SDL_Mouse *mouse = SDL_GetMouse();
        for (int i = 0; mouse && i < mouse->num_sources; ++i) {
            const Uint8 plane = mouse->sources[i].mouseID == SDL_DEFAULT_MOUSE_ID ? 1 : 2;
            if (plane_mask & plane) mouse->sources[i].buttonstate = 0;
        }
        return;
    }
    if (input_window->internal &&
        input_window->internal->surface_state ==
            OPENHARMONY_SURFACE_DESTROYING) {
        /* SDL_DestroyWindow is already in its one-way teardown transaction;
         * dispatching synchronous button-up events here would let a watcher
         * re-enter that same object.  Clear the per-source state directly;
         * the window cannot be observed by the next generation. */
        SDL_Mouse *mouse = SDL_GetMouse();
        if (mouse && mouse->sources) {
            for (int i = 0; i < mouse->num_sources; ++i) {
                mouse->sources[i].buttonstate = 0;
            }
        }
        return;
    }
    const SDL_WindowID input_window_id = input_window->id;
    typedef struct
    {
        SDL_MouseID mouse_id;
        SDL_MouseButtonFlags held;
    } OPENHARMONY_HeldMouseSource;

    SDL_Mouse *mouse = SDL_GetMouse();
    const int source_count = mouse ? mouse->num_sources : 0;
    OPENHARMONY_HeldMouseSource *held_sources = source_count > 0
        ? (OPENHARMONY_HeldMouseSource *)SDL_malloc(
              (size_t)source_count * sizeof(*held_sources))
        : NULL;
    if (source_count > 0 && !held_sources) {
        /* A reset must still make internal polling fail-safe under OOM. Event
         * watchers cannot be called safely without a stable source snapshot. */
        SDL_LogError(SDL_LOG_CATEGORY_INPUT,
                     "openharmony: mouse reset snapshot allocation failed; clearing %d source states",
                     source_count);
        for (int source_index = 0; source_index < source_count; ++source_index) {
            if (plane_mask & (mouse->sources[source_index].mouseID == SDL_DEFAULT_MOUSE_ID ? 1 : 2))
                mouse->sources[source_index].buttonstate = 0;
        }
        return;
    }
    for (int source_index = 0; source_index < source_count; ++source_index) {
        held_sources[source_index].mouse_id = mouse->sources[source_index].mouseID;
        const Uint8 source_plane = mouse->sources[source_index].mouseID == SDL_DEFAULT_MOUSE_ID ? 1 : 2;
        held_sources[source_index].held = (plane_mask & source_plane)
            ? mouse->sources[source_index].buttonstate : 0;
    }

    /* SDL event watchers run synchronously from SDL_SendMouseButton.  Mark
     * this short release transaction as one-way teardown so a watcher cannot
     * recursively free the same SDL_Window while the outer lifecycle edge is
     * still unwinding.  Restore the flag only if the object remains live. */
    const bool was_destroying = input_window->is_destroying;
    if (teardown) {
        input_window->is_destroying = true;
    }

    bool window_lost = false;
    for (int source_index = 0; source_index < source_count; ++source_index) {
        for (int button = SDL_BUTTON_LEFT; button <= SDL_BUTTON_X2; ++button) {
            if (!(held_sources[source_index].held & SDL_BUTTON_MASK(button))) {
                continue;
            }
            input_window = OPENHARMONY_AMCL_GetLiveInputWindowForTeardown(
                input_window_id);
            if (!input_window) {
                window_lost = true;
                break;
            }
            /* A synchronous watcher may remove a source after an earlier UP.
             * Reconfirm this exact id still owns the bit so SDL's compatibility
             * fallback cannot release the same button from a different mouse. */
            bool still_held = false;
            mouse = SDL_GetMouse();
            for (int live_index = 0; mouse && live_index < mouse->num_sources;
                 ++live_index) {
                if (mouse->sources[live_index].mouseID ==
                        held_sources[source_index].mouse_id &&
                    (mouse->sources[live_index].buttonstate &
                     SDL_BUTTON_MASK(button)) != 0u) {
                    still_held = true;
                    break;
                }
            }
            if (!still_held) {
                continue;
            }
            /* During a lifecycle teardown do not hand the retiring window
             * back to SDL's post-release focus machinery. */
            SDL_SendMouseButton(0, teardown ? NULL : input_window,
                                held_sources[source_index].mouse_id,
                                (Uint8)button, false);
        }
        if (window_lost) {
            break;
        }
    }
    if (window_lost) {
        mouse = SDL_GetMouse();
        for (int live_index = 0; mouse && live_index < mouse->num_sources;
             ++live_index) {
            mouse->sources[live_index].buttonstate = 0;
        }
    }
    SDL_free(held_sources);
    SDL_Window *live_window = SDL_GetWindowFromID(input_window_id);
    if (teardown && live_window && !was_destroying) {
        live_window->is_destroying = false;
    }
}

static void OPENHARMONY_RetireControls(Uint8 mask, Uint64 device, bool only_device, bool teardown);
/* SDL video寿命结束后不能复用旧consumer/线程；只关闭本consumer，不卸载借出的neutral owner。 */
static void OPENHARMONY_CloseControl(void)
{
    if (host_look_port && host_control_consumer) {
        (void)host_look_port->setBackendActive(AMCL_BACKEND_ID_SDL3, 0);
        host_look_port->closeConsumer(host_control_consumer);
    }
    if (host_control_port && host_control_consumer) host_control_port->close(host_control_consumer);
    host_control_consumer = 0;
    host_control_target = 0;
    host_control_thread_valid = false;
}
/* 在实际SDL窗口/消费线程内取得共享端口；坏描述符与未准备都不消费输入环。
 * target改变只由真实pump确认，旧绑定缓存的清理由既有窗口失活事务完成。 */
static bool OPENHARMONY_ControlReady(SDL_WindowID target)
{
    SDL_Window *window = OPENHARMONY_AMCL_GetInputWindow();
    if (!target || !window || window->id != target || !OPENHARMONY_AMCL_GetLiveInputWindow(target)) return false;
    if (host_control_thread_valid && host_control_thread != SDL_GetCurrentThreadID()) return false;
    if (!host_control_port) {
        /* SDK自身隐藏锚验证在实际consumer namespace执行；这里只借唯一Core，不另载库。 */
        if (!SDL_AMCL_ValidateInputRuntimeV1(true)) return false;
        if (amclControlDeliveryResolveV1(&host_control_port) < 0) return false;
    }
    if (!host_control_consumer) {
        if (host_control_port->open(AMCL_BACKEND_ID_SDL3, target, &host_control_consumer) < 0) return false;
        host_control_thread = SDL_GetCurrentThreadID();
        host_control_thread_valid = true;
    } else if (host_control_target != target) {
        /* 旧窗口释放可能因watcher换窗而无可发目标。先清其真实ABI缓存，再绑定新目标；
         * 新target不能借旧keystate/buttonstate把首Down变成repeat或吞掉按钮。 */
        OPENHARMONY_RetireControls(3, 0, false, true);
        if (host_control_port->bindTarget(host_control_consumer, target) < 0) return false;
    }
    host_control_target = target;
    /* 激活/换 target/模式重锚借真正 SDL 缓存作为基线；同一 activation 下 owner 幂等，
     * 不用最新宿主累计重算历史。内部读取不是公开 getter，不记游戏实际轮询。 */
    if (!host_look_port && amclLookExecutionResolveV1(&host_look_port) < 0) return false;
    if (!host_latency_attempted) {
        host_latency_attempted = true;
        (void)amclInputLatencyResolveV2(host_look_port, host_control_port, &host_latency_port);
    }
    SDL_Mouse *mouse = SDL_GetMouse();
    const double basis_x = mouse->x, basis_y = mouse->y;
    /* 先核实际 control 身份，再公告 look 出口活跃，最后以同一实际基线重锚新的 look epoch。
     * active 翻转使旧票退休；三步间新到 token 保守丢弃，绝不把它宣称为已缓存。 */
    if (host_look_port->bindConsumer(host_control_consumer, basis_x, basis_y) < 0 ||
        host_look_port->setBackendActive(AMCL_BACKEND_ID_SDL3, 1) < 0) return false;
    return host_look_port->bindConsumer(host_control_consumer, basis_x, basis_y) == 0;
}

/* 栈上下文冻结原ticket/target与teardown权限。同步SDK hook只复核，不重claim/重绑定。 */
typedef struct OPENHARMONY_ControlContext {
    const AmclControlDeliveryPortV1 *port;
    AmclControlEmissionV1 emission;
    bool teardown;
    bool cacheOnly;
} OPENHARMONY_ControlContext;
static bool OPENHARMONY_ControlCurrent(void *value)
{
    OPENHARMONY_ControlContext *context = (OPENHARMONY_ControlContext *)value;
    if (!context || !host_control_thread_valid || host_control_thread != SDL_GetCurrentThreadID() ||
        context->emission.consumer != host_control_consumer || context->emission.target != host_control_target ||
        context->port->validate(&context->emission) != AMCL_CONTROL_EDGE) return false;
    /* 无目标终局只许可old UP缓存清理，不允许Down/repeat或任何旧窗口事件。 */
    if (context->cacheOnly) return context->teardown && context->emission.action == AMCL_CONTROL_UP;
    SDL_Window *window = context->teardown
        ? OPENHARMONY_AMCL_GetLiveInputWindowForTeardown((SDL_WindowID)context->emission.target)
        : OPENHARMONY_AMCL_GetLiveInputWindow((SDL_WindowID)context->emission.target);
    SDL_Window *input = OPENHARMONY_AMCL_GetInputWindow();
    return window && input && input->id == context->emission.target;
}
static void OPENHARMONY_ControlCacheApplied(void *value)
{
    OPENHARMONY_ControlContext *context = (OPENHARMONY_ControlContext *)value;
    (void)context->port->complete(&context->emission, AMCL_CONTROL_STATE_ONLY);
}

/* claim仅表示进入SDK围栏；缓存写点先phase0，真实SDL_PushEvent返回true才phase2。
 * filter拒绝/事件disabled仍可能改变真实缓存，因此以STATE_FINAL完成，绝不称游戏已读取。 */
static void OPENHARMONY_DeliverControlScoped(const AmclControlEmissionV1 *emission, Uint64 time, bool teardown,
                                               const SDL_AMCL_InputReceipt *textScope)
{
    if (!host_control_port || !emission) return;
    SDL_Window *input = OPENHARMONY_AMCL_GetInputWindow();
    /* 已接纳的旧IME DOWN可能写过SDL缓存。对应UP只清缓存，不交付给新的文本需求。 */
    const bool stale_text = textScope && !SDL_AMCL_TextDemandCurrent(&textScope->textDemand);
    const bool cache_only = emission->action == AMCL_CONTROL_UP &&
        (stale_text || !input || input->id != emission->target ||
         !OPENHARMONY_AMCL_GetLiveInputWindowForTeardown((SDL_WindowID)emission->target));
    OPENHARMONY_ControlContext context = { host_control_port, *emission, teardown || cache_only, cache_only };
    if (!OPENHARMONY_ControlCurrent(&context) || context.port->claim(emission) != AMCL_CONTROL_EDGE) return;
    SDL_AMCL_InputReceipt receipt = { &context, OPENHARMONY_ControlCurrent,
        OPENHARMONY_ControlCacheApplied, (SDL_WindowID)emission->target, cache_only, false, false, { 0, NULL } };
    if (textScope && !cache_only) receipt.textDemand = textScope->textDemand;
    /* SDK的filter/watchers可以读cache与Poll；原始来源pull不能在当前交接未结束时嵌套。 */
    ++host_control_dispatch_depth;
    if (emission->kind == AMCL_CONTROL_KEY) {
        (void)SDL_SendKeyboardKeyWithReceipt(time, SDL_DEFAULT_KEYBOARD_ID, emission->scanCode,
            (SDL_Scancode)emission->code, emission->action != AMCL_CONTROL_UP, &receipt);
    } else {
        SDL_Window *window = teardown ? OPENHARMONY_AMCL_GetLiveInputWindowForTeardown(receipt.target)
            : OPENHARMONY_AMCL_GetLiveInputWindow(receipt.target);
        if (window || cache_only) SDL_SendMouseButtonWithReceipt(time, cache_only ? NULL : window, SDL_DEFAULT_MOUSE_ID,
            (Uint8)emission->code, emission->action != AMCL_CONTROL_UP, &receipt);
    }
    --host_control_dispatch_depth;
    (void)context.port->complete(emission, receipt.posted ? AMCL_CONTROL_PULL_COMMITTED :
        (receipt.cached ? AMCL_CONTROL_STATE_FINAL : AMCL_CONTROL_DISCARDED));
}

static void OPENHARMONY_DeliverControl(const AmclControlEmissionV1 *emission, Uint64 time, bool teardown)
{
    OPENHARMONY_DeliverControlScoped(emission, time, teardown, NULL);
}

/* 仅翻译上游来源身份与SDL码值，不保存plane集合。键盘typed已是Core汇总，按钮保留设备owner。 */
static void OPENHARMONY_SendKeyFromPlaneScoped(Uint8 plane, Uint64 time, int raw, SDL_Scancode key, int action,
                                               const SDL_AMCL_InputReceipt *textScope)
{
    SDL_Window *window = OPENHARMONY_AMCL_GetInputWindow();
    if ((plane != 1 && plane != 2) || key <= SDL_SCANCODE_UNKNOWN || key >= SDL_SCANCODE_COUNT ||
        !window || !OPENHARMONY_ControlReady(window->id) ||
        (textScope && action != AMCL_CONTROL_UP && !SDL_AMCL_TextDemandCurrent(&textScope->textDemand))) return;
    AmclControlEmissionV1 emission;
    const int status = host_control_port->apply(host_control_consumer, plane == 1 ? AMCL_CONTROL_LEGACY : AMCL_CONTROL_TYPED,
        0, AMCL_CONTROL_KEY, key, raw, action, &emission);
    if (status == AMCL_CONTROL_PRESSURE) SDL_LogWarn(SDL_LOG_CATEGORY_INPUT, "openharmony: control key pressure consumer=%llu", (unsigned long long)host_control_consumer);
    if (status == AMCL_CONTROL_EDGE) {
        OPENHARMONY_DeliverControlScoped(&emission, time, false, textScope);
    }
}
static void OPENHARMONY_SendKeyFromPlane(Uint8 plane, Uint64 time, int raw, SDL_Scancode key, int action)
{
    OPENHARMONY_SendKeyFromPlaneScoped(plane, time, raw, key, action, NULL);
}
static void OPENHARMONY_SendButtonFromPlane(Uint8 plane, Uint64 device, Uint64 time,
    SDL_Window *window, Uint8 button, bool down)
{
    if ((plane != 1 && plane != 2) || !window || button < SDL_BUTTON_LEFT || button > SDL_BUTTON_X2 ||
        !OPENHARMONY_ControlReady(window->id)) return;
    /* 原生鼠标与触摸镜像允许 device=0。编号缺失不代表非法按钮。
     * 与 Core 一致，把这一组按键放在 typed 的匿名贡献中，已知鼠标仍逐设备持有。
     * 不能编造真实设备号，也不能借 legacy 的 owner，否则同码松开和热拔除会互相干扰。 */
    const Uint32 owner_class = plane == 1 ? AMCL_CONTROL_LEGACY :
        (device ? AMCL_CONTROL_TYPED_DEVICE : AMCL_CONTROL_TYPED);
    AmclControlEmissionV1 emission;
    const int status = host_control_port->apply(host_control_consumer, owner_class,
        plane == 1 ? 0 : device, AMCL_CONTROL_BUTTON, button, 0, down ? AMCL_CONTROL_DOWN : AMCL_CONTROL_UP,
        &emission);
    if (status == AMCL_CONTROL_PRESSURE) SDL_LogWarn(SDL_LOG_CATEGORY_INPUT, "openharmony: control button pressure consumer=%llu", (unsigned long long)host_control_consumer);
    if (status == AMCL_CONTROL_EDGE) OPENHARMONY_DeliverControl(&emission, time, false);
}

/* 每个生命周期事实一次原子摘掉整批旧贡献，逐ticket输出时再核重入后的新贡献与原窗口。
 * mask仍按旧plane接口传1/2/3；转换成neutral class mask，不能顺序退休键盘/鼠标而误删新owner。 */
static void OPENHARMONY_RetireControls(Uint8 mask, Uint64 device, bool only_device, bool teardown)
{
    if (!host_control_port || !host_control_consumer || !host_control_thread_valid ||
        host_control_thread != SDL_GetCurrentThreadID()) return;
    const Uint32 classes = mask == 1 ? AMCL_CONTROL_MASK_LEGACY :
        (mask == 2 ? AMCL_CONTROL_MASK_TYPED : AMCL_CONTROL_MASK_ALL);
    const int status = host_control_port->retire(host_control_consumer, classes, device, only_device ? 1 : 0);
    if (status < 0) {
        SDL_LogWarn(SDL_LOG_CATEGORY_INPUT, "openharmony: control retirement rejected status=%d consumer=%llu", status, (unsigned long long)host_control_consumer);
        return;
    }
    AmclControlEmissionV1 emission;
    while (host_control_port->nextRetired(host_control_consumer, &emission) == AMCL_CONTROL_EDGE) {
        OPENHARMONY_DeliverControl(&emission, 0, teardown);
    }
}

/* 只在真实公开getter已读取SDK状态后调用；每次getter一次锁，不推进owner/事件。 */
void SDL_AMCL_ObserveKeyboardPoll(const bool *states, int count)
{
    if (!host_control_port || !host_control_consumer || !states || count != SDL_SCANCODE_COUNT) return;
    Uint8 actual[SDL_SCANCODE_COUNT];
    for (int i = 0; i < count; ++i) actual[i] = states[i] ? 1 : 0;
    (void)host_control_port->observePollView(host_control_consumer, AMCL_CONTROL_KEY, actual, (Uint32)count);
}
void SDL_AMCL_ObserveMousePoll(SDL_MouseButtonFlags state)
{
    if (!host_control_port || !host_control_consumer) return;
    Uint8 actual[SDL_BUTTON_X2 + 1] = { 0 };
    for (int i = SDL_BUTTON_LEFT; i <= SDL_BUTTON_X2; ++i) actual[i] = (state & SDL_BUTTON_MASK(i)) ? 1 : 0;
    (void)host_control_port->observePollView(host_control_consumer, AMCL_CONTROL_BUTTON, actual, SDL_BUTTON_X2 + 1);
}

/* prefix 执行上下文只冻结一次原票。任何同步 SDL hook 换 target、退休 Core/resource
 * 或停源，后续 SDK 写/ADD 都须继续验证原票，不能重新绑定当前窗口放行旧运动。 */
typedef struct OPENHARMONY_LookContext {
    const AmclLookExecutionPortV1 *port;
    AmclLookEmissionV1 emission;
    /* 原 prepare 生成的同一票及本次调用前捕获的可选 owner；同步 SDK hook 不重绑。 */
    const AmclInputLatencyPortV2 *latency;
    AmclInputLatencyV1 observation;
} OPENHARMONY_LookContext;
static bool OPENHARMONY_LookCurrent(void *value)
{
    OPENHARMONY_LookContext *context = (OPENHARMONY_LookContext *)value;
    if (!context || !host_control_thread_valid || host_control_thread != SDL_GetCurrentThreadID() ||
        context->emission.consumer != host_control_consumer || context->emission.target != host_control_target ||
        context->port->validate(&context->emission) != AMCL_LOOK_PREFIX_READY) return false;
    SDL_Window *input = OPENHARMONY_AMCL_GetInputWindow();
    return input && input->id == context->emission.target &&
        OPENHARMONY_AMCL_GetLiveInputWindow((SDL_WindowID)context->emission.target);
}
static void OPENHARMONY_LookCacheApplied(void *value)
{
    OPENHARMONY_LookContext *context = (OPENHARMONY_LookContext *)value;
    if (context->latency && context->latency->pid == amclInputLatencyClientPidV2())
        context->latency->note(AMCL_ILAT_CACHE, AMCL_BACKEND_ID_SDL3,
            AMCL_ILAT_ENDPOINT_SDL_QUEUE_ADD, &context->observation);
    (void)context->port->complete(&context->emission, AMCL_CONTROL_STATE_ONLY);
}
/* 运输只携 opaque token。SDL 只转换可表示的 float 增量与真实 SDK 边缘，不能把加工的
 * virtual counts 写成 public raw。队列过滤/disabled 不撤已应用运动，也不假称 ADD。 */
static void OPENHARMONY_DeliverLookForMouse(Uint64 token, SDL_MouseID mouse_id, Uint64 timestamp)
{
    if (!token || !host_look_port || !host_control_consumer) return;
    /* 停源可能发生在 prepare 与真实 cache 之间；最多一次重取同 token 的仍活动兄弟贡献。
     * 已写 cache 的运动绝不重试/回滚；target/resource 退休则 prepare/current 仍然拒绝。 */
    for (int attempt = 0; attempt < 2; ++attempt) {
        AmclLookEmissionV1 emission;
        if (host_look_port->prepare(host_control_consumer, token, &emission) != AMCL_LOOK_PREFIX_READY) break;
        OPENHARMONY_LookContext context = { host_look_port, emission, host_latency_port, { 0 } };
        context.observation.prefix = emission.prefix; context.observation.consumer = emission.consumer;
        context.observation.activation = emission.activation; context.observation.target = emission.target;
        context.observation.ticket = emission.ticket;
        if (context.port->claim(&emission) != AMCL_LOOK_PREFIX_READY) {
            (void)context.port->complete(&emission, AMCL_CONTROL_DISCARDED);
            continue;
        }
        const float dx = (float)emission.dx, dy = (float)emission.dy;
        if (!isfinite(dx) || !isfinite(dy)) {
            (void)context.port->complete(&emission, AMCL_CONTROL_DISCARDED);
            break;
        }
        if (!OPENHARMONY_LookCurrent(&context)) {
            (void)context.port->complete(&emission, AMCL_CONTROL_DISCARDED);
            continue;
        }
        SDL_AMCL_InputReceipt receipt = { &context, OPENHARMONY_LookCurrent,
            OPENHARMONY_LookCacheApplied, (SDL_WindowID)emission.target, false, false, false };
        ++host_control_dispatch_depth;
        SDL_Window *window = OPENHARMONY_AMCL_GetLiveInputWindow(receipt.target);
        if (window) SDL_SendMouseMotionWithReceipt(timestamp, window, mouse_id, true, dx, dy, &receipt);
        --host_control_dispatch_depth;
        /* posted 只表示真正 SDK ADD 成功；此钟位于原 SendMouseMotionWithReceipt 返回后，
         * 是 ADD 成功回执的 Native 观察边界，不是 SDL_PollEvent/game ACK 或精确 ADD 语句钟。
         * note 忙丢时另以同票 finish 确认终态；finish 不补钟，业务 complete 仍走原时机。 */
        if (context.latency && context.latency->pid == amclInputLatencyClientPidV2()) {
            if (receipt.posted) {
                context.latency->note(AMCL_ILAT_RETURN, AMCL_BACKEND_ID_SDL3,
                    AMCL_ILAT_ENDPOINT_SDL_QUEUE_ADD, &context.observation);
                context.latency->finish(AMCL_BACKEND_ID_SDL3, AMCL_ILAT_ENDPOINT_SDL_QUEUE_ADD,
                    &context.observation, AMCL_ILAT_SDL_QUEUE_COMMITTED);
            } else {
                context.latency->finish(AMCL_BACKEND_ID_SDL3, AMCL_ILAT_ENDPOINT_SDL_QUEUE_ADD,
                    &context.observation, receipt.cached ? AMCL_ILAT_NO_CALLBACK : AMCL_ILAT_REJECTED);
            }
        }
        (void)context.port->complete(&emission, receipt.posted ? AMCL_CONTROL_PULL_COMMITTED :
            (receipt.cached ? AMCL_CONTROL_STATE_FINAL : AMCL_CONTROL_DISCARDED));
        if (receipt.cached) return;
    }
    (void)host_look_port->abandonPrefix(host_control_consumer, token);
}
/* 五整数虚拟 prefix 使用原默认逻辑指针；实体 typed 边缘必须另传其真实 device MouseID，
 * 不能因为两条运动共用 neutral 数学/执行协议就把硬件来源身份也折成默认指针。 */
static void OPENHARMONY_DeliverLook(Uint64 token)
{
    OPENHARMONY_DeliverLookForMouse(token, SDL_DEFAULT_MOUSE_ID, 0);
}
/* 仅真实公开坐标 getter 已读 SDK 数据之后调用。这里只记合法读取事实，不要求 neutral
 * processed-count cursor 等于 SDK 经变换/约束的坐标，更不声明游戏 camera/attack 已采纳。 */
void SDL_AMCL_ObserveLookPoll(double x, double y)
{
    if (host_look_port && host_control_consumer)
        (void)host_look_port->observePoll(host_control_consumer, x, y);
}

// ---------------------------------------------------------------------------
// Discrete events
// ---------------------------------------------------------------------------
typedef struct OPENHARMONY_MenuMotion {
    OPENHARMONY_HostBridge *bridge;
    SDL_WindowID window;
    Uint64 generation;
    Uint64 mode_epoch;
    double x, y;
} OPENHARMONY_MenuMotion;

static bool OPENHARMONY_MenuMotionCurrent(void *userdata)
{
    OPENHARMONY_MenuMotion *motion = userdata;
    SDL_Window *window = OPENHARMONY_AMCL_GetLiveInputWindow(motion->window);
    return window && window == SDL_GetMouseFocus() && window->internal &&
        window->internal->amcl_generation == motion->generation && host_menu_mode_epoch == motion->mode_epoch &&
        !motion->bridge->IsGrabbing();
}

static void OPENHARMONY_MenuMotionCached(void *userdata)
{
    OPENHARMONY_MenuMotion *motion = userdata;
    host_last_x = motion->x;
    host_last_y = motion->y;
    host_baseline_valid = true;
}

static void OPENHARMONY_SendCarriedMotion(OPENHARMONY_HostBridge *bridge, SDL_Window *window,
                                         double x, double y, bool warp)
{
    OPENHARMONY_MenuMotion motion = {bridge, window->id, window->internal->amcl_generation, host_menu_mode_epoch, x, y};
    SDL_AMCL_InputReceipt receipt = {&motion, OPENHARMONY_MenuMotionCurrent, OPENHARMONY_MenuMotionCached, window->id};
    if (!OPENHARMONY_MenuMotionCurrent(&motion)) return;
    if (warp) SDL_GetMouse()->has_position = false;
    receipt.carriedMenuMotion = true;
    host_menu_warp_dispatching = warp;
    SDL_SendMouseMotionWithReceipt(0, window, SDL_DEFAULT_MOUSE_ID, false, (float)x, (float)y, &receipt);
    host_menu_warp_dispatching = false;
}

static void OPENHARMONY_PumpHostEvents(OPENHARMONY_HostBridge *bridge)
{
    if (!bridge || !bridge->NextEvent) {
        return; // same defensive rule as OPENHARMONY_PumpHostCursor()
    }
    SDL_Window *input_window = OPENHARMONY_AMCL_GetInputWindow();
    if (!input_window) {
        return;
    }
    const SDL_WindowID input_window_id = input_window->id;
    /* 生命周期drain也先核同一端口/线程，不能绕过ordered入口提前取源。 */
    if (host_control_dispatch_depth || !OPENHARMONY_ControlReady(input_window_id)) return;

    int budget = bridge->pump_budget > 0 ? bridge->pump_budget : AMCL_PUMP_BUDGET;
    int type = 0, i1 = 0, i2 = 0, i3 = 0, i4 = 0;

    while ((budget-- > 0) && (bridge->LegacyNextThrough
        ? bridge->LegacyNextThrough(&type, &i1, &i2, &i3, &i4, bridge->pump_order_limit)
        : bridge->NextEvent(&type, &i1, &i2, &i3, &i4))) {
        bridge->pump_did_read = true;
        input_window = OPENHARMONY_AMCL_GetLiveInputWindow(input_window_id);
        if (!input_window) {
            return;
        }
        switch (type) {
        case 1020: {
            /* 五整数前缀冻结：i1/i2 是 token 的低/高 32 位，保留位损坏就拒绝。 */
            const Uint64 token = (Uint64)(Uint32)i1 | ((Uint64)(Uint32)i2 << 32);
            if (i3 == 0 && i4 == 0) {
                OPENHARMONY_DeliverLook(token);
            } else if (host_look_port && host_control_consumer) {
                /* 损坏运输不触碰缓存，但要终结仅此接收者的保留，避免 prefix 池滞留。 */
                (void)host_look_port->abandonPrefix(host_control_consumer, token);
            }
            break;
        }
        case AMCL_EVENT_CARRIED_WARP:
        case AMCL_EVENT_CARRIED_MOTION:
        case AMCL_EVENT_CURSOR_POSITION: {
            const int words[4] = {i1, i2, i3, i4};
            double x = 0.0, y = 0.0;
            SDL_memcpy(&x, words, sizeof(x));
            SDL_memcpy(&y, words + 2, sizeof(y));
            if (!isfinite(x) || !isfinite(y) || bridge->IsGrabbing()) break;
            if (type == AMCL_EVENT_CURSOR_POSITION) {
                SDL_SendMouseMotion(0, input_window, SDL_DEFAULT_MOUSE_ID, false, (float)x, (float)y);
            } else {
                OPENHARMONY_SendCarriedMotion(bridge, input_window, x, y, type == AMCL_EVENT_CARRIED_WARP);
            }
            break;
        }
        case AMCL_EVENT_KEY: {
            const SDL_Scancode scancode = OPENHARMONY_ScancodeFromGlfwKey(i1);
            if (scancode != SDL_SCANCODE_UNKNOWN) {
                // i2 carries the host's scancode, which is what SDL wants as
                // the raw code; fall back to the key itself when absent.
                const int rawcode = i2 ? i2 : i1;
                OPENHARMONY_SendKeyFromPlane(1, 0, rawcode, scancode, i3);
            }
            break;
        }

        case AMCL_EVENT_CHAR:
        case AMCL_EVENT_CHAR_MODS: {
            // i1 is a Unicode code point; SDL_SendKeyboardText wants UTF-8.
            char utf8[5];
            char *end = SDL_UCS4ToUTF8((Uint32)i1, utf8);
            *end = '\0';
            if (utf8[0]) {
                SDL_SendKeyboardText(utf8);
            }
            break;
        }

        case AMCL_EVENT_MOUSE_BUTTON:
            if (input_window) {
                OPENHARMONY_SendButtonFromPlane(1, 0, 0, input_window,
                                                OPENHARMONY_ButtonFromGlfwButton(i1),
                                                i2 != AMCL_GLFW_RELEASE);
            }
            break;

        case AMCL_EVENT_SCROLL:
            if (input_window) {
                SDL_SendMouseWheel(0, input_window, SDL_DEFAULT_MOUSE_ID,
                                   (float)i1, (float)i2, SDL_MOUSEWHEEL_NORMAL);
            }
            break;

        case AMCL_EVENT_INPUT_RESET:
            // legacy通道恢复仅清自身键盘/鼠标来源，不影响仍持有的实体typed输入。
            OPENHARMONY_RetireControls(1, 0, false, false);
            host_baseline_valid = false;
            break;

        default:
            break;  // unknown host event; ignore rather than guess.
        }
    }
}

// ---------------------------------------------------------------------------
// Already-SDL-encoded events
// ---------------------------------------------------------------------------
// No key/button translation happens here: `code` is a SDL_Scancode for keys and
// a SDL_BUTTON_* for buttons, because the host mapped raw OpenHarmony identity
// straight to SDL's encoding. That is the whole point of this channel -- the
// legacy path below has to run OPENHARMONY_ScancodeFromGlfwKey, which means the
// same key was translated twice and the platform's own scan code was already
// discarded by the first hop.
static void OPENHARMONY_DisableRelativeModeForHostLoss(Uint32 authority)
{
    if (!SDL_GetRelativeMouseMode()) {
        return;
    }
    host_relative_disable_authority = authority;
    const bool disabled = SDL_SetRelativeMouseMode(false);
    host_relative_disable_authority = AMCL_RELATIVE_DISABLE_NONE;
    if (!disabled) {
        SDL_LogWarn(SDL_LOG_CATEGORY_INPUT,
                    "openharmony: failed to leave relative mode after host lifecycle loss: %s",
                    SDL_GetError());
    }
}

static bool OPENHARMONY_ApplyTypedFocus(SDL_WindowID window_id, bool focused)
{
    SDL_Window *window = OPENHARMONY_AMCL_GetLiveInputWindow(window_id);
    if (!window) {
        return false;
    }
    if (focused) {
        SDL_SetKeyboardFocus(window);
        window = OPENHARMONY_AMCL_GetLiveInputWindow(window_id);
        if (!window) {
            return false;
        }
        SDL_SetMouseFocus(window);
        return true;
    }

    if (SDL_GetKeyboardFocus() == window) {
        host_relative_disable_authority = AMCL_RELATIVE_DISABLE_FOCUS_LOST;
        SDL_SetKeyboardFocus(NULL);
        host_relative_disable_authority = AMCL_RELATIVE_DISABLE_NONE;
        if (SDL_GetRelativeMouseMode()) {
            OPENHARMONY_DisableRelativeModeForHostLoss(
                AMCL_RELATIVE_DISABLE_FOCUS_LOST);
        }
    }
    window = OPENHARMONY_AMCL_GetLiveInputWindow(window_id);
    if (!window) {
        return false;
    }
    if (SDL_GetMouseFocus() == window) {
        SDL_SetMouseFocus(NULL);
    }
    return true;
}

static void OPENHARMONY_ApplyTypedCapture(
    const AMCL_BackendInputEvent *event)
{
    host_capture_requested = event->code != 0;
    host_capture_active = event->action != 0u;
    /* requested=1, active=0, reason=NONE is the asynchronous pending state.
     * It must suppress relative samples without cancelling SDL's request; only
     * an explicit release or a non-NONE loss result exits relative mode. */
    if (!host_capture_requested ||
        (!host_capture_active &&
         event->resetReason != AMCL_CAPTURE_REASON_NONE)) {
        host_baseline_valid = false;
        OPENHARMONY_DisableRelativeModeForHostLoss(
            AMCL_RELATIVE_DISABLE_CAPTURE_LOST);
        return;
    }

    /* A granted capture can arrive after focus/lifecycle handling suspended
     * SDL's derived relative bit while the application's per-window request
     * remained set.  Capture is an explicit recovery authority: restore the
     * derived bit once, but only for the live focused presented window.  The
     * driver hook observes that the bridge request is already true and keeps
     * this just-granted active result instead of publishing a second request. */
    SDL_Window *input_window = OPENHARMONY_AMCL_GetInputWindow();
    OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
    if (host_capture_requested && host_capture_active &&
        event->resetReason == AMCL_CAPTURE_REASON_GRANTED &&
        host_presented_active && input_window && bridge &&
        bridge->IsGrabbing && bridge->IsGrabbing() &&
        SDL_GetKeyboardFocus() == input_window &&
        (input_window->flags & SDL_WINDOW_MOUSE_RELATIVE_MODE) != 0 &&
        !SDL_GetRelativeMouseMode() &&
        !SDL_SetRelativeMouseMode(true)) {
        SDL_LogWarn(SDL_LOG_CATEGORY_INPUT,
                    "openharmony: failed to restore relative mode after capture grant: %s",
                    SDL_GetError());
    }
}

static void OPENHARMONY_SendTypedCandidates(
        OPENHARMONY_HostBridge *bridge,
        const AMCL_BackendInputEvent *event) {
    Uint8 *encoded = NULL;
    if (!OPENHARMONY_ReadAndReleaseText(
            bridge, event->deviceId, (Uint32)event->code, &encoded)) {
        return;
    }
    if ((Uint32)event->code < 4u ||
        OPENHARMONY_ReadLe32(encoded) > AMCL_TEXT_MAX_ITEMS) {
        SDL_free(encoded);
        OPENHARMONY_RecordTextDegradation(
            "candidates-malformed", &amcl_typed_text_degraded_candidates);
        return;
    }
    const Uint32 count = OPENHARMONY_ReadLe32(encoded);
    Uint32 offset = 4u;
    char **items = (char **)SDL_calloc(count, sizeof(*items));
    if (count != 0u && !items) {
        SDL_free(encoded);
        return;
    }
    bool valid = true;
    for (Uint32 index = 0u; index < count; ++index) {
        if (offset > (Uint32)event->code - 4u ||
            4u > (Uint32)event->code - offset) {
            valid = false;
            break;
        }
        const Uint32 length = OPENHARMONY_ReadLe32(encoded + offset);
        offset += 4u;
        if (length > (Uint32)event->code - offset ||
            length > AMCL_TEXT_MAX_BLOB_BYTES ||
            memchr(encoded + offset, 0, length) != NULL ||
            !OPENHARMONY_ValidUtf8Bytes(encoded + offset, length)) {
            valid = false;
            break;
        }
        items[index] = (char *)SDL_malloc((size_t)length + 1u);
        if (!items[index]) {
            valid = false;
            break;
        }
        if (length != 0u) SDL_memcpy(items[index], encoded + offset, length);
        items[index][length] = '\0';
        offset += length;
    }
    if (!valid || offset != (Uint32)event->code) {
        OPENHARMONY_RecordTextDegradation(
            "candidates-malformed", &amcl_typed_text_degraded_candidates);
    } else {
        if ((event->resetReason != 0u &&
             (event->modifiers != 0u ||
              event->lockState != count))) {
            OPENHARMONY_RecordTextDegradation(
                "candidates-page", &amcl_typed_text_degraded_candidates);
        }
        SDL_SendEditingTextCandidates(
            items, (int)count, (int)event->action, false);
    }
    if (items) {
        for (Uint32 index = 0u; index < count; ++index) {
            SDL_free(items[index]);
        }
        SDL_free(items);
    }
    SDL_free(encoded);
}

/* 64字节事件布局保持。普通键不使用标记，文本事件的原闲置rawCode/lockState承载序号。 */
#define AMCL_BACKEND_SCOPED_TEXT_KEY_REASON 0x494d4501u
static Uint64 OPENHARMONY_TypedTextDemand(const AMCL_BackendInputEvent *event)
{
    switch (event->eventType) {
    case AMCL_BACKEND_EVENT_KEY:
        return event->resetReason == AMCL_BACKEND_SCOPED_TEXT_KEY_REASON ? event->deviceId : 0;
    case AMCL_BACKEND_EVENT_TEXT_SESSION:
    case AMCL_BACKEND_EVENT_TEXT_COMMIT:
    case AMCL_BACKEND_EVENT_TEXT_EDITING:
        return ((Uint64)event->lockState << 32u) | (Uint32)event->rawCode;
    default:
        return 0;
    }
}

static SDL_AMCL_InputReceipt *OPENHARMONY_InitTextReceipt(SDL_Window *window, Uint64 demand,
                                                           SDL_AMCL_InputReceipt *receipt)
{
    if (!demand) return NULL;
    SDL_zero(*receipt);
    receipt->target = window->id;
    receipt->textDemand.identity = demand;
    const SDL_WindowData *data = window->internal;
    const AMCL_NativeWindowLeaseBrokerV2 *broker = data
        ? (const AMCL_NativeWindowLeaseBrokerV2 *)data->native_window_lease_broker : NULL;
    if (broker && broker->structSize >= offsetof(AMCL_NativeWindowLeaseBrokerV2, textInputDemandIdentity) +
            sizeof(broker->textInputDemandIdentity)) {
        receipt->textDemand.peek = broker->textInputDemandIdentity;
    }
    return receipt;
}

static void OPENHARMONY_PumpTypedEvents(OPENHARMONY_HostBridge *bridge)
{
    OPENHARMONY_TypedNextFn typed_next = OPENHARMONY_GetTypedNext(bridge);
    if (!typed_next) {
        return; // same defensive rule as OPENHARMONY_PumpHostCursor()
    }
    SDL_Window *input_window = OPENHARMONY_AMCL_GetInputWindow();
    if (!input_window) {
        return;
    }
    const SDL_WindowID input_window_id = input_window->id;
    /* 生命周期drain也先核同一端口/线程，不能绕过ordered入口提前取源。 */
    if (host_control_dispatch_depth || !OPENHARMONY_ControlReady(input_window_id)) return;

    int budget = bridge->pump_budget > 0 ? bridge->pump_budget : AMCL_PUMP_BUDGET;
    AMCL_BackendInputEvent event;
    for (;;) {
        if (budget-- <= 0) {
            break;
        }
        /* The host is allowed to leave the output untouched for non-event
         * statuses.  Zero it before the call so a buggy producer cannot make
         * stale payload bytes look like a newly delivered event. */
        SDL_zero(event);
        const int status = bridge->TypedNextThrough
            ? bridge->TypedNextThrough(AMCL_BACKEND_ID_SDL3, &event, bridge->pump_order_limit)
            : typed_next(AMCL_BACKEND_ID_SDL3, &event);
        if (status == AMCL_BACKEND_RESULT_UNAVAILABLE) {
            // The host is on the legacy route, so physical edges are in the ring
            // and this channel must stay out of the way for good. Latching it off
            // matters: retrying every pump would be a per-frame call into the
            // host for a channel that cannot become available without a restart
            // (the route bit is startup-latched).
            SDL_SetAtomicInt(&host_typed_state, AMCL_TYPED_ABSENT);
            SDL_Log("openharmony: typed input channel unavailable (host on legacy route); using the ring");
            return;
        }
        if (status == AMCL_BACKEND_RESULT_NOT_READY ||
            status == AMCL_BACKEND_RESULT_EMPTY) {
            /* NOT_READY is retryable (the host may still be publishing its
             * table); an empty queue simply ends this pump. */
            break;
        }
        if (status != AMCL_BACKEND_RESULT_EVENT) {
            /* Any other negative status is an ABI/argument failure, not an
             * empty queue. Disable only the typed channel and continue the
             * legacy ring, avoiding repeated calls through a bad contract. */
            if (status < 0) {
                SDL_SetAtomicInt(&host_typed_state, AMCL_TYPED_ABSENT);
                SDL_LogWarn(SDL_LOG_CATEGORY_INPUT,
                            "openharmony: disabling typed input channel after host error status=%d",
                            status);
            }
            break;
        }
        bridge->pump_did_read = true;
        if (!OPENHARMONY_ValidateTypedEvent(&event)) {
            /* Consume-and-drop malformed records.  Retrying the same record
             * would either spin forever or repeatedly inject the same bad
             * state, depending on the producer's queue semantics. */
            continue;
        }
        input_window = OPENHARMONY_AMCL_GetLiveInputWindow(input_window_id);
        if (!input_window) {
            if (event.eventType == AMCL_BACKEND_EVENT_TEXT_COMMIT ||
                event.eventType == AMCL_BACKEND_EVENT_TEXT_EDITING ||
                event.eventType == AMCL_BACKEND_EVENT_TEXT_CANDIDATES) {
                Uint8 *discarded_text = NULL;
                (void)OPENHARMONY_ReadAndReleaseText(
                    bridge, event.deviceId, (Uint32)event.code,
                    &discarded_text);
                SDL_free(discarded_text);
            }
            return;
        }
        SDL_AMCL_InputReceipt text_receipt;
        SDL_AMCL_InputReceipt *scope = OPENHARMONY_InitTextReceipt(input_window,
            OPENHARMONY_TypedTextDemand(&event), &text_receipt);
        switch (event.eventType) {
        case AMCL_BACKEND_EVENT_KEY:
            // `rawCode` is the platform hardware scan code when the platform
            // reported one. The legacy path could only ever pass the GLFW key
            // back as its own raw code, because the first translation dropped it.
            OPENHARMONY_SendKeyFromPlaneScoped(2, event.monotonicTimeNs, event.rawCode,
                                              (SDL_Scancode)event.code,
                                              event.action == AMCL_BACKEND_ACTION_UP ? 0 :
                                              (event.action == AMCL_BACKEND_ACTION_REPEAT ? 2 : 1), scope);
            break;

        case AMCL_BACKEND_EVENT_BUTTON:
            if (input_window) {
                OPENHARMONY_SendButtonFromPlane(2, event.deviceId, event.monotonicTimeNs,
                                                input_window, (Uint8)event.code,
                                                event.action != AMCL_BACKEND_ACTION_UP);
            }
            break;

        case AMCL_BACKEND_EVENT_WHEEL:
            if (input_window) {
                // Float straight through: the host deliberately does not
                // quantise on this channel, because "one detent" is a GLFW
                // notion and SDL's wheel has always been continuous.
                SDL_SendMouseWheel(event.monotonicTimeNs, input_window,
                                   OPENHARMONY_MouseIDFromHost(event.deviceId), event.wheelX,
                                   event.wheelY, SDL_MOUSEWHEEL_NORMAL);
            }
            break;

        case AMCL_BACKEND_EVENT_RESET:
            // typed恢复只清自己的键盘与鼠标来源；legacy持有继续有效。
            OPENHARMONY_RetireControls(2, 0, false, false);
            SDL_SendEditingText("", 0, 0);
            /* RESET is a held-state boundary, not capture authority.  Focus,
             * capture and surface lifecycle records carry their own ordered
             * facts; collapsing every queue/baseline/device reset into a
             * relative-mode release desynchronizes the application's retained
             * per-window request from SDL and the host grab owner. */
            host_baseline_valid = false;
            break;

        case AMCL_BACKEND_EVENT_FOCUS:
            if (event.action == 0u) {
                // SDL 的焦点清理会清公共键盘态，先同步撤销平面owner，防止恢复后首个Down被旧位吞掉。
                OPENHARMONY_RetireControls(3, 0, false, false);
            }
            if (!OPENHARMONY_ApplyTypedFocus(
                    input_window_id, event.action != 0u)) {
                return;
            }
            break;

        case AMCL_BACKEND_EVENT_CAPTURE:
            OPENHARMONY_ApplyTypedCapture(&event);
            break;

        case AMCL_BACKEND_EVENT_RELATIVE: {
            /* 原 Core sequence 指向接受点已加工的一份独立 physical memo；不在此处
             * 重算 policy，也不把 raw 字段当成 token 或虚拟增量。设备 MouseID 沿原记录。 */
            Uint64 token = 0;
            if (host_look_port && host_look_port->physicalPrefixByOrder(event.sequence, &token) == AMCL_LOOK_PREFIX_READY) {
                if (OPENHARMONY_TypedRelativeCaptureGranted() && SDL_GetRelativeMouseMode()) {
                    OPENHARMONY_DeliverLookForMouse(token, OPENHARMONY_MouseIDFromHost(event.deviceId), event.monotonicTimeNs);
                } else {
                    /* 此实际 SDL 资格拒绝也要终结本接收者保留；兄弟 ABI 不受影响。 */
                    (void)host_look_port->abandonPrefix(host_control_consumer, token);
                }
            }
            break;
        }

        case AMCL_BACKEND_EVENT_DEVICE: {
            const SDL_MouseID mouse_id =
                OPENHARMONY_MouseIDFromHost(event.deviceId);
            if (event.code == AMCL_DEVICE_ADDED) {
                const char *name =
                    event.resetReason == AMCL_DEVICE_CLASS_TOUCHPAD
                        ? "OpenHarmony Touchpad"
                        : (event.resetReason == AMCL_DEVICE_CLASS_MOUSE
                               ? "OpenHarmony Mouse"
                               : "OpenHarmony Pointer");
                SDL_AddMouse(mouse_id, name);
            } else {
                /* The host orders synthesized button releases before REMOVE,
                 * so deleting the source cannot strand held state. */
                OPENHARMONY_RetireControls(2, event.deviceId, true, false);
                SDL_RemoveMouse(mouse_id);
            }
            break;
        }

        case AMCL_BACKEND_EVENT_SURFACE_CONTEXT:
            /* Geometry is already consumed through the versioned NativeWindow
             * broker.  Retain the generation only to make the additive typed
             * ABI record an accepted, observable fact instead of treating a
             * valid host event as malformed input. */
            if (event.deviceId > host_surface_context_generation) {
                host_surface_context_generation = event.deviceId;
            }
            break;

        case AMCL_BACKEND_EVENT_TEXT_SESSION:
            if (event.code == (Sint32)AMCL_TEXT_SESSION_ENDED ||
                event.code == (Sint32)AMCL_TEXT_SESSION_ABORTED) {
                // SDL has no independent session token. Clearing the active
                // composition is the only portable end/abort operation.
                SDL_SendEditingTextWithReceipt("", 0, 0, scope);
            }
            break;

        case AMCL_BACKEND_EVENT_TEXT_COMMIT: {
            Uint8 *text = NULL;
            if (!OPENHARMONY_ReadAndReleaseText(
                    bridge, event.deviceId, (Uint32)event.code, &text)) {
                OPENHARMONY_RecordTextDegradation(
                    "commit-read", &amcl_typed_text_degraded_editing);
                break;
            }
            if (!OPENHARMONY_ValidUtf8Bytes(text, (Uint32)event.code) ||
                memchr(text, 0, (size_t)event.code) != NULL) {
                OPENHARMONY_RecordTextDegradation(
                    "commit-invalid", &amcl_typed_text_degraded_editing);
            } else {
                SDL_SendKeyboardTextWithReceipt((const char *)text, scope);
            }
            SDL_free(text);
            break;
        }

        case AMCL_BACKEND_EVENT_TEXT_EDITING: {
            Uint8 *text = NULL;
            if (!OPENHARMONY_ReadAndReleaseText(
                    bridge, event.deviceId, (Uint32)event.code, &text)) {
                OPENHARMONY_RecordTextDegradation(
                    "editing-read", &amcl_typed_text_degraded_editing);
                break;
            }
            if (!OPENHARMONY_ValidUtf8Bytes(text, (Uint32)event.code) ||
                memchr(text, 0, (size_t)event.code) != NULL) {
                OPENHARMONY_RecordTextDegradation(
                    "editing-invalid", &amcl_typed_text_degraded_editing);
            } else {
                SDL_SendEditingTextWithReceipt(
                    (const char *)text, (int)event.action,
                    (int)event.modifiers, scope);
            }
            SDL_free(text);
            break;
        }

        case AMCL_BACKEND_EVENT_TEXT_CANDIDATES:
            OPENHARMONY_SendTypedCandidates(bridge, &event);
            break;

        case AMCL_BACKEND_EVENT_TEXT_SELECTION:
            // SDL3 has no standalone scalar selection event. Keep this
            // explicit rather than pretending the range is a preedit range.
            OPENHARMONY_RecordTextDegradation(
                "selection", &amcl_typed_text_degraded_selection);
            break;

        default:
            break;  // unknown host event; ignore rather than guess.
        }
    }
}

// 单帧有界归并：所有外部回调后重新确认目标，未来事件留到下一帧。
static void OPENHARMONY_PumpOrderedEvents(OPENHARMONY_HostBridge *bridge,
                                         SDL_WindowID presented_id)
{
    /* 不准备/错误owner都不能提前领取源事件；真实线程与目标先取得统一consumer。 */
    if (bridge->pump_budget || host_control_dispatch_depth || !OPENHARMONY_ControlReady(presented_id)) return;
    const bool typed_relative_owner = OPENHARMONY_GetTypedNext(bridge) != NULL;
        const Uint64 frame_fence = bridge->InteractionFence();
        bool finish_request = bridge->pump_order_limit != UINT64_MAX;
        Uint64 fence = SDL_min(frame_fence, bridge->pump_order_limit);
        unsigned followups = 0;
        bridge->pump_budget = 1;
        /* 显式设位只处理其有限序号前缀；日常轮询保持原预算。 */
        for (unsigned budget = 0; finish_request || budget < AMCL_PUMP_BUDGET || bridge->pending_menu_warp_order; ++budget) {
            /* watcher返回后才扩展到其请求的有限前缀。最多8次；循环应答余下留给下一次正常pump。 */
            if (bridge->pending_menu_warp_order) {
                if (bridge->pending_menu_warp_target == presented_id && bridge->pending_menu_warp_order > fence &&
                    followups < 8 && !bridge->IsGrabbing()) {
                    fence = bridge->pending_menu_warp_order;
                    finish_request = true;
                    ++followups;
                }
                bridge->pending_menu_warp_order = 0;
            }
            if (!OPENHARMONY_AMCL_IsPresentedActive() ||
                !OPENHARMONY_AMCL_GetLiveInputWindow(presented_id)) break;
            const Uint64 legacy_order = bridge->LegacyPeekOrder();
            bridge->pump_order_limit = legacy_order < fence ? legacy_order : fence;
            bridge->pump_did_read = false;
            if (OPENHARMONY_GetTypedNext(bridge)) OPENHARMONY_PumpTypedEvents(bridge);
            if (bridge->pump_did_read) continue;
            if (legacy_order > fence && legacy_order != UINT64_MAX) break;
            bridge->pump_order_limit = legacy_order <= fence ? legacy_order : fence;
            OPENHARMONY_PumpHostEvents(bridge);
            // MENU_POINTER 可能只推进坐标且无按钮输出；先送出位置，再选择下一条 typed 点击。
            OPENHARMONY_PumpHostCursor(bridge, typed_relative_owner);
            if (!bridge->pump_did_read && bridge->LegacyPeekOrder() == legacy_order) break;
        }
        bridge->pump_budget = 0;
        bridge->pump_order_limit = UINT64_MAX;

}

/* 主窗口的 SDL 缓存可在游戏尚未采纳时就已等于宿主尺寸。普通 SendWindowEvent
 * 会去掉这个同值通知。只在首次显示或被约束的设窗后补逻辑事件，不触发系统
 * resize、像素重建或同步游戏回调。是否真正采用由游戏线程另外核对。 */
static bool OPENHARMONY_AMCL_DeliverLogicalSize(SDL_Window *window)
{
    if (!window || !window->internal) return false;
    SDL_WindowData *data = window->internal;
    if (data->amcl_sync_dispatching) return false;
    if (data->native_xcomponent || data->role != OPENHARMONY_WINDOW_PRESENTED) return true;
    if (!data->shown || !data->construction_committed || data->surface_state != OPENHARMONY_SURFACE_READY ||
        !data->amcl_generation || window->w <= 0 || window->h <= 0) return false;
    /* 只有事件线程向实际呈现窗口发布宿主代次。游戏线程用它拒绝旧窗口、辅助面和迟到的读请求。
     * 不在稳定的每一帧查询属性表。跨屏或进入新窗口时，首先使旧代次失效。 */
    if (data->amcl_notified_generation != data->amcl_generation) {
        if (SDL_SetNumberProperty(SDL_GetWindowProperties(window), "SDL.openharmony.amcl_generation",
                                  (Sint64)data->amcl_generation)) {
            data->amcl_notified_generation = data->amcl_generation;
        }
    }
    if (!data->amcl_sync_width || data->amcl_sync_command) return true;

    const int width = data->amcl_sync_width, height = data->amcl_sync_height;
    data->amcl_sync_width = data->amcl_sync_height = 0;
    /* 同步等候期间已由真实改窗接手，不给新目标补旧宽高。 */
    if (width != window->w || height != window->h) return true;
    const SDL_WindowID id = window->id;
    const Uint64 generation = data->amcl_generation;
    const unsigned int attempt = ++data->amcl_sync_attempts;
    SDL_Event event;
    SDL_zero(event);
    event.type = SDL_EVENT_WINDOW_RESIZED;
    event.window.windowID = id;
    event.window.data1 = width;
    event.window.data2 = height;
    data->amcl_sync_dispatching = true;
    const bool posted = SDL_EventEnabled(event.type) && SDL_PushEvent(&event);

    /* 过滤器与 watcher 允许重入、发起新请求或销毁窗口。不得解引用已退休的私有数据。 */
    SDL_Window *current = SDL_GetWindowFromID(id);
    if (!current || current != window || current->internal != data) return false;
    data->amcl_sync_dispatching = false;
    if (generation != data->amcl_generation || current->w != width || current->h != height ||
        data->amcl_sync_width || !data->shown || !OPENHARMONY_AMCL_IsPresentedActive()) return false;
    if (!posted) {
        /* 一次有界重试。被禁用或持续拒绝的队列不能永久阻塞事件循环。 */
        if (attempt == 1) {
            data->amcl_sync_width = width;
            data->amcl_sync_height = height;
            return false;
        }
        SDL_LogWarn(SDL_LOG_CATEGORY_VIDEO, "OPENHARMONY_WINDOW event=logical_size_rejected id=%u size=%dx%d", (unsigned int)id, width, height);
    } else {
        SDL_LogInfo(SDL_LOG_CATEGORY_VIDEO, "OPENHARMONY_WINDOW event=logical_size_queued id=%u size=%dx%d", (unsigned int)id, width, height);
    }
    return true;
}

void OPENHARMONY_AMCL_PumpEvents(void)
{
    /* Foreground reconciliation can synchronously dispatch focus/input events;
     * a watcher is allowed to destroy the presented window from that boundary.
     * Keep only its stable ID across the call and re-fetch before touching the
     * backend object. */
    SDL_Window *presented = OPENHARMONY_Window;
    const SDL_WindowID presented_id = presented ? presented->id : 0;
    OPENHARMONY_AMCL_UpdatePresentedForeground();
    presented = presented_id ? SDL_GetWindowFromID(presented_id) : NULL;
    /* A host-injected XComponent still carries native_xcomponent, but SDL did
     * not register the standalone XComponent callbacks in that mode. The host
     * bridge owns typed/ring delivery, while the cursor snapshot is pumped
     * above. Only standalone SDL-owned XComponents may return early. */
    OPENHARMONY_HostBridge *host_bridge_for_injected_window =
        OPENHARMONY_GetHostBridge();
    if (presented && presented->internal &&
        presented->internal->native_xcomponent &&
        (!host_bridge_for_injected_window ||
         !host_bridge_for_injected_window->NextEvent)) {
        return;
    }
    /* Utility-only startup must not consume the host ring. Showing the
     * presented window is the activation commit point for both channels. */
    if (!OPENHARMONY_AMCL_IsPresentedActive()) {
        return;
    }
    /* 构造时仍可能没有鼠标处理器。显示后把逻辑尺寸排在首个新指针之前。 */
    if (!OPENHARMONY_AMCL_DeliverLogicalSize(presented)) return;
    OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
    if (!bridge) {
        return; // not resolved (yet); nothing to pump
    }
    if (bridge->SetActive && !bridge->legacy_activated) {
        bridge->SetActive(1);
        bridge->legacy_activated = true;
    }
    OPENHARMONY_TypedSetActiveFn typed_set_active =
        OPENHARMONY_GetTypedSetActive(bridge);
    if (typed_set_active && !bridge->typed_activated) {
        typed_set_active(AMCL_BACKEND_ID_SDL3, 1);
        bridge->typed_activated = true;
    }
    OPENHARMONY_AMCL_PublishTouchInputTarget(bridge, presented);
    bool typed_relative_owner = OPENHARMONY_GetTypedNext(bridge) != NULL;
    if (bridge->InteractionFence) {
        if (!bridge->MenuWarp && OPENHARMONY_ControlReady(presented_id)) (void)OPENHARMONY_GetMenuWarpRequest(bridge);
        OPENHARMONY_PumpOrderedEvents(bridge, presented_id);
    } else {
        // 明确缺少扩展的旧宿主保留兼容行为；现役锁定宿主始终提供有序四槽表。
        OPENHARMONY_PumpHostCursor(bridge, typed_relative_owner);
        if (typed_relative_owner) OPENHARMONY_PumpTypedEvents(bridge);
        OPENHARMONY_PumpHostEvents(bridge);
    }
    OPENHARMONY_PumpHostCursor(bridge, OPENHARMONY_GetTypedNext(bridge) != NULL);
}

void OPENHARMONY_AMCL_NotifyFramePresented(void)
{
    if (!host_presented_active) {
        return;
    }
    OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
    SDL_Window *current_window = SDL_GL_GetCurrentWindow();
    if (current_window && current_window->internal &&
        current_window->internal->role == OPENHARMONY_WINDOW_AUXILIARY_PBUFFER) {
        SDL_VideoDevice *device = SDL_GetVideoDevice();
        if (device && device->internal) {
            ((SDL_VideoData *)device->internal)->auxiliary_present_notify++;
        }
        return;
    }
    SDL_Window *presented = OPENHARMONY_Window;
    if (bridge && bridge->NotifyFramePresentedForTarget && presented && presented->internal &&
        presented->internal->role == OPENHARMONY_WINDOW_PRESENTED &&
        (!current_window || current_window == presented)) {
        /* 成功present的真实逻辑窗口与已采纳代次；辅助窗口和失败swap不推进触控屏障。 */
        OPENHARMONY_AMCL_PublishTouchInputTarget(bridge, presented);
        bridge->NotifyFramePresentedForTarget((Uint64)presented->id, presented->internal->amcl_generation);
    } else if (bridge && !bridge->NotifyFramePresentedForTarget && bridge->NotifyFramePresented) {
        /* 明确旧宿主兼容路径，不能用匿名present替新协议的精确目标解锁。 */
        bridge->NotifyFramePresented();
    }
}

void OPENHARMONY_AMCL_SetPresentedActive(bool active)
{
    /* 隐藏/真实失活先退休原 look 出口，随后控制释放的同步 hook 不能继续投旧运动。
     * 只用已经实际绑定的 port/consumer，standalone 不因此解析或初始化宿主。
     * 恢复只在实际 ControlReady 三步绑定成功后公告，不靠窗口或 capture 假 Ready。 */
    if (!active && host_look_port && host_control_consumer)
        (void)host_look_port->setBackendActive(AMCL_BACKEND_ID_SDL3, 0);
    if (!active && host_deactivation_draining) {
        return;
    }
    SDL_Window *presented = OPENHARMONY_Window;
    const bool host_injected = !presented || !presented->internal ||
        !presented->internal->native_xcomponent;
    if (!active && host_presented_active && host_injected) {
        /* Core publishes RESET/CAPTURE/FOCUS before the foreground gate closes.
         * Drain those lifecycle records while the old presented identity is
         * still valid, then retire the consumer. Otherwise SetActive(0) clears
         * the queue and SDL never observes the backend focus/capture facts. */
        host_deactivation_draining = true;
        OPENHARMONY_HostBridge *drain_bridge = OPENHARMONY_GetHostBridge();
        if (drain_bridge && drain_bridge->typed_activated &&
            OPENHARMONY_GetTypedNext(drain_bridge)) {
            OPENHARMONY_PumpTypedEvents(drain_bridge);
        }
        host_deactivation_draining = false;
        presented = OPENHARMONY_Window;
    }
    /* A lifecycle edge is a held-input boundary, not just a producer toggle.
     * Clear both SDL keyboard and mouse state before changing the host cursors;
     * otherwise a key/button whose release arrived during a surface gap remains
     * latched into the next presented window generation. */
    if (!active) {
        SDL_Window *release_window = OPENHARMONY_Window;
        const SDL_WindowID release_window_id =
            release_window ? release_window->id : 0;
        const bool release_window_was_destroying =
            release_window ? release_window->is_destroying : false;
        if (release_window) {
            /* Keyboard and mouse resets push events synchronously.  Prevent a
             * watcher from recursively freeing this window until both device
             * states have crossed the lifecycle boundary. */
            release_window->is_destroying = true;
        }
        OPENHARMONY_RetireControls(3, 0, false, true);
        /* SDL自己的来源仍按原ABI生命周期清理；不可让旧窗口安全兜底投向替换窗口。 */
        if (!release_window_id || OPENHARMONY_AMCL_GetInputWindow() == release_window) SDL_ResetKeyboard();
        /* Release before deactivating either consumer, and keep this helper
         * valid even when a repeated teardown already cleared the bits. */
        /* 键盘/鼠标旧贡献已由上方一次共同退休摘除。 */
        OPENHARMONY_ReleaseHeldMouseButtons(true, release_window_id, 3);
        if (release_window_id && !release_window_was_destroying) {
            SDL_Window *live_window = SDL_GetWindowFromID(release_window_id);
            if (live_window) {
                live_window->is_destroying = false;
            }
        }
    }
    SDL_VideoData *videodata = OPENHARMONY_AMCL_GetVideoData();
    if (presented && presented->internal &&
        presented->internal->native_xcomponent) {
        host_presented_active = false;
        /* The held-button release was completed above before either active bit
         * changed; standalone XComponent input is not backed by the host ring. */
        if (videodata) {
            videodata->presented_input_active = active;
        }
        if (active) {
            return;
        }
        /* SDL-owned XComponent callbacks are not backed by the AMCL bridge;
         * never resolve/deactivate a host ring merely because this standalone
         * window was hidden or its surface was destroyed. */
        return;
    }
    if (!active && videodata) {
        videodata->presented_input_active = false;
    }
    if (host_presented_active != active) ++host_menu_mode_epoch;
    host_presented_active = active;
    OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
    if (active) {
        if (bridge && bridge->SetActive && !bridge->legacy_activated) {
            bridge->SetActive(1);
            bridge->legacy_activated = true;
        }
        OPENHARMONY_AMCL_PublishTouchInputTarget(bridge, presented);
        OPENHARMONY_TypedSetActiveFn typed_set_active =
            OPENHARMONY_GetTypedSetActive(bridge);
        if (typed_set_active && !bridge->typed_activated) {
            typed_set_active(AMCL_BACKEND_ID_SDL3, 1);
            bridge->typed_activated = true;
        }
        return;
    }

    OPENHARMONY_TypedSetActiveFn typed_set_active =
        OPENHARMONY_GetTypedSetActive(bridge);
    if (bridge && bridge->typed_activated) {
        if (typed_set_active) {
            typed_set_active(AMCL_BACKEND_ID_SDL3, 0);
        }
        bridge->typed_activated = false;
    }
    OPENHARMONY_AMCL_PublishTouchInputTarget(bridge, NULL);
    if (bridge && bridge->legacy_activated && bridge->SetActive) {
        bridge->SetActive(0);
        bridge->legacy_activated = false;
    }
    host_capture_requested = false;
    host_capture_active = false;
    host_baseline_valid = false;
}

bool OPENHARMONY_AMCL_IsPresentedActive(void)
{
    SDL_VideoData *videodata = OPENHARMONY_AMCL_GetVideoData();
    SDL_Window *presented = OPENHARMONY_Window;
    if (videodata && presented && presented->internal &&
        presented->internal->native_xcomponent) {
        /* SDL-owned XComponent input is delivered directly by the native
         * callbacks, not through the AMCL host bridge.  Keep its activation
         * bit separate from host_presented_active (which intentionally stays
         * false for that path). */
        return videodata->presented_input_active;
    }
    return host_presented_active;
}

static bool OPENHARMONY_AMCL_HostIsForeground(void)
{
    SDL_Window *window = OPENHARMONY_Window;
    if (!window || !window->internal) return false;
    const AMCL_NativeWindowLeaseBrokerV2 *broker =
        (const AMCL_NativeWindowLeaseBrokerV2 *)window->internal->native_window_lease_broker;
    // SDL 自己拥有的 XComponent 继续由其回调授权；host 注入窗口要求可验证的实时尾表。
    if (!broker) return window->internal->native_xcomponent != NULL;
    return broker->abiVersion == 2u && broker->structSize >= AMCL_INPUT_FOREGROUND_BROKER_SIZE &&
        broker->peekInputForeground && broker->peekInputForeground() == 1u;
}

void OPENHARMONY_AMCL_UpdatePresentedForeground(void)
{
#ifdef SDL_VIDEO_OPENGL_EGL
    SDL_Window *window = OPENHARMONY_Window;
    bool should_be_active = false;
    if (window && window->internal &&
        window->internal->role == OPENHARMONY_WINDOW_PRESENTED &&
        window->internal->shown &&
        window->internal->surface_state == OPENHARMONY_SURFACE_READY &&
        !window->internal->amcl_surface_suspended &&
        (!(window->flags & SDL_WINDOW_OPENGL) ||
         window->internal->egl_surface != EGL_NO_SURFACE) &&
        OPENHARMONY_AMCL_HostIsForeground()) {
        if (window->internal->native_xcomponent) {
            return;
        }
        if (window->internal->native_window_lease_broker) {
            Uint64 published_generation = 0;
            unsigned int published_state =
                AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED;
            should_be_active =
                OPENHARMONY_AMCL_ReadStableNativeWindowPublication(
                    &published_generation, &published_state) &&
                published_generation == window->internal->amcl_generation &&
                published_state == AMCL_NATIVE_WINDOW_PUBLICATION_READY;
        } else {
            /* A host-injected window without a broker is never an input
             * authority.  Do not infer lifecycle from a borrowed pointer. */
            should_be_active = false;
        }
    }
    if (should_be_active != host_presented_active) {
        OPENHARMONY_AMCL_SetPresentedActive(should_be_active);
    }
    if (should_be_active && host_presented_active) {
        /* SetPresentedActive仅在布尔边沿执行；同窗geometry采纳仍须发布新的输入目标代次。 */
        window = OPENHARMONY_Window;
        OPENHARMONY_AMCL_PublishTouchInputTarget(OPENHARMONY_GetHostBridge(), window);
    }
    if (window && window->internal &&
        window->internal->role == OPENHARMONY_WINDOW_PRESENTED &&
        (window->flags & SDL_WINDOW_MOUSE_RELATIVE_MODE) == 0) {
        /* SDL_SetWindowRelativeMouseMode(false) clears the per-window request
         * before updating the global derived bit.  If host loss had already
         * made that global bit false, SDL correctly skips the driver hook; the
         * bridge request would otherwise remain true forever.  Reconcile that
         * one missed app-release edge from current state.  SetGrabState(0) is
         * idempotent and makes the next pass a no-op, so this cannot become a
         * periodic release loop. */
        OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
        if (bridge && bridge->SetGrabState && bridge->IsGrabbing &&
            bridge->IsGrabbing()) {
            host_capture_requested = false;
            host_capture_active = false;
            host_baseline_valid = false;
            bridge->SetGrabState(0);
            SDL_Log("openharmony: reconciled application relative-mode release "
                    "after host suspension");
        }
    }
    if (should_be_active && host_presented_active) {
        /* SDL focus is derived state for a host-injected presented window.  A
         * generic SDL mouse/focus path may clear it without an Ability,
         * XComponent or broker loss.  Reconcile from the same current-state
         * predicate that owns activation; SDL_SetKeyboardFocus also restores
         * a still-requested per-window relative mode. */
        const SDL_WindowID window_id = window->id;
        if (SDL_GetKeyboardFocus() != window) {
            SDL_SetKeyboardFocus(window);
            window = SDL_GetWindowFromID(window_id);
        }
        if (window && window->internal && SDL_GetMouseFocus() != window) {
            SDL_SetMouseFocus(window);
        }
    }
#else
    /* OpenHarmony's supported build always has EGL; keep the internal helper
     * harmless for reduced test configurations. */
    return;
#endif
}

// ---------------------------------------------------------------------------
// Mouse driver hooks
// ---------------------------------------------------------------------------
// Relative mouse mode has to land on the host's grab state, and nowhere else:
// the host derives both the look accumulator and its menu-cursor behaviour
// from that single flag, so a second source of truth would desynchronise them.

static bool OPENHARMONY_SetRelativeMouseMode(bool enabled)
{
    const Uint32 disable_authority = host_relative_disable_authority;
    if (!enabled) {
        /* Authority is scoped to exactly one core->driver disable attempt,
         * including attempts made while the presented window is disappearing. */
        host_relative_disable_authority = AMCL_RELATIVE_DISABLE_NONE;
    }
    SDL_VideoDevice *video = SDL_GetVideoDevice();
    const bool driver_teardown = video && video->is_quitting;
    const bool message_box = SDL_GetMessageBoxCount() > 0;
    OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
    SDL_Window *input_window = OPENHARMONY_AMCL_GetInputWindow();

    if (!enabled && disable_authority != AMCL_RELATIVE_DISABLE_NONE) {
        /* Focus/capture loss suspends only SDL's derived active bit.  The SDL
         * per-window flag and bridge grabbed value both remain the application's
         * request; the typed CAPTURE tuple independently carries host-active. */
        host_capture_active = false;
        host_baseline_valid = false;
        SDL_Log("openharmony: suspended relative mode for host authority=%u; "
                "the application request remains active",
                disable_authority);
        return true;
    }

    if (!enabled && driver_teardown) {
        /* QuitMouse can run after the presented window vanished.  There is no
         * request to preserve across driver teardown, so clear the process-wide
         * bridge state whenever its symbol table is still reachable. */
        host_capture_requested = false;
        host_capture_active = false;
        host_baseline_valid = false;
        if (bridge && bridge->SetGrabState) {
            bridge->SetGrabState(0);
        }
        SDL_Log("openharmony: accepted relative-mode release source=driver-teardown");
        return true;
    }

    if (!host_presented_active || !input_window) {
        return SDL_SetError("OpenHarmony: relative mouse mode requires an active presented window");
    }
    if (!bridge || !bridge->SetGrabState || !bridge->IsGrabbing) {
        return SDL_Unsupported();
    }

    if (!enabled &&
        (input_window->flags & SDL_WINDOW_MOUSE_RELATIVE_MODE) != 0 &&
        !message_box) {
        ++host_unclassified_relative_release_count;
        if (host_unclassified_relative_release_count == 1u ||
            (host_unclassified_relative_release_count &
             (host_unclassified_relative_release_count - 1u)) == 0u) {
            SDL_LogWarn(SDL_LOG_CATEGORY_INPUT,
                        "openharmony: rejected unclassified relative-mode release "
                        "while the presented request remains active count=%" SDL_PRIu64,
                        host_unclassified_relative_release_count);
        }
        return SDL_SetError(
            "OpenHarmony: relative-mode release lacks app or host lifecycle authority");
    }
    if (!enabled) {
        SDL_Log("openharmony: accepted relative-mode release source=%s",
                message_box ? "message-box" : "application");
        host_capture_requested = false;
        host_capture_active = false;
        bridge->SetGrabState(0);
    } else {
        host_capture_requested = true;
        /* A focus/capture recovery leaves the bridge request set.  Preserve an
         * already granted host result and avoid a duplicate pending request;
         * only a genuine application 0->1 transition starts a fresh capture. */
        if (!bridge->IsGrabbing()) {
            host_capture_active = false;
            bridge->SetGrabState(1);
        }
    }
    ++host_menu_mode_epoch;
    // Force a re-baseline: the host switches coordinate spaces on this call.
    host_baseline_valid = false;
    return true;
}


/* 程序设位在启动后的已验证neutral映像中执行。不依赖两个加载命名空间能按名称互相dlopen。 */
static bool OPENHARMONY_VerifyMenuAddress(uintptr_t address, const char *name)
{
#ifdef _WIN32
    HMODULE module = NULL;
    return GetModuleHandleExA(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS | GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
        (LPCSTR)(uintptr_t)host_look_port->verifyOwner, &module) &&
        (uintptr_t)GetProcAddress(module, name) == address && amclControlAddressInOwner(address, (uintptr_t)module);
#else
    Dl_info owner = {0}, symbol = {0};
    return dladdr((const void *)host_look_port->verifyOwner, &owner) && dladdr((const void *)address, &symbol) &&
        owner.dli_fbase == symbol.dli_fbase && (uintptr_t)symbol.dli_saddr == address && symbol.dli_sname &&
        SDL_strcmp(symbol.dli_sname, name) == 0 && amclControlAddressInOwner(address, (uintptr_t)owner.dli_fbase);
#endif
}

static OPENHARMONY_MenuWarpRequest OPENHARMONY_GetMenuWarpRequest(OPENHARMONY_HostBridge *bridge)
{
    if (bridge->MenuWarp) return bridge->MenuWarp;
    const char *desc = SDL_getenv_unsafe("AMCL_SDL_MENU_WARP_V1");
    const char prefix[] = "AMCLSDLW:2:";
    if (!desc || SDL_strncmp(desc, prefix, sizeof(prefix) - 1) != 0 ||
        !host_look_port || !host_control_port || host_look_port->ownerHost != host_control_port->ownerHost) return NULL;
    const char *p = desc + sizeof(prefix) - 1;
    char *end = NULL;
    if (*p < '0' || *p > '9' || SDL_strtoull(p, &end, 10) != (Uint64)getpid() || *end != ':') return NULL;
    p = end + 1;
    if (*p < '0' || *p > '9') return NULL;
    const Uint64 request = SDL_strtoull(p, &end, 10);
    if (!request || request >= UINTPTR_MAX || *end != ':') return NULL;
    p = end + 1;
    if (*p < '0' || *p > '9') return NULL;
    const Uint64 next = SDL_strtoull(p, &end, 10);
    if (*end || !next || next >= UINTPTR_MAX ||
        !OPENHARMONY_VerifyMenuAddress((uintptr_t)request, "inputBridge_requestCarriedMenuWarpV1") ||
        !OPENHARMONY_VerifyMenuAddress((uintptr_t)next, "inputBridge_sdlNextCarriedThroughV1")) return NULL;
    bridge->LegacyNextThrough = (int (*)(int *, int *, int *, int *, int *, Uint64))(uintptr_t)next;
    bridge->MenuWarp = (OPENHARMONY_MenuWarpRequest)(uintptr_t)request;
    return bridge->MenuWarp;
}

static bool OPENHARMONY_TryWarpMenuCursor(SDL_Window *window, float x, float y)
{
    const SDL_WindowID target = window->id;
    if (window != SDL_GetMouseFocus() || !OPENHARMONY_ControlReady(target) ||
        window != OPENHARMONY_AMCL_GetLiveInputWindow(target) || window != SDL_GetMouseFocus()) return false;
    if (host_menu_warp_dispatching && host_control_target == window->id && host_last_x == x && host_last_y == y) return true;
    OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
    if (!bridge || !bridge->InteractionFence || bridge->IsGrabbing()) return false;
    OPENHARMONY_MenuWarpRequest request = OPENHARMONY_GetMenuWarpRequest(bridge);
    const Uint64 order = request ? request(AMCL_BACKEND_ID_SDL3, window->id, x, y) : 0;
    if (!order) return false;
    if (bridge->pump_budget || host_control_dispatch_depth) {
        bridge->pending_menu_warp_order = order;
        bridge->pending_menu_warp_target = target;
    } else {
        /* 窗口初始化返回前交付有限前缀；回调内新请求在外层交付完成后按序消费。 */
        bridge->pump_order_limit = order;
        OPENHARMONY_PumpOrderedEvents(bridge, target);
        bridge->pump_order_limit = UINT64_MAX;
    }
    return true;
}

static bool OPENHARMONY_WarpMenuGlobal(float x, float y)
{
    SDL_Window *window = SDL_GetMouseFocus();
    int origin_x, origin_y;
    if (window && window == OPENHARMONY_AMCL_GetInputWindow() && SDL_GetWindowPosition(window, &origin_x, &origin_y) &&
        SDL_AMCL_TryWarpMenuCursor(window, x - (float)origin_x, y - (float)origin_y)) return true;
    return SDL_Unsupported();
}

static bool OPENHARMONY_WarpMouse(SDL_Window *window, float x, float y)
{
    if (!host_presented_active || !window ||
        !window->internal ||
        window->internal->role != OPENHARMONY_WINDOW_PRESENTED) {
        return SDL_SetError("OpenHarmony: cursor warp is only available for the presented window");
    }
    OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
    if (!bridge || !bridge->SetLookCursor) {
        return SDL_Unsupported();
    }
    // The host treats this as "the caller's idea of where the cursor is",
    // which is exactly what it needs to keep its own reference point aligned.
    bridge->SetLookCursor((double)x, (double)y);
    host_baseline_valid = false;
    return true;
}

// There is no system cursor to manipulate on this platform, but the mouse
// subsystem still expects a cursor object to exist. Hand back a bare
// SDL_Cursor so cursor bookkeeping in SDL_mouse.c has something to hold;
// visibility is entirely the host's business.
static SDL_Cursor *OPENHARMONY_CreateDefaultCursor(void)
{
    return (SDL_Cursor *)SDL_calloc(1, sizeof(SDL_Cursor));
}

static SDL_Cursor *OPENHARMONY_CreateCursor(SDL_Surface *surface, int hot_x, int hot_y)
{
    (void)surface;
    (void)hot_x;
    (void)hot_y;
    return (SDL_Cursor *)SDL_calloc(1, sizeof(SDL_Cursor));
}

static SDL_Cursor *OPENHARMONY_CreateSystemCursor(SDL_SystemCursor id)
{
    (void)id;
    return (SDL_Cursor *)SDL_calloc(1, sizeof(SDL_Cursor));
}

static void OPENHARMONY_FreeCursor(SDL_Cursor *cursor)
{
    SDL_free(cursor);
}

static bool OPENHARMONY_ShowCursor(SDL_Cursor *cursor)
{
    (void)cursor;
    return true;  // host owns whether anything is drawn.
}

static SDL_MouseButtonFlags OPENHARMONY_GlobalMouseState(float *x, float *y)
{
    const SDL_MouseButtonFlags buttons = SDL_GetMouseState(x, y);
    SDL_Window *window = SDL_GetMouseFocus();
    int origin_x = 0;
    int origin_y = 0;
    /* 游戏用 global - SDL_GetWindowPosition 恢复窗口内坐标。全屏的原点也是 SDL 决定的，
       使用同一入口避免把宿主可绘区偏移或物理/逻辑缩放再算一次。 */
    if (window && window->internal && window->internal->role == OPENHARMONY_WINDOW_PRESENTED && (x || y) && SDL_GetWindowPosition(window, &origin_x, &origin_y)) {
        if (x) *x += (float)origin_x;
        if (y) *y += (float)origin_y;
    }
    return buttons;
}

void OPENHARMONY_AMCL_InitMouse(void)
{
    OPENHARMONY_ResetHostBridgeForPid();
    OPENHARMONY_CloseControl();
    /* A new SDL video lifetime starts inactive even if a previous lifetime
     * ended through an abbreviated teardown.  Explicitly close both host
     * consumers before clearing the local activation bits. */
    if (SDL_GetAtomicInt(&host_bridge_state) == AMCL_BRIDGE_READY) {
        OPENHARMONY_TypedSetActiveFn typed_set_active =
            OPENHARMONY_GetTypedSetActive(&host_bridge);
        if (host_bridge.typed_activated && typed_set_active) {
            typed_set_active(AMCL_BACKEND_ID_SDL3, 0);
        }
        if (host_bridge.legacy_activated && host_bridge.SetActive) {
            host_bridge.SetActive(0);
        }
        host_bridge.typed_activated = false;
        host_bridge.legacy_activated = false;
    }
    host_presented_active = false;
    host_capture_requested = false;
    host_capture_active = false;
    host_relative_disable_authority = AMCL_RELATIVE_DISABLE_NONE;
    host_surface_context_generation = 0u;
    host_unclassified_relative_release_count = 0u;
    SDL_Mouse *mouse = SDL_GetMouse();
    if (!mouse) {
        return;
    }

    /* 游戏用global减窗口原点恢复菜单坐标，平板/手机的非零窗口原点也只换算一次。 */
    mouse->GetGlobalMouseState = OPENHARMONY_GlobalMouseState;
    mouse->CreateCursor = OPENHARMONY_CreateCursor;
    mouse->CreateSystemCursor = OPENHARMONY_CreateSystemCursor;
    mouse->ShowCursor = OPENHARMONY_ShowCursor;
    mouse->FreeCursor = OPENHARMONY_FreeCursor;
    mouse->WarpMouse = OPENHARMONY_WarpMouse;
    mouse->TryWarpMenuCursor = OPENHARMONY_TryWarpMenuCursor;
    mouse->WarpMouseGlobal = OPENHARMONY_WarpMenuGlobal;
    mouse->SetRelativeMouseMode = OPENHARMONY_SetRelativeMouseMode;

    SDL_SetDefaultCursor(OPENHARMONY_CreateDefaultCursor());

    /* Activation is completed by the presented-window ShowWindow hook.  A
     * hidden utility pbuffer must not claim the host input stream while the
     * visible surface has not been created yet. */
    host_baseline_valid = false;
}

void OPENHARMONY_AMCL_QuitMouse(void)
{
    // The SDL window still exists while the mouse driver quits, so release first. SetActive(0)
    // then discards every pending pre-present transaction and aligns the consumer to "now";
    // neither a held button nor an old token may cross into the next SDL window generation.
    OPENHARMONY_AMCL_SetPresentedActive(false);
    OPENHARMONY_CloseControl();
    /* SDL_QuitMouse() skips the backend false hook when host loss already made
     * the global relative bit false.  Teardown nevertheless ends the retained
     * application request, so clear the process-wide bridge explicitly. */
    OPENHARMONY_HostBridge *bridge = OPENHARMONY_GetHostBridge();
    if (bridge && bridge->SetGrabState) {
        bridge->SetGrabState(0);
    }
    host_capture_requested = false;
    host_capture_active = false;
    host_relative_disable_authority = AMCL_RELATIVE_DISABLE_NONE;
    host_baseline_valid = false;
}

// ===========================================================================
// Live-window surface recovery (host-injected windows only)
// ===========================================================================
// A host-injected window retains an ABI-v2 lease while its EGL surface is live.
// When the host destroys/recreates its XComponent surface (background /
// foreground cycle, rotation, fold), the broker publishes a new generation;
// the render/pump owner compares the lock-free generation/state pair and
// rebuilds only the presented window surface.  Auxiliary pbuffer windows and
// SDL-owned XComponent callbacks are outside this recovery path.


// ---------------------------------------------------------------------------
// Versioned NativeWindow lease broker
// ---------------------------------------------------------------------------
// The host and SDL can be loaded in different OpenHarmony linker namespaces.
// A raw NativeWindow pointer copied from getenv() is not an ownership proof:
// the host may retire it immediately after publication.  The broker descriptor
// is process-lifetime storage owned by the XComponent host and performs the
// reference operation back in that owner image.
#define AMCL_NATIVE_WINDOW_LEASE_BROKER_ENV "AMCL_NATIVE_WINDOW_LEASE_BROKER"
#define AMCL_NATIVE_WINDOW_LEASE_BROKER_ABI_VERSION 2u

#define AMCL_NATIVE_WINDOW_LEASE_BROKER_V2_CORE_SIZE \
    ((Uint32)(offsetof(AMCL_NativeWindowLeaseBrokerV2, endInputPublication) + \
              sizeof(((AMCL_NativeWindowLeaseBrokerV2 *)0)->endInputPublication)))
#define AMCL_NATIVE_WINDOW_LEASE_BROKER_V2_PEEK_SIZE \
    ((Uint32)(offsetof(AMCL_NativeWindowLeaseBrokerV2, peekState) + \
              sizeof(((AMCL_NativeWindowLeaseBrokerV2 *)0)->peekState)))

/* Keep the private SDL mirror mechanically self-consistent.  The host side
 * has the same C layout assertions in its shared ABI header; these checks do
 * not make a foreign pointer safe by themselves, but they prevent an SDL-only
 * field insertion/reordering from silently changing the wire contract. */
SDL_COMPILE_TIME_ASSERT(amcl_lease_broker_acquire_offset,
                        offsetof(AMCL_NativeWindowLeaseBrokerV2, acquire) ==
                            sizeof(Uint32) * 2);
SDL_COMPILE_TIME_ASSERT(amcl_lease_broker_release_offset,
                        offsetof(AMCL_NativeWindowLeaseBrokerV2, release) ==
                            offsetof(AMCL_NativeWindowLeaseBrokerV2, acquire) +
                                sizeof(((AMCL_NativeWindowLeaseBrokerV2 *)0)->acquire));
SDL_COMPILE_TIME_ASSERT(amcl_lease_broker_core_layout,
                        AMCL_NATIVE_WINDOW_LEASE_BROKER_V2_CORE_SIZE ==
                            offsetof(AMCL_NativeWindowLeaseBrokerV2, endInputPublication) +
                                sizeof(((AMCL_NativeWindowLeaseBrokerV2 *)0)->endInputPublication));
SDL_COMPILE_TIME_ASSERT(amcl_lease_broker_tail_layout,
                        AMCL_NATIVE_WINDOW_LEASE_BROKER_V2_PEEK_SIZE <=
                            sizeof(AMCL_NativeWindowLeaseBrokerV2));
SDL_COMPILE_TIME_ASSERT(amcl_presentation_broker_tail_layout,
                        AMCL_PRESENTATION_BROKER_SIZE <= sizeof(AMCL_NativeWindowLeaseBrokerV2));

static bool OPENHARMONY_AMCL_BrokerDescriptorValid(
    const AMCL_NativeWindowLeaseBrokerV2 *broker)
{
    if (!broker || broker->abiVersion != AMCL_NATIVE_WINDOW_LEASE_BROKER_ABI_VERSION ||
        broker->structSize < AMCL_NATIVE_WINDOW_LEASE_BROKER_V2_CORE_SIZE ||
        !broker->acquire || !broker->release ||
        !broker->beginInputPublication || !broker->endInputPublication) {
        return false;
    }

    /* Hybrid recovery has no safe full-acquire operation on the steady path,
     * so the atomic generation/state pair is mandatory for this consumer.
     * Accepting a core-only v2 descriptor would make Peek return a permanent
     * zero epoch and silently disable surface recovery. */
    if (broker->structSize < AMCL_NATIVE_WINDOW_LEASE_BROKER_V2_PEEK_SIZE ||
        !broker->peekGeneration || !broker->peekState) {
        return false;
    }
    return true;
}

static bool OPENHARMONY_AMCL_BrokerHasPeek(
    const AMCL_NativeWindowLeaseBrokerV2 *broker)
{
    return OPENHARMONY_AMCL_BrokerDescriptorValid(broker) &&
           broker->peekGeneration && broker->peekState;
}

static void *amcl_native_window_lease_broker_atomic;
static SDL_AtomicInt amcl_native_window_lease_broker_rejected;
static SDL_AtomicInt amcl_native_window_lease_broker_present;
static SDL_AtomicInt amcl_native_window_lease_broker_pid;

static SDL_VideoData *OPENHARMONY_AMCL_GetVideoData(void)
{
    SDL_VideoDevice *device = SDL_GetVideoDevice();
    return device ? (SDL_VideoData *)device->internal : NULL;
}

static const AMCL_NativeWindowLeaseBrokerV2 *OPENHARMONY_AMCL_ResolveLeaseBroker(void)
{
    const int current_pid = (int)getpid();
    const int cached_pid = SDL_GetAtomicInt(&amcl_native_window_lease_broker_pid);
    if (cached_pid != current_pid &&
        SDL_CompareAndSwapAtomicInt(&amcl_native_window_lease_broker_pid,
                                    cached_pid, current_pid)) {
        /* A forked launcher child inherits the parent's static address space,
         * but not necessarily the host publication. Force a fresh descriptor
         * parse in the child. */
        SDL_SetAtomicPointer(&amcl_native_window_lease_broker_atomic, NULL);
        SDL_SetAtomicInt(&amcl_native_window_lease_broker_rejected, 0);
        SDL_SetAtomicInt(&amcl_native_window_lease_broker_present, 0);
    }
    const AMCL_NativeWindowLeaseBrokerV2 *cached =
        (const AMCL_NativeWindowLeaseBrokerV2 *)SDL_GetAtomicPointer(
            &amcl_native_window_lease_broker_atomic);
    if (cached) {
        return cached;
    }

    const char *encoded = SDL_getenv_unsafe(AMCL_NATIVE_WINDOW_LEASE_BROKER_ENV);
    if (!encoded || !*encoded) {
        return NULL;
    }
    SDL_SetAtomicInt(&amcl_native_window_lease_broker_present, 1);

    char descriptor[128];
    SDL_strlcpy(descriptor, encoded, sizeof(descriptor));
    char *colon = SDL_strchr(descriptor, ':');
    if (!colon) {
        SDL_SetAtomicInt(&amcl_native_window_lease_broker_rejected, 1);
        return NULL;
    }
    *colon = '\0';
    char *end = NULL;
    const unsigned long abi = SDL_strtoul(descriptor, &end, 10);
    if (!end || end == descriptor || *end != '\0' ||
        abi != AMCL_NATIVE_WINDOW_LEASE_BROKER_ABI_VERSION) {
        SDL_SetAtomicInt(&amcl_native_window_lease_broker_rejected, 1);
        return NULL;
    }
    const unsigned long long raw = SDL_strtoull(colon + 1, &end, 0);
    if (!end || end == (colon + 1) || *end != '\0' || raw == 0) {
        SDL_SetAtomicInt(&amcl_native_window_lease_broker_rejected, 1);
        return NULL;
    }

    const AMCL_NativeWindowLeaseBrokerV2 *broker =
        (const AMCL_NativeWindowLeaseBrokerV2 *)(uintptr_t)raw;
    if (!OPENHARMONY_AMCL_BrokerDescriptorValid(broker)) {
        SDL_SetAtomicInt(&amcl_native_window_lease_broker_rejected, 1);
        return NULL;
    }
    SDL_SetAtomicInt(&amcl_native_window_lease_broker_rejected, 0);
    SDL_MemoryBarrierRelease();
    SDL_SetAtomicPointer(&amcl_native_window_lease_broker_atomic,
                         (void *)broker);
    return broker;
}

static bool OPENHARMONY_AMCL_AcquireNativeWindowLeaseInternal(
    SDL_WindowData *data, int *width, int *height, Uint64 *generation,
    bool steady_state, bool *new_reference)
{
    if (width) {
        *width = 0;
    }
    if (height) {
        *height = 0;
    }
    if (generation) {
        *generation = 0;
    }
    if (new_reference) {
        *new_reference = false;
    }
    if (!data) {
        return false;
    }

    const AMCL_NativeWindowLeaseBrokerV2 *broker =
        OPENHARMONY_AMCL_ResolveLeaseBroker();
    if (broker) {
        void *native_window = NULL;
        int native_width = 0;
        int native_height = 0;
        Uint64 native_generation = 0;
        const bool can_retain = data->native_window_lease_owned &&
                                data->native_window_lease_broker == broker;
        const int status = broker->acquire(
            can_retain ? data->native_window : NULL,
            can_retain ? data->native_window_lease_generation : 0,
            &native_window, &native_width, &native_height,
            &native_generation);
        const bool valid_output = native_window && native_width > 0 &&
                                  native_height > 0 && native_generation != 0;
        const bool retained_match = can_retain &&
                                    native_window == data->native_window &&
                                    native_generation ==
                                        data->native_window_lease_generation;
        if (status == 2 && (!valid_output || !retained_match)) {
            return SDL_SetError("OpenHarmony: lease broker returned invalid retained status");
        }
        if (status == 1 && !valid_output) {
            if (native_window) {
                broker->release(native_window);
            }
            return SDL_SetError("OpenHarmony: lease broker returned an invalid acquired snapshot");
        }
        if ((status == 1 || status == 2) && valid_output) {
            data->native_window = native_window;
            data->native_window_lease_broker = broker;
            /* status 1 adds a reference; status 2 confirms the retained one. */
            data->native_window_lease_owned = status == 1 ? true :
                                                       data->native_window_lease_owned;
            data->native_window_lease_generation = native_generation;
            if (status == 1) {
                if (new_reference) {
                    *new_reference = true;
                }
                SDL_VideoData *videodata = OPENHARMONY_AMCL_GetVideoData();
                if (videodata) {
                    videodata->lease_acquire++;
                    videodata->full_acquire++;
                    if (steady_state) {
                        videodata->steady_full_acquire++;
                    }
                }
            }
            if (width) {
                *width = native_width;
            }
            if (height) {
                *height = native_height;
            }
            if (generation) {
                *generation = native_generation;
            }
            return true;
        }
        if (status != 0) {
            return SDL_SetError("OpenHarmony: lease broker returned unknown status %d",
                                status);
        }
        /* A published broker is authoritative.  SUSPENDED/CLEARED is a
         * recoverable publication state, not permission to use a borrowed
         * pointer or another acquisition channel. */
        return false;
    }
    if (SDL_GetAtomicInt(&amcl_native_window_lease_broker_rejected) ||
        SDL_GetAtomicInt(&amcl_native_window_lease_broker_present)) {
        return SDL_SetError("OpenHarmony: host lease broker descriptor is invalid");
    }

    /* Host-injected windows have one ownership protocol.  A missing or
     * malformed broker is a hard failure; never turn a borrowed environment
     * pointer into a fake lease.  SDL-owned XComponent windows bypass this
     * helper entirely and retain their callback-owned lifetime. */
    return SDL_SetError(
        "OpenHarmony: host NativeWindow lease broker unavailable or invalid");
}

bool OPENHARMONY_AMCL_AcquireNativeWindowLease(SDL_WindowData *data,
                                                int *width, int *height,
                                                Uint64 *generation)
{
    return OPENHARMONY_AMCL_AcquireNativeWindowLeaseInternal(
        data, width, height, generation, false, NULL);
}

void OPENHARMONY_AMCL_ReleaseNativeWindowLease(SDL_WindowData *data)
{
    if (!data) {
        return;
    }
    if (data->native_window_lease_owned && data->native_window &&
        data->native_window_lease_broker) {
        const AMCL_NativeWindowLeaseBrokerV2 *broker =
            (const AMCL_NativeWindowLeaseBrokerV2 *)data->native_window_lease_broker;
        if (OPENHARMONY_AMCL_BrokerDescriptorValid(broker)) {
            broker->release(data->native_window);
            SDL_VideoData *videodata = OPENHARMONY_AMCL_GetVideoData();
            if (videodata) {
                videodata->lease_release++;
            }
        }
    }
    data->native_window_lease_broker = NULL;
    data->native_window_lease_owned = false;
    data->native_window_lease_generation = 0;
}


/* 失败路径通知既有宿主，不在多线程游戏中改写 environ。 */
void OPENHARMONY_AMCL_RequestRendererRestart(void)
{
    int status;
    const AmclEnvWireV1 *wire = AmclParseEnvWire(SDL_getenv_unsafe(AMCL_ENV_REGISTRY_NAME),
                                                 (uint64_t)getpid(), &status);
    if (wire) {
        status = wire->store(AMCL_RENDERER_RESTART_NAME, "1");
    }
    if (status < 0) {
        const char *current = SDL_getenv_unsafe(AMCL_RENDERER_RESTART_NAME);
        if (!current || SDL_strcmp(current, "1") != 0) {
            SDL_LogWarn(SDL_LOG_CATEGORY_VIDEO, "AMCL renderer restart notification failed: %d", status);
        }
    }
}

static bool OPENHARMONY_AMCL_PresentationFailure(SDL_WindowData *data, const char *operation)
{
    OPENHARMONY_AMCL_RequestRendererRestart();
    SDL_VideoData *videodata = OPENHARMONY_AMCL_GetVideoData();
    if (videodata) {
        videodata->renderer_fatal = true;
    }
    SDL_LogError(SDL_LOG_CATEGORY_VIDEO,
                 "OPENHARMONY_PRESENTATION event=fatal operation=%s token=%" SDL_PRIu64 " live=%u",
                 operation, data ? data->presentation.token : 0,
                 data ? AMCL_PresentationLive(&data->presentation) : 0);
    return SDL_SetError("OpenHarmony presentation ownership failure: %s", operation);
}

#ifdef SDL_VIDEO_OPENGL_EGL
typedef struct OPENHARMONY_PresentationCreateContext
{
    SDL_VideoDevice *device;
    SDL_Window *window;
} OPENHARMONY_PresentationCreateContext;

static void *OPENHARMONY_AMCL_CreateSurfaceCallback(void *context, void *native_window)
{
    OPENHARMONY_PresentationCreateContext *create = context;
    return SDL_EGL_CreateSurface(create->device, create->window, (NativeWindowType)native_window);
}

static bool OPENHARMONY_AMCL_DestroySurfaceCallback(void *context, void *surface)
{
    SDL_VideoDevice *_this = context;
    if (!_this || !_this->egl_data || !_this->egl_data->eglDestroySurface) {
        return SDL_SetError("OpenHarmony: EGL provider disappeared before surface retirement");
    }
    if (_this->egl_data->eglDestroySurface(_this->egl_data->egl_display, (EGLSurface)surface) != EGL_TRUE) {
        const EGLint error = _this->egl_data->eglGetError();
        return SDL_EGL_SetErrorEx("OpenHarmony: presented surface retirement failed", "eglDestroySurface", error);
    }
    return true;
}
#endif

SDL_EGLSurface OPENHARMONY_AMCL_CreatePresentedSurface(SDL_VideoDevice *_this,
    SDL_Window *window, SDL_WindowData *data, const SDL_WindowData *candidate)
{
#ifdef SDL_VIDEO_OPENGL_EGL
    if (!data || !candidate || data->role != OPENHARMONY_WINDOW_PRESENTED) {
        SDL_SetError("OpenHarmony: only presented OpenGL windows can claim presentation");
        return NULL;
    }
    if (data->native_xcomponent) {
        /* Standalone SDL owns its XComponent; it has no AMCL host broker. */
        return SDL_EGL_CreateSurface(_this, window, (NativeWindowType)candidate->native_window);
    }
    OPENHARMONY_PresentationCreateContext context = { _this, window };
    const AMCL_NativeWindowLeaseBrokerV2 *broker = candidate->native_window_lease_broker;
    const SDL_EGLSurface surface = AMCL_PresentationCreate(&data->presentation, broker,
        candidate->native_window, candidate->native_window_lease_generation,
        &context, OPENHARMONY_AMCL_CreateSurfaceCallback);
    if (!surface) {
        SDL_SetError("OpenHarmony: presented GL surface creation or ownership claim failed");
    }
    return surface;
#else
    (void)_this;
    (void)window;
    (void)data;
    (void)candidate;
    return NULL;
#endif
}

bool OPENHARMONY_AMCL_RetirePresentedSurface(SDL_VideoDevice *_this,
    SDL_WindowData *data, SDL_EGLSurface surface)
{
#ifdef SDL_VIDEO_OPENGL_EGL
    if (!surface) return true;
    const bool retired = data->native_xcomponent
        ? OPENHARMONY_AMCL_DestroySurfaceCallback(_this, surface)
        : AMCL_PresentationRetire(&data->presentation, surface, _this,
                                  OPENHARMONY_AMCL_DestroySurfaceCallback);
    return retired ? true : OPENHARMONY_AMCL_PresentationFailure(data, "surface-retirement");
#else
    (void)_this;
    (void)data;
    return surface == NULL;
#endif
}

bool OPENHARMONY_AMCL_MovePresentation(SDL_WindowData *data, void *native_window, Uint64 generation)
{
    if (data->native_xcomponent) return true;
    /* The same session can retain old and candidate resources while preparing
     * a transaction, but cannot move its token until old resources retire. */
    if (!AMCL_PresentationMove(&data->presentation, native_window, generation)) {
        return SDL_SetError("OpenHarmony: presentation generation changed during recovery");
    }
    return true;
}

bool OPENHARMONY_AMCL_ReleasePresentation(SDL_WindowData *data)
{
    if (!data || !data->presentation.token) return true;
    const Uint64 token = data->presentation.token;
    if (!AMCL_PresentationRelease(&data->presentation)) {
        return OPENHARMONY_AMCL_PresentationFailure(data, "token-release-before-retirement");
    }
    SDL_LogInfo(SDL_LOG_CATEGORY_VIDEO,
                "OPENHARMONY_PRESENTATION event=release token=%" SDL_PRIu64
                " created=%" SDL_PRIu64 " destroyed=%" SDL_PRIu64 " rejected=%" SDL_PRIu64 " live=0",
                token, data->presentation.created, data->presentation.destroyed, data->presentation.rejected);
    return true;
}
Uint64 OPENHARMONY_AMCL_PeekNativeWindowGeneration(void)
{
    const AMCL_NativeWindowLeaseBrokerV2 *broker =
        OPENHARMONY_AMCL_ResolveLeaseBroker();
    if (OPENHARMONY_AMCL_BrokerHasPeek(broker)) {
        return broker->peekGeneration();
    }
    return 0;
}

unsigned int OPENHARMONY_AMCL_PeekNativeWindowState(void)
{
    const AMCL_NativeWindowLeaseBrokerV2 *broker =
        OPENHARMONY_AMCL_ResolveLeaseBroker();
    if (OPENHARMONY_AMCL_BrokerHasPeek(broker)) {
        return (unsigned int)broker->peekState();
    }
    return AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED;
}

/* 两次读到同一发布代次只能作为快速路径提示。写入期间可能观察到上一状态，
 * 转交资源和放行输入还要核对完整 owner 与当次绘制资格。 */
bool OPENHARMONY_AMCL_ReadStableNativeWindowPublication(
    Uint64 *generation, unsigned int *state)
{
    const AMCL_NativeWindowLeaseBrokerV2 *broker =
        OPENHARMONY_AMCL_ResolveLeaseBroker();
    if (!OPENHARMONY_AMCL_BrokerHasPeek(broker)) {
        /* Do not turn a missing/invalid broker into a stable zero epoch.  A
         * caller with an existing surface must treat that as publication loss
         * and enter the explicit suspended/retry path. */
        return false;
    }
    for (int attempt = 0; attempt < 3; ++attempt) {
        const Uint64 first = broker->peekGeneration();
        const unsigned int observed = (unsigned int)broker->peekState();
        const Uint64 second = broker->peekGeneration();
        if (first == second) {
            if (generation) {
                *generation = second;
            }
            if (state) {
                *state = observed;
            }
            return true;
        }
    }
    return false;
}

/* Broker-backed recovery.  Host-injected windows never use a borrowed
 * snapshot/refcount fallback; SDL-owned XComponent callbacks have their own
 * lifecycle and bypass this protocol. */
#ifdef SDL_VIDEO_OPENGL_EGL
static void OPENHARMONY_AMCL_RefreshDisplayDesktopMode(int w, int h);
#endif

static void OPENHARMONY_AMCL_ReleasePendingLease(SDL_WindowData *data)
{
    if (!data) {
        return;
    }
    if (data->amcl_pending_lease_owned && data->amcl_pending_native_window &&
        data->amcl_pending_lease_broker) {
        SDL_WindowData pending;
        SDL_zero(pending);
        pending.native_window = data->amcl_pending_native_window;
        pending.native_window_lease_broker = data->amcl_pending_lease_broker;
        pending.native_window_lease_owned = true;
        pending.native_window_lease_generation = data->amcl_pending_generation;
        OPENHARMONY_AMCL_ReleaseNativeWindowLease(&pending);
    }
    data->amcl_pending_native_window = NULL;
    data->amcl_pending_lease_broker = NULL;
    data->amcl_pending_lease_owned = false;
    data->amcl_pending_generation = 0;
    data->amcl_pending_width = 0;
    data->amcl_pending_height = 0;
}

void OPENHARMONY_AMCL_ReleasePendingNativeWindowLease(SDL_WindowData *data)
{
    OPENHARMONY_AMCL_ReleasePendingLease(data);
}

static void OPENHARMONY_AMCL_StorePendingLease(
    SDL_WindowData *data, const SDL_WindowData *candidate,
    int width, int height, Uint64 generation, bool owns_new_reference)
{
    OPENHARMONY_AMCL_ReleasePendingLease(data);
    data->amcl_pending_native_window = candidate->native_window;
    data->amcl_pending_lease_broker = candidate->native_window_lease_broker;
    /* A pending tuple is always an independently retained lease.  The
     * status=2 broker result reuses data's current lease and therefore must
     * never be stored as an unowned tuple. */
    data->amcl_pending_lease_owned = owns_new_reference;
    data->amcl_pending_generation = generation;
    data->amcl_pending_width = width;
    data->amcl_pending_height = height;
}

static void OPENHARMONY_AMCL_CommitGeometry(SDL_Window *window,
                                            SDL_WindowData *data,
                                            int width, int height)
{
    (void)window;
    data->surface_width = width;
    data->surface_height = height;
}

static bool OPENHARMONY_AMCL_GetRecoveryCandidate(
    SDL_WindowData *data, SDL_WindowData *candidate,
    int *width, int *height, Uint64 *generation,
    bool *owns_new_reference, bool *from_pending, bool steady_state)
{
    SDL_zero(*candidate);
    *owns_new_reference = false;
    *from_pending = false;
    if (data->amcl_pending_native_window &&
        data->amcl_pending_generation != 0) {
        if (!data->amcl_pending_lease_owned ||
            !data->amcl_pending_lease_broker) {
            OPENHARMONY_AMCL_ReleasePendingLease(data);
            return false;
        }
        const AMCL_NativeWindowLeaseBrokerV2 *pending_broker =
            (const AMCL_NativeWindowLeaseBrokerV2 *)data->amcl_pending_lease_broker;
        if (!OPENHARMONY_AMCL_BrokerDescriptorValid(pending_broker)) {
            OPENHARMONY_AMCL_ReleasePendingLease(data);
            return false;
        }
        candidate->native_window = data->amcl_pending_native_window;
        candidate->native_window_lease_broker = data->amcl_pending_lease_broker;
        candidate->native_window_lease_owned = data->amcl_pending_lease_owned;
        candidate->native_window_lease_generation = data->amcl_pending_generation;
        *width = data->amcl_pending_width;
        *height = data->amcl_pending_height;
        *generation = data->amcl_pending_generation;
        *owns_new_reference = true;
        *from_pending = true;
        if (!candidate->native_window || *width <= 0 || *height <= 0 ||
            *generation == 0) {
            OPENHARMONY_AMCL_ReleasePendingLease(data);
            return false;
        }
        return true;
    }

    candidate->native_window = data->native_window;
    candidate->native_window_lease_broker = data->native_window_lease_broker;
    candidate->native_window_lease_owned = data->native_window_lease_owned;
    candidate->native_window_lease_generation = data->native_window_lease_generation;
    if (!OPENHARMONY_AMCL_AcquireNativeWindowLeaseInternal(
            candidate, width, height, generation, steady_state,
            owns_new_reference)) {
        return false;
    }
    return true;
}

#ifdef SDL_VIDEO_OPENGL_EGL
static void OPENHARMONY_AMCL_CommitCurrentCache(SDL_VideoDevice *_this,
                                                SDL_Window *window,
                                                SDL_GLContext context);

static bool OPENHARMONY_AMCL_RebindPreviousSurface(
    SDL_VideoDevice *_this, SDL_Window *previous_window,
    SDL_GLContext context)
{
    if (!previous_window || !previous_window->internal || !context) {
        const bool result = SDL_EGL_MakeCurrent(_this, NULL, NULL);
        if (result) {
            OPENHARMONY_AMCL_CommitCurrentCache(_this, NULL, NULL);
        }
        return result;
    }
    SDL_WindowData *previous = previous_window->internal;
    if (previous->egl_surface == EGL_NO_SURFACE) {
        return false;
    }
    const bool result = SDL_EGL_MakeCurrent(_this, previous->egl_surface, context);
    if (result) {
        OPENHARMONY_AMCL_CommitCurrentCache(_this, previous_window, context);
    }
    return result;
}

static void OPENHARMONY_AMCL_CommitCurrentCache(SDL_VideoDevice *_this,
                                                SDL_Window *window,
                                                SDL_GLContext context)
{
    SDL_Window *previous = SDL_GL_GetCurrentWindow();
    if (previous && previous != window && previous->internal) {
        previous->internal->is_current = false;
        previous->internal->owner_thread = 0;
    }
    if (window && window->internal) {
        window->internal->is_current = true;
        window->internal->owner_thread = SDL_GetCurrentThreadID();
        window->internal->last_context = context;
    }
    _this->current_glwin = window;
    _this->current_glctx = context;
    SDL_SetTLS(&_this->current_glwin_tls, window, NULL);
    SDL_SetTLS(&_this->current_glctx_tls, context, NULL);
}

static bool OPENHARMONY_AMCL_IsContextLostError(EGLint error);


static void OPENHARMONY_AMCL_PreserveRecoveryCandidate(SDL_WindowData *data,
    const SDL_WindowData *candidate, int width, int height, Uint64 generation,
    bool owns_new_reference)
{
    const bool already_pending = data->amcl_pending_lease_owned &&
        data->amcl_pending_native_window == candidate->native_window &&
        data->amcl_pending_lease_broker == candidate->native_window_lease_broker &&
        data->amcl_pending_generation == generation;
    if (owns_new_reference && !already_pending) {
        OPENHARMONY_AMCL_StorePendingLease(data, candidate, width, height, generation, true);
    }
}

static bool OPENHARMONY_AMCL_AbortRecovery(SDL_WindowData *data,
    const SDL_WindowData *candidate, int width, int height, Uint64 generation,
    bool owns_new_reference, const char *operation)
{
    OPENHARMONY_AMCL_PreserveRecoveryCandidate(data, candidate, width, height, generation, owns_new_reference);
    data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
    data->amcl_surface_suspended = true;
    data->amcl_recovery_in_progress = false;
    OPENHARMONY_AMCL_PresentationFailure(data, operation);
    OPENHARMONY_AMCL_SetPresentedActive(false);
    return false;
}

/* Failed driver retirement retains both the resource record and its candidate
 * reference. A transient failed create can retry; an unretired driver resource
 * requires process teardown and must never release the exclusive token. */
static bool OPENHARMONY_AMCL_RetireRecoverySurface(SDL_VideoDevice *_this,
    SDL_WindowData *data, EGLSurface surface, const SDL_WindowData *candidate,
    int width, int height, Uint64 generation, bool owns_new_reference, bool from_pending)
{
    if (OPENHARMONY_AMCL_RetirePresentedSurface(_this, data, surface)) return true;
    if (owns_new_reference && !from_pending) {
        OPENHARMONY_AMCL_PreserveRecoveryCandidate(data, candidate, width, height, generation, true);
    }
    data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
    data->amcl_surface_suspended = true;
    data->amcl_recovery_in_progress = false;
    OPENHARMONY_AMCL_SetPresentedActive(false);
    return false;
}

#ifdef SDL_VIDEO_OPENGL_EGL
/* 仅在候选租约、绑定、间隔回放及旧面处置全部成功后提交。纯几何变化不走此处。 */
static void OPENHARMONY_AMCL_CommitRecoveredDrawable(SDL_WindowData *data, EGLSurface new_surface,
                                                     Uint64 generation, SDL_GLContext context)
{
    data->egl_surface = new_surface;
    /* 地址及发布代次都可能复用。旧表面上的最后一次复制不能作为新表面已绘制的证据。 */
    ++data->amcl_drawable_revision;
    data->amcl_unconfirmed_drawable = true;
    data->amcl_generation = generation;
    data->surface_state = OPENHARMONY_SURFACE_READY;
    data->amcl_surface_suspended = false;
    data->amcl_resume_context = NULL;
    data->amcl_resume_thread = 0;
    data->owner_thread = SDL_GetCurrentThreadID();
    data->last_context = context;
}
#endif

static bool OPENHARMONY_AMCL_SyncBrokerWindow(SDL_VideoDevice *_this,
                                               SDL_Window *window,
                                               SDL_WindowData *data,
                                               SDL_GLContext context,
                                               bool force_revalidate)
{
#ifdef SDL_VIDEO_OPENGL_EGL
    if (!_this || !window || !data || data->amcl_recovery_in_progress) {
        return false;
    }
    const SDL_WindowID window_id = window->id;
    SDL_VideoData *videodata = (SDL_VideoData *)_this->internal;
    if (videodata) {
        videodata->generation_peek++;
    }

    Uint64 published_generation = 0;
    unsigned int published_state = AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED;
    if (!OPENHARMONY_AMCL_ReadStableNativeWindowPublication(
            &published_generation, &published_state)) {
        if (videodata) {
            videodata->generation_mismatch++;
        }
        /* A torn/invalid publication is not permission to keep presenting on
         * the old surface.  Suspend and let the owner-thread boundary retry
         * once a coherent broker tuple can be read. */
        data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
        data->amcl_surface_suspended = true;
        OPENHARMONY_AMCL_ReleasePendingLease(data);
        data->amcl_pending_generation = 0;
        SDL_SetError("OpenHarmony: host NativeWindow publication unavailable");
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }
    if (!published_generation) {
        if (videodata) {
            videodata->generation_mismatch++;
        }
        data->surface_state = OPENHARMONY_SURFACE_LOST;
        data->amcl_surface_suspended = true;
        OPENHARMONY_AMCL_ReleasePendingLease(data);
        data->amcl_pending_generation = 0;
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }
    if (!force_revalidate &&
        published_generation == data->amcl_generation &&
        published_state == AMCL_NATIVE_WINDOW_PUBLICATION_READY &&
        data->surface_state == OPENHARMONY_SURFACE_READY &&
        !data->amcl_surface_suspended) {
        /* A host may have published this generation after VideoInit used the
         * panel-size fallback.  Keep SDL's display/mode cache in the same
         * pixel space even when no EGL surgery is needed. */
        const int width = data->surface_width;
        const int height = data->surface_height;
        const bool geometry_changed = window->w != width || window->h != height;
        OPENHARMONY_AMCL_RefreshDisplayDesktopMode(width, height);
        window = SDL_GetWindowFromID(window_id);
        if (!window || !window->internal) {
            return false;
        }
        data = window->internal;
        if (geometry_changed) {
            OPENHARMONY_AMCL_CommitGeometry(window, data, width, height);
            SDL_SendWindowEvent(window, SDL_EVENT_WINDOW_RESIZED, width, height);
            window = SDL_GetWindowFromID(window_id);
            if (!window || !window->internal) {
                return false;
            }
            SDL_SendWindowEvent(window, SDL_EVENT_WINDOW_PIXEL_SIZE_CHANGED,
                                width, height);
        }
        return SDL_GetWindowFromID(window_id) != NULL;
    }
    if (published_state != AMCL_NATIVE_WINDOW_PUBLICATION_READY) {
        if (videodata) {
            videodata->generation_mismatch++;
        }
        data->surface_state = OPENHARMONY_SURFACE_LOST;
        data->amcl_surface_suspended = true;
        OPENHARMONY_AMCL_ReleasePendingLease(data);
        data->amcl_pending_generation = published_generation;
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }

    SDL_LogInfo(SDL_LOG_CATEGORY_VIDEO,
                "OPENHARMONY_WINDOW schema=1 event=recovery_begin role=presented old_generation=%" SDL_PRIu64 " new_generation=%" SDL_PRIu64 " old_window=%p",
                data->amcl_generation, published_generation,
                data->native_window);

    /* A remembered context is not a current binding. Explicit release or a
     * successful switch frees the surface for another render thread. */
    const SDL_ThreadID current_thread = SDL_GetCurrentThreadID();
    if (data->is_current && data->owner_thread &&
        data->owner_thread != current_thread) {
        data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
        data->amcl_surface_suspended = true;
        data->amcl_pending_generation = published_generation;
        SDL_SetError("OpenHarmony: presented surface recovery deferred to its owner thread");
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }

    if (!context) {
        context = data->amcl_resume_context;
    }
    if (!context || (data->amcl_resume_thread &&
                     data->amcl_resume_thread != SDL_GetCurrentThreadID())) {
        data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
        data->amcl_surface_suspended = true;
        data->amcl_pending_generation = published_generation;
        SDL_SetError("OpenHarmony: presented surface recovery requires its owner thread/context");
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }
    if (!OPENHARMONY_GLES_EnsureWindowConfig(_this, false)) {
        data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
        data->amcl_surface_suspended = true;
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }

    SDL_WindowData candidate;
    int width = 0;
    int height = 0;
    Uint64 generation = 0;
    bool owns_new_reference = false;
    bool candidate_from_pending = false;
    bool had_pending_lease = data->amcl_pending_native_window != NULL;
    if (had_pending_lease && data->amcl_pending_generation != published_generation) {
        OPENHARMONY_AMCL_ReleasePendingLease(data);
        had_pending_lease = false;
    }
    const bool steady_state =
        !force_revalidate &&
        published_generation == data->amcl_generation &&
        data->surface_state == OPENHARMONY_SURFACE_READY &&
        !data->amcl_surface_suspended;
    if (!OPENHARMONY_AMCL_GetRecoveryCandidate(
            data, &candidate, &width, &height, &generation,
            &owns_new_reference, &candidate_from_pending, steady_state)) {
        data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
        data->amcl_surface_suspended = true;
        data->amcl_pending_generation = published_generation;
        SDL_SetError("OpenHarmony: unable to acquire the published NativeWindow lease");
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }
    if (videodata && (generation != data->amcl_generation || force_revalidate)) {
        videodata->generation_mismatch++;
    }

    const bool same_pointer = candidate.native_window == data->native_window;
    const bool same_generation = candidate.native_window_lease_generation ==
                                 data->native_window_lease_generation;
    if (same_pointer && same_generation && !force_revalidate &&
        data->surface_state == OPENHARMONY_SURFACE_READY &&
        !data->amcl_surface_suspended) {
        return true;
    }

    data->amcl_recovery_in_progress = true;
    if (same_pointer && !force_revalidate &&
        data->surface_state == OPENHARMONY_SURFACE_READY &&
        !data->amcl_surface_suspended &&
        AMCL_PresentationCanPreserve(&data->presentation, candidate.native_window, generation)) {
        Uint64 checkpoint_generation = 0;
        unsigned int checkpoint_state = AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED;
        if (!OPENHARMONY_AMCL_ReadStableNativeWindowPublication(
                &checkpoint_generation, &checkpoint_state) ||
            checkpoint_generation != generation ||
            checkpoint_state != AMCL_NATIVE_WINDOW_PUBLICATION_READY) {
            if (candidate_from_pending) {
                OPENHARMONY_AMCL_ReleasePendingLease(data);
            } else if (owns_new_reference) {
                OPENHARMONY_AMCL_ReleaseNativeWindowLease(&candidate);
            }
            data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
            data->amcl_pending_generation = checkpoint_generation;
            data->amcl_surface_suspended = true;
            data->amcl_recovery_in_progress = false;
            OPENHARMONY_AMCL_SetPresentedActive(false);
            return false;
        }
        /* Same NativeWindow, new publication: no surface retirement is needed
         * for the metadata-only atomic token move. */
        if (!OPENHARMONY_AMCL_MovePresentation(data, candidate.native_window, generation)) {
            if (candidate_from_pending) {
                OPENHARMONY_AMCL_ReleasePendingLease(data);
            } else if (owns_new_reference) {
                OPENHARMONY_AMCL_ReleaseNativeWindowLease(&candidate);
            }
            data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
            data->amcl_surface_suspended = true;
            data->amcl_recovery_in_progress = false;
            OPENHARMONY_AMCL_SetPresentedActive(false);
            return false;
        }
        /* Transfer the reference only after the session owns this generation. */
        SDL_WindowData old = *data;
        data->native_window = candidate.native_window;
        data->native_window_lease_broker = candidate.native_window_lease_broker;
        data->native_window_lease_owned = candidate.native_window_lease_owned;
        data->native_window_lease_generation = candidate.native_window_lease_generation;
        data->amcl_generation = generation;
        data->surface_state = OPENHARMONY_SURFACE_READY;
        data->amcl_surface_suspended = false;
        if (owns_new_reference) {
            OPENHARMONY_AMCL_ReleaseNativeWindowLease(&old);
        }
        SDL_SetPointerProperty(SDL_GetWindowProperties(window),
                               SDL_PROP_WINDOW_OPENHARMONY_WINDOW_POINTER,
                               data->native_window);
        const bool geometry_changed = window->w != width || window->h != height;
        OPENHARMONY_AMCL_CommitGeometry(window, data, width, height);
        if (candidate_from_pending) {
            /* The pending lease was transferred into `data`; clear only the
             * bookkeeping tuple and do not release the live lease. */
            data->amcl_pending_native_window = NULL;
            data->amcl_pending_lease_broker = NULL;
            data->amcl_pending_lease_owned = false;
            data->amcl_pending_generation = 0;
            data->amcl_pending_width = 0;
            data->amcl_pending_height = 0;
        } else {
            OPENHARMONY_AMCL_ReleasePendingLease(data);
        }
        data->amcl_recovery_in_progress = false;
        OPENHARMONY_AMCL_RefreshDisplayDesktopMode(width, height);
        window = SDL_GetWindowFromID(window_id);
        if (!window || !window->internal) {
            return false;
        }
        data = window->internal;
        SDL_LogInfo(SDL_LOG_CATEGORY_VIDEO,
                    "OPENHARMONY_WINDOW schema=1 event=recovery_commit role=presented generation=%" SDL_PRIu64 " window=%p size=%dx%d same_pointer=1",
                    data->amcl_generation, data->native_window, width, height);
        if (geometry_changed) {
            SDL_SendWindowEvent(window, SDL_EVENT_WINDOW_RESIZED, width, height);
        }
        /* Run the activation edge last: event delivery above may synchronously
         * destroy the window, so no stale WindowData is touched afterwards. */
        OPENHARMONY_AMCL_UpdatePresentedForeground();
        return true;
    }

    SDL_Window *previous_window = SDL_GL_GetCurrentWindow();
    EGLSurface old_surface = data->egl_surface;
    SDL_WindowData old_lease = *data;
    const bool different_pointer = !same_pointer;
    EGLSurface new_surface = EGL_NO_SURFACE;
    data->amcl_resume_context = context;
    data->amcl_resume_thread = SDL_GetCurrentThreadID();

    if (different_pointer) {
        /* A different NativeWindow can own a second EGLSurface while the old
         * one remains valid. Prove create+bind+interval first, then commit and
         * retire old resources. */
        new_surface = OPENHARMONY_AMCL_CreatePresentedSurface(_this, window, data, &candidate);
        EGLint bind_error = EGL_SUCCESS;
        const bool bind_ok =
            new_surface != EGL_NO_SURFACE &&
            SDL_EGL_MakeCurrentWithError(_this, new_surface, context,
                                         &bind_error);
        if (!bind_ok) {
            if (new_surface != EGL_NO_SURFACE) {
                if (!OPENHARMONY_AMCL_RetireRecoverySurface(_this, data, new_surface, &candidate,
                        width, height, generation, owns_new_reference, candidate_from_pending)) {
                    return false;
                }
            }
            if (owns_new_reference && !candidate_from_pending) {
                OPENHARMONY_AMCL_ReleaseNativeWindowLease(&candidate);
            }
            data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
            data->amcl_surface_suspended = true;
            const bool context_lost =
                OPENHARMONY_AMCL_IsContextLostError(bind_error);
            data->amcl_recovery_in_progress = false;
            OPENHARMONY_AMCL_SetPresentedActive(false);
            if (context_lost) {
                SDL_Window *live_window = SDL_GetWindowFromID(window_id);
                return live_window
                           ? OPENHARMONY_GLES_MarkRendererFatal(
                                 live_window, "surface-recovery-context-lost")
                           : false;
            }
            return false;
        }
        if (previous_window && previous_window != window &&
            previous_window->internal) {
            previous_window->internal->is_current = false;
        }
        data->is_current = true;
    } else {
        /* Same pointer after loss, or a forced BAD_SURFACE revalidation: the
         * platform cannot have two window surfaces for one NativeWindow.
         * Detach/destroy first and retain an explicit pending lease/context so
         * the same owner thread can resume after a transient create failure. */
        if (!had_pending_lease && owns_new_reference) {
            OPENHARMONY_AMCL_StorePendingLease(
                data, &candidate, width, height, generation, true);
        }
        EGLint unbind_error = EGL_SUCCESS;
        const bool unbound =
            previous_window != window ||
            SDL_EGL_MakeCurrentWithError(_this, NULL, NULL, &unbind_error);
        if (!unbound) {
            data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
            data->amcl_surface_suspended = true;
            const bool context_lost =
                OPENHARMONY_AMCL_IsContextLostError(unbind_error);
            data->amcl_recovery_in_progress = false;
            OPENHARMONY_AMCL_SetPresentedActive(false);
            if (context_lost) {
                SDL_Window *live_window = SDL_GetWindowFromID(window_id);
                return live_window
                           ? OPENHARMONY_GLES_MarkRendererFatal(
                                 live_window, "surface-recovery-unbind-context-lost")
                           : false;
            }
            return false;
        }
        if (previous_window == window) {
            OPENHARMONY_AMCL_CommitCurrentCache(_this, NULL, NULL);
        }
        if (old_surface != EGL_NO_SURFACE) {
            if (!OPENHARMONY_AMCL_RetireRecoverySurface(_this, data, old_surface, &candidate,
                    width, height, generation, owns_new_reference, candidate_from_pending)) {
                return false;
            }
        }
        data->egl_surface = EGL_NO_SURFACE;
        SDL_SetPointerProperty(SDL_GetWindowProperties(window),
                               SDL_PROP_WINDOW_OPENHARMONY_SURFACE_POINTER,
                               NULL);
        new_surface = OPENHARMONY_AMCL_CreatePresentedSurface(_this, window, data, &candidate);
        EGLint bind_error = EGL_SUCCESS;
        const bool bind_ok =
            new_surface != EGL_NO_SURFACE &&
            SDL_EGL_MakeCurrentWithError(_this, new_surface, context,
                                         &bind_error);
        if (!bind_ok) {
            if (new_surface != EGL_NO_SURFACE) {
                if (!OPENHARMONY_AMCL_RetireRecoverySurface(_this, data, new_surface, &candidate,
                        width, height, generation, owns_new_reference, candidate_from_pending)) {
                    return false;
                }
            }
            if (previous_window && previous_window != window) {
                OPENHARMONY_AMCL_RebindPreviousSurface(_this, previous_window,
                                                       context);
            }
            data->egl_surface = EGL_NO_SURFACE;
            SDL_SetPointerProperty(SDL_GetWindowProperties(window),
                                   SDL_PROP_WINDOW_OPENHARMONY_SURFACE_POINTER,
                                   NULL);
            data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
            data->amcl_surface_suspended = true;
            const bool context_lost =
                OPENHARMONY_AMCL_IsContextLostError(bind_error);
            data->amcl_recovery_in_progress = false;
            OPENHARMONY_AMCL_SetPresentedActive(false);
            if (context_lost) {
                SDL_Window *live_window = SDL_GetWindowFromID(window_id);
                return live_window
                           ? OPENHARMONY_GLES_MarkRendererFatal(
                                 live_window, "surface-recovery-context-lost")
                           : false;
            }
            return false;
        }
        if (previous_window && previous_window != window &&
            previous_window->internal) {
            previous_window->internal->is_current = false;
        }
        data->is_current = true;
    }

    /* The new surface is current but not published. A presented interval
     * replay is part of the transaction and must succeed before commit. */
    const int previous_has_swap_interval = data->has_swap_interval;
    const int previous_swap_interval = data->swap_interval;
    data->has_swap_interval = 0;
    if (!OPENHARMONY_GLES_ReplaySwapInterval(_this, window, true)) {
        if (previous_window == window) {
            /* `new_surface` is current and the old same-pointer surface was
             * already retired; unbind before destroying the new one. */
            if (!SDL_EGL_MakeCurrent(_this, NULL, NULL)) {
                return OPENHARMONY_AMCL_AbortRecovery(data, &candidate, width, height, generation,
                    owns_new_reference, "rollback-unbind");
            }
            OPENHARMONY_AMCL_CommitCurrentCache(_this, NULL, NULL);
            data->is_current = false;
        } else {
            if (!OPENHARMONY_AMCL_RebindPreviousSurface(_this, previous_window, context)) {
                return OPENHARMONY_AMCL_AbortRecovery(data, &candidate, width, height, generation,
                    owns_new_reference, "rollback-restore");
            }
            data->is_current = false;
        }
        if (!OPENHARMONY_AMCL_RetireRecoverySurface(_this, data, new_surface, &candidate,
                width, height, generation, owns_new_reference, candidate_from_pending)) {
            return false;
        }
        if (!different_pointer) {
            data->egl_surface = EGL_NO_SURFACE;
            SDL_SetPointerProperty(SDL_GetWindowProperties(window),
                                   SDL_PROP_WINDOW_OPENHARMONY_SURFACE_POINTER,
                                   NULL);
        } else {
            data->has_swap_interval = previous_has_swap_interval;
            data->swap_interval = previous_swap_interval;
        }
        if (different_pointer && owns_new_reference && !candidate_from_pending) {
            OPENHARMONY_AMCL_ReleaseNativeWindowLease(&candidate);
        }
        data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
        data->amcl_surface_suspended = true;
        data->amcl_recovery_in_progress = false;
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }

    /* The host may publish another epoch while EGL work is in flight. Never
     * commit a pointer/size pair that was already superseded by the time the
     * new surface became current. */
    Uint64 committed_generation = 0;
    unsigned int committed_state = AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED;
    const bool committed_publication =
        OPENHARMONY_AMCL_ReadStableNativeWindowPublication(
            &committed_generation, &committed_state);
    if (!committed_publication || committed_generation != generation ||
        committed_state != AMCL_NATIVE_WINDOW_PUBLICATION_READY) {
        if (previous_window == window) {
            if (!SDL_EGL_MakeCurrent(_this, NULL, NULL)) {
                return OPENHARMONY_AMCL_AbortRecovery(data, &candidate, width, height, generation,
                    owns_new_reference, "rollback-unbind");
            }
            OPENHARMONY_AMCL_CommitCurrentCache(_this, NULL, NULL);
        } else {
            if (!OPENHARMONY_AMCL_RebindPreviousSurface(_this, previous_window, context)) {
                return OPENHARMONY_AMCL_AbortRecovery(data, &candidate, width, height, generation,
                    owns_new_reference, "rollback-restore");
            }
        }
        /* Rebinding the previous window may make an auxiliary pbuffer
         * current again.  The candidate presented surface is being discarded,
         * so its WindowData must not continue to claim current ownership. */
        data->is_current = false;
        if (!OPENHARMONY_AMCL_RetireRecoverySurface(_this, data, new_surface, &candidate,
                width, height, generation, owns_new_reference, candidate_from_pending)) {
            return false;
        }
        if (different_pointer && owns_new_reference && !candidate_from_pending) {
            OPENHARMONY_AMCL_ReleaseNativeWindowLease(&candidate);
        } else if (!different_pointer &&
                   (candidate_from_pending || owns_new_reference)) {
            OPENHARMONY_AMCL_ReleasePendingLease(data);
        }
        if (different_pointer) {
            data->has_swap_interval = previous_has_swap_interval;
            data->swap_interval = previous_swap_interval;
        } else {
            data->has_swap_interval = 0;
        }
        data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
        data->amcl_surface_suspended = true;
        data->amcl_pending_generation = committed_generation;
        data->amcl_recovery_in_progress = false;
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }

    /* The candidate is bound but has not been presented. Keep the old token
     * exclusively owned while retiring the old driver resource, then move it
     * atomically before publishing the new generation. */
    if (different_pointer && old_surface != EGL_NO_SURFACE) {
        if (!OPENHARMONY_AMCL_RetireRecoverySurface(_this, data, old_surface, &candidate,
                width, height, generation, owns_new_reference, candidate_from_pending)) {
            return false;
        }
    }
    data->egl_surface = EGL_NO_SURFACE;
    if (!OPENHARMONY_AMCL_MovePresentation(data, candidate.native_window, generation)) {
        if (previous_window == window) {
            if (!SDL_EGL_MakeCurrent(_this, NULL, NULL)) {
                return OPENHARMONY_AMCL_AbortRecovery(data, &candidate, width, height, generation, owns_new_reference, "move-rollback-unbind");
            }
            OPENHARMONY_AMCL_CommitCurrentCache(_this, NULL, NULL);
        } else if (!OPENHARMONY_AMCL_RebindPreviousSurface(_this, previous_window, context)) {
            return OPENHARMONY_AMCL_AbortRecovery(data, &candidate, width, height, generation, owns_new_reference, "move-rollback-restore");
        }
        data->is_current = false;
        if (!OPENHARMONY_AMCL_RetireRecoverySurface(_this, data, new_surface, &candidate,
                width, height, generation, owns_new_reference, candidate_from_pending)) {
            return false;
        }
        if (owns_new_reference && !candidate_from_pending) {
            OPENHARMONY_AMCL_PreserveRecoveryCandidate(data, &candidate, width, height, generation, true);
        }
        data->surface_state = OPENHARMONY_SURFACE_RECREATE_PENDING;
        data->amcl_surface_suspended = true;
        data->amcl_recovery_in_progress = false;
        OPENHARMONY_AMCL_SetPresentedActive(false);
        return false;
    }

    data->native_window = candidate.native_window;
    data->native_window_lease_broker = candidate.native_window_lease_broker;
    data->native_window_lease_owned = candidate.native_window_lease_owned;
    data->native_window_lease_generation = candidate.native_window_lease_generation;
    OPENHARMONY_AMCL_CommitRecoveredDrawable(data, new_surface, generation, context);
    OPENHARMONY_AMCL_CommitCurrentCache(_this, window, context);
    SDL_SetPointerProperty(SDL_GetWindowProperties(window),
                           SDL_PROP_WINDOW_OPENHARMONY_WINDOW_POINTER,
                           data->native_window);
    SDL_SetPointerProperty(SDL_GetWindowProperties(window),
                           SDL_PROP_WINDOW_OPENHARMONY_SURFACE_POINTER,
                           (void *)data->egl_surface);
    const bool geometry_changed = window->w != width || window->h != height;
    OPENHARMONY_AMCL_CommitGeometry(window, data, width, height);

    if (owns_new_reference) {
        OPENHARMONY_AMCL_ReleaseNativeWindowLease(&old_lease);
    }
    data->amcl_pending_native_window = NULL;
    data->amcl_pending_lease_broker = NULL;
    data->amcl_pending_lease_owned = false;
    data->amcl_pending_generation = 0;
    data->amcl_pending_width = 0;
    data->amcl_pending_height = 0;
    data->amcl_recovery_in_progress = false;
    OPENHARMONY_AMCL_RefreshDisplayDesktopMode(width, height);
    window = SDL_GetWindowFromID(window_id);
    if (!window || !window->internal) {
        return false;
    }
    data = window->internal;
    SDL_LogInfo(SDL_LOG_CATEGORY_VIDEO,
                "OPENHARMONY_WINDOW schema=1 event=recovery_commit role=presented generation=%" SDL_PRIu64 " window=%p size=%dx%d same_pointer=%d",
                data->amcl_generation, data->native_window, width, height,
                different_pointer ? 0 : 1);
    if (geometry_changed) {
        SDL_SendWindowEvent(window, SDL_EVENT_WINDOW_RESIZED, width, height);
    }
    OPENHARMONY_AMCL_UpdatePresentedForeground();
    return true;
#else
    (void)_this;
    (void)window;
    (void)data;
    (void)context;
    (void)force_revalidate;
    return false;
#endif
}

#endif // SDL_VIDEO_OPENGL_EGL


#ifdef SDL_VIDEO_OPENGL_EGL
// ---------------------------------------------------------------------------
// Display geometry follows the host surface
// ---------------------------------------------------------------------------
static bool OPENHARMONY_AMCL_IsContextLostError(EGLint error)
{
#ifdef EGL_CONTEXT_LOST
    if (error == EGL_CONTEXT_LOST) {
        return true;
    }
#endif
    return error == EGL_BAD_CONTEXT;
}

// On this platform the surface IS the display: there is no mode switching and
// nothing else an application window could cover. VideoInit therefore
// publishes the host-injected size as the desktop mode when a surface is
// already up (SDL_openharmonyvideo.c); this is the live half, keeping the
// mode in step with later host publications (render-scale re-publish, fold /
// rotation, surface rebuild). Without it, every display query -- desktop /
// current mode, the fullscreen mode list that mirrors it, display bounds --
// keeps handing out geometry from a space the surface no longer lives in,
// and callers that size coordinate math from those queries mix the spaces.
static void OPENHARMONY_AMCL_RefreshDisplayDesktopMode(int w, int h)
{
    if (OPENHARMONY_DesktopAvailable()) return;
    if ((w <= 0) || (h <= 0)) {
        return;
    }
    SDL_VideoDisplay *display = SDL_GetVideoDisplay(SDL_GetPrimaryDisplay());
    if (!display) {
        return;
    }
    if ((display->desktop_mode.w == w) && (display->desktop_mode.h == h)) {
        return; // steady state: two int compares per pump
    }
    const SDL_DisplayID display_id = display->id;

    SDL_DisplayMode mode;
    SDL_copyp(&mode, &display->desktop_mode);
    // The old desktop mode keeps ownership of its driver data:
    // SDL_SetDesktopDisplayMode() frees the old mode's `internal`, so handing
    // the same pointer back in would store a freed pointer.
    mode.internal = NULL;
    mode.w = w;
    mode.h = h;

    // The published fullscreen list mirrors the desktop mode 1:1 (see
    // OPENHARMONY_GetDisplayModes). Dropping it here points current_mode back
    // at desktop_mode -- so the bounds fallback in SDL_GetDisplayBounds()
    // follows immediately -- and lets the next enumeration republish the new
    // geometry instead of a mode that no longer exists.
    SDL_ResetFullscreenDisplayModes(display);

    // SDL_SetDesktopDisplayMode() refuses to touch the desktop mode while an
    // exclusive-fullscreen window owns the display, because on a mode-setting
    // platform the current mode is then a *temporary* one that must not be
    // saved as the desktop. This platform cannot switch modes at all, so a
    // size change arriving here is the desktop itself changing; honouring the
    // guard would keep publishing a size that no longer exists.
    const bool was_fullscreen_active = display->fullscreen_active;
    display->fullscreen_active = false;
    SDL_SetDesktopDisplayMode(display, &mode);
    /* Display events are synchronous and may run user watchers that destroy
     * windows or even tear down the video device.  Never write through the
     * pre-event display pointer after SDL_SetDesktopDisplayMode returns. */
    display = SDL_GetVideoDisplay(display_id);
    if (display) {
        display->fullscreen_active = was_fullscreen_active;
    }
}
#endif // SDL_VIDEO_OPENGL_EGL

void OPENHARMONY_AMCL_RefreshPresentedGeometry(int width, int height)
{
#ifdef SDL_VIDEO_OPENGL_EGL
    OPENHARMONY_AMCL_RefreshDisplayDesktopMode(width, height);
#else
    (void)width;
    (void)height;
#endif
}

bool OPENHARMONY_AMCL_PreparePresentedWindow(SDL_VideoDevice *_this,
                                              SDL_Window *window,
                                              SDL_GLContext context,
                                              bool force_revalidate)
{
#ifdef SDL_VIDEO_OPENGL_EGL
    if (!_this || !window || !window->internal) {
        return SDL_SetError("OpenHarmony: presented recovery has no window data");
    }
    SDL_WindowData *data = window->internal;
    if (data->role != OPENHARMONY_WINDOW_PRESENTED) {
        return SDL_SetError("OpenHarmony: recovery requested for a non-presented window");
    }
    /* The broker also backs Vulkan's host window, but this function performs
     * EGL surface surgery.  Vulkan owns its VkSurface lifecycle and must not
     * be marked suspended or rebuilt through the OpenGL path. */
    if (!(window->flags & SDL_WINDOW_OPENGL)) {
        return true;
    }
    if (data->native_xcomponent) {
        if (data->surface_state != OPENHARMONY_SURFACE_READY ||
            data->amcl_surface_suspended) {
            return SDL_SetError(
                "OpenHarmony: standalone XComponent surface is unavailable; recreate the SDL window");
        }
        return data->egl_surface != EGL_NO_SURFACE;
    }
    if (data->native_window_lease_broker) {
        return OPENHARMONY_AMCL_SyncBrokerWindow(
            _this, window, data, context, force_revalidate);
    }
    return SDL_SetError(
        "OpenHarmony: presented recovery requires a valid lease broker");
#else
    (void)_this;
    (void)window;
    (void)context;
    (void)force_revalidate;
    return true;
#endif
}


/* Vulkan 的 VkSurface 仍由应用管理；这里只采纳同一受租约保护的 NativeWindow 的新发布代次/几何。
 * 背景恢复会改变宿主几何而不更换资源。若只让 EGL 路径采纳，输入资格永远与新代次不符。
 * 先取得候选租约，再二次核对稳定发布；资源指针或broker变化绝不冒充同窗更新，旧VkSurface不能指向新窗口。
 * 成功交换租约时平衡旧引用；失败只释放本次新引用。所有事件通知放在提交后，通知后不访问可能被销毁的窗口。 */
#ifdef SDL_VIDEO_OPENGL_EGL
static bool OPENHARMONY_AMCL_SyncVulkanWindow(SDL_Window *window, SDL_WindowData *data)
{
    Uint64 published_generation = 0;
    unsigned int published_state = AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED;
    if (!data->native_window_lease_owned || !data->native_window ||
        data->surface_state != OPENHARMONY_SURFACE_READY || data->amcl_surface_suspended ||
        !OPENHARMONY_AMCL_ReadStableNativeWindowPublication(&published_generation, &published_state) ||
        published_state != AMCL_NATIVE_WINDOW_PUBLICATION_READY) {
        return false;
    }
    if (published_generation == data->amcl_generation) {
        return true; /* 稳态不增加引用，不制造尺寸事件，也不反复激活输入。 */
    }
    SDL_WindowData candidate = *data;
    int width = 0, height = 0;
    Uint64 generation = 0;
    bool new_reference = false;
    if (!OPENHARMONY_AMCL_AcquireNativeWindowLeaseInternal(
            &candidate, &width, &height, &generation, true, &new_reference)) {
        return false;
    }
    Uint64 confirmed_generation = 0;
    unsigned int confirmed_state = AMCL_NATIVE_WINDOW_PUBLICATION_UNPUBLISHED;
    const bool same_live_window = candidate.native_window == data->native_window &&
        candidate.native_window_lease_broker == data->native_window_lease_broker &&
        generation == published_generation &&
        OPENHARMONY_AMCL_ReadStableNativeWindowPublication(&confirmed_generation, &confirmed_state) &&
        confirmed_generation == generation && confirmed_state == AMCL_NATIVE_WINDOW_PUBLICATION_READY;
    /* 同地址可在销毁后复用。只有原 VkSurface 的资源还活着，事件泵才可采纳几何。 */
    const bool same_resource = !data->amcl_vulkan_surface_epoch ||
        AMCL_PresentationResourceEpoch(candidate.native_window_lease_broker,
                                      candidate.native_window, generation) == data->amcl_vulkan_surface_epoch;
    if (!same_live_window || !same_resource) {
        if (new_reference) OPENHARMONY_AMCL_ReleaseNativeWindowLease(&candidate);
        return false;
    }
    const SDL_WindowID window_id = window->id;
    const bool geometry_changed = data->surface_width != width || data->surface_height != height;
    SDL_WindowData old = *data;
    data->native_window_lease_broker = candidate.native_window_lease_broker;
    data->native_window_lease_owned = candidate.native_window_lease_owned;
    data->native_window_lease_generation = candidate.native_window_lease_generation;
    data->amcl_generation = generation;
    OPENHARMONY_AMCL_CommitGeometry(window, data, width, height);
    if (new_reference) OPENHARMONY_AMCL_ReleaseNativeWindowLease(&old);
    SDL_LogInfo(SDL_LOG_CATEGORY_VIDEO,
        "OPENHARMONY_WINDOW schema=1 event=vulkan_metadata_commit role=presented generation=%" SDL_PRIu64 " size=%dx%d same_pointer=1",
        generation, width, height);
    OPENHARMONY_AMCL_RefreshDisplayDesktopMode(width, height);
    window = SDL_GetWindowFromID(window_id);
    if (!window || !window->internal) return false;
    if (geometry_changed) SDL_SendWindowEvent(window, SDL_EVENT_WINDOW_RESIZED, width, height);
    return true;
}

#endif

void OPENHARMONY_AMCL_SyncLiveWindow(SDL_VideoDevice *_this)
{
#ifdef SDL_VIDEO_OPENGL_EGL
    SDL_Window *window = OPENHARMONY_GetPresentedWindow(_this);
    if (!_this || !window || !window->internal) {
        return;
    }
    SDL_WindowData *data = window->internal;
    if (data->role != OPENHARMONY_WINDOW_PRESENTED ||
        data->native_xcomponent ||
        !data->native_window_lease_broker) {
        return;
    }
    if (window->flags & SDL_WINDOW_VULKAN) {
        (void)OPENHARMONY_AMCL_SyncVulkanWindow(window, data);
        return;
    }
    if (!(window->flags & SDL_WINDOW_OPENGL)) return;
    SDL_GLContext context = NULL;
    if (SDL_GL_GetCurrentWindow() == window) {
        context = SDL_GL_GetCurrentContext();
    } else if (data->amcl_resume_context &&
               data->amcl_resume_thread == SDL_GetCurrentThreadID()) {
        context = data->amcl_resume_context;
    }
    (void)OPENHARMONY_AMCL_SyncBrokerWindow(
        _this, window, data, context, false);
#else
    (void)_this;
#endif
}

#endif // SDL_VIDEO_DRIVER_OPENHARMONY
