// SPDX-License-Identifier: MIT

import Foundation

/// 主盘扫描期间先更新可搜索的名称。状态归索引队列所有，读盘只用不可变的 Request。
/// 扫描原件、正文及外接盘缓存不受影响，整轮结束后仍重放原始事件。
final class LocalScanPreview {
    struct Request {
        let root: String
        let path: String
        let recursive: Bool

        func read(isCancelled: () -> Bool) -> FileSearchDirectory? {
            guard !isCancelled(), DirectoryStamp(path: root) != nil else { return nil }
            // 通知可能指向尚未收录的目录。逐层核对包、缓存、隐藏属性与链接边界。
            var folder = root
            for name in path.dropFirst(root.count).split(separator: "/") {
                guard !isCancelled(), name != ".", name != ".." else { return nil }
                folder = folder == "/" ? "/" + name : folder + "/" + name
                guard FileSearchDirectory.mayReadNewFolder(folder) else { return nil }
            }
            return FileSearchDirectory.read(path, recordStamp: true, isCancelled: isCancelled)
        }
    }

    private let roots: [String]
    private(set) var folders: IndexedFolders
    // 仅为提前读过的目录保留可进入的直接子项。事件乱序时也能按路径逐级移除。
    private var updated: [String: Set<String>] = [:]
    private var links: [String: Set<String>] = [:]
    private var pending: [String: Bool] = [:]
    private var events: ArraySlice<String> = []
    private var children: ArraySlice<String> = []
    private var preferEvent = true
    var reading = false
    var publicationPending = false

    init(roots: [String], folders: IndexedFolders) {
        self.roots = roots
        self.folders = folders
    }

    private func root(of path: String) -> String? {
        roots.filter { SearchVolume.contains(path, under: $0) }.max { $0.count < $1.count }
    }

    /// 初扫可能早于通知读完，但更晚才交付。被删目录下面从未发布过的孙级也不能复活。
    func merge(_ batch: IndexedFolders.Partition) {
        for (path, entries) in batch where updated[path] == nil && stillReachable(path) {
            folders[path] = entries
        }
    }

    private func stillReachable(_ path: String) -> Bool {
        guard !updated.isEmpty, let root = root(of: path) else { return true }
        var child = path
        while child != root {
            let parent = (child as NSString).deletingLastPathComponent
            if let children = updated[parent], !children.contains(child) { return false }
            child = parent
        }
        return true
    }

    func enqueue(_ path: String, recursive: Bool = false) {
        guard root(of: path) != nil else { return }
        if pending[path] == nil { events.append(path) }
        pending[path] = recursive || pending[path] == true
    }

    /// 两组任务各自先进先出，交替处理。持续写入不能饿死已排队的子目录，大树也不能挡住新通知。
    func next() -> Request? {
        guard !events.isEmpty || !children.isEmpty else { return nil }
        let takeEvent = children.isEmpty || preferEvent && !events.isEmpty
        let path = takeEvent ? events.removeFirst() : children.removeFirst()
        preferEvent = !takeEvent
        if events.isEmpty { events = [] }
        if children.isEmpty { children = [] }
        guard let root = root(of: path), let recursive = pending.removeValue(forKey: path) else { return nil }
        return Request(root: root, path: path, recursive: recursive)
    }

    private func removeBranches(_ paths: Set<String>) {
        guard !paths.isEmpty else { return }
        // 孙级通知可能先于父目录到达，不能只沿已经连通的父子链删除。
        var stack = paths
        while let folder = stack.popFirst() {
            if let children = links.removeValue(forKey: folder) { stack.formUnion(children) }
            guard let old = folders[folder] else { continue }
            folders[folder] = nil
            for i in old.indices where old.isTraversable(at: i) {
                let child = (folder == "/" ? "" : folder) + "/" + old.name(at: i)
                if !roots.contains(child) { stack.insert(child) }
            }
        }
    }

    func accept(_ request: Request, listing: FileSearchDirectory?) -> Bool {
        let path = request.path
        let old = folders[path]
        guard let listing else {
            updated[path] = []
            let before = folders.fileCount
            removeBranches([path])
            return old != nil || before != folders.fileCount
        }
        var childPath = path
        while childPath != request.root {
            let parent = (childPath as NSString).deletingLastPathComponent
            if !links[parent, default: []].insert(childPath).inserted { break }
            childPath = parent
        }
        var added = Set(listing.subfolders)
        updated[path] = added
        let changed = old != listing.entries
        guard changed || request.recursive else { return false }
        if let old {
            var gone = Set<String>()
            for i in old.indices where old.isTraversable(at: i) {
                let child = (path == "/" ? "" : path) + "/" + old.name(at: i)
                if !added.contains(child), !roots.contains(child) { gone.insert(child) }
                else if !request.recursive { added.remove(child) }
            }
            removeBranches(gone)
        }
        if changed { folders[path] = listing.entries }
        // 上级合并通知、首次列出的分支、明确要求重扫的目录都可能有未报告的下层。
        for child in added {
            if pending[child] == nil { children.append(child) }
            pending[child] = true
        }
        return changed
    }
}
