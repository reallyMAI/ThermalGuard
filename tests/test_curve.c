//
//  test_curve.c —— TGCurve 单元测试（无需 iOS SDK，任意 clang/gcc 可编）
//
//  本地跑：clang src/TGCurve.c tests/test_curve.c -lm -o test_curve && ./test_curve
//  CI 跑：.github/workflows/build.yml 的 host-tests job
//
#include "../src/TGCurve.h"
#include <stdio.h>
#include <math.h>

static int failures = 0;
static int checks = 0;

#define CHECK(cond, fmt, ...) do { \
    checks++; \
    if (!(cond)) { failures++; printf("  FAIL %s:%d  " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); } \
} while (0)

#define NEAR(a, b) (fabs((double)(a) - (double)(b)) < 1e-6)

int main(void) {
    printf("TGCurve 单元测试\n");

    TGCurveParams p = {
        .startC = 30.0, .startW = 27.0,
        .stopC  = 43.0, .floorW = 15.0,
        .deadbandW = 0.3, .slewDownWps = 4.0, .slewUpWps = 0.5,
        .emaAlpha = 1.0,
    };
    TGCurveSanitize(&p);

    printf("[1] 低温满功率\n");
    CHECK(NEAR(TGCurveWattsAt(&p, 20.0), 27.0), "20C=%f", TGCurveWattsAt(&p, 20.0));
    CHECK(NEAR(TGCurveWattsAt(&p, 30.0), 27.0), "30C=%f", TGCurveWattsAt(&p, 30.0));

    printf("[2] 中间线性插值\n");
    CHECK(NEAR(TGCurveWattsAt(&p, 36.5), 21.0), "36.5C=%f", TGCurveWattsAt(&p, 36.5));
    CHECK(NEAR(TGCurveWattsAt(&p, 43.0), 15.0), "43C=%f", TGCurveWattsAt(&p, 43.0));

    printf("[3] 高温地板\n");
    CHECK(NEAR(TGCurveWattsAt(&p, 50.0), 15.0), "50C=%f", TGCurveWattsAt(&p, 50.0));

    printf("[4] 单调不增\n");
    {
        double prev = TGCurveWattsAt(&p, 10.0);
        for (double t = 10.0; t <= 60.0; t += 0.1) {
            double w = TGCurveWattsAt(&p, t);
            CHECK(w <= prev + 1e-9, "t=%.1f w=%.4f prev=%.4f", t, w, prev);
            if (failures) break;
            prev = w;
        }
    }

    printf("[5] 死区：微小变化不动作\n");
    {
        TGCurveState s; TGCurveReset(&s);
        double a = TGCurveStep(&s, &p, 34.0, 0.0);
        double b = TGCurveStep(&s, &p, 34.05, 0.5);
        CHECK(NEAR(a, b), "a=%f b=%f", a, b);
    }

    printf("[6] 降功率斜率受限\n");
    {
        TGCurveState s; TGCurveReset(&s);
        TGCurveStep(&s, &p, 31.0, 0.0);
        double before = s.lastW;
        double after = TGCurveStep(&s, &p, 42.0, 0.5);
        CHECK(before - after <= 4.0 * 0.5 + 1e-6,
              "before=%f after=%f drop=%f", before, after, before - after);
        CHECK(after >= p.floorW - 1e-9, "after=%f floor=%f", after, p.floorW);
    }

    printf("[7] 升功率斜率受限\n");
    {
        TGCurveState s; TGCurveReset(&s);
        TGCurveStep(&s, &p, 42.0, 0.0);          // 先停在低位
        double before = s.lastW;
        double after = TGCurveStep(&s, &p, 25.0, 1.0);   // 温度骤降
        CHECK(after - before <= 0.5 * 1.0 + 1e-6,
              "before=%f after=%f rise=%f", before, after, after - before);
    }

    printf("[8] 参数非法自动修正\n");
    {
        TGCurveParams bad = {
            .startC = 40.0, .startW = 10.0,
            .stopC  = 30.0, .floorW = 25.0,
            .deadbandW = 0, .slewDownWps = 0, .slewUpWps = 0, .emaAlpha = 0,
        };
        TGCurveSanitize(&bad);
        CHECK(bad.stopC > bad.startC, "stopC=%f startC=%f", bad.stopC, bad.startC);
        CHECK(bad.startW >= bad.floorW, "startW=%f floorW=%f", bad.startW, bad.floorW);
        CHECK(bad.deadbandW > 0, "deadband=%f", bad.deadbandW);
        CHECK(bad.emaAlpha > 0, "alpha=%f", bad.emaAlpha);
    }

    printf("[9] EMA 平滑：单点尖峰不被放大\n");
    {
        TGCurveParams sp = p;
        sp.emaAlpha = 0.35;
        TGCurveState s; TGCurveReset(&s);
        TGCurveStep(&s, &sp, 30.0, 0.0);
        double before = s.lastW;
        TGCurveStep(&s, &sp, 43.0, 0.5);        // 一个尖峰
        double after = s.lastW;
        CHECK(before - after <= 4.0 * 0.5 + 1e-6,
              "spike drop too fast: %f → %f", before, after);
    }

    printf("[10] 内置自检\n");
    {
        int r = TGCurveSelfTest();
        CHECK(r == 0, "TGCurveSelfTest 返回 %d", r);
    }

    printf("\n%d 项检查，%d 项失败\n", checks, failures);
    return failures ? 1 : 0;
}
