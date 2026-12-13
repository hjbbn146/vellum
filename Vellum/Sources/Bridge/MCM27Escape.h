//
//  MCM27Escape.h
//  Vellum
//
//  iOS 26 / 27.2 MCM "part directory symlink" sandbox escape.
//
//  与 bad_query.c 并存（不是替换）：
//    · bad_query 是 class 13 + partDomain 穿越（26.x / 27.0.x 仍可用）；
//    · 27.2 补上了 partDomain 的 ".." 校验，bad_query 必然失败，
//      本模块用 class 7 + 空 partDomain + 把 app group 的 Library/Caches
//      换成指向目标的符号链接，让内核签发扩展时解析到真实目标；
//    · 两条都失败时，调用方按原逻辑回退到配对隧道 / AirTraffic / 备份回刷。
//
//  成功返回的 handle 在进程生命周期内有效（与 bad_query 同契约），
//  符号链接在返回前就已还原，不会把 app group 容器留在不一致状态。
//

#ifndef MCM27Escape_h
#define MCM27Escape_h

#include <stdint.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 对 target（MCM 容器或其子目录）申请读写沙盒扩展。
/// 成功返回 >= 0 的 handle；失败返回负数：
///   -255 路径无效 / -1 符号缺失 / -2 查询或准备失败 / -3 daemon 拒查
///   -4 内核拒发扩展或建链失败 / -5 consume 失败 / -6 无可用 app group
///   -7 class-2 回退没开启（设置里可开）或本进程已熔断
///   -8 class-2 拿到了扩展但自身 Library 没换回去（重启 App 会自动恢复）
int64_t MCM27Escape(const char *target);

/// ⭐ fix56 —— 这是「写不进去」的真正病根。
///
/// containermanagerd 签出来的扩展只覆盖它自己拼出来的那条路径
/// （`<app group>/Library/Caches`），**不覆盖符号链接指向的真实路径**。
/// 所以拿到 handle 之后，必须用 `MCM27LastLink()` 返回的路径去访问，
/// 直接拿原始 target 路径访问仍然会被沙盒拒绝（旧版就栽在这里：
/// handle 明明是 26，`isReadableFile(target)` 照样 false）。
///
/// 约定的生命周期和 kamui 的 `BQEscape/BQEndEscape` 一致：
///   ① `MCM27Escape(target)` → handle
///   ② 用 `<MCM27LastLink()>/<相对路径>` 读写（此时 symlink 仍在）
///   ③ 全部做完再 `MCM27EndEscape(handle)` 释放扩展并还原 symlink
///
/// 成功时 **不会**自动还原 symlink（这是租约）；失败时才立刻还原。
/// `MCM27LastLink()` 返回本次可用的路径，没有租约时返回空串。
const char *MCM27LastLink(void);

/// 结束租约：释放扩展，并把 app group 的 `Library/Caches` 还原成真目录。
/// 不调用也不会坏（下次 escape 或下次启动 `MCM27RecoverStale` 会兜底还原），
/// 但调用越及时，越不会让 app group 的 Caches 长期指着别人的容器。
void MCM27EndEscape(int64_t handle);

/// 释放句柄（一般不需要调用：Swift 侧与 BadQuery 一样永久保留）。
void MCM27Release(int64_t handle);

/// fix56：inode 暴力枚举目录的直接子项（pathleak 那套）。
/// 沙盒不让我们 readdir 别人的容器目录，但 `fsgetpath` 不需要读权限。
/// 成功返回 0，`*out` 是 malloc 出来的、以 `\n` 分隔的绝对路径串（调用方 free）；
/// 失败返回负值。`maxInode` 传 0 时用保底值 400000。
int MCM27ListChildren(const char *dir, uint64_t maxInode, char **out);

