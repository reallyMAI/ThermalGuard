//
//  TGSafeBoot.c
//
#include "TGSafeBoot.h"
#include <string.h>

#define TG_BOOT_WINDOW_DEFAULT   180   // 3 分钟
#define TG_BOOT_MAX_DEFAULT      4     // 3 分钟内最多启动 4 次

TGBootResult TGBootEvaluate(TGBootState *state, int64_t now,
                            int32_t maxBoots, int64_t windowSec) {
    if (!state) return TGBootResultRun;

    if (maxBoots < 1) maxBoots = TG_BOOT_MAX_DEFAULT;
    if (windowSec < 10) windowSec = TG_BOOT_WINDOW_DEFAULT;

    // 从未启动过 → 第一次直接放行
    if (state->lastBootAt <= 0) {
        state->lastBootAt = now;
        state->bootCount = 1;
        return TGBootResultRun;
    }

    int64_t delta = now - state->lastBootAt;

    // 时间往回跳（用户改系统时间 / NTP 校正）→ 保守当作新一轮
    if (delta < 0) {
        state->lastBootAt = now;
        state->bootCount = 1;
        return TGBootResultRun;
    }

    // 超出窗口 → 计数归零
    if (delta >= windowSec) {
        state->lastBootAt = now;
        state->bootCount = 1;
        return TGBootResultRun;
    }

    // 窗口内：累加
    state->lastBootAt = now;
    state->bootCount++;

    if (state->bootCount > maxBoots) {
        // bootCount 超阈值 = 已经崩过 maxBoots 次。这一次不再装 hook。
        return TGBootResultTripped;
    }
    return TGBootResultRun;
}

int TGBootSelfTest(void) {
    TGBootState s;

    // 1) 首次启动
    memset(&s, 0, sizeof(s));
    if (TGBootEvaluate(&s, 1000, 4, 180) != TGBootResultRun) return 1;
    if (s.bootCount != 1) return 2;

    // 2) 窗口内连续启动，前 4 次放行
    for (int i = 0; i < 3; i++) {
        if (TGBootEvaluate(&s, 1000 + (i + 1) * 10, 4, 180) != TGBootResultRun) return 3;
    }
    if (s.bootCount != 4) return 4;

    // 3) 第 5 次触发
    if (TGBootEvaluate(&s, 1000 + 50, 4, 180) != TGBootResultTripped) return 5;

    // 4) 继续触发（保持在 tripped）
    if (TGBootEvaluate(&s, 1000 + 60, 4, 180) != TGBootResultTripped) return 6;

    // 5) 超出窗口后恢复
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 4, 180);
    if (TGBootEvaluate(&s, 1000 + 181, 4, 180) != TGBootResultRun) return 7;
    if (s.bootCount != 1) return 8;

    // 6) 时间倒退当作新一轮
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 5000, 4, 180);
    if (TGBootEvaluate(&s, 1000, 4, 180) != TGBootResultRun) return 9;
    if (s.bootCount != 1) return 10;

    // 7) 参数非法用默认值
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 0, 0);
    if (s.bootCount != 1) return 11;

    // 8) 长期稳定运行后的一次重启不触发
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 4, 180);
    for (int i = 1; i <= 10; i++) {
        int64_t t = 1000 + (int64_t)i * 600;   // 每 10 分钟一次
        if (TGBootEvaluate(&s, t, 4, 180) != TGBootResultRun) return 12;
    }

    return 0;
}
