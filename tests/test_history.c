//
//  test_history.c —— TGHistoryCore 单元测试
//
#include "../src/TGHistoryCore.h"
#include <stdio.h>
#include <string.h>

static int failures = 0;
static int checks = 0;

#define CHECK(cond, fmt, ...) do { \
    checks++; \
    if (!(cond)) { failures++; printf("  FAIL %s:%d  " fmt "\n", __FILE__, __LINE__, ##__VA_ARGS__); } \
} while (0)

int main(void) {
    printf("TGHistoryCore 单元测试\n");

    printf("[1] 初始化与空环\n");
    {
        TGHistRing r; tg_hist_init(&r);
        CHECK(tg_hist_count(&r) == 0, "空环 count=%d", tg_hist_count(&r));
        CHECK(tg_hist_span_seconds(&r) == 0, "空环 span");
        TGHistSample s;
        CHECK(!tg_hist_at(&r, 0, &s), "空环取样本应失败");
    }

    printf("[2] 顺序写入\n");
    {
        TGHistRing r; tg_hist_init(&r);
        for (int i = 0; i < 5; i++) {
            TGHistSample s = {0};
            s.t = 1000 + i * 30; s.batC = 30.0f + i; s.tempValid = 1;
            tg_hist_push(&r, &s);
        }
        CHECK(tg_hist_count(&r) == 5, "count=%d", tg_hist_count(&r));
        CHECK(tg_hist_span_seconds(&r) == 120, "span=%lld", (long long)tg_hist_span_seconds(&r));
        TGHistSample a, b;
        tg_hist_at(&r, 0, &a); tg_hist_at(&r, 4, &b);
        CHECK(a.batC == 30.0f && b.batC == 34.0f, "首尾值 %f/%f", a.batC, b.batC);
    }

    printf("[3] 环形回绕\n");
    {
        TGHistRing r; tg_hist_init(&r);
        for (int i = 0; i < TG_HIST_CAPACITY + 7; i++) {
            TGHistSample s = {0};
            s.t = i; s.batC = (float)i; s.tempValid = 1;
            tg_hist_push(&r, &s);
        }
        CHECK(tg_hist_count(&r) == TG_HIST_CAPACITY, "回绕后 count=%d", tg_hist_count(&r));
        TGHistSample o, n;
        tg_hist_at(&r, 0, &o);
        tg_hist_at(&r, TG_HIST_CAPACITY - 1, &n);
        CHECK(o.t == 7, "最旧应为 7，实得 %lld", (long long)o.t);
        CHECK(n.t == TG_HIST_CAPACITY + 6, "最新应为 %d，实得 %lld",
              TG_HIST_CAPACITY + 6, (long long)n.t);
    }

    printf("[4] 二次回绕（多转几圈）\n");
    {
        TGHistRing r; tg_hist_init(&r);
        for (int round = 0; round < 3; round++)
            for (int i = 0; i < TG_HIST_CAPACITY; i++) {
                TGHistSample s = {0};
                s.t = round * TG_HIST_CAPACITY + i;
                tg_hist_push(&r, &s);
            }
        CHECK(tg_hist_count(&r) == TG_HIST_CAPACITY, "多圈后 count=%d", tg_hist_count(&r));
        TGHistSample n;
        tg_hist_at(&r, TG_HIST_CAPACITY - 1, &n);
        CHECK(n.t == 3 * TG_HIST_CAPACITY - 1, "最新 %lld", (long long)n.t);
    }

    printf("[5] 越界安全\n");
    {
        TGHistRing r; tg_hist_init(&r);
        TGHistSample s = {0}; s.t = 1;
        tg_hist_push(&r, &s);
        TGHistSample out;
        CHECK(!tg_hist_at(&r, -1, &out), "负索引应失败");
        CHECK(!tg_hist_at(&r, 1, &out), "越界应失败");
        CHECK(!tg_hist_at(&r, 999, &out), "远越界应失败");
        CHECK(tg_hist_at(&r, 0, &out), "索引 0 应成功");
    }

    printf("[6] 统计正确性\n");
    {
        TGHistRing r; tg_hist_init(&r);
        for (int i = 0; i < 10; i++) {
            TGHistSample s = {0};
            s.t = i * 30;
            s.batC = 30.0f + i;
            s.dieC = 40.0f + i;
            s.nits = 100.0f + i * 10;
            s.tempValid = 1; s.charging = 1;
            s.valve = (i >= 7) ? 1 : 0;
            s.allowedMHz = (i >= 5) ? 3230 : -1;
            tg_hist_push(&r, &s);
        }
        TGHistStats st;
        tg_hist_stats(&r, &st);
        CHECK(st.minBatC == 30.0f, "min=%f", st.minBatC);
        CHECK(st.maxBatC == 39.0f, "max=%f", st.maxBatC);
        CHECK(st.avgBatC > 34.4f && st.avgBatC < 34.6f, "avg=%f", st.avgBatC);
        CHECK(st.chargeSamples == 10, "charging=%d", st.chargeSamples);
        CHECK(st.valveSamples == 3, "valve=%d", st.valveSamples);
        CHECK(st.validCount == 10, "valid=%d", st.validCount);
        CHECK(st.nitsCount == 10, "nitsCount=%d", st.nitsCount);
    }

    printf("[7] 无效样本排除\n");
    {
        TGHistRing r; tg_hist_init(&r);
        TGHistSample a = {0}; a.t = 0; a.tempValid = 0; a.batC = -1; a.nits = -1;
        TGHistSample b = {0}; b.t = 30; b.tempValid = 1; b.batC = 40; b.nits = 200;
        tg_hist_push(&r, &a); tg_hist_push(&r, &b);
        TGHistStats st; tg_hist_stats(&r, &st);
        CHECK(st.validCount == 1, "valid=%d", st.validCount);
        CHECK(st.minBatC == 40.0f, "min=%f", st.minBatC);
        CHECK(st.nitsCount == 1, "nitsCount=%d", st.nitsCount);
    }

    printf("[8] 零花线：单调上升\n");
    {
        TGHistRing r; tg_hist_init(&r);
        for (int i = 0; i < 100; i++) {
            TGHistSample s = {0};
            s.t = i * 30; s.batC = (float)i; s.tempValid = 1;
            tg_hist_push(&r, &s);
        }
        char spark[TG_SPARK_BUF];
        int n = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 99,
                                  spark, sizeof(spark));
        CHECK(n > 0, "返回 %d", n);
        // 方块梯度每个字形 3 字节：字节数 = 列数 × 3
        CHECK(strlen(spark) == (size_t)n * 3, "长度 %zu vs %d 列", strlen(spark), n);
        const char *last = spark + (size_t)(n - 1) * 3;
        CHECK(memcmp(spark, last, 3) != 0, "单调上升首尾应不同");
        CHECK(memcmp(last, "█", 3) == 0, "末尾应为最高档 █");
    }

    printf("[9] 零花线：自适应区间\n");
    {
        TGHistRing r; tg_hist_init(&r);
        for (int i = 0; i < 50; i++) {
            TGHistSample s = {0};
            s.t = i; s.batC = 35.0f + (float)(i % 5); s.tempValid = 1;
            tg_hist_push(&r, &s);
        }
        char spark[64];
        int n = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 0,
                                  spark, sizeof(spark));
        CHECK(n > 0, "自适应返回 %d", n);
    }

    printf("[10] 零花线：全平数据\n");
    {
        TGHistRing r; tg_hist_init(&r);
        for (int i = 0; i < 20; i++) {
            TGHistSample s = {0};
            s.t = i; s.batC = 35.0f; s.tempValid = 1;
            tg_hist_push(&r, &s);
        }
        char spark[32];
        int n = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 0,
                                  spark, sizeof(spark));
        CHECK(n > 0, "全平返回 %d", n);
    }

    printf("[11] 零花线：空环\n");
    {
        TGHistRing r; tg_hist_init(&r);
        char spark[16];
        int n = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 0,
                                  spark, sizeof(spark));
        CHECK(n == 0, "空环应返回 0，实得 %d", n);
    }

    printf("[12] 零花线：lastN 截取\n");
    {
        TGHistRing r; tg_hist_init(&r);
        for (int i = 0; i < 100; i++) {
            TGHistSample s = {0};
            s.t = i; s.batC = (float)i; s.tempValid = 1;
            tg_hist_push(&r, &s);
        }
        char all[TG_SPARK_BUF], last[TG_SPARK_BUF];
        int n1 = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 99,
                                   all, sizeof(all));
        int n2 = tg_hist_sparkline(&r, 10, 'b', TG_SPARK_GRADIENT, 0, 99,
                                   last, sizeof(last));
        CHECK(n1 > 0 && n2 > 0, "两种都应有输出");
        CHECK(n2 <= 10, "lastN=10 时宽度不应超过 10，实得 %d", n2);
    }

    printf("[13] 时间跨度文本\n");
    {
        char b[32];
        tg_hist_span_text(45, b, sizeof(b));   CHECK(strcmp(b, "45s") == 0, "45s → %s", b);
        tg_hist_span_text(300, b, sizeof(b));  CHECK(strcmp(b, "5m") == 0, "300s → %s", b);
        tg_hist_span_text(3661, b, sizeof(b)); CHECK(strcmp(b, "1h01m") == 0, "3661s → %s", b);
        tg_hist_span_text(7200, b, sizeof(b)); CHECK(strcmp(b, "2h") == 0, "7200s → %s", b);
        tg_hist_span_text(86400, b, sizeof(b));CHECK(strcmp(b, "1d") == 0, "86400s → %s", b);
        tg_hist_span_text(90000, b, sizeof(b));CHECK(strcmp(b, "1d01h") == 0, "90000s → %s", b);
    }

    printf("[14] CSV 行格式\n");
    {
        TGHistSample s = {0};
        s.t = 1700000000; s.tempValid = 1; s.batC = 36.5f; s.dieC = 48.2f;
        s.nits = 420.0f;
        s.allowedMHz = 3230; s.charging = 1;
        char row[256];
        int n = tg_hist_csv_row(&s, row, sizeof(row));
        CHECK(n > 0, "返回 %d", n);
        CHECK(strstr(row, "1700000000") != NULL, "缺时间戳: %s", row);
        CHECK(strstr(row, "36.50") != NULL, "缺电池温度: %s", row);
        CHECK(strstr(row, "3230") != NULL, "缺频率上限: %s", row);
        CHECK(tg_hist_csv_header() != NULL, "表头为空");
    }

    printf("[15] clear\n");
    {
        TGHistRing r; tg_hist_init(&r);
        TGHistSample s = {0}; s.t = 1;
        tg_hist_push(&r, &s);
        tg_hist_clear(&r);
        CHECK(tg_hist_count(&r) == 0, "clear 后 count=%d", tg_hist_count(&r));
        CHECK(tg_hist_span_seconds(&r) == 0, "clear 后 span 非 0");
    }

    printf("[16] 内置自检\n");
    {
        int rc = TGHistSelfTest();
        CHECK(rc == 0, "TGHistSelfTest 返回 %d", rc);
    }

    printf("\n%d 项检查，%d 项失败\n", checks, failures);
    return failures ? 1 : 0;
}
