//
//  TGSafetyCore.h —— 保护开关的判定核心（纯 C，无 Foundation，可单测）
//
//  与「安全阀」的区别：
//    安全阀（TGSensor.TGSafeValveOpen）是**瞬时**判断：这一刻温度超了就放行，
//    温度回落立刻重新接管。它是兜底，但用户看不到、也控制不了。
//
//    保护开关（本文件）是**锁存**判断：一旦跳闸就保持断开，必须有明确动作
//    才恢复。这才是"保护开关"该有的语义 —— 出了问题不应该自己悄悄恢复。
//
//  四种触发源：
//    Manual     用户手动跳闸（设置面板的「立即恢复系统控制」）
//    SocTemp    SoC 结温超过上限
//    BatTemp    电池温度超过上限（充电曲线的直接保护）
//    SensorLost 连续 N 次读不到温度（比单次失败更可靠）
//    WriteFail  连续 N 次写充电属性失败（说明执行层不可靠）
//
//  恢复规则（关键设计）：
//    • SocTemp / BatTemp / SensorLost  → 温度回落到 上限−回差 以下时可自动恢复
//    • Manual / WriteFail              → 只能手动清除，绝不自动恢复
//      写充电属性失败说明这层不可信，自动恢复等于反复试探，风险更高。
//
#ifndef TG_SAFETY_CORE_H
#define TG_SAFETY_CORE_H

#include <stdbool.h>
#include <stdint.h>

typedef enum {
    TGGuardNone       = 0,
    TGGuardManual     = 1u << 0,
    TGGuardSocTemp    = 1u << 1,
    TGGuardBatTemp    = 1u << 2,
    TGGuardSensorLost = 1u << 3,
    TGGuardWriteFail  = 1u << 4,
} TGGuardReason;

typedef struct {
    double socLimitC;        // SoC 结温上限
    double batLimitC;        // 电池温度上限
    int    failThreshold;    // 连续写失败多少次跳闸（1–99）
    int    sensorThreshold;  // 连续读温失败多少次跳闸（1–99）
    double hysteresisC;      // 自动恢复回差，必须 > 0
    bool   autoRecover;      // 温度类原因是否允许自动恢复
} TGGuardParams;

typedef struct {
    uint32_t reasons;            // 当前跳闸原因位掩码
    int      consecutiveFailures;
    int      consecutiveSensorMisses;
    int      tripCount;          // 累计跳闸次数（诊断用）
    uint32_t lastReason;         // 最近一次触发的原因
} TGGuardState;

void TGGuardSanitize(TGGuardParams *p);
void TGGuardReset(TGGuardState *s);

// 上报一次温度采样。socValid=false 表示这次没读到 SoC 温度。
void TGGuardReportSensor(TGGuardState *s, const TGGuardParams *p,
                         double socC, double batC, bool socValid);

// 上报一次充电属性写操作结果
void TGGuardReportWrite(TGGuardState *s, const TGGuardParams *p, bool ok);

// 手动跳闸 / 解除手动跳闸
void TGGuardSetManual(TGGuardState *s, bool on);

// 自动恢复：温度回落到 (上限 − 回差) 以下时清掉温度类原因
void TGGuardAutoRecover(TGGuardState *s, const TGGuardParams *p,
                        double socC, double batC, bool socValid);

// 是否处于跳闸状态
bool TGGuardTripped(const TGGuardState *s);

// 原因 → 中文描述（供设置面板显示）；未知位返回 NULL
const char *TGGuardReasonText(TGGuardReason reason);

// 自检：返回 0 通过
int TGGuardSelfTest(void);

#endif
