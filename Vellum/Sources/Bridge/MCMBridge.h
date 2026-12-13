//
//  MCMBridge.h
//  Vellum
//
//  MobileHouseArrest / ContainerManager 后端。
//
//  为什么要有这一条：hotd0g（siriactionsd 书签解析）在 daemon 门口就被
//  `VCAccessSpecifier allowConnection` 拒绝，真机取证已坐实（build264–266）。
//  M7C10 的文档写明原因是签名缺 `com.apple.developer.siri` —— 企业证书拿不到。
//
//  ContainerManager 这条路不看 entitlement，只看**签名身份**：
//  SecTaskCopySigningIdentifier 必须是 `com.apple.mobile.MobileHouseArrest`。
//  所以只要把 App 的 bundle id 改成这个名字，containermanagerd 就会把
//  App 容器 / AppGroup / 系统容器 / 系统组容器的 sandbox 租约发给我们。
//
//  移植自 M7C10（iOSVNNews）WQMCMBridge.m，GPL-3.0-or-later。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 本进程签名身份是不是 `com.apple.mobile.MobileHouseArrest`。
BOOL hd_mcm_active(void);

/// MobileContainerManager 私有框架能否加载（与身份无关）。
BOOL hd_mcm_framework_loaded(void);

/// 本进程的实际签名标识符（诊断用，失败返回 nil）。
NSString *_Nullable hd_mcm_signing_identifier(void);

/// 为 `path` 建立 ContainerManager 租约并激活 sandbox 扩展。
/// 返回字典：ok / root / stage / err。
///   ok=1 表示租约签出来了（root 是容器根；调用方仍用**原路径**读写）。
///   stage 取值：cache / ready / root-only（成功），identity / framework /
///   path / parse / identifier / activate（失败阶段）。
NSDictionary<NSString *, id> *hd_mcm_grant(NSString *path);

/// 一次性状态摘要，追加进自检日志。
NSString *hd_mcm_status_text(void);

/// 详细版（build271）：遍历计数 + 逐个真实目标签租约 + 一句结论。
/// 用来区分「身份不对」「查不到 identifier」「daemon 拒发租约」三种失败。
NSString *hd_mcm_verbose_report(void);

/// 枚举某个容器根下所有容器的路径（如 `/private/var/containers/Shared/SystemGroup`），
/// 并按需逐个激活。返回可访问的根路径数组，失败返回空数组。
NSArray<NSString *> *hd_mcm_enumerate_roots(NSString *basePath);

NS_ASSUME_NONNULL_END
