// ThermalGuardSB —— 屏蔽「粘贴自」系统横幅（注入 SpringBoard）
//
// 判别依据（实测命中）：
//   userInfo 里的 com.apple.DragUI.druid.DRPasteAnnouncementAccessibilityDescriptionKey
//   这个键只出现在粘贴横幅上，其它通知不带 → 精确匹配，不误伤。
//
// 三条安全铁律（踩过 Safe Mode 的坑）：
//   1. 安装 hook 必须在主队列（后台队列触发类初始化会崩 SpringBoard）
//   2. 方法签名必须与真实 encoding 一致（BOOL 不能写成 void）
//   3. 绝不调用可能返回结构体的方法（如 bannerContent），只看 userInfo 字典
//
// 历史说明：本文件原先还有一套「防暗屏」实现（钩 SBDisplayBrightnessController
// 的 setBrightnessLevel:animated:）。该类在 iOS 16.5 实测不存在
// （docs/03：sbCtlFound=False，二进制里出现 0 次），属死代码，已删除。
// 防暗屏现在由 thermalmonitord 侧的 TGProtect（IOKit 属性过滤）承担。
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

static const char *kPasteKey =
    "com.apple.DragUI.druid.DRPasteAnnouncementAccessibilityDescriptionKey";

static volatile BOOL g_block = NO;       // 屏蔽粘贴横幅

static void tg_read_pref(void) {
    // SpringBoard 里 CFPreferences 的读缓存不会随 Synchronize 刷新
    // （实测磁盘改 false 后仍读到 true），所以直接读偏好文件，失败再退回 API。
    BOOL now = NO;
    BOOL got = NO;

    NSDictionary *f = [NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/com.noct.thermalguard.plist"];
    if ([f isKindOfClass:[NSDictionary class]]) {
        id v = f[@"blockPasteBanner"];
        if ([v isKindOfClass:[NSNumber class]]) { now = [v boolValue]; got = YES; }
    }

    if (!got) {
        // 文件读不到时用 CFPreferences 兜底（可能有缓存，但方向正确）
        CFPropertyListRef v = CFPreferencesCopyValue(CFSTR("blockPasteBanner"),
            CFSTR("com.noct.thermalguard"), CFSTR("mobile"), kCFPreferencesCurrentHost);
        if (v) {
            if (CFGetTypeID(v) == CFBooleanGetTypeID()) now = CFBooleanGetValue((CFBooleanRef)v);
            else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
                int n = 0; CFNumberGetValue((CFNumberRef)v, kCFNumberIntType, &n); now = (n != 0);
            }
            CFRelease(v);
        }
    }

    // 只在变化时写一次状态，避免无谓的写盘
    if (now != g_block) {
        g_block = now;
        CFPreferencesSetAppValue(CFSTR("sbBlockPaste"),
            (__bridge CFPropertyListRef)(now ? @YES : @NO),
            CFSTR("com.noct.thermalguard.status"));
        CFPreferencesAppSynchronize(CFSTR("com.noct.thermalguard.status"));
    }
}

static BOOL tg_is_paste(id userInfo) {
    if (!g_block || !userInfo) return NO;
    if (![userInfo isKindOfClass:[NSDictionary class]]) return NO;
    return ((NSDictionary *)userInfo)[@(kPasteKey)] != nil;
}

// SBBannerManager -postPresentable:withOptions:userInfo:error:  [B48@0:8@16Q24@32o^@40]
static IMP g_origPost = NULL;
static BOOL tg_post(id self, SEL _cmd, id presentable,
                    unsigned long long options, id userInfo, id *error) {
    if (tg_is_paste(userInfo)) return NO;
    if (!g_origPost) return YES;
    return ((BOOL (*)(id, SEL, id, unsigned long long, id, id *))g_origPost)
        (self, _cmd, presentable, options, userInfo, error);
}

// SBBannerManager -bannerSourceListener:requestsPostingPresentable:options:userInfo:error:
//   [B56@0:8@16@24Q32@40^@48]
static IMP g_origListener = NULL;
static BOOL tg_listener(id self, SEL _cmd, id listener, id presentable,
                        unsigned long long options, id userInfo, id *error) {
    if (tg_is_paste(userInfo)) return NO;
    if (!g_origListener) return YES;
    return ((BOOL (*)(id, SEL, id, id, unsigned long long, id, id *))g_origListener)
        (self, _cmd, listener, presentable, options, userInfo, error);
}

static void tg_install(void) {
    Class mgr = NSClassFromString(@"SBBannerManager");
    if (!mgr) return;

    Method m1 = class_getInstanceMethod(mgr,
        NSSelectorFromString(@"postPresentable:withOptions:userInfo:error:"));
    if (m1) g_origPost = method_setImplementation(m1, (IMP)tg_post);

    Method m2 = class_getInstanceMethod(mgr,
        NSSelectorFromString(@"bannerSourceListener:requestsPostingPresentable:options:userInfo:error:"));
    if (m2) g_origListener = method_setImplementation(m2, (IMP)tg_listener);
}

__attribute__((constructor))
static void tg_init(void) {
    tg_read_pref();

    // 主队列安装：SpringBoard 里在后台队列碰 objc 运行时会导致崩溃
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8ull * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { tg_install(); }
    });

    // 每 5 秒重读开关，面板拨动后自动生效，不需要重启 SpringBoard。
    // 注意：ARC 下 dispatch_source_t 是托管对象，必须用静态变量持有，
    // 否则离开作用域就被释放，定时器根本不会触发（踩过这个坑）。
    static dispatch_source_t g_timer = nil;
    if (!g_timer) {
        g_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                                         dispatch_get_global_queue(0, 0));
        if (g_timer) {
            dispatch_source_set_timer(g_timer, DISPATCH_TIME_NOW,
                                      5ull * NSEC_PER_SEC, 1ull * NSEC_PER_SEC);
            dispatch_source_set_event_handler(g_timer, ^{
                tg_read_pref();
            });
            dispatch_resume(g_timer);
        }
    }
}
