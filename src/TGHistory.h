//
//  TGHistory.h —— 温控策略记录（环形缓冲，不依赖图表框架）
//
//  形式选择说明：
//    不做图表 App。理由 —— 越狱环境下开一个新进程（带 UI）风险高、
//    体积大，而且用户真正想要的是"我刚才为什么被降频、屏幕有没有跟着暗"，
//    不是一张能截图发朋友圈的曲线。
//
//    所以采用：环形缓冲 + 文本零花线（sparkline）+ CSV 导出。
//      • 内存里维持最近 2880 个样本（30s × 2880 = 24 小时）
//      • 每 10 个样本落盘一次（5 分钟），减少闪存写入
//      • 设置面板直接读 plist，渲染成字符柱状图
//      • CSV 导出到 /var/mobile/Library/Preferences/，可用 Filza / 爱思导出
//
//  样本字段（每个都是之后排查问题需要的）：
//    t        时间戳（epoch 秒）
//    batC     电池温度
//    dieC     SoC 结温
//    nits     屏幕亮度（排查"降频了但屏幕没暗"用）
//    cpu      当前允许的 CPU 上限 MHz
//    charging 是否在充电（0/1）
//    valve    安全阀是否打开（0/1）
//    guard    保护开关原因位掩码
//
#ifndef TG_HISTORY_H
#define TG_HISTORY_H
#import <Foundation/Foundation.h>
#include <stdint.h>

// 记录存到偏好域，不写文件。
//
// 为什么不能写文件（实测）：
//   thermalmonitord 是沙盒进程，直接 writeToFile 到 /var/mobile 一律失败；
//   而它也无法 chmod /var/root（该目录实测仍是 0700），
//   所以「写到 root 域 + 放宽目录权限」这条路在设备上走不通。
//
//   唯一能落盘的通道是 CFPreferences —— 由 cfprefsd 代写，
//   状态文件 com.noct.thermalguard.status 就是这么存下来的（每 2 秒都在更新）。
//
//   面板（mobile）同域读写，既能读报告，也能自己清空。
#define TG_HISTORY_DOMAIN  CFSTR("com.noct.thermalguard.history")
#define TG_HISTORY_KEY     CFSTR("samples")
#define TG_HISTORY_USER    CFSTR("mobile")
#define TG_HISTORY_MAX_SAMPLES  2880     // 24 小时 @ 30s
#define TG_HISTORY_INTERVAL     30.0     // 采样间隔（秒）
#define TG_HISTORY_FLUSH_EVERY  10       // 每 N 个样本落盘一次

@interface TGHistory : NSObject
+ (instancetype)shared;

// 主循环调用。内部自己节流，可以每 500ms 调一次。
// tempValid=NO 时只记录"读温失败"这件事，温度字段留空。
- (void)recordBatteryC:(double)batC
                  dieC:(double)dieC
                  nits:(double)nits
               allowed:(NSInteger)allowedMHz
              charging:(BOOL)charging
                 valve:(BOOL)valve
             guardMask:(uint32_t)guardMask
             tempValid:(BOOL)tempValid;

- (void)flush;                  // 强制落盘
- (void)clear;                  // 清空历史（设置面板按钮）

- (NSInteger)sampleCount;
- (NSString *)textReport;       // 设置面板显示的文本报告
- (NSString *)exportCSV;        // 返回写入路径；失败返回 nil

@end

#endif
