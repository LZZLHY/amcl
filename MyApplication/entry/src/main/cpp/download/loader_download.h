/**
 * download/loader_download.h — 一个下载任务（一组文件的集合）
 *
 * 对应 PCL2 `LoaderDownload`。一个 LoaderDownload 代表 UI 上显示的一个"任务卡片"，
 * 内含一批 NetFile（例如"下载 Minecraft 1.20.4"可能包含 1 个 client.jar + N 个
 * libraries + N 个 assets，合起来几百个文件）。
 *
 * 对 ArkTS / UI 层提供的视图：
 *   - name：任务名（用于 UI 标题）
 *   - state：LoadState（Waiting/Loading/Finished/Failed/Aborted）
 *   - progress：0.0 ~ 1.0，所有文件字节加权平均
 *   - currentFile：正在活跃下载的第一个文件（展示用）
 *   - filesDone / filesTotal
 *   - recentSpeedBps：所有活跃 thread 的 recentSpeedBps 求和
 *
 * 对 Engine 的接口：
 *   - files()：获取文件列表（Engine 会遍历并启动各 NetFile）
 *   - reportFileFinished()：每个 NetFile finalize 后调
 *
 * 事件回调：
 *   - onStateChanged / onProgressChanged / onComplete
 *   - 在任意线程触发，NAPI 层 uv_async_send 到 UI 线程
 *   - onProgressChanged 由 Engine 的全局 progress tick 定时触发（不是 NetThread 每次）
 */
#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <mutex>
#include <condition_variable>
#include <string>
#include <unordered_set>
#include <vector>

#include "exception.h"
#include "net_file.h"
#include "net_state.h"

namespace download {

struct TaskProgress {
    uint64_t             execution_epoch = 0;        // start/resume/retry generation
    double               overall_progress = 0.0;   // 0 ~ 1
    int64_t              speed_bps        = 0;
    int                  active_threads   = 0;
    std::string          current_file;             // 展示用：第一个未完成文件的 local_path
    int                  files_done       = 0;
    int                  files_total      = 0;
    int64_t              bytes_done       = 0;
    // 校验完成工作量、命中量和实际写入响应正文彼此独立，重试、断点不能伪造新的传输。
    int64_t              verified_bytes   = 0;
    int                  verified_files   = 0;
    int64_t              received_bytes   = 0;
    int64_t              cached_bytes     = 0;
    bool                 execution_settled = false;
    int64_t              bytes_total      = 0;     // -1 = 部分文件 size 未知
    // v5 新增：剩余秒数。-1 = 未知（bytes_total 未知或速度为 0）
    int64_t              eta_seconds      = -1;
    // v5 新增：当前活跃下载的文件 basename 列表（最多 3 个，展示用）
    std::vector<std::string> current_files;
};

/**
 * v5: 失败文件详情（供 UI 展示"哪个文件挂了、试过哪些源"）。
 * 仅 LoaderDownload 终态为 Failed 时通过 failedFiles() 聚合。
 */
struct FailedFileInfo {
    std::string              local_path;   // 完整路径（UI 可 basename）
    DownloadExceptionPtr     last_error;   // 最后一次错误（可能为空）
    std::vector<std::string> tried_urls;   // 所有试过的源 URL
};

class LoaderDownload : public std::enable_shared_from_this<LoaderDownload> {
public:
    // NAPI 层可能用的回调。无 thread affinity，内部会在 Engine 的线程里触发。
    using StateChangedCb    = std::function<void(LoadState old_state, LoadState new_state)>;
    using ProgressChangedCb = std::function<void(const TaskProgress&)>;
    // v5: 完成回调带 aborted 标志，用于 UI 区分"用户取消"和"下载失败"。
    //   success=true  / aborted=false → Finished
    //   success=false / aborted=true  → Aborted（用户主动取消）
    //   success=false / aborted=false → Failed
    // final_progress 是任务终态前的一次 computeProgress 快照（小文件秒下时 UI 直接用）。
    using CompleteCb        = std::function<void(bool success, bool aborted,
                                                 DownloadExceptionPtr err,
                                                 const TaskProgress& final_progress)>;

