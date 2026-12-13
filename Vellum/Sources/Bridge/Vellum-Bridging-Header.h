//
//  Vellum-Bridging-Header.h
//  Exposes the containermanager sandbox escape used by the MobileGestalt
//  tweak module. Implementation lives in bad_query.c (GPL-3.0, see NOTICE.md).
//

#import "bad_query.h"
// fix50：iOS 27.2 上 bad_query 的 class-13 partDomain 穿越已被封堵，
// 由 MCM27Escape.m 补位（class 7 + part 目录 symlink）。两者并存，不互相替换。
#import "MCM27Escape.h"

// 内核直刷（iOS 17/18）：来自 3106 的内核读写链 + 脱沙盒，GPL-3.0。
// 伞头只暴露 Swift 需要的入口：kexploit_opa334 / sandbox_escape /
// sandbox_access_is_active / proc_self。其余 krw/vnode/offsets 是内部机械，
// 由 .m 文件之间互相引用，不进 Swift 命名空间。
// ⚠️ 由 KernelDirectPremise 做版本带 + 机型表判定后才允许调用。
#import "DriftKernelDirect.h"

// build254：hotd0g 沙盒逃逸（iOS 15.0–27.3 RC，GPL-3.0，作者 lostfnm）。
// 只用普通 App 就能做的两件事：连 siriactionsd 的 XPC（resolveBookmarkData
// 漏了 VCAccessSpecifier 校验）+ 消费回来的 sandbox extension。
// 不需要任何 entitlement / 企业证书 / 配对文件，所以 Apple ID 自签也能用。
// 详细归属见 NOTICE.md。
#import "Hotd0gShim.h"

// fix68：Swift 侧 WorseQuery 需要直接读「已签名 entitlements」里的 App Group。
// 这两个是 Security 框架的私有符号（iOS 上一直存在），声明方式与真实
// Erosion 的 bridge.h 一致。注意它们是 dlsym 之外的直接链接方式，
// 链接 Security.framework 即可（本工程已链接）。
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

typedef struct CF_BRIDGED_TYPE(id) __SecTask *SecTaskRef;

SecTaskRef _Nullable SecTaskCreateFromSelf(CFAllocatorRef _Nullable allocator)
    CF_RETURNS_RETAINED;

CFTypeRef _Nullable SecTaskCopyValueForEntitlement(SecTaskRef _Nonnull task,
                                                   CFStringRef _Nonnull entitlement,
                                                   CFErrorRef _Nullable * _Nullable error)
    CF_RETURNS_RETAINED;
