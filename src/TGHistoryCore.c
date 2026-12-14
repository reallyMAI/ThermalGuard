//
//  TGHistoryCore.c —— 环形缓冲 + 零花线
//
#include "TGHistoryCore.h"
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <math.h>

void tg_hist_init(TGHistRing *r) {
    if (!r) return;
    memset(r, 0, sizeof(*r));
    r->head = 0;
    r->count = 0;
}

void tg_hist_push(TGHistRing *r, const TGHistSample *s) {
    if (!r || !s) return;
    r->buf[r->head] = *s;
    r->head = (r->head + 1) % TG_HIST_CAPACITY;
    if (r->count < TG_HIST_CAPACITY) r->count++;
}

// 逻辑索引 → 物理索引。count 满时最旧的在 head 位置。
static int tg_phys_index(const TGHistRing *r, int i) {
    int start = (r->count < TG_HIST_CAPACITY) ? 0 : r->head;
    return (start + i) % TG_HIST_CAPACITY;
}

bool tg_hist_at(const TGHistRing *r, int i, TGHistSample *out) {
    if (!r || !out || i < 0 || i >= r->count) return false;
    *out = r->buf[tg_phys_index(r, i)];
    return true;
}

int tg_hist_count(const TGHistRing *r) {
    return r ? r->count : 0;
}

void tg_hist_clear(TGHistRing *r) {
    if (!r) return;
    r->head = 0;
    r->count = 0;
}

int64_t tg_hist_span_seconds(const TGHistRing *r) {
    if (!r || r->count == 0) return 0;
    TGHistSample first, last;
    if (!tg_hist_at(r, 0, &first)) return 0;
    if (!tg_hist_at(r, r->count - 1, &last)) return 0;
    int64_t d = last.t - first.t;
    return d > 0 ? d : 0;
}

void tg_hist_stats(const TGHistRing *r, TGHistStats *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    if (!r || r->count == 0) return;

    double sumBat = 0, sumNits = 0;
    float minNits = 1e9f, maxNits = -1e9f;
    float minBat = 1e9f, maxBat = -1e9f;
    int nBat = 0;

    for (int i = 0; i < r->count; i++) {
        TGHistSample s;
        if (!tg_hist_at(r, i, &s)) continue;
        if (s.tempValid && s.batC >= 0) {
            if (s.batC < minBat) minBat = s.batC;
            if (s.batC > maxBat) maxBat = s.batC;
            sumBat += s.batC;
            nBat++;
        }
        if (s.nits > 0) {
            if (s.nits < minNits) minNits = s.nits;
            if (s.nits > maxNits) maxNits = s.nits;
            sumNits += s.nits;
            out->nitsCount++;
        }
        if (s.charging) out->chargeSamples++;
        if (s.valve) out->valveSamples++;
        if (s.guardMask != 0) out->guardSamples++;
    }

    if (nBat > 0) {
        out->minBatC = minBat; out->maxBatC = maxBat;
        out->avgBatC = (float)(sumBat / nBat);
        out->validCount = nBat;
    }
    if (out->nitsCount > 0) {
        out->minNits = minNits;
        out->maxNits = maxNits;
        out->avgNits = (float)(sumNits / out->nitsCount);
    }
}

// 取某个指标的值；无效返回 NAN
static double tg_metric_value(const TGHistSample *s, char metric) {
    switch (metric) {
        case 'b': return (s->tempValid && s->batC >= 0) ? s->batC : NAN;
        case 'd': return (s->tempValid && s->dieC >= 0) ? s->dieC : NAN;
        case 'n': return (s->nits > 0) ? s->nits : NAN;
        default:  return NAN;
    }
}

// 把 gradient 按 UTF-8 拆成字形表。
//
// 为什么必须拆：走势图现在用 "▁▂▃▄▅▆▇█"（每个 3 字节）。
// 如果继续按字节写 out[b] = gradient[idx]，多字节序列会被拦腰切断，
// 界面上就是真正的乱码 —— 这比图形好不好看重要得多。
static int tg_utf8_split(const char *s, const char **glyph, int *lens,
                         int max, int *maxLen) {
    int n = 0, ml = 1;
    const unsigned char *p = (const unsigned char *)s;
    while (*p && n < max) {
        int len;
        unsigned char c = *p;
        if      (c < 0x80)           len = 1;
        else if ((c & 0xE0) == 0xC0) len = 2;
        else if ((c & 0xF0) == 0xE0) len = 3;
        else if ((c & 0xF8) == 0xF0) len = 4;
        else break;                       // 非法起始字节：停止，不猜
        int ok = 1;
        for (int i = 1; i < len; i++) {
            if ((p[i] & 0xC0) != 0x80) { ok = 0; break; }
        }
        if (!ok) break;                   // 被截断的字形：停止
        glyph[n] = (const char *)p;
        lens[n]  = len;
        if (len > ml) ml = len;
        n++;
        p += len;
    }
    if (maxLen) *maxLen = ml;
    return n;
}

