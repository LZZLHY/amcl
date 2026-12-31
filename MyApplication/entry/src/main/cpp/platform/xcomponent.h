// xcomponent.h — XComponent 生命周期管理 + NAPI 注册
#ifndef MC_OHOS_XCOMPONENT_H
#define MC_OHOS_XCOMPONENT_H

#include <napi/native_api.h>
#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

void RegisterXComponent(napi_env env, napi_value exports);
// 运行中的会话政策只排队，不从NAPI/UI线程操作NativeWindow生产者。
bool amclResolutionRequestPercent(double percent);
// 会话独立时钟和当前前端发起的同值复查分别调用，不需要查询或写入窗口尺寸。
void amclResolutionMaintain(void);
// 仅由持有已识别游戏会话的维护端传入原 GUI scope；没有此能力的客户端保留前端交付。
void amclMaintainClientWindow(uint32_t scope);
bool amclResolutionRecheck(void);
// 返回本线程临时JSON，调用方须立即复制；包含请求/配置/actual来源，不返回窗口地址。
const char* amclResolutionStatusJson(void);

#ifdef __cplusplus
}
#endif

#endif // MC_OHOS_XCOMPONENT_H
