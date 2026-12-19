// SPDX-License-Identifier: MIT

import AppKit
import Foundation
import SwiftUI

/// 文件搜索选中项原地重命名的纯校验与执行逻辑（macOS APFS/HFS+ 兼容）。
enum FileRename {
    enum Validation: Equatable {
        case valid(name: String, destination: String)
        case unchanged
        case empty
        case invalidCharacters
        case reservedName
        case tooLong
        case alreadyExists
    }

    enum RenameError: LocalizedError, Equatable {
        case empty
        case invalidCharacters
        case reservedName
        case tooLong
        case alreadyExists
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .empty: L("文件名不能为空")
            case .invalidCharacters: L("文件名不能包含斜杠、冒号或控制字符")
            case .reservedName: L("不能使用“.”或“..”作为文件名")
            case .tooLong: L("文件名过长（最多 255 字节）")
            case .alreadyExists: L("同一目录下已存在同名项目")
            case .failed(let message): L("重命名失败：%@", message)
            }
        }
    }

    struct Outcome: Equatable {
        let oldPath: String
        let newPath: String
        let newName: String
        let parentPath: String
    }

    /// 初始选区长度（UTF-16，供 AppKit `NSRange` 使用）：普通文件与 `.app` 包默认保留后缀，文件夹和无后缀点文件全选。
    static func stemUTF16Length(for name: String, isDirectory: Bool, isPackage: Bool = false) -> Int {
        if isDirectory && !isPackage {
            return (name as NSString).length
        }
        if let dot = name.lastIndex(of: "."), dot > name.startIndex {
            return (String(name[..<dot]) as NSString).length
        }
        return (name as NSString).length
    }

    static func validate(
        newName raw: String,
        originalName: String,
        parentPath: String,
        fileExists: (String) -> Bool = FileManager.default.fileExists(atPath:)
    ) -> Validation {
        let stripped = raw.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
        guard !stripped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .empty
        }
        for scalar in stripped.unicodeScalars {
            if scalar == "/" || scalar == ":" || scalar.value < 0x20 || scalar.value == 0x7F {
                return .invalidCharacters
            }
        }
        if stripped == "." || stripped == ".." {
            return .reservedName
        }
        if stripped.utf8.count > 255 {
            return .tooLong
        }
        if stripped == originalName {
            return .unchanged
        }
        let destination = parentPath == "/" ? "/" + stripped : parentPath + "/" + stripped
        // 允许仅修改大小写（例如 foo.txt → Foo.txt），不同名碰撞则提前拦截。
        let isCaseOnlyChange = stripped.localizedCaseInsensitiveCompare(originalName) == .orderedSame
        if !isCaseOnlyChange && fileExists(destination) {
            return .alreadyExists
        }
        return .valid(name: stripped, destination: destination)
    }

    static func perform(at sourcePath: String, toNewName raw: String) -> Result<Outcome?, RenameError> {
        let parentPath = (sourcePath as NSString).deletingLastPathComponent
        let originalName = (sourcePath as NSString).lastPathComponent
        switch validate(newName: raw, originalName: originalName, parentPath: parentPath) {
        case .unchanged:
            return .success(nil)
        case .empty:
            return .failure(.empty)
        case .invalidCharacters:
            return .failure(.invalidCharacters)
        case .reservedName:
            return .failure(.reservedName)
        case .tooLong:
            return .failure(.tooLong)
        case .alreadyExists:
            return .failure(.alreadyExists)
        case let .valid(name, destination):
            do {
                try FileManager.default.moveItem(atPath: sourcePath, toPath: destination)
                return .success(Outcome(oldPath: sourcePath, newPath: destination, newName: name, parentPath: parentPath))
            } catch {
                return .failure(.failed(error.localizedDescription))
            }
        }
    }
}

/// 选中项原地重命名输入框：首次聚焦自动只选主文件名（保留后缀），输入法选词期间不拦截回车/Esc。
struct InlineRenameField: NSViewRepresentable {
    @Binding var text: String
    let stemLength: Int
    let focusToken: Int
    var fontSize: CGFloat = 13
    let onCommit: () -> Void
    let onCancel: () -> Void
    var onFocusLost: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .default
        field.font = .systemFont(ofSize: fontSize)
        field.delegate = context.coordinator
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.cell?.usesSingleLineMode = true
        field.stringValue = text
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text, (field.currentEditor() as? NSTextView)?.hasMarkedText() != true {
            context.coordinator.isApplyingText = true
            field.stringValue = text
            context.coordinator.isApplyingText = false
        }
        if context.coordinator.lastFocusToken != focusToken {
            context.coordinator.lastFocusToken = focusToken
            let shouldSelectStem = !context.coordinator.didSelectInitialStem
            context.coordinator.didSelectInitialStem = true
            let targetStem = stemLength
            DispatchQueue.main.async { [weak field] in
                guard let field, let window = field.window else { return }
                window.makeFirstResponder(field)
                if shouldSelectStem, let editor = field.currentEditor() as? NSTextView {
                    let maxLen = (editor.string as NSString).length
                    editor.selectedRange = NSRange(location: 0, length: min(max(0, targetStem), maxLen))
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: InlineRenameField
        var lastFocusToken = -1
        var didSelectInitialStem = false
        var isApplyingText = false
        var handledExplicitEnd = false

        init(_ parent: InlineRenameField) {
            self.parent = parent
        }

        func controlTextDidChange(_ note: Notification) {
            guard !isApplyingText, let field = note.object as? NSTextField else { return }
            if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText() { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
        }

        func controlTextDidEndEditing(_ note: Notification) {
            if handledExplicitEnd {
                handledExplicitEnd = false
                return
            }
            let callback = parent.onFocusLost
            DispatchQueue.main.async {
                callback?()
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if textView.hasMarkedText() { return false }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                handledExplicitEnd = true
                parent.onCommit()
                DispatchQueue.main.async { [weak self] in self?.handledExplicitEnd = false }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                handledExplicitEnd = true
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}
