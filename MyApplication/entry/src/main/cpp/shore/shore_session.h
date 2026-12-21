#pragma once
#include "shore_model.h"
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <memory>
#include <mutex>

namespace amcl::shore {
// 入口和独立 GLES 动态库只共享这一份纯数据。互斥范围不覆盖解压、GL 或交换缓冲。
struct Skin {
    std::vector<uint8_t> pixels;
    int size{};
    bool premultiplied{};
};
struct State {
    Input input;
    int width{},height{};
    // 直到宿主发来首次完整的光照、身份与可见性快照，不向窗口提交任何默认帧。
    bool visible{false};
    // XComponent 旋转时可重新配置 NativeWindow。记录过程中的变化，不能只比较上一帧和末帧的宽高。
    bool surfaceDirty{true};
    std::shared_ptr<const Skin> skin;
    uint64_t serial{};
};
struct Session {
    uint64_t surface{};
    std::vector<uint8_t> archive,lake;
    std::mutex lock;
    std::condition_variable wake;
    std::atomic<bool> closing{false};
    std::atomic<int> status{0}; // 0 准备中，1 含人物，2 仅景物，-1 已关闭或渲染失败。
    State latest;
    // 只在输入变化或尺寸收敛后登记。交换缓冲期间若已旋转或换肤，旧帧不能放行新首页。
    uint64_t presentedSerial{};
    void Presented(const State& frame,bool player){
        std::lock_guard<std::mutex> hold(lock);
        if(closing||!frame.visible||frame.serial!=latest.serial)return;
        presentedSerial=frame.serial;
        status=player?1:2;
    }
    int FrameStatus(){
        std::lock_guard<std::mutex> hold(lock);
        const int value=status.load();
        if(closing||value<0)return -1;
        return presentedSerial==latest.serial?value:0;
    }
    void Close(){
        {std::lock_guard<std::mutex> hold(lock);closing.store(true);}
        wake.notify_one();
    }
    using Time = std::chrono::steady_clock::time_point;
    // 输入可以打断待机档的长等待，但不能突破交互档的最短帧距。拖动期间只取最后一份状态。
    // 等待时释放锁。隐藏或销毁是资源指令，必须立即唤醒，不受帧率限制。
    bool Next(State& out,bool first,Time scheduled,Time earliest,bool needsFrame=false){
        std::unique_lock<std::mutex> guard(lock);
        auto changed=[&](){return closing||latest.serial!=out.serial;};
        if(!first){
            // 暂停生态时仅为有限的观景过渡或窗口尺寸收敛补帧，隐藏和关闭仍然优先。
            if(!out.visible||(out.input.still&&!needsFrame))wake.wait(guard,changed);
            else wake.wait_until(guard,scheduled,changed);
            if(!closing&&latest.visible&&std::chrono::steady_clock::now()<earliest){
                wake.wait_until(guard,earliest,[&](){return closing||!latest.visible;});
            }
        }
        if(closing)return false;
        out=latest;
        // 隐藏时线程只休眠，不消费尺寸失效。只有即将绘制的快照可以领走它。
        if(out.visible)latest.surfaceDirty=false;
        return true;
    }
    template<class F> void Offer(F edit){
        {
            std::lock_guard<std::mutex> hold(lock);
            if(closing.load())return;
            const int w=latest.width,h=latest.height;
            const bool visible=latest.visible;
            edit(latest);
            // 快速切页可能合并为一次唤醒。恢复时也要核对真实队列，普通镜头和皮肤更新不触发查询。
            if(w!=latest.width||h!=latest.height||(!visible&&latest.visible))latest.surfaceDirty=true;
            ++latest.serial;
        }
        wake.notify_one();
    }
};
using Run = void (*)(Session*);
} // namespace amcl::shore