int tg_hist_sparkline(const TGHistRing *r, int lastN, char metric,
                      const char *gradient, double lo, double hi,
                      char *out, size_t outLen) {
    if (!r || !gradient || !out || outLen < 2) return 0;
    if (r->count == 0) { out[0] = '\0'; return 0; }

    const char *glyph[64];
    int lens[64];
    int maxGlyph = 1;
    int glen = tg_utf8_split(gradient, glyph, lens, 64, &maxGlyph);
    if (glen < 2) { out[0] = '\0'; return 0; }

    int start = 0;
    if (lastN > 0 && lastN < r->count) start = r->count - lastN;
    int n = r->count - start;
    if (n <= 0) { out[0] = '\0'; return 0; }

    // 宽度按「最宽字形的字节数」折算，保证每个字符都放得下
    int width = (int)((outLen - 1) / (size_t)maxGlyph);
    if (width > n) width = n;          // 样本比宽度还少时不做插值放大
    if (width < 1) { out[0] = '\0'; return 0; }

    // 先算每桶平均（跳过无效值）
    double buckets[256];
    if (width > 256) width = 256;
    for (int b = 0; b < width; b++) {
        int a = start + (int)((int64_t)b * n / width);
        int e = start + (int)((int64_t)(b + 1) * n / width);
        if (e <= a) e = a + 1;
        double sum = 0;
        int cnt = 0;
        for (int i = a; i < e && i < start + n; i++) {
            TGHistSample s;
            if (!tg_hist_at(r, i, &s)) continue;
            double v = tg_metric_value(&s, metric);
            if (isnan(v)) continue;
            sum += v; cnt++;
        }
        buckets[b] = cnt ? (sum / cnt) : NAN;
    }

    // 自适应区间
    if (hi <= lo) {
        double mn = 1e9, mx = -1e9;
        int found = 0;
        for (int b = 0; b < width; b++) {
            if (isnan(buckets[b])) continue;
            if (buckets[b] < mn) mn = buckets[b];
            if (buckets[b] > mx) mx = buckets[b];
            found = 1;
        }
        if (!found) { out[0] = '\0'; return 0; }
        lo = mn; hi = mx;
        if (hi - lo < 1e-6) { hi = lo + 1.0; }   // 全平时给个最小跨度
    }

    size_t pos = 0;
    for (int b = 0; b < width; b++) {
        int idx;
        if (isnan(buckets[b])) {
            idx = 0;                      // 无效样本落最低档，不留空洞
        } else {
            double f = (buckets[b] - lo) / (hi - lo);
            if (f < 0) f = 0;
            if (f > 1) f = 1;
            idx = (int)(f * (glen - 1) + 0.5);
            if (idx < 0) idx = 0;
            if (idx >= glen) idx = glen - 1;
        }
        memcpy(out + pos, glyph[idx], (size_t)lens[idx]);
        pos += (size_t)lens[idx];
    }
    out[pos] = '\0';
    return width;
}

void tg_hist_span_text(int64_t seconds, char *out, size_t outLen) {
    if (!out || outLen == 0) return;
    if (seconds < 60) {
        snprintf(out, outLen, "%llds", (long long)seconds);
    } else if (seconds < 3600) {
        snprintf(out, outLen, "%lldm", (long long)(seconds / 60));
    } else if (seconds < 86400) {
        long long h = seconds / 3600;
        long long m = (seconds % 3600) / 60;
        if (m) snprintf(out, outLen, "%lldh%02lldm", h, m);
        else   snprintf(out, outLen, "%lldh", h);
    } else {
        long long d = seconds / 86400;
        long long h = (seconds % 86400) / 3600;
        if (h) snprintf(out, outLen, "%lldd%02lldh", d, h);
        else   snprintf(out, outLen, "%lldd", d);
    }
}

const char *tg_hist_csv_header(void) {
    return "timestamp,temp_valid,battery_c,die_c,screen_nits,allowed_mhz,charging,valve,guard_mask";
}

int tg_hist_csv_row(const TGHistSample *s, char *out, size_t outLen) {
    if (!s || !out || outLen == 0) return 0;
    int n = snprintf(out, outLen,
        "%lld,%d,%.2f,%.2f,%.1f,%d,%d,%d,%u",
        (long long)s->t, s->tempValid ? 1 : 0,
        s->batC, s->dieC, s->nits, (int)s->allowedMHz,
        s->charging ? 1 : 0, s->valve ? 1 : 0,
        (unsigned)s->guardMask);
    return n > 0 ? n : 0;
}

