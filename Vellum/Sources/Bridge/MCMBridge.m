//
//  MCMBridge.m
//  Vellum
//
//  MobileHouseArrest / ContainerManager 后端实现。
//  移植精简自 M7C10（iOSVNNews）的 WQMCMBridge.m，GPL-3.0-or-later。
//
//  与 hotd0g 的根本区别：
//    hotd0g        —— 走 siriactionsd，靠「书签解析漏检查」这个漏洞；
//                     daemon 门口有 VCAccessSpecifier.allowConnection，缺
//                     com.apple.developer.siri 就一律拒（真机已坐实）。
//    MobileHouseArrest —— 走 containermanagerd 的**身份白名单**。
//                     com.apple.mobile.MobileHouseArrest 是系统自己的
//                     /usr/libexec/mobile_house_arrest 的签名标识符，
//                     containermanagerd 见到它就发容器租约。
//                     不需要任何 entitlement，只需要改签名身份。
//

#import "MCMBridge.h"
#import <dlfcn.h>
#import <xpc/xpc.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <sys/stat.h>

#pragma mark - SecTask（私有，dlsym 取，避免依赖 SDK 头）

typedef struct __SecTask *HDSecTask;

static HDSecTask (*sSecTaskCreateFromSelf)(CFAllocatorRef) = NULL;
static CFStringRef (*sSecTaskCopySigningIdentifier)(HDSecTask, CFErrorRef *) = NULL;

static void HDSecTaskLoad(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *sec = dlopen("/System/Library/Frameworks/Security.framework/Security",
                           RTLD_LAZY | RTLD_GLOBAL);
        if (!sec) return;
        sSecTaskCreateFromSelf = (HDSecTask (*)(CFAllocatorRef))dlsym(sec, "SecTaskCreateFromSelf");
        sSecTaskCopySigningIdentifier =
            (CFStringRef (*)(HDSecTask, CFErrorRef *))dlsym(sec, "SecTaskCopySigningIdentifier");
    });
}

NSString *hd_mcm_signing_identifier(void) {
    HDSecTaskLoad();
    if (!sSecTaskCreateFromSelf || !sSecTaskCopySigningIdentifier) return nil;
    HDSecTask task = sSecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return nil;
    CFErrorRef err = NULL;
    CFStringRef ident = sSecTaskCopySigningIdentifier(task, &err);
    NSString *out = ident ? [NSString stringWithString:(__bridge NSString *)ident] : nil;
    if (ident) CFRelease(ident);
    if (err) CFRelease(err);
    CFRelease(task);
    return out;
}

BOOL hd_mcm_active(void) {
    static BOOL active = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *ident = hd_mcm_signing_identifier();
        active = [ident isEqualToString:@"com.apple.mobile.MobileHouseArrest"];
    });
    return active;
}

#pragma mark - ContainerManager 私有 API

typedef void *(*CMQueryCreate)(void);
typedef void (*CMQuerySetClass)(void *, uint64_t);
typedef void (*CMQuerySetXPC)(void *, xpc_object_t);
typedef void (*CMQuerySetU64)(void *, uint64_t);
typedef void (*CMQuerySetCStr)(void *, const char *);
typedef void *(*CMQueryGetSingle)(void *);
typedef bool (*CMQueryIterate)(void *, bool (^)(void *));
typedef void (*CMQueryFree)(void *);
typedef const char *(*CMObjGetPath)(void *);
typedef const char *(*CMObjGetIdentifier)(void *);
typedef void *(*CMObjCopy)(void *);
typedef char *(*CMObjCopyToken)(void *);
typedef bool (*CMObjActivate)(void *, bool);
typedef void (*CMObjFree)(void *);

typedef struct {
    CMQueryCreate queryCreate;
    CMQuerySetClass querySetClass;
    CMQuerySetXPC querySetIdentifiers;
    CMQuerySetXPC querySetGroupIdentifiers;
    CMQuerySetU64 querySetFlags;
    CMQuerySetU64 querySetPart;
    CMQuerySetCStr querySetPartDomain;
    CMQueryGetSingle queryGetSingle;
    CMQueryIterate queryIterate;
    CMQueryFree queryFree;
    CMObjGetPath objectGetPath;
    CMObjGetIdentifier objectGetIdentifier;
    CMObjCopy objectCopy;
    CMObjCopyToken objectCopyToken;
    CMObjActivate objectActivate;
    CMObjFree objectFree;
    BOOL ready;
} HDMCMAPI;

