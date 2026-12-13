//
//  PosterBoardRefresher.swift
//  Vellum
//
//  fix54：iOS 27.2 上「让 PosterBoard 重新扫库」不再只有回环隧道一条路。
//
//  背景：27.2 起 NeoSpring 的 WebKit 花招失效，25–26 那套「用 WKWebView 把
//  桌面撑爆」已经不能把 PosterBoard 顶掉；而隧道（Diagnostics Relay）能重启，
//  但代价是可能要整机重启一次，还得先插电脑配对。
//
//  这里补一条**本机**手段：直接用 posix_spawn 调 /usr/bin/killall 把 PosterBoard
//  干掉，launchd 会立刻把它拉起来 —— 重新拉起的 PosterBoard 会重新扫一遍壁纸库，
//  画廊索引就有新条目了。
//
//  权限：这条依赖平台权限（TrollStore 签名给的 platform-application 之类）。
//  普通自签跑不通 —— posix_spawn 会直接返回 EPERM。跑不通不致命，调用方
//  会退回到隧道或者提示用户手动重启，所以这里一律「失败就返回 false」。
//

import Darwin
import Foundation

enum PosterBoardRefresher {
    struct Outcome {
        let ok: Bool
        let detail: String
    }

    /// 依次尝试：先只重启 PosterBoard（轻），不行再重启 SpringBoard（重）。
    /// 返回 ok=false 时 detail 里是每一步的 rc，方便排查。
    static func restartPosterBoard() -> Outcome {
        var notes: [String] = []

        let posterRC = killall("PosterBoard")
        notes.append("PosterBoard rc=\(posterRC)")
        if posterRC == 0 {
            return Outcome(ok: true, detail: notes.joined(separator: "，"))
        }

        let kitRC = killall("WallpaperKit")
        notes.append("WallpaperKit rc=\(kitRC)")
        if kitRC == 0 {
            return Outcome(ok: true, detail: notes.joined(separator: "，"))
        }

        let springRC = killall("SpringBoard")
        notes.append("SpringBoard rc=\(springRC)")
        if springRC == 0 {
            return Outcome(ok: true, detail: notes.joined(separator: "，"))
        }

        return Outcome(ok: false, detail: notes.joined(separator: "，"))
    }

    /// 调一次 `/usr/bin/killall -9 <name>`，返回它的退出码（0 = 至少杀到一个）。
    /// spawn 本身失败（沙盒不允许 exec）时返回正数 errno 或 -1。
    private static func killall(_ name: String) -> Int32 {
        var argv: [UnsafeMutablePointer<CChar>?] = [
            strdup("/usr/bin/killall"),
            strdup("-9"),
            strdup(name),
            nil
        ]
        defer {
            for pointer in argv where pointer != nil { free(pointer) }
        }

        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { return -1 }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        defer { posix_spawn_file_actions_destroy(&actions) }

        var pid: pid_t = 0
        let spawnRC = argv.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return posix_spawn(&pid, "/usr/bin/killall", &actions, nil, base, nil)
        }
        guard spawnRC == 0 else {
            DiagLog.append("refresh: posix_spawn \(name) failed rc=\(spawnRC) errno=\(errno)")
            return spawnRC
        }

        var status: Int32 = 0
        var waited: pid_t = 0
        repeat {
            waited = waitpid(pid, &status, 0)
        } while waited == -1 && errno == EINTR

        guard waited == pid else { return -1 }
        let exitedNormally = (status & 0x7F) == 0
        guard exitedNormally else { return -1 }
        return (status >> 8) & 0xFF
    }
}
