//
//  test_guard.c —— TGSafetyCore 单元测试（纯 C，无 iOS SDK）
//
#include "../src/TGSafetyCore.h"
#include <stdio.h>

static int failures = 0;
static int checks = 0;

#define CHECK(cond, fmt, ...) do { \
    checks++; \
    if (!(cond)) { failures++; printf("  FAIL %s:%d  " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); } \
} while (0)

static TGGuardParams base(void) {
    TGGuardParams p = {
        .socLimitC = 58.0, .batLimitC = 45.0,
        .failThreshold = 5, .sensorThreshold = 10,
        .hysteresisC = 2.0, .autoRecover = true,
    };
    TGGuardSanitize(&p);
    return p;
}

int main(void) {
    printf("TGSafetyCore 单元测试\n");
    TGGuardParams p = base();

    printf("[1] 初始状态\n");
    {
        TGGuardState s; TGGuardReset(&s);
        CHECK(!TGGuardTripped(&s), "初始不应跳闸");
        CHECK(s.reasons == TGGuardNone, "初始原因应为 None");
        CHECK(s.tripCount == 0, "初始次数应为 0");
    }

    printf("[2] SoC 超限跳闸\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 59.0, 35.0, true);
        CHECK(TGGuardTripped(&s), "59C > 58C 应跳闸");
        CHECK(s.reasons & TGGuardSocTemp, "原因应含 SocTemp");
    }

    printf("[3] 边界值：恰好等于上限应跳闸\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 58.0, 35.0, true);
        CHECK(s.reasons & TGGuardSocTemp, "58C == 58C 应跳闸（>=）");
    }

    printf("[4] 回差内不恢复\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 59.0, 35.0, true);
        TGGuardAutoRecover(&s, &p, 57.0, 35.0, true);   // 58-2=56，57 > 56
        CHECK(s.reasons & TGGuardSocTemp, "回差内不应恢复");
    }

    printf("[5] 低于回差恢复\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 59.0, 35.0, true);
        TGGuardAutoRecover(&s, &p, 55.9, 35.0, true);   // < 56
        CHECK(!(s.reasons & TGGuardSocTemp), "低于回差应恢复");
    }

    printf("[6] 电池超限独立跳闸\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 40.0, 46.0, true);
        CHECK(s.reasons & TGGuardBatTemp, "46C > 45C 应跳闸");
        CHECK(!(s.reasons & TGGuardSocTemp), "不应误报 SoC");
    }

    printf("[7] 手动跳闸不自动恢复\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardSetManual(&s, true);
        TGGuardAutoRecover(&s, &p, 25.0, 25.0, true);
        CHECK(s.reasons & TGGuardManual, "手动跳闸不应自动恢复");
        TGGuardSetManual(&s, false);
        CHECK(!TGGuardTripped(&s), "手动清除后应恢复");
    }

    printf("[8] 写失败累计到阈值\n");
    {
        TGGuardState s; TGGuardReset(&s);
        for (int i = 0; i < 4; i++) TGGuardReportWrite(&s, &p, false);
        CHECK(!TGGuardTripped(&s), "4 < 5 不应跳闸");
        TGGuardReportWrite(&s, &p, false);
        CHECK(s.reasons & TGGuardWriteFail, "第 5 次应跳闸");
    }

    printf("[9] 成功写清零计数\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportWrite(&s, &p, false);
        TGGuardReportWrite(&s, &p, false);
        CHECK(s.consecutiveFailures == 2, "应累计 2");
        TGGuardReportWrite(&s, &p, true);
        CHECK(s.consecutiveFailures == 0, "成功后应清零");
    }

    printf("[10] 写失败跳闸后成功写不解除\n");
    {
        TGGuardState s; TGGuardReset(&s);
        for (int i = 0; i < 5; i++) TGGuardReportWrite(&s, &p, false);
        TGGuardReportWrite(&s, &p, true);
        CHECK(s.reasons & TGGuardWriteFail, "已跳闸不应被成功写解除");
    }

    printf("[11] 读温失败累计\n");
    {
        TGGuardState s; TGGuardReset(&s);
        for (int i = 0; i < 9; i++) TGGuardReportSensor(&s, &p, 0, 0, false);
        CHECK(!TGGuardTripped(&s), "9 < 10 不应跳闸");
        TGGuardReportSensor(&s, &p, 0, 0, false);
        CHECK(s.reasons & TGGuardSensorLost, "第 10 次应跳闸");
    }

    printf("[12] 重新读到温度解除 SensorLost\n");
    {
        TGGuardState s; TGGuardReset(&s);
        for (int i = 0; i < 10; i++) TGGuardReportSensor(&s, &p, 0, 0, false);
        CHECK(s.reasons & TGGuardSensorLost, "应先跳闸");
        TGGuardAutoRecover(&s, &p, 40.0, 38.0, true);
        CHECK(!(s.reasons & TGGuardSensorLost), "重新读到温度应解除");
    }

    printf("[13] 成功读温清零 miss 计数\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 0, 0, false);
        TGGuardReportSensor(&s, &p, 0, 0, false);
        TGGuardReportSensor(&s, &p, 40.0, 38.0, true);
        CHECK(s.consecutiveSensorMisses == 0, "成功读温应清零");
    }

    printf("[14] autoRecover 关闭时温度类也不恢复\n");
    {
        TGGuardParams q = p; q.autoRecover = false;
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &q, 60.0, 30.0, true);
        TGGuardAutoRecover(&s, &q, 25.0, 25.0, true);
        CHECK(s.reasons & TGGuardSocTemp, "autoRecover=false 时不应恢复");
    }

    printf("[15] 同时多个原因\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 60.0, 47.0, true);
        CHECK((s.reasons & TGGuardSocTemp) && (s.reasons & TGGuardBatTemp),
              "SoC 与电池应同时跳闸");
    }

    printf("[16] 重复同原因只计一次\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 60.0, 30.0, true);
        TGGuardReportSensor(&s, &p, 61.0, 30.0, true);
        TGGuardReportSensor(&s, &p, 62.0, 30.0, true);
        CHECK(s.tripCount == 1, "同原因重复触发不应累加次数，实得 %d", s.tripCount);
    }

    printf("[17] 不同原因各自计数\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 60.0, 30.0, true);
        TGGuardReportSensor(&s, &p, 40.0, 47.0, true);
        CHECK(s.tripCount == 2, "两个不同原因应计 2 次，实得 %d", s.tripCount);
    }

    printf("[18] 部分恢复：只清掉已冷却的原因\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, 60.0, 47.0, true);
        // SoC 冷却足够，电池仍然热
        TGGuardAutoRecover(&s, &p, 50.0, 44.5, true);
        CHECK(!(s.reasons & TGGuardSocTemp), "SoC 应恢复");
        CHECK(s.reasons & TGGuardBatTemp, "电池 44.5 > 43 不应恢复");
    }

    printf("[19] 参数修正\n");
    {
        TGGuardParams bad = { .socLimitC = 0, .batLimitC = 0, .failThreshold = 0,
                              .sensorThreshold = 0, .hysteresisC = 0, .autoRecover = true };
        TGGuardSanitize(&bad);
        CHECK(bad.socLimitC >= 40.0, "socLimit 修正为 %f", bad.socLimitC);
        CHECK(bad.batLimitC >= 35.0, "batLimit 修正为 %f", bad.batLimitC);
        CHECK(bad.failThreshold >= 1, "failThreshold 修正为 %d", bad.failThreshold);
        CHECK(bad.sensorThreshold >= 1, "sensorThreshold 修正为 %d", bad.sensorThreshold);
        CHECK(bad.hysteresisC > 0.0, "hysteresis 修正为 %f", bad.hysteresisC);
    }

    printf("[20] 原因文本非空\n");
    {
        CHECK(TGGuardReasonText(TGGuardNone) != NULL, "None 文本");
        CHECK(TGGuardReasonText(TGGuardManual) != NULL, "Manual 文本");
        CHECK(TGGuardReasonText(TGGuardSocTemp) != NULL, "SocTemp 文本");
        CHECK(TGGuardReasonText(TGGuardBatTemp) != NULL, "BatTemp 文本");
        CHECK(TGGuardReasonText(TGGuardSensorLost) != NULL, "SensorLost 文本");
        CHECK(TGGuardReasonText(TGGuardWriteFail) != NULL, "WriteFail 文本");
    }

    printf("[21] 内置自检\n");
    {
        int r = TGGuardSelfTest();
        CHECK(r == 0, "TGGuardSelfTest 返回 %d", r);
    }

    printf("[22] 非法温度值不触发\n");
    {
        TGGuardState s; TGGuardReset(&s);
        TGGuardReportSensor(&s, &p, -1.0, -1.0, true);   // 负值 = 无效
        CHECK(!TGGuardTripped(&s), "负温度不应触发跳闸");
        TGGuardReportSensor(&s, &p, 0.0, 0.0, true);
        CHECK(!TGGuardTripped(&s), "0 温度不应触发跳闸");
    }

    printf("\n%d 项检查，%d 项失败\n", checks, failures);
    return failures ? 1 : 0;
}