static HDMCMAPI *MCM(void) {
    static HDMCMAPI api;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/usr/lib/system/libsystem_containermanager.dylib",
                         RTLD_NOW | RTLD_LOCAL);
        if (!h) h = dlopen("/System/Library/PrivateFrameworks/MobileContainerManager.framework/MobileContainerManager",
                           RTLD_LAZY | RTLD_GLOBAL);
        if (!h) h = dlopen("/usr/lib/libMobileContainerManager.dylib", RTLD_LAZY | RTLD_GLOBAL);
        if (!h) h = dlopen("MobileContainerManager.framework/MobileContainerManager", RTLD_LAZY | RTLD_GLOBAL);
        if (!h) return;
#define HD_LOAD(field, name) api.field = (__typeof__(api.field))dlsym(h, name)
        HD_LOAD(queryCreate,          "container_query_create");
        HD_LOAD(querySetClass,        "container_query_set_class");
        HD_LOAD(querySetIdentifiers,  "container_query_set_identifiers");
        HD_LOAD(querySetGroupIdentifiers, "container_query_set_group_identifiers");
        HD_LOAD(querySetFlags,        "container_query_operation_set_flags");
        HD_LOAD(querySetPart,         "container_query_operation_set_part");
        HD_LOAD(querySetPartDomain,   "container_query_operation_set_part_domain");
        HD_LOAD(queryGetSingle,       "container_query_get_single_result");
        HD_LOAD(queryIterate,         "container_query_iterate_results_sync");
        HD_LOAD(queryFree,            "container_query_free");
        HD_LOAD(objectGetPath,        "container_object_get_path");
        HD_LOAD(objectGetIdentifier,  "container_object_get_identifier");
        HD_LOAD(objectCopy,           "container_object_copy");
        HD_LOAD(objectCopyToken,      "container_copy_sandbox_token");
        HD_LOAD(objectActivate,       "container_object_sandbox_extension_activate");
        HD_LOAD(objectFree,           "container_object_free");
#undef HD_LOAD
        api.ready = api.queryCreate && api.querySetClass && api.querySetIdentifiers &&
                    api.querySetFlags && api.queryGetSingle && api.queryFree &&
                    api.objectGetPath && api.objectCopy;
    });
    return &api;
}

BOOL hd_mcm_framework_loaded(void) { return MCM()->ready; }

// 与 M7C10 保持一致的位掩码。
static const uint64_t kHDMCMFlags            = 0x900000000ULL;   // 元数据 + 遍历
static const uint64_t kHDMCMReadWritePart    = 0x8100000000ULL; // 读写（带 part）
static const uint64_t kHDMCMMetadataFlags    = 0x100000000ULL;

#pragma mark - 租约持有

/// 激活过的租约必须活着，一旦 free 扩展立刻失效。
static NSMutableDictionary<NSString *, NSArray *> *gLeases;
static NSMutableDictionary<NSString *, NSString *> *gPathCache;
static NSLock *gLeaseLock;

static void MCMEnsureState(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLeases = [NSMutableDictionary new];
        gPathCache = [NSMutableDictionary new];
        gLeaseLock = [NSLock new];
    });
}

static NSString *MCMNorm(NSString *path) {
    NSString *p = [path stringByStandardizingPath];
    if ([p isEqualToString:@"/var"] || [p hasPrefix:@"/var/"])
        p = [@"/private" stringByAppendingString:p];
    return p;
}

static BOOL MCMSafeIdentifier(NSString *s) {
    if (!s.length || s.length > 255) return NO;
    static NSCharacterSet *bad;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bad = [NSCharacterSet characterSetWithCharactersInString:
               @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"].invertedSet;
    });
    return [s rangeOfCharacterFromSet:bad].location == NSNotFound &&
           ![s isEqualToString:@"."] && ![s isEqualToString:@".."];
}

