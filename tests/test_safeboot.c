//
//  test_safeboot.c —— 崩溃循环保护测试
//
#include "../src/TGSafeBoot.h"
#include <stdio.h>
#include <string.h>

static int failures = 0;
static int checks = 0;

#define CHECK(cond, fmt, ...) do { \
    checks++; \
    if (!(cond)) { failures++; printf("  FAIL %s:%d  " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); } \
} while (0)

int main(void) {
    printf("TGSafeBoot 单元测试\n");
    TGBootState s;

    printf("[1] 首次启动放行\n");
    memset(&s, 0, sizeof(s));
    CHECK(TGBootEvaluate(&s, 1000, 4, 180) == TGBootResultRun, "首次应放行");
    CHECK(s.bootCount == 1, "count=%d", s.bootCount);
    CHECK(s.lastBootAt == 1000, "last=%lld", (long long)s.lastBootAt);

    printf("[2] 窗口内前 4 次放行\n");
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 4, 180);
    for (int i = 1; i <= 3; i++) {
        TGBootResult r = TGBootEvaluate(&s, 1000 + (int64_t)i * 10, 4, 180);
        CHECK(r == TGBootResultRun, "第 %d 次应放行，实得 %d", i + 1, r);
    }
    CHECK(s.bootCount == 4, "count=%d", s.bootCount);

    printf("[3] 第 5 次触发保护\n");
    CHECK(TGBootEvaluate(&s, 1050, 4, 180) == TGBootResultTripped, "第 5 次应触发");

    printf("[4] 持续触发保持禁用\n");
    CHECK(TGBootEvaluate(&s, 1060, 4, 180) == TGBootResultTripped, "应保持禁用");
    CHECK(TGBootEvaluate(&s, 1070, 4, 180) == TGBootResultTripped, "应保持禁用");

    printf("[5] 超出窗口后恢复\n");
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 4, 180);
    TGBootResult r = TGBootEvaluate(&s, 1000 + 181, 4, 180);
    CHECK(r == TGBootResultRun, "超窗口应放行，实得 %d", r);
    CHECK(s.bootCount == 1, "应归零，实得 %d", s.bootCount);

    printf("[6] 时间倒退当新一轮\n");
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 5000, 4, 180);
    CHECK(TGBootEvaluate(&s, 1000, 4, 180) == TGBootResultRun, "倒退应放行");
    CHECK(s.bootCount == 1, "count=%d", s.bootCount);

    printf("[7] 长期稳定运行不误判\n");
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 4, 180);
    for (int i = 1; i <= 20; i++) {
        int64_t t = 1000 + (int64_t)i * 600;
        CHECK(TGBootEvaluate(&s, t, 4, 180) == TGBootResultRun,
              "第 %d 次（间隔 10 分钟）不应触发", i);
        if (failures) break;
    }

    printf("[8] 间隔恰好等于窗口边界\n");
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 4, 180);
    CHECK(TGBootEvaluate(&s, 1180, 4, 180) == TGBootResultRun, "恰好 180s 应算新窗口");

    printf("[9] 参数非法用默认\n");
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 0, 0);
    CHECK(s.bootCount == 1, "count=%d", s.bootCount);

    printf("[10] maxBoots=1 时第二次就触发\n");
    memset(&s, 0, sizeof(s));
    TGBootEvaluate(&s, 1000, 1, 180);
    CHECK(TGBootEvaluate(&s, 1010, 1, 180) == TGBootResultTripped, "应立即触发");

    printf("[11] 内置自检\n");
    {
        int r2 = TGBootSelfTest();
        CHECK(r2 == 0, "TGBootSelfTest 返回 %d", r2);
    }

    printf("\n%d 项检查，%d 项失败\n", checks, failures);
    return failures ? 1 : 0;
}