// ---------------------------------------------------------------------------
// fix84 · 权限无关的容器内部扫描（对齐 WQFiles §4.3 / §3.1）
// ---------------------------------------------------------------------------
// 病根：FileManager.enumerator / subpathsOfDirectory 都是 readdir 语义，
// 对别人容器根直接 EPERM，而旧代码用 try? 把错误全吞了，于是「检测到 0 个
// .cpbitmap」却又说不清为什么。fsgetpath 只按 (fsid, inode) 反查路径，
// **不需要目标目录的任何读权限**，是 iOS 27 上唯一稳定的容器内部枚举手段。
//
// MCM27ListChildren 只返回「直接子项」（碰到更深的 '/' 就跳过），拿不到
// Library/Caches/... 里的壁纸文件；下面这个返回**任意深度**的路径。

/// 全卷 fsgetpath 扫描，返回落在 rootPrefix 之下、以 suffix 结尾的绝对路径。
/// rootPrefix 传 NULL = 扫整卷（用于一次扫出所有容器的 .cpbitmap，再按 UUID 分组）。
/// suffix 传 NULL = 不过滤（用于取目录树诊断）。
/// 路径统一归一成 /var/... （与 MCM27ListChildren 一致）。
/// 成功返回 0；*out 是 malloc 的 \n 分隔串，调用方 free。
/// 失败返回负值： -255 参数 / -1 statfs 失败 / -2 内存不足。
/// *outErrno 收最后一次 errno；*outScanned / *outHits 收扫描与命中计数（诊断用）。
/// rootPrefix 传空串 = 扫整卷；suffix 传空串 = 不过滤。
int MCM27ScanPathsByInode(const char *rootPrefix, const char *suffix,
                          uint64_t maxInode, uint32_t maxResults,
                          char **out, int *outErrno,
                          uint64_t *outScanned, uint64_t *outHits);

/// 逐级 openat(O_NOFOLLOW) + fdopendir 列单层目录，**把真实 errno 带回来**。
/// 每项输出 "name\tt\n"，t = d(目录)/f(普通文件)/l(符号链接)/o(其它)。
/// 成功返回 0；失败返回负 errno（-1 打开失败 / -2 fdopendir 失败 / -3 内存）。
/// 与 WQAccessKit 的 WQAccessList 同思路：不用路径字符串枚举，避免 TOCTOU，
/// 且能区分「沙盒拒绝 EPERM」「不存在 ENOENT」「IO 错误」三种完全不同的问题。
int MCM27ListDirNoLinks(const char *dir, uint32_t maxEntries,
                        char **out, int *outErrno);

/// 诊断：本次生效的策略名、最后错误码、人话原因、运行时 app group。
const char *MCM27LastStrategy(void);
const char *MCM27LastDetail(void);
int64_t MCM27LastCode(void);
bool MCM27HasAppGroup(void);
const char *MCM27GroupID(void);

/// class-2 回退（会临时移动自身 Library）。
/// fix54 起：iOS 27 及以上**默认开启**（27.0.1 / 27.1 / 27.2 一视同仁），
/// 更早的系统默认关；用户在设置里手动设过就以设置为准。
void MCM27SetClass2OptIn(bool on);
bool MCM27Class2OptIn(void);
/// 按系统版本算出来的默认值，给界面展示用。
bool MCM27Class2AutoDefault(void);
/// 连续两次被中断后会自动禁用，这里是禁用状态。
bool MCM27Class2Disabled(void);
/// 清掉禁用标记与中断计数（设置页的「重新启用」）。
void MCM27ResetClass2(void);

/// 启动时调用：还原上次中断留下的 symlink / 备份目录。
void MCM27RecoverStale(void);

// ---------------------------------------------------------------------------
// fix62 · TerminalSBX（a-Shell 2.3.2 full + worse_query, GPL-3.0）带来的新能力
// ---------------------------------------------------------------------------
// 这些接口只增加「可用的取权 / 枚举 / 诊断手段」，不改变 MCM27Escape 的既有行为。
// 参考实现里最关键的两点：
//   ① 没有 app group 时，class-13 part-domain traversal 仍可独立拿到扩展；
//   ② containermanagerd 的 iterate 接口能直接列出容器，不用暴力扫 inode。