/// 容器根表：前缀 → (class, 是否 group)。
typedef struct {
    const char *prefix;
    uint64_t cls;
    BOOL group;
} HDMCMRoot;

static const HDMCMRoot kMCMRoots[] = {
    { "/private/var/mobile/Containers/Data/Application/",     2,  NO  },
    { "/private/var/mobile/Containers/Shared/AppGroup/",      7,  YES },
    { "/private/var/mobile/Containers/Data/PluginKitPlugin/", 4,  NO  },
    { "/private/var/mobile/Containers/Data/VPNPlugin/",       6,  NO  },
    { "/private/var/mobile/Containers/Data/InternalDaemon/",  10, NO  },
    { "/private/var/containers/Data/System/",                 12, NO  },
    { "/private/var/containers/Shared/SystemGroup/",          13, YES },
    { "/private/var/mobile/Containers/Bundle/Application/",   1,  NO  },
};

/// 把任意深层路径归到最近的容器根：root = prefix + 第一段。
static BOOL MCMParse(NSString *path, uint64_t *cls, BOOL *group,
                     NSString **container, NSString **root) {
    NSString *p = MCMNorm(path);
    for (size_t i = 0; i < sizeof(kMCMRoots) / sizeof(kMCMRoots[0]); i++) {
        NSString *prefix = @(kMCMRoots[i].prefix);
        if (![p hasPrefix:prefix]) continue;
        NSString *rest = [p substringFromIndex:prefix.length];
        if (!rest.length) continue;
        NSRange slash = [rest rangeOfString:@"/"];
        NSString *child = slash.location == NSNotFound ? rest : [rest substringToIndex:slash.location];
        if (!MCMSafeIdentifier(child)) continue;
        *cls = kMCMRoots[i].cls;
        *group = kMCMRoots[i].group;
        *container = child;
        *root = [prefix stringByAppendingString:child];
        return YES;
    }
    return NO;
}

/// 激活一个容器，返回其可访问的根路径。
static NSString *MCMActivate(uint64_t cls, NSString *identifier, BOOL group,
                             uint64_t part, NSString *partDomain, uint64_t flags) {
    if (!hd_mcm_active()) return nil;
    HDMCMAPI *api = MCM();
    if (!api->ready) return nil;
    if (!MCMSafeIdentifier(identifier)) return nil;
    MCMEnsureState();

    NSString *key = [NSString stringWithFormat:@"%llu:%@:%d:%llu:%@:%llx",
                     cls, identifier, group ? 1 : 0, part, partDomain ?: @"", flags];

    [gLeaseLock lock];
    NSArray *cached = gLeases[key];
    NSString *cachedRoot = cached.count ? cached[0] : nil;
    if (cachedRoot.length) { [gLeaseLock unlock]; return cachedRoot; }
    [gLeaseLock unlock];

    void *query = api->queryCreate();
    if (!query) return nil;

    api->querySetClass(query, cls);
    xpc_object_t val = xpc_string_create(identifier.UTF8String);
    if (group && api->querySetGroupIdentifiers) api->querySetGroupIdentifiers(query, val);
    else api->querySetIdentifiers(query, val);
    api->querySetFlags(query, flags);
    if (part != 0 && api->querySetPart) api->querySetPart(query, part);
    if (partDomain.length && api->querySetPartDomain)
        api->querySetPartDomain(query, partDomain.fileSystemRepresentation);

    void *obj = api->queryGetSingle(query);
    if (!obj) { api->queryFree(query); return nil; }

    const char *rawPath = api->objectGetPath(obj);
    NSString *root = rawPath ? MCMNorm(@(rawPath)) : nil;
    if (!root.length || ![root hasPrefix:@"/"]) { api->queryFree(query); return nil; }

    void *copied = api->objectCopy(obj);
    if (!copied) { api->queryFree(query); return nil; }

    BOOL tokenPresent = NO;
    if (api->objectCopyToken) {
        char *tok = api->objectCopyToken(copied);
        tokenPresent = tok && tok[0] != '\0';
        if (tok) free(tok);
    }

    BOOL activated = NO;
    if (api->objectActivate && tokenPresent) activated = api->objectActivate(copied, false);

    if (!activated) {
        if (api->objectFree) api->objectFree(copied);
        api->queryFree(query);
        return nil;
    }

    // 探一下真的能开 —— 扩展签了但开不了等于没签。
    int fd = open(root.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW);
    if (fd >= 0) close(fd);
    else if (errno == EPERM) {
        if (api->objectFree) api->objectFree(copied);
        api->queryFree(query);
        return nil;
    }

    [gLeaseLock lock];
    gLeases[key] = @[ root ];
    // query / copied 指针永不释放 —— 租约必须活到进程结束，一 free 扩展立刻失效。
    static NSMutableArray<NSValue *> *keepAlive;
    if (!keepAlive) keepAlive = [NSMutableArray array];
    [keepAlive addObject:[NSValue valueWithPointer:query]];
    [keepAlive addObject:[NSValue valueWithPointer:copied]];
    [gLeaseLock unlock];
    return root;
}

