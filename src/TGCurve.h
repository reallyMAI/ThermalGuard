//
//  TGCurve.h —— 充电功率-温度曲线（纯 C，无 Foundation 依赖，可在测试里直接验证）
//
//  模型：两锚点线性 + 地板
//     t <= startC          → startW        （正常温度：满瓦数快充）
//     startC < t < stopC   → 线性 startW → floorW
//     t >= stopC           → floorW        （默认 15W 地板，不再继续降）
//
//  三个工程细节，缺一个充电就会抖：
//    1) EMA 平滑   —— 电池温度有 ±0.3°C 抖动，不平滑会让功率每 0.5s 跳一次
//    2) 死区       —— 目标变化小于 deadbandW 时不动作，避免反复写 IOKit
//    3) 斜率限制   —— 降功率可以快（散热优先），升功率必须慢（保护充电器与电池）
//
#ifndef TG_CURVE_H
#define TG_CURVE_H

#include <stdbool.h>

typedef struct {
    double startC;      // 低于此温度 = 满功率
    double startW;      // 满功率（W），正常温度下的目标瓦数
    double stopC;       // 到达此温度 = 地板
    double floorW;      // 地板功率（W），默认 15
    double deadbandW;   // 死区（W）
    double slewDownWps; // 最大降功率速度（W/s）
    double slewUpWps;   // 最大升功率速度（W/s）
    double emaAlpha;    // 温度 EMA 系数 0~1，越小越平滑
} TGCurveParams;

typedef struct {
    double emaC;        // 平滑后的温度
    double lastW;       // 上次输出
    bool   primed;      // 是否已初始化
} TGCurveState;

// 参数合法化：保证 stopC > startC + 0.5、startW >= floorW、系数在合理区间
void   TGCurveSanitize(TGCurveParams *p);

// 纯函数：给定温度直接算目标瓦数（无状态、无平滑），测试与 UI 预览都用它
double TGCurveWattsAt(const TGCurveParams *p, double tempC);

// 有状态步进：输入原始温度与时间戳（秒），输出本周期应施加的功率
// dt <= 0 表示不限制斜率（首帧 / 测试用）
double TGCurveStep(TGCurveState *s, const TGCurveParams *p,
                   double rawTempC, double dtSeconds);

// 重置状态（充电断开、开关切换、安全阀动作时调用）
void   TGCurveReset(TGCurveState *s);

// 自检：返回 0 表示通过，否则返回失败用例编号。启动时跑一遍写日志。
int    TGCurveSelfTest(void);

#endif
