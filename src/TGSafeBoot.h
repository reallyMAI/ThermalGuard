//
//  TGSafeBoot.h —— 崩溃循环自保护（纯 C，可单测）
//
//  为什么必须有这个：
//    这个插件注入 thermalmonitord，而 thermalmonitord 是 iOS 的温控守护进程。
//    如果 %ctor 里崩了，launchd 会立刻重启它，然后再次崩 —— 形成崩溃循环。
//    后果不是"插件不生效"，而是「整台手机的温控与电池状态上报都没了」。
//
//    只有一台测试机的人承受不起这个。所以启动时先算命：
//    短时间内启动次数超阈值 → 自我禁用，一个 hook 都不装。
//
//  判定逻辑：
//    • 距上次启动 < windowSec 且 count >= maxBoots  → 禁用
//    • 距上次启动 >= windowSec                       → 计数归零重来
//    • 禁用后写入 disabled 标记，后续启动直接跳过
//
//  恢复方法（写进 README）：
//    删除 /var/mobile/Library/Preferences/com.noct.thermalguard.boot.plist
//    或执行 `dpkg -r com.noct.thermalguard`
//
#ifndef TG_SAFE_BOOT_H
#define TG_SAFE_BOOT_H

#include <stdbool.h>
#include <stdint.h>

typedef struct {
    int64_t lastBootAt;    // 上次启动的 epoch 秒（0 = 从未）
    int32_t bootCount;     // 窗口内累计启动次数
} TGBootState;

typedef enum {
    TGBootResultRun      = 0,   // 正常启动，可以接管
    TGBootResultDisabled = 1,   // 之前已自我禁用，这次也不接管
    TGBootResultTripped  = 2,   // 本次触发保护，从现在起禁用
} TGBootResult;

// 判定。state 是上次值，now 是当前 epoch 秒。
// 返回结果并就地更新 state（调用方负责落盘）。
TGBootResult TGBootEvaluate(TGBootState *state, int64_t now,
                            int32_t maxBoots, int64_t windowSec);

// 自检：返回 0 通过
int TGBootSelfTest(void);

#endif