/// 遍历某一类容器，建立「容器根路径 → identifier」全表。
///
/// ★ build271：这是 M7C10 有、我们漏掉的那一层兜底，也是 build270
///   「自测失败 identifier」的真因。别家 App 容器里的
///   `.com.apple.mobile_container_manager.metadata.plist` 我们读不到（沙盒
///   对这条路径直接 PERM_DENIED），所以「从路径反推 identifier」这条路本身
///   不通。container_query 的遍历结果里**同时带 identifier 和 path**，
///   两者配对就不需要读任何别人的文件。
static NSMutableDictionary<NSNumber *, NSDictionary<NSString *, NSString *> *> *gPathToID;

static NSDictionary<NSString *, NSString *> *MCMPathToIDMap(uint64_t cls, BOOL refresh) {
    MCMEnsureState();
    HDMCMAPI *api = MCM();
    if (!api->ready || !api->queryIterate || !api->objectGetIdentifier) return @{};

    [gLeaseLock lock];
    NSDictionary *cached = refresh ? nil : gPathToID[@(cls)];
    [gLeaseLock unlock];
    if (cached) return cached;

    void *q = api->queryCreate();
    if (!q) return @{};
    api->querySetClass(q, cls);
    api->querySetFlags(q, kHDMCMMetadataFlags);
    if (api->querySetPart) api->querySetPart(q, 0);

    NSMutableDictionary<NSString *, NSString *> *map = [NSMutableDictionary new];
    api->queryIterate(q, ^bool(void *obj) {
        if (!obj) return true;
        const char *rid = api->objectGetIdentifier(obj);
        const char *rp  = api->objectGetPath(obj);
        if (rid && rp) {
            NSString *ident = @(rid);
            NSString *path  = MCMNorm(@(rp));
            if (MCMSafeIdentifier(ident) && path.length) map[path] = ident;
        }
        return map.count < 8192;
    });
    api->queryFree(q);

    [gLeaseLock lock];
    if (!gPathToID) gPathToID = [NSMutableDictionary new];
    gPathToID[@(cls)] = [map copy];
    [gLeaseLock unlock];
    return map;
}

/// 从容器根推 identifier：system group 直接用目录名；其余先试 metadata
/// （只有自己容器读得到），再退「遍历全表按路径查」。
static NSString *MCMIdentifierFor(uint64_t cls, NSString *container, NSString *root) {
    if (cls == 13) return container;

    NSString *meta = [root stringByAppendingPathComponent:
                      @".com.apple.mobile_container_manager.metadata.plist"];
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:meta];
    NSString *mid = [d[@"MCMMetadataIdentifier"] isKindOfClass:NSString.class]
                    ? d[@"MCMMetadataIdentifier"] : nil;
    if (MCMSafeIdentifier(mid)) return mid;

    NSString *found = MCMPathToIDMap(cls, NO)[root];
    if (!found.length) found = MCMPathToIDMap(cls, YES)[root];
    return MCMSafeIdentifier(found) ? found : nil;
}