    // 仅限现代哈希寻址资源。传递有界的摘要/长度行和来源前缀，后台还原普通 NetFile 规格；
    // 不携带 URL 凭据、单次授权、目录名或可执行选项，旧版按名称落盘仍用通用规格。
    // 整批按不可变路径登记写入权。命中时只保留本地事实，缺件才构造 URL 和传输对象。
    struct ObjectEntry {
        std::string path;
        int64_t expected_size = -1;
        int64_t local_size = -1;
    };
    struct ObjectBatch {
        std::string root;
        std::vector<std::string> bases;
        std::string rows;
        size_t count = 0;
        bool ordered = false;
    };

    struct Config {
        uint64_t                 task_id = 0;   // 由 Engine 生成
        std::string              name;
        std::vector<NetFile::Config> files;
        ObjectBatch objects;
        std::vector<ObjectEntry> object_entries;
    };

    // 生产桥只登记可取消的任务，磁盘解析和文件对象构造随受管理 startup 在后台进行。
    explicit LoaderDownload(Config cfg, bool deferred = false);
    ~LoaderDownload();

    LoaderDownload(const LoaderDownload&) = delete;
    LoaderDownload& operator=(const LoaderDownload&) = delete;

    // ---- 只读 ----
    uint64_t                   taskId() const { return cfg_.task_id; }
    const std::string&         name() const { return cfg_.name; }
    // 终态在 callback 屏障登记后 release 发布；回收者必须 acquire 读取，不能在 ARM
    // 上看到新终态却仍读取到旧的 callback=0，提前放走路径所有权。
    LoadState                  state() const { return state_.load(std::memory_order_acquire); }
    TaskProgress               computeProgress() const;
    DownloadExceptionPtr       error() const;
    // 建批期间只读空视图。文件向量完整发布后不再换址，取消和 ticker 不会读到半批。
    const std::vector<NetFilePtr>& files() const {
        static const std::vector<NetFilePtr> empty;
        return prepared_.load(std::memory_order_acquire) ? files_ : empty;
    }
    size_t fileCount() const { return file_count_; }
    bool prepared() const { return prepared_.load(std::memory_order_acquire); }
    TaskProgress progressSnapshot() const;
    /** v5: 任务启动到当前（或终态）的毫秒数；未启动返回 0 */
    int64_t                    durationMs() const;
    /** v5: 聚合所有 NetState::Failed 的文件（last_error + tried_urls），供 UI 展示 */
    // 同一执行内按归集顺序分页。Native 直接调用者保持完整结果，桥接首帧最多传一页。
    static constexpr size_t kFailurePageSize = 48;
    size_t failureCount() const;
    std::vector<FailedFileInfo> failedFiles(size_t offset = 0, size_t limit = SIZE_MAX) const;

    // ---- 生命周期 ----
    /** Engine 启动时调用：创建 NetFile + 设置 state=Loading */
    void onStart();
    /** 单个文件完成（成功或失败）；仅接受终态文件，按 NetFile* exactly-once。 */
    void reportFileFinished(NetFile* f);
    /** Engine startup 在取消发生于 NetFile::start 前时，用逻辑 Aborted 收敛该文件。 */
    void reportFileAbortedBeforeStart(NetFile* f);
    /** 写入回调只做单个原子累加。保留重复传输量，不把复用的前缀、预分配区或缓存算作网络。 */
    void recordReceived(int64_t bytes) { received_bytes_.fetch_add(bytes, std::memory_order_relaxed); }
    /** 运行对象数与逻辑工件数分开，供宿主直接验证缓存不会被展开为完整网络任务。 */
    size_t runtimeCount() const;
    std::vector<NetFilePtr> activeFiles() const;
    /** 外部取消 */
    void abort();
    bool isAbortRequested() const { return abort_requested_.load(std::memory_order_acquire); }
    /** 所有文件的传输、完成回调及本任务状态/终态回调均已退出；Engine 还需检查 startup。 */
    bool isExecutionSettled() const;

    /** Engine startup/retry 用：当前 epoch 是否允许启动该文件。 */
    bool shouldStartFile(const NetFile* file) const;
    uint64_t selectionEpoch() const { return selection_epoch_.load(std::memory_order_acquire); }

    /** Engine 内部错误通道：连续 meta 持久化失败会让任务明确失败而非静默丢恢复点。 */
    void reportMetaPersistenceResult(bool success, const std::string& meta_path);