int tg_hist_line(const TGHistSample *s, char *out, size_t outLen) {
    if (!s || !out || outLen == 0) return 0;
    int n = snprintf(out, outLen, "%lld|%.2f|%.2f|%d|%d|%d|%u|%.0f",
        (long long)s->t,
        s->tempValid ? s->batC : -1.0f,
        s->tempValid ? s->dieC : -1.0f,
        (int)s->allowedMHz,
        s->charging ? 1 : 0,
        s->valve ? 1 : 0,
        (unsigned)s->guardMask,
        s->nits);
    return n > 0 ? n : 0;
}

bool tg_hist_parse_line(const char *line, TGHistSample *out) {
    if (!line || !out) return false;

    // 最多 8 段：t|bat|die|mhz|chg|valve|guard|nits
    const char *p[8] = {0};
    size_t len[8] = {0};
    int nf = 0;
    const char *cur = line;
    while (nf < 8) {
        p[nf] = cur;
        const char *bar = strchr(cur, '|');
        len[nf] = bar ? (size_t)(bar - cur) : strlen(cur);
        nf++;
        if (!bar) break;
        cur = bar + 1;
    }
    if (nf < 7) return false;

    char tmp[32];
    #define TGH_FIELD(idx, conv)                                        \
        do {                                                            \
            if (len[idx] == 0 || len[idx] >= sizeof(tmp)) return false; \
            memcpy(tmp, p[idx], len[idx]);                              \
            tmp[len[idx]] = 0;                                          \
            conv;                                                       \
        } while (0)

    long long t = 0;      TGH_FIELD(0, t = strtoll(tmp, NULL, 10));
    double bat = -1.0, die = -1.0, nits = -1.0;
    int mhz = -1, chg = 0, valve = 0;
    unsigned guard = 0;
    TGH_FIELD(1, bat = strtod(tmp, NULL));
    TGH_FIELD(2, die = strtod(tmp, NULL));
    TGH_FIELD(3, mhz = (int)strtol(tmp, NULL, 10));
    TGH_FIELD(4, chg = (int)strtol(tmp, NULL, 10));
    TGH_FIELD(5, valve = (int)strtol(tmp, NULL, 10));
    TGH_FIELD(6, guard = (unsigned)strtoul(tmp, NULL, 10));
    if (nf >= 8) TGH_FIELD(7, nits = strtod(tmp, NULL));
    #undef TGH_FIELD

    out->t          = (int64_t)t;
    out->tempValid  = (bat > -1.0 && die > -1.0) ? 1 : 0;
    out->batC       = (float)(bat > -1.0 ? bat : -1.0);
    out->dieC       = (float)(die > -1.0 ? die : -1.0);
    out->nits       = (float)nits;
    out->allowedMHz = (int32_t)mhz;
    out->charging   = (uint8_t)(chg != 0);
    out->valve      = (uint8_t)(valve != 0);
    out->guardMask  = (uint32_t)guard;
    return true;
}

#pragma mark - 自检