static NSDictionary *MCMResult(BOOL ok, NSString *root, NSString *stage, NSString *err) {
    return @{ @"ok": @(ok), @"root": root ?: @"", @"stage": stage ?: @"", @"err": err ?: @"" };
}

NSDictionary *hd_mcm_grant(NSString *path) {
    if (!hd_mcm_active())
        return MCMResult(NO, nil, @"identity", @"签名身份不是 com.apple.mobile.MobileHouseArrest");
    if (!MCM()->ready)
        return MCMResult(NO, nil, @"framework", @"MobileContainerManager 加载失败");

    NSString *p = MCMNorm(path);
    if (!p.length) return MCMResult(NO, nil, @"path", @"空路径");

    // 先看缓存：同一条路径之前签过就直接用。
    MCMEnsureState();
    [gLeaseLock lock];
    NSString *hit = gPathCache[p];
    [gLeaseLock unlock];
    if (hit.length) {
        int fd = open(p.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
        if (fd >= 0) { close(fd); return MCMResult(YES, hit, @"cache", nil); }
    }

    uint64_t cls = 0; BOOL group = NO;
    NSString *container = nil, *root = nil;
    if (!MCMParse(p, &cls, &group, &container, &root))
        return MCMResult(NO, nil, @"parse", @"不是 ContainerManager 管理的容器路径");

    NSString *identifier = MCMIdentifierFor(cls, container, root);
    if (!identifier.length)
        return MCMResult(NO, nil, @"identifier", @"读不到容器 identifier");

    NSString *activated = nil;
    if (cls == 13) {
        // 系统组：先试读写 part，再退普通元数据 flags。
        activated = MCMActivate(13, identifier, YES, 3, nil, kHDMCMReadWritePart)
                 ?: MCMActivate(13, identifier, YES, 0, nil, kHDMCMFlags);
        // ★ build271：MG 缓存这条，M7C10 还有一层「借 geod 的容器 + partDomain
        //   指到目标」的技巧。直连被拒时这条能过，系统调整就靠它写 CacheExtra。
        if (!activated.length &&
            [identifier isEqualToString:@"systemgroup.com.apple.mobilegestaltcache"]) {
            activated = MCMActivate(12, @"com.apple.geod", NO, 3,
                                    @"../../../../../../containers/Shared/SystemGroup/"
                                    "systemgroup.com.apple.mobilegestaltcache/Library/Caches",
                                    kHDMCMReadWritePart);
        }
    } else {
        activated = MCMActivate(cls, identifier, group, 0, nil, kHDMCMFlags)
                 ?: MCMActivate(cls, identifier, group, 3, nil, kHDMCMReadWritePart);
    }
    if (!activated.length)
        return MCMResult(NO, nil, @"activate", @"container_query 没有拿到租约");

    // 再验一次目标本身能不能开。
    int fd = open(p.fileSystemRepresentation, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
    BOOL openOK = fd >= 0;
    if (fd >= 0) close(fd);

    [gLeaseLock lock];
    gPathCache[p] = activated;
    [gLeaseLock unlock];

    return MCMResult(YES, activated, openOK ? @"ready" : @"root-only", nil);
}

NSArray<NSString *> *hd_mcm_enumerate_roots(NSString *basePath) {
    NSMutableArray *out = [NSMutableArray array];
    if (!hd_mcm_active() || !MCM()->ready) return out;
    HDMCMAPI *api = MCM();
    NSString *base = MCMNorm(basePath);
    uint64_t cls = 0; BOOL group = NO;
    for (size_t i = 0; i < sizeof(kMCMRoots) / sizeof(kMCMRoots[0]); i++) {
        NSString *prefix = @(kMCMRoots[i].prefix);
        if ([base isEqualToString:[prefix stringByDeletingLastPathComponent]]) {
            cls = kMCMRoots[i].cls; group = kMCMRoots[i].group;
        }
    }
    if (!cls || !api->queryIterate || !api->objectGetPath) return out;

    void *q = api->queryCreate();
    if (!q) return out;
    api->querySetClass(q, cls);
    api->querySetFlags(q, kHDMCMMetadataFlags);

    NSMutableArray *roots = [NSMutableArray array];
    api->queryIterate(q, ^bool(void *obj) {
        if (!obj) return true;
        const char *p = api->objectGetPath(obj);
        if (p) { NSString *s = MCMNorm(@(p)); if (s.length) [roots addObject:s]; }
        return roots.count < 4096;
    });
    api->queryFree(q);

    for (NSString *r in roots) {
        NSDictionary *g = hd_mcm_grant(r);
        if ([g[@"ok"] boolValue]) [out addObject:r];
    }
    return out;
}

NSString *hd_mcm_status_text(void) {
    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"签名身份=%@（%@）",
        hd_mcm_signing_identifier() ?: @"(nil)",
        hd_mcm_active() ? @"MobileHouseArrest 已就位" : @"不是 MobileHouseArrest"];
    [s appendFormat:@" · 框架=%@", MCM()->ready ? @"加载成功" : @"加载失败"];

    // 用本机自己的容器探一下，确认租约真能签出来。
    NSDictionary *g = hd_mcm_grant(NSHomeDirectory());
    BOOL ok = [g[@"ok"] boolValue];
    [s appendFormat:@" · 自测%@ %@", ok ? @"成功" : @"失败", g[@"stage"] ?: @"?"];
    NSString *err = g[@"err"];
    if (!ok && err.length) [s appendFormat:@"（%@）", err];
    return s;
}

NSString *hd_mcm_verbose_report(void) {
    if (!hd_mcm_active()) return @"MCM 未激活（签名身份不是 com.apple.mobile.MobileHouseArrest）";
    if (!MCM()->ready) return @"MCM 框架加载失败";

    NSMutableString *s = [NSMutableString string];
    [s appendFormat:@"身份=%@ 框架=ok\n", hd_mcm_signing_identifier() ?: @"(nil)"];

    // ① 三类容器的遍历计数 —— 这一步不需要任何租约，纯粹读表。
    const uint64_t classes[] = { 2, 7, 13 };
    const char *names[] = { "App数据(2)", "App组(7)", "系统组(13)" };
    for (int i = 0; i < 3; i++) {
        NSDictionary *m = MCMPathToIDMap(classes[i], YES);
        [s appendFormat:@"  遍历 %s：%lu 个\n", names[i], (unsigned long)m.count];
    }

    // ② 真实目标逐个签租约。这三个就是「系统调整 / 壁纸」要碰的地方。
    NSArray *targets = @[
        @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache",
        @"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches",
        @"/private/var/mobile/Containers/Data/Application",
    ];
    for (NSString *t in targets) {
        NSDictionary *r = hd_mcm_grant(t);
        NSString *shortPath = t.length > 46 ? [@"…" stringByAppendingString:[t substringFromIndex:t.length - 44]] : t;
        [s appendFormat:@"  %@ → %@", shortPath,
            [r[@"ok"] boolValue]
                ? [NSString stringWithFormat:@"OK(%@)", r[@"stage"]]
                : [NSString stringWithFormat:@"FAIL(%@:%@)", r[@"stage"], r[@"err"]]];
        if ([r[@"ok"] boolValue] && [r[@"root"] length]) [s appendFormat:@" root=%@", r[@"root"]];
        [s appendString:@"\n"];
    }

    // ③ 用自测结果给结论 —— 别再让人猜。
    NSDictionary *probe = hd_mcm_grant(@"/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache/Library/Caches");
    if ([probe[@"ok"] boolValue])
        [s appendString:@"结论：MCM 可用 —— 本机不用 Siri 证书也能拿到系统组租约。"];
    else if ([probe[@"stage"] isEqualToString:@"activate"])
        [s appendString:@"结论：MCM 身份认了、容器也查到了，但 containermanagerd 拒发租约 —— iOS 27.3 正式版收紧了，只能走配对隧道。"];
    else if ([probe[@"stage"] isEqualToString:@"identifier"])
        [s appendString:@"结论：MCM 查到了容器但拿不到 identifier —— 遍历表也空了，容器查询本身被拒。"];
    else
        [s appendString:@"结论：MCM 失败，见上面每一行的 stage。"];
    return s;
}