/// 列出某一类容器的路径与标识。
/// cls: 2=Application / 5=AppGroup / 8=PluginKitPlugin / 10=InternalDaemon / 11=SystemGroup
/// 成功返回 0；*out 是 malloc 的、以 \n 分隔的 "path\tidentifier" 串（调用方 free）。
int MCM27EnumerateClass(uint64_t containerClass, char **out);

/// 读容器目录的 bundle id：先 getxattr("com.apple.containermanager.identifier")，
/// 取不到再读 .com.apple.mobile_container_manager.metadata.plist。
/// 返回静态缓冲区（下次调用覆盖），失败返回空串。
const char *MCM27BundleID(const char *containerPath);

/// 多来源解析 app group 候选：Info.plist(AppGroupIdentifier) / SecTask entitlements
/// / embedded.mobileprovision 的 Entitlements 段。
/// 成功返回 0；*out 是 malloc 的、以 \n 分隔的 group id 串（调用方 free）。
int MCM27GroupCandidates(char **out);

/// 带启动竞态重试地解析 app group（默认 15 次 × 100ms）。
/// 免费签名 / 某些 TrollStore 环境下容器目录会在启动后几百毫秒才出现。
bool MCM27ResolveGroupWithRetry(int attempts);

/// 完整容器根列表（\n 分隔），含 iOS 27 专用
/// /private/var/containers/Shared/AppGroup。静态缓冲区，不要 free。
const char *MCM27ContainerRoots(void);

/// 指定 class / flags 的独立查询（通道注册表用）。
/// cls==7 时 identifier 是 app group；cls==13 时是 systemgroup id。
/// domain 传 NULL 表示空 domain（daemon 不校验 part 是不是 symlink）。
int64_t MCM27QueryExplicit(uint64_t cls, const char *identifier,
                           uint64_t part, const char *domain, uint64_t flags);

/// 按系统版本 + 路径推荐 flags（TerminalSBX 的 sbx_uses_alt_flags）。
/// 26.x + /var/mobile/Containers/Shared/AppGroup -> kFlagAlt26；
/// 27.2+ -> kFlagPathRW；其余 -> kFlagRW。
uint64_t MCM27RecommendedFlags(const char *path);

/// class-7 的 flags 偏好：非 0 时把它排到第一位再试其余三个。
/// 传 0 恢复「三个全试」的原行为。
void MCM27SetFlagPreference(uint64_t flags);
uint64_t MCM27FlagPreference(void);

/// 通道优先级决策用的设备事实，静态串（不要 free）：
/// productType=...;os=A.B.C;appGroup=yes/no;tunnel=yes/no;provision=yes/no;groupId=...
const char *MCM27DeviceFacts(void);

// ---------------------------------------------------------------------------
// fix68 · 严格对齐 forcequitOS/worse_query（GPL-3.0）的独立取权原语
// ---------------------------------------------------------------------------
//
// 为什么单独开一个函数、而不是改上面的 MCM27Escape：
//   上面的 MCM27EscapeClass7 是「租约式」的 —— 成功后**保留** symlink，
//   要求调用方用 MCM27LastLink() 返回的 `<group>/Library/Caches` 前缀访问。
//   壁纸链路（DirectWallpaperStore）就是按这个契约写的，不能动。
//
//   但真实 worse_query 的语义**恰好相反**：
//     · 签权前 lstat(target)，create_dir=false 时目标必须存在；
//     · 签完**立即** clean_symlink（删 symlink + 重建 Library/Caches 目录）；
//     · 扩展绑定的是 target 的 vnode，调用方用 **canonical 原路径**读写。
//   系统调整与容器清理必须按真实语义走，否则就是真机上的
//   「写入失败 / 目录取权失败 / 清理无权限」。
//
//   所以这里新增两个独立符号，既有 MCM27Escape 一行不改。
//
// target: 目标绝对路径（必须是已存在的文件或目录）。
// group:  App Group identifier（用 MCM27WorseResolveGroup 取）。
// altFlags: iOS 26 + /var/mobile/Containers/Shared/AppGroup 传 true。
// createDir: 参考里固定 false；true 会跳过 lstat 前置检查。
//
/// 成功返回 >= 0 的 handle；失败返回负数（与参考 worse_query 一致）：
///   -1 参数无效或无 App Group 容器 / -2 符号缺失 / -3 查询创建失败
///   -4 建符号链接失败 / -5 daemon 拒查 / -6 未拿到 sandbox token
///   -255 目标不存在（create_dir=false 时）
int64_t MCM27WorseQuery(const char *target, const char *group,
                        bool altFlags, bool createDir);