    /** Engine 注册的独立终态观察者，不会被 NAPI 的 onComplete 覆盖。 */
    void setOnTerminal(std::function<void(uint64_t)> cb);

    /** 创建阶段配置/ownership 冲突的可观察拒绝。 */
    void reject(DownloadExceptionPtr ex);
    /** 调度/完成栈分配失败的无分配降级：取消子执行并发布 Failed，允许异常为空供查询恢复。 */
    void failSchedulingWithoutAllocation() noexcept;
    /**
     * v5: 清理磁盘残留（Aborted / Failed 状态下才允许调用）。
     * 对每个非 Finished 的文件只清理本任务识别的 staging/meta，保留原 final。
     * Engine 必须先占用任务操作屏障并确认 startup、传输与回调全部收敛。
     * 返回实际成功删除的字节数；无创建收据的文件不能仅因路径相同而删除。
     */
    int64_t deleteFilesOnDisk();
    /**
     * v5: 从 Aborted 状态复位成 Waiting，重置失败计数、清理 error_，
     * 配合 engine.resumeTask 使用。仅当状态是 Aborted 时有效。
     * 文件级状态保留（meta/local 不动），配合断点续传。
     */
    bool resetToWaiting();
    /**
     * v5: 只重试指定路径的失败文件。
     * 把目标文件里 Failed/Aborted 的线程清 error、重置状态入队。
     * 对成功的文件不动。任务整体状态若为 Failed/Aborted 会被拉回 Loading。
     */
    bool retryFailedFiles(const std::vector<std::string>& local_paths);

    // ---- 回调注册 ----
    void setOnStateChanged(StateChangedCb cb);
    void setOnProgressChanged(ProgressChangedCb cb);
    /** 单独的退出提示，不向普通 Native 进度观察者发送空白进度。 */
    void setOnExecutionSettled(ProgressChangedCb cb);
    void setOnComplete(CompleteCb cb);

    /** Engine 定时触发：调 computeProgress 并且如果变化超过阈值就 fire callback */
    void tickProgress();

private:
    friend class DownloadEngine;
    // 只有创建者或初次 startup 写 cfg_.files。外界只读不变的名称、身份、数量和已发布向量。
    Config                   cfg_;
    const size_t             file_count_;
    // 只对受限的哈希对象格式并行启动。普通文件和带授权的传输不进入该路径。
    const bool               object_batch_;
    std::atomic<bool>        prepared_{false};
    void buildFiles_();
    // 只由 Engine 在唯一写入权真正取得后置位；拒绝的任务不可复用以绕过冲突检查。
    bool                     admitted_ = true;
    // 普通查询不扫描所有资源、不进入逐文件锁。首次 tick 前展示已知数量和未知字节。
    mutable std::mutex       snapshot_mu_;
    TaskProgress             snapshot_;
    bool                     terminal_snapshot_ = false;
    void rememberProgress_(const TaskProgress& progress, bool terminal);
    // 只在首次准备时定长，紧凑批次允许空槽。发布/读取并发写入的 shared_ptr 必须使用原子接口。
    std::vector<NetFilePtr>  files_;
    NetFilePtr fileAt_(size_t index) const { return std::atomic_load(&files_[index]); }
    const std::string& pathAt_(size_t index) const;
    NetFilePtr prepareObject_(size_t index);
    void accountCached_(size_t index, int64_t bytes);
    void resetAccountingLocked_();
    void accountResultLocked_(const NetFile& file, NetState state, int64_t bytes);
    bool beginFile_(const NetFilePtr& file);
    // 部分重试时，未领取且未选中的对象仍是本轮取消项。它们没有 NetFile，也不会有完成回调。
    size_t settledCountLocked_() const { return completed_files_.size() + local_objects_ + skipped_objects_; }
    LoadState resultLocked_() const;
    void stopFiles_() noexcept;
    std::atomic<bool> cancel_pending_{false};
    std::atomic<bool> purge_pending_{false};
    std::atomic<uint64_t> settled_epoch_{UINT64_MAX};
    std::atomic<int64_t> received_bytes_{0};
    // 存活文件仅在真正开始到收据归集期间参与进度、拆段和落盘。对象仍由定长向量保活。
    std::unordered_set<NetFile*> active_files_;
    static constexpr size_t kObjectHighWater = 768;
    static constexpr size_t kObjectLowWater = 256;
    std::condition_variable ready_for_file_;
    int64_t plan_bytes_ = 0;
    int64_t verified_bytes_ = 0;
    int64_t cached_bytes_ = 0;
    int64_t unverified_bytes_ = 0;
    size_t unknown_sizes_ = 0;
    size_t verified_files_ = 0;
    size_t local_objects_ = 0;
    size_t skipped_objects_ = 0;
    std::vector<size_t> failed_indices_;

