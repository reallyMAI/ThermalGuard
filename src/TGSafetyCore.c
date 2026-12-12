//
//  TGSafetyCore.c —— 保护开关判定核心
//
#include "TGSafetyCore.h"
#include <math.h>
#include <stddef.h>

void TGGuardSanitize(TGGuardParams *p) {
    if (!p) return;
    if (!(p->socLimitC >= 40.0) || p->socLimitC > 110.0) p->socLimitC = 55.0;
    if (!(p->batLimitC >= 35.0) || p->batLimitC > 70.0)  p->batLimitC = 45.0;
    if (p->batLimitC < 35.0) p->batLimitC = 35.0;
    if (p->failThreshold < 1 || p->failThreshold > 99)   p->failThreshold = 5;
    if (p->sensorThreshold < 1 || p->sensorThreshold > 99) p->sensorThreshold = 10;
    if (!(p->hysteresisC > 0.0) || p->hysteresisC > 10.0) p->hysteresisC = 2.0;
}

void TGGuardReset(TGGuardState *s) {
    if (!s) return;
    s->reasons = TGGuardNone;
    s->consecutiveFailures = 0;
    s->consecutiveSensorMisses = 0;
    s->tripCount = 0;
    s->lastReason = TGGuardNone;
}

static void tg_trip(TGGuardState *s, uint32_t reason) {
    if (!(s->reasons & reason)) s->tripCount++;
    s->reasons |= reason;
    s->lastReason = reason;
}

void TGGuardReportSensor(TGGuardState *s, const TGGuardParams *p,
                         double socC, double batC, bool socValid) {
    if (!s || !p) return;

    if (!socValid) {
        s->consecutiveSensorMisses++;
        if (s->consecutiveSensorMisses >= p->sensorThreshold)
            tg_trip(s, TGGuardSensorLost);
        return;
    }
    s->consecutiveSensorMisses = 0;

    if (socC > 0.0 && socC >= p->socLimitC)  tg_trip(s, TGGuardSocTemp);
    if (batC > 0.0 && batC >= p->batLimitC)  tg_trip(s, TGGuardBatTemp);
}

void TGGuardReportWrite(TGGuardState *s, const TGGuardParams *p, bool ok) {
    if (!s || !p) return;
    if (ok) {
        s->consecutiveFailures = 0;
        return;
    }
    s->consecutiveFailures++;
    if (s->consecutiveFailures >= p->failThreshold)
        tg_trip(s, TGGuardWriteFail);
}

void TGGuardSetManual(TGGuardState *s, bool on) {
    if (!s) return;
    if (on) {
        tg_trip(s, TGGuardManual);
    } else {
        s->reasons &= ~TGGuardManual;
    }
}

void TGGuardAutoRecover(TGGuardState *s, const TGGuardParams *p,
                        double socC, double batC, bool socValid) {
    if (!s || !p || !p->autoRecover) return;

    // 温度类原因才有自动恢复资格；Manual / WriteFail 只能手动清
    if (s->reasons & TGGuardSocTemp) {
        double back = p->socLimitC - p->hysteresisC;
        if (socValid && socC > 0.0 && socC < back)
            s->reasons &= ~TGGuardSocTemp;
    }
    if (s->reasons & TGGuardBatTemp) {
        double back = p->batLimitC - p->hysteresisC;
        if (batC > 0.0 && batC < back)
            s->reasons &= ~TGGuardBatTemp;
    }
    if (s->reasons & TGGuardSensorLost) {
        // 只要重新读到温度就解除
        if (socValid) s->reasons &= ~TGGuardSensorLost;
    }
}

bool TGGuardTripped(const TGGuardState *s) {
    return s && s->reasons != TGGuardNone;
}

const char *TGGuardReasonText(TGGuardReason reason) {
    switch (reason) {
        case TGGuardNone:       return "正常";
        case TGGuardManual:     return "手动关闭";
        case TGGuardSocTemp:    return "SoC 过热";
        case TGGuardBatTemp:    return "电池过热";
        case TGGuardSensorLost: return "温度读取失败";
        case TGGuardWriteFail:  return "充电属性写入失败";
        default:                return NULL;
    }
}

#pragma mark - 自检

