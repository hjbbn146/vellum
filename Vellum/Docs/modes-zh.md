# 兼容模式与完整模式：Vellum 的壁纸写入链路

这份说明对应 `Sources/Wallpaper/` 里的代码。看完应该能回答三个问题：
壁纸是怎么写进去的、两个模式差在哪、为什么「定位不到容器」和「取不到权限」是两件不同的事。

---

## 一、两种运行模式

模式存在 `UserDefaults` 的 `vellum.wallpaper.runMode`，默认是兼容模式
（`WallpaperRunMode.current`）。它决定的**不是写什么**，而是**通道怎么排班**：

| 模式 | 调度行为 | 结束动作 |
|---|---|---|
| 兼容模式 `compatible` | 按设备算出的优先级依次尝试通道，**当前通道成功就停**，后面的不再试 | 有任意通道成功 → 统一重启一次 PosterBoard / 界面刷新 |
| 完整模式 `full` | 全部通道依次跑完，**成功或失败都不中断** | 全部结束后统一重启（转菊花），避免每条通道各自重启把服务打断 |

两种模式共用同一张通道表、同一套取权原语、同一套写入器，区别只在「要不要把每一条都试一遍」。

### 为什么完整模式不总是更好

通道看着有 11 条，实际只有 4 套取权原语：

```
mcm27   class-7 租约        → worseQueryFree / paidMCM27 / containerEnumeration / pathleakInode / class2Fallback
class13 class-13 穿越       → class13Free / badQueryLegacy
loopback 回环 + AirTraffic  → loopbackTunnel / airTrafficDirect
kernel  内核直刷            → kernelDirect（仅 iOS 17.0–18.7.1、iPhone XS–16）
```

同一套原语**连续失败会把当前进程的 class 额度烧到熔断（-7）**，越往后越必然失败。
所以「完整模式 11 条全崩、兼容模式却能过」不是矛盾，而是完整模式自己把额度耗光了。
调度器因此在「同一原语已经真实失败过」时不再重复烧额度（见 `AppViewModel.applyTendies`）。

---

## 二、通道表

`WallpaperChannel` 的 11 条，`hotd0g` 之外的都算「旧逃逸」，默认禁用
（`WallpaperChannelPreference.legacyEscapesDisabled`）；旧代码保留、不删，只在需要时回退。

| 通道 | 取权原语 | 依赖 | 说明 |
|---|---|---|---|
| `hotd0g` | hotd0g | iOS 15.0–27.3 RC，免 entitlement / 免企业证书 / 免配对 / 免隧道，Apple ID 自签可用 | siriactionsd `resolveBookmarkData` 漏审 + PhotosFileProvider / LocalStorage 穿越 + consume 扩展 |
| `worseQueryFree` | mcm27 | 需要系统分配的 app group 容器 | 普通版主通道：class 7 / part 3 / Caches symlink，flags 按版本与路径自适应 |
| `class13Free` | class13 | 不依赖 app group，普通签名可用 | class 13 + partDomain 相对穿越 |
| `paidMCM27` | mcm27 | app group | class 7 租约（MCM27LastLink）+ class 2 兜底 |
| `loopbackTunnel` | loopback | Network Extension 插件 + 配对文件 | 内置 NE 回环 + AirTraffic |
| `containerEnumeration` | mcm27 | app group | `container_query_iterate_results_sync` 列容器 + class 7 取权 |
| `pathleakInode` | mcm27 | app group | `statfs` + `fsgetpath(inode)` 枚举容器 + class 7 取权 |
| `badQueryLegacy` | class13 | 普通签名 | `bad_query(path, false/true, nil, false)`，27.2 起被封，仍保留尝试并记原因 |
| `airTrafficDirect` | loopback | 回环或配对通道 | AirTraffic 同步写 + 落盘回读 canary（协议可能回 rc=0 但不落盘） |
| `class2Fallback` | mcm27 | app group | 临时挪自身 Library 建 Caches symlink |
| `kernelDirect` | kernel | iOS 17.0–18.7.1、XS–16 | 内核读写链脱沙盒后直接写，免配对 / 免隧道 |

设备分级（`VellumDeviceClass`：`legacy` / `mainstream` / `modern`）决定优先级顺序，
不是所有机器都从同一条开始试。

---

## 三、容器定位：四套途径