int TGHistSelfTest(void) {
    TGHistRing r;

    // 1) 空环
    tg_hist_init(&r);
    if (tg_hist_count(&r) != 0) return 1;
    if (tg_hist_span_seconds(&r) != 0) return 2;

    // 2) 写入少量
    for (int i = 0; i < 5; i++) {
        TGHistSample s = {0};
        s.t = 1000 + i * 30;
        s.batC = 30.0f + i;
        s.tempValid = 1;
        tg_hist_push(&r, &s);
    }
    if (tg_hist_count(&r) != 5) return 3;
    if (tg_hist_span_seconds(&r) != 120) return 4;

    // 3) 逻辑顺序正确（最旧在前）
    TGHistSample s0, s4;
    if (!tg_hist_at(&r, 0, &s0)) return 5;
    if (!tg_hist_at(&r, 4, &s4)) return 6;
    if (s0.batC != 30.0f) return 7;
    if (s4.batC != 34.0f) return 8;

    // 4) 环形回绕：写满再多写 3 条
    tg_hist_init(&r);
    for (int i = 0; i < TG_HIST_CAPACITY + 3; i++) {
        TGHistSample s = {0};
        s.t = i;
        s.batC = (float)(i % 100);
        s.tempValid = 1;
        tg_hist_push(&r, &s);
    }
    if (tg_hist_count(&r) != TG_HIST_CAPACITY) return 9;
    TGHistSample oldest, newest;
    if (!tg_hist_at(&r, 0, &oldest)) return 10;
    if (!tg_hist_at(&r, TG_HIST_CAPACITY - 1, &newest)) return 11;
    if (oldest.t != 3) return 12;                             // 最旧的是第 3 条
    if (newest.t != TG_HIST_CAPACITY + 2) return 13;          // 最新是最后一条

    // 5) 越界访问安全
    TGHistSample dummy;
    if (tg_hist_at(&r, -1, &dummy)) return 14;
    if (tg_hist_at(&r, TG_HIST_CAPACITY, &dummy)) return 15;

    // 6) 统计
    tg_hist_init(&r);
    for (int i = 0; i < 10; i++) {
        TGHistSample s = {0};
        s.t = i * 30;
        s.batC = 30.0f + i;   // 30..39
        s.tempValid = 1;
        s.charging = 1;
        tg_hist_push(&r, &s);
    }
    TGHistStats st;
    tg_hist_stats(&r, &st);
    if (st.minBatC != 30.0f || st.maxBatC != 39.0f) return 16;
    if (st.avgBatC < 34.4f || st.avgBatC > 34.6f) return 17;
    if (st.chargeSamples != 10) return 18;
    if (st.validCount != 10) return 20;

    // 7) 无效样本不计入温度统计
    tg_hist_init(&r);
    {
        TGHistSample a = {0}; a.t = 0; a.tempValid = 0; a.batC = -1;
        TGHistSample b = {0}; b.t = 30; b.tempValid = 1; b.batC = 40;
        tg_hist_push(&r, &a);
        tg_hist_push(&r, &b);
    }
    tg_hist_stats(&r, &st);
    if (st.validCount != 1) return 21;
    if (st.minBatC != 40.0f) return 22;

    // 8) 零花线基本形状
    tg_hist_init(&r);
    for (int i = 0; i < 100; i++) {
        TGHistSample s = {0};
        s.t = i * 30;
        s.batC = (float)i;      // 0..99 单调上升
        s.tempValid = 1;
        tg_hist_push(&r, &s);
    }
    char spark[TG_SPARK_BUF];
    int n = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 99, spark, sizeof(spark));
    if (n <= 0) return 23;
    // 方块梯度每字形 3 字节：UTF-8 下 strlen 是字节数，不等于列数
    if (strlen(spark) != (size_t)n * 3) return 24;
    if (memcmp(spark, spark + (size_t)(n - 1) * 3, 3) == 0) return 25;  // 首尾应不同
    if (memcmp(spark + (size_t)(n - 1) * 3, "█", 3) != 0) return 40;    // 末列应为最高档

    // 9) 自适应区间
    n = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 0, spark, sizeof(spark));
    if (n <= 0) return 26;

    // 10) 全平数据不崩
    tg_hist_init(&r);
    for (int i = 0; i < 20; i++) {
        TGHistSample s = {0};
        s.t = i; s.batC = 35.0f; s.tempValid = 1;
        tg_hist_push(&r, &s);
    }
    n = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 0, spark, sizeof(spark));
    if (n <= 0) return 27;

    // 11) 空环零花线返回 0
    tg_hist_init(&r);
    n = tg_hist_sparkline(&r, 0, 'b', TG_SPARK_GRADIENT, 0, 0, spark, sizeof(spark));
    if (n != 0) return 28;

    // 12) 时间跨度文本
    char buf[32];
    tg_hist_span_text(45, buf, sizeof(buf));
    if (strcmp(buf, "45s") != 0) return 29;
    tg_hist_span_text(300, buf, sizeof(buf));
    if (strcmp(buf, "5m") != 0) return 30;
    tg_hist_span_text(3661, buf, sizeof(buf));
    if (strcmp(buf, "1h01m") != 0) return 31;
    tg_hist_span_text(86400, buf, sizeof(buf));
    if (strcmp(buf, "1d") != 0) return 32;

    // 13) CSV
    TGHistSample csv = {0};
    csv.t = 1700000000; csv.tempValid = 1; csv.batC = 36.5f; csv.dieC = 48.2f;
    csv.allowedMHz = 3230; csv.charging = 1;
    char row[256];
    int rn = tg_hist_csv_row(&csv, row, sizeof(row));
    if (rn <= 0) return 33;
    if (!strstr(row, "1700000000")) return 34;
    if (!strstr(row, "36.50")) return 35;
    if (tg_hist_csv_header() == NULL) return 36;

    // 14) clear
    tg_hist_init(&r);
    { TGHistSample s = {0}; s.t = 1; tg_hist_push(&r, &s); }
    tg_hist_clear(&r);
    if (tg_hist_count(&r) != 0) return 37;
    if (tg_hist_span_seconds(&r) != 0) return 38;

    return 0;
}
