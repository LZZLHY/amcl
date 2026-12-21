#pragma once

#include <string>

namespace amcl {
// 启动前校正所选语言和移动端全屏。失败返回 false，调用者仍可用原配置继续启动。
bool updateGameOptions(const std::string &gameDir, const std::string &lang, bool forceWindowed);
// 仅用于 Forge 族的提前建窗开关，遵守同样的完整写入约束。
bool updateForgeOptions(const std::string &gameDir);
}