「找不到 PosterBoard 容器」是**定位**问题，和「hotd0g 显示可用」是两件事 ——
后者说明取权手段还在，前者说明还没认出该往哪个目录写。`PosterBoardContainer` 依次走：

1. **`hotd0g-scan`** —— 拿到 `Containers/Data` 后按容器 metadata 找 PosterBoard，不依赖 containermanagerd，也不依赖 inode 枚举。
2. **`store-scan`** —— `fsgetpath` 按 inode 反查所有 `…/PRBPosterExtensionDataStore`，**这条路不需要读权限**：沙盒禁止 `readdir` 别人容器，但 inode → path 的解析不受限。命中的 store 路径再回溯容器根（最后一个 `/Library/` 之前的部分），所以系统换布局也能兜住。
3. **`inode-scan`** —— `statfs` + 按 inode 批量枚举（kamui 的 `bq_list` / worse_query 的 pathleak 思路），带硬预算，避免卡死界面。
4. **LaunchServices** —— `LSApplicationWorkspace` / `LSApplicationProxy` 取容器 URL，全部用字符串取 selector，拿不到就安静返回 nil。

每个候选都要过 `probe()`：先判权限（`canWriteInPlace`），再判库类型（`storeKind`）：

- `live` —— 有 `PosterExtensionDataStore*.sqlite`、`GalleryCache`、`*-gallery-index.json` / `*-switcher-index.json`，或扩展目录下有 `suggestionDescriptors` / `staticdescriptors` / `configurations`；
- `mirrorOnly` —— 有数字 generation 目录或 `Extensions`，但没有活库标记；
- `none` —— 空。

排序取 **live 优先 → mtime 新 → 条目多**。早期版本「`kind != .live` 一票否决」会把能用的机器挡在门外，现在改成软判据。

`storeBase` 只在**确认目录存在**时才写缓存 —— 旧版在没权限时搜不到，会把错误路径永久缓存，
权限到手也不再搜，这是「重装后永远缺容器」的一个隐性成因。

---

## 四、写入策略按系统版本切换

`WallpaperInjection` 在每次应用壁纸时重新生成方案：

| 系统 | 路线 | 行为 |
|---|---|---|
| iOS 27+ | 直接写旧版 descriptor | 只写 `PRBPosterExtensionDataStore/<generation>/Extensions/<旧扩展 ID>/descriptors`，不碰 `.Posters.*` 新容器，不写迁移偏好 |
| iOS 18–26 | 回环隧道 + 双写 | 旧目录与新容器同时维护，并刷新 PosterBoard 缓存 |
| iOS 16 及以下 | 回环隧道 + 旧目录 | 只写旧目录，不刷新偏好 |

iOS 27 上写新容器或重写迁移偏好会让壁纸列表在重启后消失，直到系统重置 —— 这是这条分叉存在的原因。

---

## 五、账本：只删自己写的东西

`InjectedWallpaperStore` 在每次安装后记录：目标容器、generation、扩展 ID、随机目录名、写入时间。
删除壁纸时按账本逐项清理，不整目录删 —— 避免把用户原有的壁纸一起清掉。

---

## 六、排错顺序

1. **签名**：`application-identifier` 要和包名一字不差，App ID 必须是显式的（不能是 `TEAM.*` 通配）；`com.apple.developer.siri` 或 `com.apple.MobileHouseArrest` 至少有一条。用 [SigCheck](../SigCheck) 读签名，比猜快。
2. **容器**：自检页「容器路径」有没有值；没有就点「复制通道诊断」，看 `store-scan` 扫了多少 inode、命中几条。
   - 扫到路径但拼不出容器根 → 系统布局又变了，属于定位规则要跟进；
   - 一条都没命中 → 该进程连 inode 反查都被拦，说明取权档位不够。
3. **权限**：容器有值但「拿不到读写权」 → 是取权原语的问题（签名资格 / 系统版本），不是定位问题。

---

## 七、已知边界

- iOS 26/27 + 免费 Apple ID 的组合，取权只剩 hotd0g 一条；siriactionsd 在没有 Siri 能力时
  会直接断连。代码变不出系统没给的权限。
- 内核直刷只在 iOS 17.0–18.7.1、iPhone XS–16 上成立。
- 部分 AirTraffic 写入返回成功但不落盘，必须回读确认 —— `airTrafficDirect` 通道的 canary 就是为此。
