// SPDX-License-Identifier: MIT

import AppKit

struct CapturePinGroups: Codable {
    struct Group: Codable {
        let id: UUID
        var name: String
    }

    // 默认组固定存在。active 为 nil 时显示全部组，新图归默认组。
    static let base = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    private(set) var custom: [Group] = []
    private(set) var active: UUID?
    var target: UUID { active ?? Self.base }
    var groups: [Group] { [Group(id: Self.base, name: L("默认分组"))] + custom }

    func isVisible(_ id: UUID) -> Bool { active == nil || active == id }

    mutating func select(_ id: UUID?) {
        active = groups.contains { $0.id == id } ? id : nil
    }

    mutating func cycle() {
        let list = groups
        let i = list.firstIndex { $0.id == active } ?? -1
        active = list[(i + 1) % list.count].id
    }

    mutating func save(name: String, replacing id: UUID? = nil) -> UUID? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 32, trimmed.rangeOfCharacter(from: .controlCharacters) == nil,
              trimmed.caseInsensitiveCompare(L("全部分组")) != .orderedSame,
              !groups.contains(where: { $0.id != id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return nil }
        if let id {
            guard let index = custom.firstIndex(where: { $0.id == id }) else { return nil }
            custom[index].name = trimmed
            return id
        }
        guard custom.count < 20 else { return nil }
        let item = Group(id: UUID(), name: trimmed)
        custom.append(item)
        return item.id
    }

    mutating func remove(_ id: UUID) {
        custom.removeAll { $0.id == id }
        if active == id { active = Self.base }
    }
}

@MainActor
extension ScreenPins {
    func groupMenu(for pin: ScreenPinPanel? = nil) -> NSMenuItem {
        let parent = NSMenuItem(title: L("贴图分组"), action: nil, keyEquivalent: "")
        parent.image = NSImage(systemSymbolName: "rectangle.3.group", accessibilityDescription: nil)
        let menu = NSMenu()
        parent.submenu = menu
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let sub = NSMenu()
            item.submenu = sub
            menu.addItem(item)
            return sub
        }
        let all = ActionMenuItem(L("全部分组")) { [weak self] in self?.selectGroup(nil) }
        all.state = groups.active == nil ? .on : .off
        menu.addItem(all)
        for group in groups.groups {
            let count = windows.filter { $0.groupID == group.id }.count
            let item = ActionMenuItem("\(group.name)  (\(count))") { [weak self] in self?.selectGroup(group.id) }
            item.state = groups.active == group.id ? .on : .off
            menu.addItem(item)
        }
        if !groups.custom.isEmpty {
            menu.addItem(ActionMenuItem(L("下一分组（G）")) { [weak self] in self?.cycleGroup() })
        }
        menu.addItem(.separator())
        if let pin, !groups.custom.isEmpty {
            let move = submenu(L("移至分组"))
            for group in groups.groups {
                let item = ActionMenuItem(group.name) { [weak self, weak pin] in
                    if let pin { self?.move(pin, to: group.id) }
                }
                item.state = pin.groupID == group.id ? .on : .off
                move.addItem(item)
            }
        }
        if groups.custom.count < 20 {
            menu.addItem(ActionMenuItem(L("新建分组…"), symbol: "plus") { [weak self, weak pin] in self?.promptGroup(pin: pin) })
        }
        if !groups.custom.isEmpty {
            let rename = submenu(L("重命名分组"))
            let remove = submenu(L("删除分组"))
            for group in groups.custom {
                rename.addItem(ActionMenuItem(group.name) { [weak self] in self?.promptGroup(group: group) })
                remove.addItem(ActionMenuItem(group.name) { [weak self] in
                    let alert = NSAlert()
                    alert.messageText = L("删除分组“%@”？", group.name)
                    alert.informativeText = L("组内贴图会移到默认分组。")
                    alert.addButton(withTitle: L("删除"))
                    alert.addButton(withTitle: L("取消"))
                    NSApp.activate()
                    if alert.runModal() == .alertFirstButtonReturn { self?.deleteGroup(group.id) }
                })
            }
        }
        return parent
    }

    private func promptGroup(group: CapturePinGroups.Group? = nil, pin: ScreenPinPanel? = nil) {
        let alert = NSAlert()
        alert.messageText = group == nil ? L("新建分组") : L("重命名分组")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = group?.name ?? ""
        input.placeholderString = L("分组名称（最多 32 个字符）")
        alert.accessoryView = input
        alert.addButton(withTitle: L("确定"))
        alert.addButton(withTitle: L("取消"))
        alert.window.initialFirstResponder = input
        NSApp.activate()
        while alert.runModal() == .alertFirstButtonReturn {
            if let id = saveGroup(input.stringValue, replacing: group?.id) {
                if group == nil {
                    if let pin { move(pin, to: id) }
                    selectGroup(id)
                }
                return
            }
            alert.informativeText = L("请输入不重复的分组名称，最多 32 个字符。")
        }
    }
}
