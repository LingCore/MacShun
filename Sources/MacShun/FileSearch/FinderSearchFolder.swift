// SPDX-License-Identifier: MIT

import AppKit
import Carbon

struct FinderSearchFolder {
    let path: String?
    let title: String
    var windowID: CGWindowID? = nil

    /// 只在从访达呼出时取一次位置。无需额外授权，虚拟位置和没有窗口时照常全局搜索。
    @MainActor
    static func current() -> Self? {
        guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == AppCatalog.finder else { return nil }
        return read(from: front, background: false)
    }

    /// 文件面板在别的应用里时只读取访达的主窗口，不激活访达或按标题猜目录。
    @MainActor
    static func forFileDialog() -> Self? {
        guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: AppCatalog.finder).first else { return nil }
        return read(from: finder, background: true)
    }

    @MainActor
    private static func read(from finder: NSRunningApplication, background: Bool) -> Self? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(finder.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.05)
        guard let window = background
            ? app.axElement(kAXMainWindowAttribute) ?? app.axElement(kAXFocusedWindowAttribute)
            : app.axElement(kAXFocusedWindowAttribute) else { return nil }
        AXUIElementSetMessagingTimeout(window, 0.05)
        guard window.string(kAXIdentifierAttribute) == "FinderWindow",
              let title = window.string(kAXTitleAttribute), !title.isEmpty else { return nil }
        if let document = window.string(kAXDocumentAttribute), let url = URL(string: document), url.isFileURL,
           let path = (url as NSURL).filePathURL?.standardizedFileURL.path {
            return Self(path: path, title: title)
        }
        let windowID = background ? WindowElement(element: window, pid: finder.processIdentifier).windowID : nil
        let windowOnly = Self(path: nil, title: title, windowID: windowID)
        guard let view = app.axElement(kAXFocusedUIElementAttribute) else { return windowOnly }
        AXUIElementSetMessagingTimeout(view, 0.03)
        if background {
            guard let owner = view.axElement(kAXWindowAttribute), CFEqual(owner, window) else { return windowOnly }
        }
        let identifier = view.string(kAXIdentifierAttribute)
        let column = identifier == nil && view.string(kAXRoleAttribute) == kAXListRole
        guard ["ListView", "IconView", "GalleryView"].contains(identifier ?? "") || column else { return windowOnly }

        // 按个数取子项，不能把一个几万行的访达列表跨进程复制过来。
        let deadline = ContinuousClock.now + .milliseconds(40)
        func folder(in element: AXUIElement, depth: Int) -> String? {
            guard ContinuousClock.now < deadline else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.025)
            if let reference: URL = element.value(kAXURLAttribute), reference.isFileURL,
               let item = (reference as NSURL).filePathURL {
                let parent = item.deletingLastPathComponent()
                if parent.lastPathComponent == title { return parent.standardizedFileURL.path }
                if column && item.hasDirectoryPath && item.lastPathComponent == title { return item.standardizedFileURL.path }
            }
            var children: CFArray?
            guard depth < 4, AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString,
                                                            0, 3, &children) == .success else { return nil }
            for child in children as? [AXUIElement] ?? [] {
                if let path = folder(in: child, depth: depth + 1) { return path }
            }
            return nil
        }
        return Self(path: folder(in: view, depth: 0), title: title, windowID: windowID)
    }

    /// 访达的空文件夹有时没有 AXDocument。通过访达公开的脚本字典读取指定窗口的 target.URL。
    /// 后台预读只用已有授权；用户在面板明确选择这条目录后才允许系统询问。
    static func windowURL(_ id: CGWindowID, requestPermission: Bool) throws -> URL? {
        let finder = NSAppleEventDescriptor(bundleIdentifier: AppCatalog.finder)
        let eventClass = UInt32(kAECoreSuite), getData = UInt32(kAEGetData)
        let status = AEDeterminePermissionToAutomateTarget(finder.aeDesc, eventClass, getData, requestPermission)
        guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }

        func object(_ kind: OSType, form: Int, key: NSAppleEventDescriptor,
                    in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
            let record = NSAppleEventDescriptor.record()
            record.setDescriptor(.init(typeCode: kind), forKeyword: UInt32(keyAEDesiredClass))
            record.setDescriptor(.init(enumCode: UInt32(form)), forKeyword: UInt32(keyAEKeyForm))
            record.setDescriptor(key, forKeyword: UInt32(keyAEKeyData))
            record.setDescriptor(container, forKeyword: UInt32(keyAEContainer))
            return record.coerce(toDescriptorType: UInt32(typeObjectSpecifier))
        }
        // fvtg = Finder window 的 target，pURL = 所指项目的 URL。
        guard let window = object(cWindow, form: formUniqueID, key: .init(int32: Int32(bitPattern: id)), in: .null()),
              let target = object(cProperty, form: formPropertyID, key: .init(typeCode: 0x66767467), in: window),
              let location = object(cProperty, form: formPropertyID, key: .init(typeCode: 0x7055524c), in: target) else { return nil }
        let event = NSAppleEventDescriptor(eventClass: eventClass, eventID: getData, targetDescriptor: finder,
                                           returnID: Int16(kAutoGenerateReturnID), transactionID: Int32(kAnyTransactionID))
        event.setParam(location, forKeyword: UInt32(keyDirectObject))
        let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
        guard let string = reply.paramDescriptor(forKeyword: UInt32(keyDirectObject))?.stringValue,
              let url = URL(string: string), url.isFileURL else { return nil }
        return url
    }
}
