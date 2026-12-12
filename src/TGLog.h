//
//  TGLog.h —— 统一日志（不依赖 os_log，越狱进程里 NSLog 最稳）
//
#ifndef TG_LOG_H
#define TG_LOG_H
#import <Foundation/Foundation.h>

#define TG_TAG @"[ThermalGuard] "

#ifdef TG_DEBUG
#define TGLog(fmt, ...)  NSLog(TG_TAG fmt, ##__VA_ARGS__)
#else
#define TGLog(fmt, ...)  ((void)0)
#endif

#define TGInfo(fmt, ...) NSLog(TG_TAG fmt, ##__VA_ARGS__)
#define TGErr(fmt, ...)  NSLog(TG_TAG @"ERROR " fmt, ##__VA_ARGS__)

#endif