    std::atomic<LoadState>   state_{LoadState::Waiting};
    // 覆盖 Loading/终态的同步回调，防止观察到终态后抢先销毁或复位任务。
    std::atomic<unsigned>    active_callbacks_{0};
    std::atomic<int>         files_done_count_{0};
    // v4.1 fix：单 file Failed 不再 cascading abort 整个任务。每个 file 收敛时走
    // reportFileFinished，若是 Failed 则 files_failed_count_++，其他 file 继续
    // 跑。所有 file 都收敛（done_count == files_.size()）后才做整体判定：
    //   - failed == 0   → LoadState::Finished
    //   - failed >  0   → LoadState::Failed（保留首个 error_ 用于上报）
    //   - 外部 abort() 已经 transit 到 Aborted，本函数尊重
    // 这是 v4 文档 § 二 gap #1 "cascading abort" 的修复，也是 3805/3805 全败的
    // 直接根因。
    std::atomic<int>         files_failed_count_{0};
    // H-4 修复：单文件 Aborted（不走 task->abort() 的边缘路径，例如 Engine shutdown
    // 直接把 multi 池里的 thread 都置 Aborted）需要被 task 终态识别。否则任务会
    // 误判为 Finished，UI 报告下载成功。
    std::atomic<int>         files_aborted_count_{0};
    // v5 bugfix: abort() 设此 flag 而非直接 store Aborted（避免 transitTo 的
    // exchange 判重跳过 onComplete 回调）。reportFileFinished 收敛时检查此 flag。
    std::atomic<bool>        abort_requested_{false};
    std::atomic<bool>        infrastructure_failure_{false};
    std::atomic<int>         consecutive_meta_failures_{0};

    // 每个 retry epoch 的启动选择与 exactly-once 文件收敛守卫。
    mutable std::mutex       completion_mu_;
    std::unordered_set<const NetFile*> completed_files_;
    std::unordered_set<std::string> selected_retry_paths_;
    bool                     selection_enabled_{false};
    std::atomic<uint64_t>    selection_epoch_{0};

    mutable std::mutex       mu_;
    DownloadExceptionPtr     error_;

    // 上次 tick 推送给 UI 的数据，用于比较是否值得再推
    // H-5 修复：由 mu_ 保护（与 error_ 同 mutex）。ticker 线程 + NAPI 线程
    // 都会写此字段（tickProgress 写、resetToWaiting 写），非原子 double/int 在
    // aarch64 弱内存模型下会撕裂读 → 节流逻辑误判。
    double                   last_pushed_progress_ = -1.0;
    int                      last_pushed_files_done_ = -1;
    int64_t                  last_pushed_speed_bps_ = -1;
    int64_t                  last_pushed_eta_seconds_ = -2;
    int                      last_pushed_active_threads_ = -1;
    std::string              last_pushed_current_file_;
    std::vector<std::string> last_pushed_current_files_;
    int64_t                  last_pushed_bytes_done_ = -1;
    int64_t                  last_pushed_bytes_total_ = -2;
    int64_t                  last_push_at_ms_ = 0;

    // v5: 任务启动/终态的 steady_clock 时间戳（毫秒）。onStart 时设，
    // transitTo 到终态时 stop，供 NAPI 层算 durationMs 字段。
    std::atomic<int64_t>     started_at_ms_{0};
    std::atomic<int64_t>     finished_at_ms_{0};

    StateChangedCb           on_state_changed_;
    ProgressChangedCb        on_progress_changed_;
    ProgressChangedCb        on_execution_settled_;
    CompleteCb               on_complete_;
    std::function<void(uint64_t)> on_terminal_;

    void transitTo(LoadState new_state);
    void setError(DownloadExceptionPtr ex);
    void settleFile_(NetFile* f, NetState terminal_state, bool require_file_terminal);
};

using LoaderDownloadPtr = std::shared_ptr<LoaderDownload>;

} // namespace download