/// 归还扩展（sandbox_extension_release）。
void MCM27WorseRelease(int64_t handle);

/// 按真实 WorseQuery.getAppGroup() 的优先级解析 App Group：
///   ① Info.plist 的 AppGroupIdentifier
///   ② SecTask 已签名 entitlements
///   ③ embedded.mobileprovision 的 Entitlements
/// 逐个用 containerURLForSecurityApplicationGroupIdentifier 验证可打开。
/// 返回静态缓冲区（下次调用覆盖），失败返回空串。
const char *MCM27WorseResolveGroup(void);

// ---------------------------------------------------------------------------
// fix81 · MobileHouseArrest（对齐 CarCanvas/AirWall 与 FilzaSlop 的容器访问）
// ---------------------------------------------------------------------------
//
// 事实来源（已逐条核对二进制与文档，不是猜的）：
//   · CarCanvas 真名 AirWall.app，Info.plist 的 CFBundleIdentifier =
//     `com.apple.mobile.MobileHouseArrest`；
//   · 它的 CarPlayWallpaperStore 只做五步：container_query_create →
//     set_class(2) → set_identifiers("com.apple.CarPlayWallpaper") →
//     get_single_result → object_get_path，然后 container_copy_sandbox_token
//     配合 container_object_sandbox_extension_activate 激活扩展；
//   · 上游 FilzaSlop README 明写：CFBundleIdentifier 与 CodeDirectory
//     identifier 必须同为 `com.apple.mobile.MobileHouseArrest`，否则这条通道
//     失效；免费账号侧载会被 Apple 以 9400/9401 拒绝。
//
// 结论：这条通道能不能用，**取决于签名身份**，不取决于再堆多少条 fallback。
// 本组函数因此把「查到什么 / 被什么拒绝」原样带回来，供界面与日志判定。

/// 以 MobileHouseArrest 身份查询 CarPlay 壁纸容器并激活沙盒扩展。
/// 成功返回容器根（静态缓冲区，形如 /private/var/mobile/Containers/Data/
/// Application/<UUID>）；失败返回空串。无论成败，`MCM27CarPlayDetail()`
/// 都有最后一次尝试的 id/class/part/flags/errno 原文。
const char *MCM27CarPlayRoot(void);

/// 上一次 MCM27CarPlayRoot 的详细结果（人话 + errno）。
const char *MCM27CarPlayDetail(void);

/// 扩展是否真的激活成功（拿到路径但激活失败时是 false）。
bool MCM27CarPlayActivated(void);

/// 当前进程的签名身份：bundle=<CFBundleIdentifier>;appid=<application-identifier>。
const char *MCM27SigningIdentity(void);

/// 是否正以 MobileHouseArrest 身份运行（这条通道的前提条件）。
bool MCM27HasHouseArrestIdentity(void);

/// fix170（参考 CarCanvas 的 CCLaunchServices）：**零权限**拿全部容器的
/// path → bundleID 映射。LaunchServices 的 app proxy 自带 dataContainerURL，
/// 不需要枚举目录、不需要扫 inode、不需要任何沙盒扩展。
/// 输出每行 `path\tbundleID`；返回条目数，调用方负责 free(*out)。
int MCM27LaunchServicesMap(char **out);

#ifdef __cplusplus
}
#endif

#endif /* MCM27Escape_h */
