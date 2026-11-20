//
//  TGCompat.m
//
#import "TGCompat.h"
#import "TGLog.h"
#import <dlfcn.h>
#import <pthread.h>
#import <stdlib.h>

typedef char *(*tg_prefix_fn)(void);
typedef char *(*tg_map_fn)(const char *);

static void        *g_libroot      = NULL;
static tg_prefix_fn g_jbrootPrefix = NULL;
static tg_map_fn    g_jbrootpath   = NULL;
static tg_map_fn    g_rootfspath   = NULL;
static NSString    *g_prefixCache  = nil;
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;

static void tg_load_libroot(void) {
    pthread_mutex_lock(&g_lock);
    if (g_libroot) { pthread_mutex_unlock(&g_lock); return; }

    // 顺序很重要：
    //  1) 裸名 libroot.dylib —— roothide 会把 bootstrap 装在一个随机的
    //     .jbroot-XXXX 目录里，路径不可预测；但 roothide 会把 libroot 注入到
    //     每个进程，所以按裸名找最可靠。
    //  2) /var/jb/usr/lib —— rootless (Dopamine / palera1n rootless)
    //  3) /usr/lib        —— rootful，或已 symlink 过的环境
    g_libroot = dlopen("libroot.dylib", RTLD_NOW);
    if (!g_libroot) g_libroot = dlopen("/var/jb/usr/lib/libroot.dylib", RTLD_NOW);
    if (!g_libroot) g_libroot = dlopen("/usr/lib/libroot.dylib", RTLD_NOW);

    if (g_libroot) {
        g_jbrootPrefix = (tg_prefix_fn)dlsym(g_libroot, "libroot_get_jbroot_prefix");
        g_jbrootpath   = (tg_map_fn)   dlsym(g_libroot, "libroot_jbrootpath");
        g_rootfspath   = (tg_map_fn)   dlsym(g_libroot, "libroot_rootfspath");
        TGLog(@"libroot ok (jbrootpath=%p rootfspath=%p)", g_jbrootpath, g_rootfspath);
    } else {
        TGLog(@"libroot missing → 按 rootful 布局处理");
    }
    pthread_mutex_unlock(&g_lock);
}

NSString *TGJBRootPrefix(void) {
    if (g_prefixCache) return g_prefixCache;
    tg_load_libroot();

    NSString *p = @"/";
    if (g_jbrootPrefix) {
        char *raw = g_jbrootPrefix();
        if (raw && *raw) p = [NSString stringWithUTF8String:raw];
    } else {
        char *env = getenv("JBROOT_PREFIX");
        if (env && *env) p = [NSString stringWithUTF8String:env];
    }
    g_prefixCache = p;
    return p;
}

NSString *TGJbPath(NSString *relPath) {
    tg_load_libroot();
    if (g_jbrootpath && relPath) {
        char *out = g_jbrootpath(relPath.UTF8String);
        if (out) {
            NSString *s = [NSString stringWithUTF8String:out];
            free(out);
            return s;
        }
    }
    NSString *prefix = TGJBRootPrefix();
    if ([prefix isEqualToString:@"/"]) return relPath;
    NSString *trim = [relPath hasPrefix:@"/"] ? [relPath substringFromIndex:1] : relPath;
    return [prefix stringByAppendingPathComponent:trim];
}

NSString *TGRootfsPath(NSString *sysPath) {
    tg_load_libroot();
    if (g_rootfspath && sysPath) {
        char *out = g_rootfspath(sysPath.UTF8String);
        if (out) {
            NSString *s = [NSString stringWithUTF8String:out];
            free(out);
            return s;
        }
    }
    return sysPath;
}
