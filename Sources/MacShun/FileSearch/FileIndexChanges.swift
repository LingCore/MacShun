// SPDX-License-Identifier: MIT

import CoreServices
import Foundation

/// FSEvents 在一次回调里可能多次报告同一路径。目录重扫优先于普通目录核对。
struct FileIndexChanges {
    enum FileChange { case contents, checkName }

    private(set) var directories: [String: Bool] = [:]
    private(set) var files: [String: FileChange] = [:]

    var isEmpty: Bool { directories.isEmpty && files.isEmpty }

    mutating func merge(_ other: Self) {
        directories.merge(other.directories) { $0 || $1 }
        files.merge(other.files) { $0 == .checkName ? $0 : $1 }
    }

    /// 原生 FSEvents 字符串的寿命只到回调结束。立即复制为 Swift 值，不在接收队列上
    /// 对整批路径做 CFArray / NSString 桥接。丢失通知的路径可能仅是根斜杠。
    mutating func recordEvent(_ pointer: UnsafePointer<CChar>?, flags: FSEventStreamEventFlags, roots: [String]) {
        let ignored = UInt32(kFSEventStreamEventFlagHistoryDone | kFSEventStreamEventFlagUnmount)
        guard flags & ignored == 0 else { return }
        let dropped = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)
        guard flags & dropped == 0, let pointer, let path = String(validatingUTF8: pointer), !path.isEmpty else {
            for root in roots { directories[root] = true }
            return
        }
        record(path, flags: flags)
    }

    mutating func record(_ rawPath: String, flags: FSEventStreamEventFlags) {
        guard !rawPath.isEmpty else { return }
        // 卷卸载由挂载通知单独处理，不能记成目录删除以免清掉外接盘已收录的正文索引。
        if flags & UInt32(kFSEventStreamEventFlagUnmount) != 0 { return }
        // 历史事件重放结束哨兵不是真实文件变动。
        if flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 { return }
        let path = rawPath.hasSuffix("/") && rawPath != "/" ? String(rawPath.dropLast()) : rawPath
        let file = UInt32(kFSEventStreamEventFlagItemIsFile)
        let directory = UInt32(kFSEventStreamEventFlagItemIsDir)
        let symlink = UInt32(kFSEventStreamEventFlagItemIsSymlink)
        let type = flags & (file | directory | symlink)
        let rescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
        if flags & rescan != 0 {
            let folder = type == file || type == symlink ? (path as NSString).deletingLastPathComponent : path
            directories[folder] = true
            return
        }

        if type == file {
            let modified = file | UInt32(kFSEventStreamEventFlagItemModified)
            let dataFlags = modified | UInt32(kFSEventStreamEventFlagItemInodeMetaMod)
            if flags & modified == modified, flags & ~dataFlags == 0 {
                if files[path] == nil { files[path] = .contents }
            } else {
                files[path] = .checkName
            }
            return
        }

        // 无文件类型时按目录级事件处理；目录或链接的结构变化还需核对父目录。
        let structural = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved
                                | kFSEventStreamEventFlagItemRenamed)
        if type != 0 || flags & structural != 0 {
            let parent = (path as NSString).deletingLastPathComponent
            if directories[parent] == nil { directories[parent] = false }
        }
        if type == 0 || type & directory != 0, directories[path] == nil { directories[path] = false }
    }
}

/// FSEvents 按物理路径报告系统目录，Foundation 可能给出 /var、/tmp 等短路径。
/// 只对应系统的这几组别名，不解析用户创建的链接，也不改变结果里显示的路径。
struct LocalWatchPaths {
    let roots: [String]
    private let aliases: [String]
    private let requested: [String]

    init(_ paths: [String]) {
        let short = paths.filter { path in
            ["/tmp", "/var", "/etc"].contains { SearchVolume.contains(path, under: $0) }
        }
        requested = paths
        aliases = short
        roots = short.isEmpty ? paths : Array(Set(paths.map { short.contains($0) ? "/private" + $0 : $0 }))
    }

    func directories(_ changes: [String: Bool]) -> [String: Bool] {
        guard !aliases.isEmpty else { return changes }
        var result = changes
        for (path, recursive) in changes where path.hasPrefix("/private/") {
            let short = String(path.dropFirst("/private".count))
            guard aliases.contains(where: { SearchVolume.contains(short, under: $0) }) else { continue }
            result[short] = recursive || result[short] == true
            if !requested.contains(where: { SearchVolume.contains(path, under: $0) }) {
                result[path] = nil
            }
        }
        return result
    }
}

/// FSEvents 可以在一次解压中连续交付多批通知。显示面板时也要留一个短合并窗口，
/// 后台持续写入则恢复常规合并，避免低于风暴门槛的定时保存反复触发大目录核对。
struct LocalChangePacing {
    private var quickBatches = 0

    mutating func delay(visible: Bool, quiet: Bool, small: Bool, stormLevel: Int,
                        stormDelay: TimeInterval, scheduled: Bool) -> TimeInterval {
        if quiet { quickBatches = 0 }
        if visible {
            if stormLevel == 0 { return scheduled ? 0.012 : 0.002 }
            return 0.05
        }
        guard small, quickBatches < 4, stormLevel == 0 || quiet else { return stormDelay }
        if !scheduled { quickBatches += 1 }
        return 0.05
    }
}
