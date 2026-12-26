// SPDX-License-Identifier: MIT

import Foundation

/// 自动存档和 ⌘S 共用不覆盖同名文件的写入路径。模板按触发时展开。
struct CaptureAutoSave {
    private static let pending = DispatchGroup()
    private static let output = DispatchQueue(label: "MacShun.capture.archive", qos: .utility)
    let directory: URL
    let stem: String

    init?(config: CaptureConfig, directory: URL?, size: CGSize, appName: String?) {
        guard config.autoSave, let directory, directory.isFileURL else { return nil }
        self.directory = directory
        stem = CaptureFileNameTemplate.formatStem(config.filenameTemplate, pixelSize: size, appName: appName)
    }

    func write(_ data: Data) throws -> URL {
        try Self.writeUnique(data, directory: directory, stem: stem)
    }

    static func writeUnique(_ data: Data, directory: URL, stem: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        try data.write(to: staging, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: staging) }
        for n in 1...1000 {
            let name = n == 1 ? stem : "\(stem) (\(n))"
            let url = directory.appendingPathComponent(name + ".png")
            do {
                try fm.moveItem(at: staging, to: url)
                return url
            } catch CocoaError.fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    @MainActor func save(_ png: PreparedPNG, failure: @escaping @MainActor () -> Void) {
        Self.output.async(group: Self.pending) {
            guard let data = png.data(), (try? write(data)) != nil else {
                DispatchQueue.main.async { failure() }
                return
            }
        }
    }

    /// 退出时给本地写入留时间；断开的网络目录不能无限期阻塞退出。
    static func finishPending() { _ = pending.wait(timeout: .now() + 3) }
}
