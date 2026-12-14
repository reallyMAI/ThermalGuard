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
    float    nits;       // 屏幕亮度（nits，<0 表示未知；排查"降频了但没暗屏"用）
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
    int   chargeSamples;    // 处于充电状态的样本数
    int   valveSamples;     // 安全阀打开过的样本数
    int   guardSamples;     // 保护开关跳闸的样本数
    int   validCount;       // 温度有效样本数
    int   nitsCount;        // 亮度有效样本数
    float minNits, maxNits, avgNits;
} TGHistStats;

// 只统计 tempValid 的样本；无有效样本时 min/max 为 0
void tg_hist_stats(const TGHistRing *r, TGHistStats *out);

// 零花线：把一段样本按某种指标降采样成 width 个桶，每桶取平均，
// 再映射到给定的字符梯度。
//   out 必须是 UTF-8 缓冲：宽度按「最宽字形的字节数」自动折算，
//   汉字/方块这类多字节字形不会被切断。建议直接用 TG_SPARK_BUF。
//   metric: 'b'=电池温度 'd'=结温 'n'=屏幕亮度
//   gradient: 从低到高的字符，推荐 TG_SPARK_GRADIENT
//   lo/hi: 映射区间。传 0/0 表示按样本自身 min/max 自适应。
// 返回实际写入的列数（字符个数，不是字节数）。UTF-8 下 strlen(out) != 返回值。
int tg_hist_sparkline(const TGHistRing *r, int lastN, char metric,
                      const char *gradient, double lo, double hi,
                      char *out, size_t outLen);

// 走势图统一使用的方块梯度（8 级，每个 3 字节）与缓冲大小。
// 之前用 ASCII " .:-=+*#%@"，在手机上看就是一堆标点，用户直接当成乱码。
#define TG_SPARK_GRADIENT "▁▂▃▄▅▆▇█"
#define TG_SPARK_COLUMNS  63          // 与界面宽度对齐
#define TG_SPARK_BUF      (TG_SPARK_COLUMNS * 3 + 1)

// 时间轴标签：把 span 格式化成 "24h" / "1h30m" 这种
void tg_hist_span_text(int64_t seconds, char *out, size_t outLen);

// 生成一行 CSV（不含换行）。返回写入长度。
int tg_hist_csv_row(const TGHistSample *s, char *out, size_t outLen);

// 存储用的紧凑行：t|bat|die|mhz|chg|valve|guard|nits（不含换行）。
// 记录整个环形缓冲时用它，比字典数组省 3~4 倍空间。
// 无效温度写成 -1；nits 无法读取写 -1。
int tg_hist_line(const TGHistSample *s, char *out, size_t outLen);

// tg_hist_line 的反向解析。成功返回 true。
// 缺列或数字非法返回 false（调用方跳过该行即可）。
bool tg_hist_parse_line(const char *line, TGHistSample *out);

// CSV 表头
const char *tg_hist_csv_header(void);

// 自检：返回 0 通过
int TGHistSelfTest(void);

#endif
