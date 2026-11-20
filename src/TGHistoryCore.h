//
//  TGHistoryCore.h —— 记录核心：环形缓冲 + 零花线渲染（纯 C，可单测）
//
//  为什么把这一层抽成纯 C：
//    采样是高频操作（每 30 秒一次，一天 2880 次），用 NSDictionary 数组
//    会产生大量小对象，在 thermalmonitord 这种长驻进程里就是内存碎片。
//    固定结构体数组只有一个 malloc，且可以脱离 iOS 环境验证。
//
#ifndef TG_HISTORY_CORE_H
#define TG_HISTORY_CORE_H

#include <stdbool.h>
#include <stdint.h>
#include <stddef.h>

#define TG_HIST_CAPACITY 2880      // 24 小时 @ 30s

typedef struct {
    int64_t  t;          // epoch 秒
    float    batC;       // 电池温度（<0 表示无效）
    float    dieC;       // SoC 结温
    float    targetW;    // 曲线目标瓦数（<0 表示曲线未运行）
    float    actualW;    // 实际输入瓦数（<0 表示未知）
    int32_t  appliedMA;  // 限流值（0 = 未限制）
    int32_t  allowedMHz; // CPU 上限（-1 = 不干预）
    uint8_t  charging;
    uint8_t  valve;
    uint8_t  tempValid;
    uint8_t  _pad;
    uint32_t guardMask;
} TGHistSample;

typedef struct {
    TGHistSample buf[TG_HIST_CAPACITY];
    int head;      // 下一个写入位置
    int count;     // 已填数量（<= CAPACITY）
} TGHistRing;

void tg_hist_init(TGHistRing *r);
// 追加一条；满了就覆盖最旧的
void tg_hist_push(TGHistRing *r, const TGHistSample *s);
// 第 i 条（0 = 最旧）。越界返回 false。
bool tg_hist_at(const TGHistRing *r, int i, TGHistSample *out);
int  tg_hist_count(const TGHistRing *r);
void tg_hist_clear(TGHistRing *r);

// 时间范围（秒）：最旧样本到最新样本
int64_t tg_hist_span_seconds(const TGHistRing *r);

// 聚合 / 统计
typedef struct {
    float minBatC, maxBatC, avgBatC;
    float minActualW, maxActualW, avgActualW;
    int   chargeSamples;    // 处于充电状态的样本数
    int   limitedSamples;   // 施加过限流的样本数
    int   valveSamples;     // 安全阀打开过的样本数
    int   guardSamples;     // 保护开关跳闸的样本数
    int   validCount;       // 温度有效样本数
} TGHistStats;

// 只统计 tempValid 的样本；无有效样本时 min/max 为 0
void tg_hist_stats(const TGHistRing *r, TGHistStats *out);

// 零花线：把一段样本按某种指标降采样成 width 个桶，每桶取平均，
// 再映射到给定的字符梯度。out 必须至少有 width+1 字节。
//   metric: 'b'=电池温度 'd'=结温 't'=目标瓦数 'a'=实际瓦数
//   gradient: 从低到高的字符，如 " .:-=+*#%@"（10 级）
//   lo/hi: 映射区间。传 0/0 表示按样本自身 min/max 自适应。
// 返回实际写入的字符数。
int tg_hist_sparkline(const TGHistRing *r, int lastN, char metric,
                      const char *gradient, double lo, double hi,
                      char *out, size_t outLen);

// 时间轴标签：把 span 格式化成 "24h" / "1h30m" 这种
void tg_hist_span_text(int64_t seconds, char *out, size_t outLen);

// 生成一行 CSV（不含换行）。返回写入长度。
int tg_hist_csv_row(const TGHistSample *s, char *out, size_t outLen);

// CSV 表头
const char *tg_hist_csv_header(void);

// 自检：返回 0 通过
int TGHistSelfTest(void);

#endif