int TGGuardSelfTest(void) {
    TGGuardParams p = {
        .socLimitC = 55.0, .batLimitC = 45.0,
        .failThreshold = 3, .sensorThreshold = 5,
        .hysteresisC = 2.0, .autoRecover = true,
    };
    TGGuardSanitize(&p);

    // 1) 初始不跳闸
    TGGuardState s; TGGuardReset(&s);
    if (TGGuardTripped(&s)) return 1;

    // 2) SoC 超限跳闸
    TGGuardReportSensor(&s, &p, 56.0, 35.0, true);
    if (!TGGuardTripped(&s)) return 2;
    if (!(s.reasons & TGGuardSocTemp)) return 3;

    // 3) 回差内不恢复（55 上限，回差 2 → 必须低于 53 才恢复）
    TGGuardAutoRecover(&s, &p, 54.0, 35.0, true);
    if (!(s.reasons & TGGuardSocTemp)) return 4;

    // 4) 低于回差恢复
    TGGuardAutoRecover(&s, &p, 52.0, 35.0, true);
    if (s.reasons & TGGuardSocTemp) return 5;

    // 5) 电池超限单独跳闸
    TGGuardReset(&s);
    TGGuardReportSensor(&s, &p, 40.0, 46.0, true);
    if (!(s.reasons & TGGuardBatTemp)) return 6;
    if (s.reasons & TGGuardSocTemp) return 7;

    // 6) 手动跳闸不会自动恢复
    TGGuardReset(&s);
    TGGuardSetManual(&s, true);
    TGGuardAutoRecover(&s, &p, 30.0, 30.0, true);
    if (!(s.reasons & TGGuardManual)) return 8;
    TGGuardSetManual(&s, false);
    if (TGGuardTripped(&s)) return 9;

    // 7) 写失败累计到阈值才跳闸
    TGGuardReset(&s);
    TGGuardReportWrite(&s, &p, false);
    TGGuardReportWrite(&s, &p, false);
    if (TGGuardTripped(&s)) return 10;      // 2 < 3，还不该跳
    TGGuardReportWrite(&s, &p, false);
    if (!(s.reasons & TGGuardWriteFail)) return 11;

    // 8) 一次成功写清零计数，但已跳闸不会自己解除
    TGGuardReportWrite(&s, &p, true);
    if (s.consecutiveFailures != 0) return 12;
    TGGuardAutoRecover(&s, &p, 30.0, 30.0, true);
    if (!(s.reasons & TGGuardWriteFail)) return 13;   // 仍应保持跳闸

    // 9) 读温失败累计
    TGGuardReset(&s);
    for (int i = 0; i < 4; i++) TGGuardReportSensor(&s, &p, 0, 0, false);
    if (TGGuardTripped(&s)) return 14;      // 4 < 5
    TGGuardReportSensor(&s, &p, 0, 0, false);
    if (!(s.reasons & TGGuardSensorLost)) return 15;

    // 10) 重新读到温度后 SensorLost 自动解除
    TGGuardAutoRecover(&s, &p, 40.0, 38.0, true);
    if (s.reasons & TGGuardSensorLost) return 16;

    // 11) 成功读温清零 misses
    TGGuardReset(&s);
    TGGuardReportSensor(&s, &p, 0, 0, false);
    TGGuardReportSensor(&s, &p, 0, 0, false);
    TGGuardReportSensor(&s, &p, 40.0, 38.0, true);
    if (s.consecutiveSensorMisses != 0) return 17;

    // 12) autoRecover 关闭时温度类也不自动恢复
    p.autoRecover = false;
    TGGuardReset(&s);
    TGGuardReportSensor(&s, &p, 60.0, 30.0, true);
    TGGuardAutoRecover(&s, &p, 30.0, 30.0, true);
    if (!(s.reasons & TGGuardSocTemp)) return 18;

    // 13) 参数非法自动修正
    TGGuardParams bad = { .socLimitC = 0, .batLimitC = 0, .failThreshold = 0,
                          .sensorThreshold = 0, .hysteresisC = 0, .autoRecover = true };
    TGGuardSanitize(&bad);
    if (!(bad.socLimitC >= 40.0)) return 19;
    if (bad.failThreshold < 1) return 20;
    if (!(bad.hysteresisC > 0.0)) return 21;

    // 14) 重复同原因只算一次跳闸
    TGGuardReset(&s);
    TGGuardReportSensor(&s, &p, 60.0, 30.0, true);
    TGGuardReportSensor(&s, &p, 61.0, 30.0, true);
    TGGuardReportSensor(&s, &p, 62.0, 30.0, true);
    if (s.tripCount != 1) return 22;

    return 0;
}
