//
//  TGCurve.c —— 曲线核心实现
//
#include "TGCurve.h"
#include <math.h>

static double tg_clamp(double v, double lo, double hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static double tg_abs(double v) { return v < 0 ? -v : v; }

void TGCurveSanitize(TGCurveParams *p) {
    if (!p) return;

    if (!(p->floorW > 0)) p->floorW = 15.0;
    if (!(p->startW > 0)) p->startW = 27.0;
    if (p->startW < p->floorW) p->startW = p->floorW;

    if (!(p->startC > 0)) p->startC = 30.0;
    if (!(p->stopC  > 0)) p->stopC  = 43.0;
    if (p->stopC <= p->startC + 0.5) p->stopC = p->startC + 0.5;

    if (!(p->deadbandW > 0) || p->deadbandW > 3.0) p->deadbandW = 0.3;
    if (!(p->slewDownWps > 0)) p->slewDownWps = 4.0;
    if (!(p->slewUpWps   > 0)) p->slewUpWps   = 0.5;
    if (p->slewUpWps > p->slewDownWps) p->slewUpWps = p->slewDownWps;

    if (!(p->emaAlpha > 0.02) || p->emaAlpha > 1.0) p->emaAlpha = 0.35;
}

double TGCurveWattsAt(const TGCurveParams *p, double tempC) {
    if (!p) return 0.0;
    if (tempC <= p->startC) return p->startW;
    if (tempC >= p->stopC)  return p->floorW;

    double span = p->stopC - p->startC;
    if (span < 0.5) span = 0.5;
    double f = (tempC - p->startC) / span;
    f = tg_clamp(f, 0.0, 1.0);
    return p->startW - (p->startW - p->floorW) * f;
}

void TGCurveReset(TGCurveState *s) {
    if (!s) return;
    s->emaC   = 0.0;
    s->lastW  = 0.0;
    s->primed = false;
}

double TGCurveStep(TGCurveState *s, const TGCurveParams *p,
                   double rawTempC, double dtSeconds) {
    if (!s || !p) return 0.0;

    TGCurveParams q = *p;
    TGCurveSanitize(&q);

    // 1) EMA 平滑
    if (!s->primed) {
        s->emaC = rawTempC;
    } else {
        s->emaC = s->emaC + (rawTempC - s->emaC) * q.emaAlpha;
    }

    // 2) 目标
    double target = TGCurveWattsAt(&q, s->emaC);
    target = tg_clamp(target, q.floorW, q.startW);

    if (!s->primed) {
        s->lastW  = target;
        s->primed = true;
        return s->lastW;
    }

    // 3) 死区：变化太小就沿用上次值（避免 IOKit 写风暴）
    if (tg_abs(target - s->lastW) <= q.deadbandW)
        return s->lastW;

    // 4) 斜率限制
    if (dtSeconds > 0.0) {
        double maxDown = q.slewDownWps * dtSeconds;
        double maxUp   = q.slewUpWps   * dtSeconds;
        if (target < s->lastW) {
            double lo = s->lastW - maxDown;
            if (target < lo) target = lo;
        } else {
            double hi = s->lastW + maxUp;
            if (target > hi) target = hi;
        }
    }

    target = tg_clamp(target, q.floorW, q.startW);
    s->lastW = target;
    return s->lastW;
}

#pragma mark - 自检

int TGCurveSelfTest(void) {
    TGCurveParams p = {
        .startC = 30.0, .startW = 27.0,
        .stopC  = 43.0, .floorW = 15.0,
        .deadbandW = 0.3, .slewDownWps = 4.0, .slewUpWps = 0.5,
        .emaAlpha = 1.0,          // 关掉平滑，让断言可精确比较
    };
    TGCurveSanitize(&p);

    // 1) 低温 = 满功率
    if (tg_abs(TGCurveWattsAt(&p, 25.0) - 27.0) > 1e-9) return 1;
    // 2) 中点 = 线性插值（30→43 的中点 36.5，正好 21W）
    if (tg_abs(TGCurveWattsAt(&p, 36.5) - 21.0) > 1e-9) return 2;
    // 3) 高温 = 地板
    if (tg_abs(TGCurveWattsAt(&p, 44.0) - 15.0) > 1e-9) return 3;
    // 4) 单调不增
    double prev = TGCurveWattsAt(&p, 20.0);
    for (double t = 20.0; t <= 50.0; t += 0.25) {
        double w = TGCurveWattsAt(&p, t);
        if (w > prev + 1e-9) return 4;
        prev = w;
    }
    // 5) 死区生效：0.1W 的变化不动作
    TGCurveState s; TGCurveReset(&s);
    double a = TGCurveStep(&s, &p, 34.0, 0.0);
    double b = TGCurveStep(&s, &p, 34.05, 0.5);   // 约 +0.06W，小于死区
    if (tg_abs(a - b) > 1e-9) return 5;
    // 6) 降功率斜率受限：0.5s 最多降 2W
    TGCurveReset(&s);
    TGCurveStep(&s, &p, 31.0, 0.0);
    double before = s.lastW;
    double after  = TGCurveStep(&s, &p, 42.0, 0.5);
    if (before - after > 4.0 * 0.5 + 1e-6) return 6;
    // 7) 下限不被击穿
    if (after < p.floorW - 1e-9) return 7;
    return 0;
}
