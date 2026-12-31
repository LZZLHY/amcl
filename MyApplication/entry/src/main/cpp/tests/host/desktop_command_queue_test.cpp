#include "../../platform/desktop_command_queue.h"
#include <iostream>
#include <cstdlib>
#define CHECK(expression) do { if (!(expression)) { std::cerr << "failed line " << __LINE__ << ": " << #expression << '\n'; std::exit(1); } } while (false)
using amcl::desktop::Command;
using amcl::desktop::CommandQueue;
int main() {
    CommandQueue queue;
    Command resize; resize.kind = AMCL_DESKTOP_RESIZE; resize.a = 1280; resize.b = 720;
    CHECK(queue.submit(resize) == 0);
    const auto first = queue.attach();
    const auto sequence = queue.submit(resize);
    CHECK(sequence > 0);
    Command taken;
    CHECK(queue.take(taken)); CHECK(taken.a == 1280 && taken.b == 720);
    CHECK(!queue.take(taken));
    CHECK(!queue.complete(first, sequence + 1, 0));
    CHECK(!queue.complete(first + 1, sequence, 0));
    CHECK(queue.complete(first, sequence, 1300002));
    CHECK(queue.failed() == 1 && queue.lastError() == 1300002);
    CHECK(!queue.complete(first, sequence, 0));
    for (int i = 0; i < 128; ++i) CHECK(queue.submit(resize) > 0);
    CHECK(queue.submit(resize) == 0);
    CHECK(queue.take(taken));
    const auto beforeDetach = queue.failed();
    queue.detach(); CHECK(queue.failed() == beforeDetach + 128);
    CHECK(!queue.complete(first, taken.sequence, 0)); CHECK(!queue.take(taken));
    const auto next = queue.attach(); CHECK(next > first);
    const auto nextSequence = queue.submit(resize); CHECK(nextSequence > sequence);
    CHECK(queue.take(taken)); CHECK(queue.complete(next, nextSequence, 0));
    CHECK(queue.lastError() == 0);
    // 只剩一个位置时，退出全屏四个参数仍共享一个序号。后续错误/完成不能代替它。
    Command restore;
    restore.kind = AMCL_DESKTOP_WINDOWED_RESTORE;
    restore.a = -121; restore.b = 91; restore.c = 960; restore.d = 540;
    for (int i = 0; i < 127; ++i) CHECK(queue.submit(resize));
    const auto restoreId = queue.submit(restore);
    CHECK(restoreId && !queue.submit(restore));
    for (int i = 0; i < 127; ++i) {
        CHECK(queue.take(taken) && taken.kind == AMCL_DESKTOP_RESIZE);
        CHECK(!queue.complete(next, restoreId, 0));
        CHECK(queue.complete(next, taken.sequence, 0));
    }
    CHECK(queue.take(taken) && taken.sequence == restoreId && taken.generation == next);
    CHECK(taken.kind == AMCL_DESKTOP_WINDOWED_RESTORE && taken.a == -121 && taken.b == 91);
    CHECK(taken.c == 960 && taken.d == 540 && queue.complete(next, restoreId, -1));
    CHECK(!queue.take(taken));
    restore.c = 0;
    CHECK(!queue.submit(restore));
    Command invalid; invalid.kind = 999; CHECK(queue.submit(invalid) == 0);
    invalid.kind = AMCL_DESKTOP_TITLE; invalid.text.assign(65537, 'x'); CHECK(queue.submit(invalid) == 0);
    std::cout << "desktop command queue: stale leases, ordering, overflow, teardown and errors PASS\n";
}
