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
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <sys/time.h>

static void tg_install_brightness(void);

static const char *kPasteKey =
    "com.apple.DragUI.druid.DRPasteAnnouncementAccessibilityDescriptionKey";

static volatile BOOL g_block = NO;       // 屏蔽粘贴横幅
static volatile BOOL g_dimProtect = NO;  // 防暗屏钳制
static volatile int   g_dimBlocks  = 0;  // 拦截系统降亮度次数
static volatile float g_brightness = -1.0f;   // 最近一次看到的亮度 0..1
static volatile BOOL  g_brightHook = NO;      // 亮度 hook 是否装上
static __unsafe_unretained id g_brightCtl = nil;  // SBDisplayBrightnessController 实例
static volatile BOOL  g_ctlFound = NO;

static void tg_read_pref(void) {
    // SpringBoard 里 CFPreferences 的读缓存不会随 Synchronize 刷新
    // （实测磁盘改 false 后仍读到 true），所以直接读偏好文件，失败再退回 API。
    BOOL now = NO;
    BOOL got = NO;
    BOOL dimNow = NO;

    NSDictionary *f = [NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/com.noct.thermalguard.plist"];
    if ([f isKindOfClass:[NSDictionary class]]) {
        id v = f[@"blockPasteBanner"];
        if ([v isKindOfClass:[NSNumber class]]) { now = [v boolValue]; got = YES; }
        id e = f[@"enabled"];
        id d = f[@"antiDim"];
        BOOL en = [e isKindOfClass:[NSNumber class]] ? [e boolValue] : YES;
        BOOL ad = [d isKindOfClass:[NSNumber class]] ? [d boolValue] : NO;
        dimNow = en && ad;      // 防暗屏 = 总开关 && 防暗屏开关
    }
    BOOL fileOK = [f isKindOfClass:[NSDictionary class]];
    if (!fileOK) {
        // 文件读不到时用 CFPreferences 兜底（可能有缓存，但方向正确）
        CFPropertyListRef e = CFPreferencesCopyValue(CFSTR("enabled"),
            CFSTR("com.noct.thermalguard"), CFSTR("mobile"), kCFPreferencesCurrentHost);
        CFPropertyListRef a = CFPreferencesCopyValue(CFSTR("antiDim"),
            CFSTR("com.noct.thermalguard"), CFSTR("mobile"), kCFPreferencesCurrentHost);
        BOOL en = YES, ad = NO;
        if (e) { if (CFGetTypeID(e)==CFBooleanGetTypeID()) en = CFBooleanGetValue((CFBooleanRef)e); CFRelease(e); }
        if (a) { if (CFGetTypeID(a)==CFBooleanGetTypeID()) ad = CFBooleanGetValue((CFBooleanRef)a); CFRelease(a); }
        dimNow = en && ad;
    }

    if (!got) {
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

    g_dimProtect = dimNow;

    // 上报当前亮度与拦截情况，便于远程核验
    {
        CFMutableDictionaryRef m = CFDictionaryCreateMutable(NULL, 4,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        float b = g_brightness;
        if (g_brightCtl) {
            SEL bs = NSSelectorFromString(@"brightnessLevel");
            if ([g_brightCtl respondsToSelector:bs]) {
                float lv = ((float (*)(id, SEL))objc_msgSend)(g_brightCtl, bs);
                if (lv >= 0) b = lv;
            }
        }
        CFNumberRef bn = CFNumberCreate(NULL, kCFNumberFloatType, &b);
        int blocks = g_dimBlocks;
        CFNumberRef kn = CFNumberCreate(NULL, kCFNumberIntType, &blocks);
        CFDictionaryAddValue(m, CFSTR("sbBrightness"), bn);
        CFDictionaryAddValue(m, CFSTR("sbDimBlock"), kn);
        CFDictionaryAddValue(m, CFSTR("sbBrightHook"), g_brightHook ? kCFBooleanTrue : kCFBooleanFalse);
        CFDictionaryAddValue(m, CFSTR("sbCtlFound"), g_ctlFound ? kCFBooleanTrue : kCFBooleanFalse);
        CFDictionaryAddValue(m, CFSTR("sbDimProtect"), g_dimProtect ? kCFBooleanTrue : kCFBooleanFalse);
        CFRelease(bn); CFRelease(kn);
        CFPreferencesSetAppValue(CFSTR("sb_bright"), m, CFSTR("com.noct.thermalguard.status"));
        CFRelease(m);
        CFPreferencesAppSynchronize(CFSTR("com.noct.thermalguard.status"));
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

    tg_install_brightness();
}


#pragma mark - 防暗屏：钳制系统降亮度（iOS 16.5 真正执行点）

// 热控降亮度最终由 SpringBoard 的 SBDisplayBrightnessController 执行，
// thermalmonitord 侧的显示驱动上报在 16.5 上根本不会被调用（实测 dimCallCount=0），
// 所以必须在这里守住，否则温度一高屏幕照样暗下去。
static float  g_lastUserLevel = -1.0;   // 用户主动设置过的亮度
static double g_userTouchAt    = 0;     // 最近一次用户调亮度的时间
static volatile double g_dieC  = -1;    // 从状态文件读到的 SoC 温度


static double tg_now_s(void) {
    struct timeval tv; gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + tv.tv_usec / 1e6;
}

// 从状态文件读 SoC 温度（thermalmonitord 每 2 秒写一次）
static void tg_read_die_temp(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:
        @"/var/mobile/Library/Preferences/com.noct.thermalguard.status.plist"];
    if (![d isKindOfClass:[NSDictionary class]]) return;
    id v = d[@"dieC"];
    if ([v isKindOfClass:[NSNumber class]]) g_dieC = [v doubleValue];
}

// 用户主动调亮度（音量键式/控制中心拖动）会走这个入口
static IMP g_origKeyPress = NULL;
static void tg_keyPress(id self, SEL _cmd, void *event) {
    g_userTouchAt = tg_now_s();
    if (g_origKeyPress) ((void (*)(id, SEL, void *))g_origKeyPress)(self, _cmd, event);
}

// [B24@0:8f16B20]
static IMP g_origSetBrightness = NULL;
static IMP g_origPriv = NULL;

// [_setBrightnessLevel:animated:]  [v24@0:8f16B20]
static void tg_privSetBrightness(id self, SEL _cmd, float level, BOOL animated) {
    g_brightCtl = self;
    g_ctlFound = YES;
    if (level >= 0) g_brightness = level;
    if (g_origPriv) ((void (*)(id, SEL, float, BOOL))g_origPriv)(self, _cmd, level, animated);
}
static BOOL tg_setBrightness(id self, SEL _cmd, float level, BOOL animated) {
    @try {
        // 读当前亮度：直接调 brightnessLevel getter（本类自身方法，安全）
        float cur = -1.0f;
        SEL g = NSSelectorFromString(@"brightnessLevel");
        if ([self respondsToSelector:g])
            cur = ((float (*)(id, SEL))objc_msgSend)(self, g);

        double since = tg_now_s() - g_userTouchAt;
        BOOL userDriven = (since < 1.5);

        if (cur >= 0) g_brightness = cur;

        if (userDriven) {
            g_lastUserLevel = level;      // 用户说了算
        } else if (g_dimProtect && g_dieC >= 43.0 && cur > 0 && level < cur - 0.005f) {
            // 系统在高温下要把亮度压下去 → 拦住，保持当前亮度
            g_dimBlocks++;
            CFPreferencesSetAppValue(CFSTR("sbDimBlock"),
                (__bridge CFPropertyListRef)@(g_dimBlocks),
                CFSTR("com.noct.thermalguard.status"));
            return YES;                    // 假装成功，不改亮度
        }
    } @catch (NSException *e) {}
    if (!g_origSetBrightness) return YES;
    return ((BOOL (*)(id, SEL, float, BOOL))g_origSetBrightness)(self, _cmd, level, animated);
}

static void tg_install_brightness(void) {
    Class c = NSClassFromString(@"SBDisplayBrightnessController");
    if (!c) return;
    Method m = class_getInstanceMethod(c, NSSelectorFromString(@"setBrightnessLevel:animated:"));
    if (m) { g_origSetBrightness = method_setImplementation(m, (IMP)tg_setBrightness); g_brightHook = YES; }

    // 私有入口也挂一份，只为了抓到实例（不改行为）
    Method m2 = class_getInstanceMethod(c, NSSelectorFromString(@"_setBrightnessLevel:animated:"));
    if (m2) {
        IMP orig2 = method_getImplementation(m2);
        g_origPriv = orig2;
        method_setImplementation(m2, (IMP)tg_privSetBrightness);
    }

    // 有的版本有 sharedInstance
    for (NSString *sn in @[@"sharedInstance", @"sharedController"]) {
        SEL ss = NSSelectorFromString(sn);
        if ([c respondsToSelector:ss]) {
            id inst = ((id (*)(id, SEL))objc_msgSend)(c, ss);
            if (inst) { g_brightCtl = inst; g_ctlFound = YES; break; }
        }
    }
    Method k = class_getInstanceMethod(c, NSSelectorFromString(@"handleBrightnessKeyPressEvent:"));
    if (k) g_origKeyPress = method_setImplementation(k, (IMP)tg_keyPress);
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
            tg_read_die_temp();
        });
            dispatch_resume(g_timer);
        }
    }
}
