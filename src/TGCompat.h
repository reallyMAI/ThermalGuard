//
//  TGCompat.h —— rootful / rootless / roothide 三兼容路径桥
//
//  与 CPU Free 5.2.0 的做法一致：运行期 dlopen libroot.dylib，不建立链接期依赖。
//  反汇编证据：CPUFree.dylib 引用 libroot_get_jbroot_prefix / libroot_jbrootpath /
//  libroot_rootfspath 三个符号（见 docs/01-逆向依据.md）。
//
#ifndef TG_COMPAT_H
#define TG_COMPAT_H
#import <Foundation/Foundation.h>

// 只要头文件里出现过一处 _Nonnull / _Nullable，clang 的
// -Wnullability-completeness 就要求整个头文件所有指针都标注，
// 否则报 error（theos 默认带 -Werror）。用 assume-nonnull 区间一次解决：
// 默认全部 _Nonnull，个别可空的再显式写 _Nullable。
NS_ASSUME_NONNULL_BEGIN

NSString *TGJBRootPrefix(void);
NSString *TGJbPath(NSString *relPath);
NSString *TGRootfsPath(NSString *sysPath);

NS_ASSUME_NONNULL_END

#endif
