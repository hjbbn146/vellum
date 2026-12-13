//
//  Hotd0gShim.h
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

#ifndef Hotd0gShim_h
#define Hotd0gShim_h

//  Vendored into Vellum (build254) about as-is: only this note and the
//  NSDictionary<NSString *, id> generics below differ from upstream.
//  Upstream: https://github.com/lostfnm/hotd0g (GPL-3.0, © 2026 Simon Münch).
//  See NOTICE.md for attribution.

#import <Foundation/Foundation.h>

void hd_set_logger(void (^log)(NSString *line));

NSDictionary<NSString *, id> *hd_connect(void);
/// build255: 连接状态（alive / interrupted / invalidated）+ 强制重建。
NSDictionary<NSString *, id> *hd_connection_state(void);
void hd_reset_connection(void);
NSDictionary<NSString *, id> *hd_grant(NSString *path);         // the bug: resolve a caller bookmark -> scope

NSDictionary<NSString *, id> *hd_status(NSString *path);
NSDictionary<NSString *, id> *hd_list(NSString *path);
NSDictionary<NSString *, id> *hd_read(NSString *path, unsigned long long offset, unsigned long long maxBytes);

NSDictionary<NSString *, id> *hd_identity(void);

NSDictionary<NSString *, id> *hd_fid_grant(NSString *path);     // LocalStorage route, fid=<inode>
NSDictionary<NSString *, id> *hd_photos_grant(NSString *path);  // PhotosFileProvider route, relative traversal
/// build261：通用穿越 —— /private/var 下任意路径，爬 1–8 层逐个验，
/// 用来覆盖容器根之外的系统调整路径（MobileGestalt 缓存 / 温控 / 系统偏好）。
NSDictionary<NSString *, id> *hd_traverse_grant(NSString *path);

/// build257：从 launchd 侧确认「这个名字认不认得 / 沙盒放不放行」。
NSString *hd_bootstrap_check(NSString *name);
/// build257：一次性连接层自检，多行文本，直接进诊断日志。
NSString *hd_diagnose(void);

/// build267：MobileHouseArrest / ContainerManager 后端是否就位。
/// 只看签名身份（必须是 com.apple.mobile.MobileHouseArrest）+ 框架可加载，
/// 与 hotd0g 的 XPC 连接无关，因此可以在主线程无阻塞调用。
BOOL hd_mcm_ready(void);
/// build267：MCM 后端一行状态（界面 / 日志用）。
NSString *hd_mcm_report(void);

/// build271：本进程有没有真的拿到 com.apple.developer.siri。
/// hotd0g 唯一的准入门票（siriactionsd 的 VCAccessSpecifier.allowConnection）。
/// 有它 → 走 hotd0g（/private/var 整片）；没有 → 退 MobileHouseArrest（只到容器）。
BOOL hd_siri_entitled(void);

/// build282：签名体检 —— 把「这台手机上这份安装到底带了什么身份」摆到界面上。
///
/// 背景：iPhone 15 上一条就通、iPhone 11 上一直转圈，最省时间的区分方式是
/// 先看签名身份，而不是继续猜漏洞：
///   · `siri=0`            → 签名没带 Siri 能力，hotd0g 在 daemon 门口就被拒，
///                           任何路径都必然超时（换证书重签才有用）；
///   · `appID` 与 Bundle ID 不一致 → siriactionsd 断连（NSCocoaErrorDomain 4097）；
///   · 两者都对 → 才轮到系统/设备差异。
///
/// 全部走 SecTask 读自身 entitlements，纯本地，不触发任何 XPC。
NSDictionary<NSString *, id> *hd_signing_summary(void);
/// build282：读单个 entitlement 的字符串值（不存在返回空串）。
NSString *hd_entitlement_text(NSString *key);

/// build279：用户选的载体文件夹（security-scoped bookmark）。
/// blobswap 的硬性前提：必须用「我的 iPhone」下的文件夹当载体，伪造的 fp: item
/// 才落在正确的 domain 上。传 nil 清除，并让已解析的载体缓存作废。
void hd_set_carrier(NSData * _Nullable bm);

/// build281：自动载体 —— 给一个目录，建 bookmark 并确认里面有 0x2070 fp: 记录。
/// 全离线（bookmark 是本地 TOC 解析），不花 XPC；失败返回 ok=0 + detail，上层据此弹窗。
/// 用法：传 App 自己的 `Documents`（=「文件 › 我的 iPhone › Vellum」），
/// 深度与上游 `../../../../../Media` / `../../../../Data` 完全对齐，用户零操作。
NSDictionary<NSString *, id> *hd_auto_carrier(NSString *dir);

/// build281：当前载体能不能解析出 fp: 记录（要连接，失败时最多等一次 resolve 超时）。
NSDictionary<NSString *, id> *hd_carrier_check(void);

/// build258：只试指定的服务名（诊断用，不用重新出包就能逐个排除）。
void hd_set_service_override(NSString *name);
/// build258：从已加载镜像的字符串里挖 mach 服务名 + 每个名字的 launchd 结论。
NSString *hd_names_report(void);

/// build259：隔离探针 —— 自己开一条一次性连接问 getVoiceShortcuts，
/// 用来证实「这个方法会把连接弄死」，主连接不受影响。
NSDictionary<NSString *, id> *hd_probe_voice_shortcuts(void);

/// build260：resolveBookmarkData 的等待时长（默认 8 秒）。UI 线程调用时可临时调短。
void hd_set_resolve_timeout(double seconds);

#endif /* Hotd0gShim_h */
