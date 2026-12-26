// SPDX-License-Identifier: MIT

import SwiftUI

enum DialogFolderSource {
    case finder, clipboard, pinned, recent

    var title: String {
        switch self {
        case .finder: L("访达当前目录")
        case .clipboard: L("剪贴板路径")
        case .pinned: L("常用项目夹")
        case .recent: L("最近前往")
        }
    }
}

struct PinnedFolderRow: View {
    let name: String
    let path: String?
    var keyword: String? = nil
    var source: DialogFolderSource? = nil
    var finderAccessDenied = false
    let selected: Bool
    let expanded: Bool
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HoverReader { hovering in
                let iconSize = FileSearchRowStyle.iconSize(expanded: expanded)
                HStack(spacing: FileSearchRowStyle.spacing) {
                    Image(systemName: "folder.fill")
                        .font(.system(size: expanded ? 15 : 19))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: iconSize, height: iconSize)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(name).font(.system(size: 14)).truncationMode(.middle)
                        if let path {
                            Text(((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                                .font(.system(size: 11)).foregroundStyle(.secondary).truncationMode(.head)
                        } else {
                            Text(finderAccessDenied ? L("需要访达授权，也可输入目录名称") : L("读取访达窗口的位置"))
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                    }
                    .lineLimit(1)
                    .layoutPriority(1)
                    Spacer(minLength: 8)
                    if let keyword {
                        Text(keyword).font(.system(.caption, design: .monospaced))
                            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                            .frame(maxWidth: 108, alignment: .trailing)
                    }
                    if let source {
                        Text(source.title).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Image(systemName: "pin.fill").font(.caption).foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                }
                .modifier(FileSearchRowStyle(expanded: expanded, selected: selected, hovering: hovering))
            }
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(path ?? (finderAccessDenied ? L("可在系统设置的“隐私与安全性 › 自动化”中允许访问访达，也可以直接搜索目录。")
                                          : L("读取访达窗口的位置")))
    }
}
