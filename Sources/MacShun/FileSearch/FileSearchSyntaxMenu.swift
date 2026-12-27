// SPDX-License-Identifier: MIT

import AppKit

/// 开菜单时才构造示例。插入的是可继续编辑的普通查询，不会改变持久筛选或历史记录。
@MainActor
extension FileSearchModel {
    func syntaxMenu() -> NSMenu {
        let menu = NSMenu(title: L("搜索语法"))
        let hasQuery = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        func section(_ title: String) {
            if menu.numberOfItems > 0 { menu.addItem(.separator()) }
            menu.addItem(.sectionHeader(title: title))
        }
        func example(_ text: String, _ meaning: String) {
            let title = text + "    " + meaning
            let item = ActionMenuItem(title) { [weak self] in
                guard let self else { return }
                let separator = self.query.isEmpty || self.query.last?.isWhitespace == true ? "" : " "
                self.query += separator + text
                self.focusSearch()
            }
            let label = NSMutableAttributedString(string: title)
            label.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium),
                               range: NSRange(location: 0, length: text.utf16.count))
            item.attributedTitle = label
            menu.addItem(item)
        }
        section(hasQuery ? L("点选后追加到搜索词") : L("点选示例，试试搜索"))
        example(L("“年度 报告”"), L("按短语查找"))
        example(hasQuery ? L("| 总结") : L("报告 | 总结"), L("满足任一条件"))
        example(L("!草稿"), L("排除名称中的词"))
        section(L("按名称筛选"))
        example("^IMG", L("名称开头"))
        example(".md$", L("名称结尾"))
        example("^README.md$", L("完整名称"))
        example("fz:rpt", L("按顺序跳字，匹配 Report"))
        example(L("报告?.*"), L("问号匹配一个字，星号匹配任意长度"))
        section(L("按类型筛选"))
        example("ext:pdf,docx", L("指定扩展名"))
        if effectiveScope != .contents {
            example(":folder", L("只看文件夹"))
            example(":apps", L("只看应用"))
            example(":pictures,videos", L("图片或视频"))
        }
        section(L("按修改时间和大小筛选"))
        example("dm:7d", L("最近 7 天"))
        example("dm:thismonth", L("本月"))
        example("dm:2026-01..2026-03", L("指定月份范围"))
        example("size:>10mb", L("大于 10 MB"))
        example("size:1mb..5mb", L("指定大小范围"))
        if !inFileDialog { section(L("列表中按住 ⌥ 查看编号，按 ⌥1–9 打开")) }
        return menu
    }
}
