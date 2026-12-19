# AGENTS.md

Mac顺（MacShun）是 macOS 14+ 菜单栏应用（SwiftPM，Swift 5 语言模式，AppKit + SwiftUI），仅需 Xcode Command Line Tools 即可编译。

## 仓库边界

- 当前仓库是 Mac顺 客户端主仓；`gleaning-web/` 是列入根 `.gitignore` 的独立子仓库（`github.com/LingCore/gleaning-web`），改动网站或发布服务时进入该目录并独立提交。
- `macshun-资料/`（已由 `.git/info/exclude` 忽略）是早期调研归档，仅作背景参考，不作为当前规格或编码约束。

## 自主执行与确认边界

- **可直接完成**：读写代码、文档与 `Resources/en.lproj/Localizable.strings`；本地编译、运行验收脚本与 `gleaning-web/` 检查。
- **本机实测**：用户已授权每次客户端改动在对应检查通过后，直接运行 `scripts/build-app.sh --install` 替换并启动 `/Applications/Mac顺.app`，并用 `scripts/check.sh --verify-install` 确认安装包哈希与运行进程路径来自安装目录。
- **须先确认（同时由 `.agents/hooks.json` 与 `.claude/settings.json` 硬拦截）**：`scripts/release.sh --publish`、`gh release`、`git push`、部署或修改 `/opt/gleaning` 生产服务器、清理用户未提交改动，以及修改验收脚本/钩子本身。
- **完成标准**：按改动范围跑通验证（非平凡改动交付前派独立只读 `research` 子代理对照 [REVIEW.md](REVIEW.md) 审一轮 diff），不必为小改动补写冗余测试。

## 验证命令

```bash
scripts/check.sh                  # 增量门禁（静态不变量 + l10n + 单测 + 卫生检查）
scripts/check.sh --fast           # 快速门禁（静态不变量 + l10n + 卫生检查，跳过单测）
scripts/check.sh --all            # 全量门禁（与 CI 一致）
scripts/check.sh --verify-install # 核对 /Applications/Mac顺.app 与 build 产物及运行进程一致
scripts/test.sh --filter <Suite>  # 定向单元测试（按改动模块选择）
scripts/build-app.sh --install    # 签名打包、替换安装并启动供用户实测
```

真机交互自测（会模拟键鼠输入并短暂重启开发版）的触发条件与流程见 [.agents/skills/verify/SKILL.md](.agents/skills/verify/SKILL.md)。改动 `gleaning-web/` 时见 [gleaning-web/AGENTS.md](gleaning-web/AGENTS.md)。

## 代码看不出的关键约定

- **并发与主线程隔离**：`EventTapService` 运行在独立线程，与主线程/界面共享的状态须用 `Locked` 包装；AppKit 与 Text Input Sources 调用仅可在主线程执行，否则会导致竞态崩溃或卡死全局输入。
- **仅靠 CLT 编译**：SwiftUI 视图不使用 `@State`（仅装 Command Line Tools 时缺少 Swift 宏插件，沿用 `@StateObject` / `@ObservedObject` / `Binding`）；由 `scripts/check.sh` 静态门禁强制检查。
- **签名与身份不可漂移**：保留 Bundle ID（`io.github.lingcore.winshun`）与开发证书名（`WinShun Development`），改名会破坏用户已授予的辅助功能/屏幕录制权限以及原地自动更新签名校验；由 `scripts/check.sh` 断言检查。
- **许可证与第三方登记**：Swift 源文件首行保留 `// SPDX-License-Identifier: MIT`（由 `scripts/check.sh` 检查）；新增第三方代码须同步登记到 `THIRD_PARTY_NOTICES.md`（`scripts/build-app.sh` 会打入 `.app`）。
- **双语版本说明格式**：`docs/release-notes/v<版本>.md` 须保持 `Updater.swift` 与 `scripts/release.sh` 解析依赖的结构（开头中英文摘要，其后 `## 新功能 · What's new` 下每条 `- emoji 中文` 接缩进英文）。

## 按需查阅

- `docs/architecture.md`（模块划分与并发约束）· `docs/requirements.md`（产品需求）· `README.md`（用户说明与权限说明）· [REVIEW.md](REVIEW.md)（独立代码评审规范）
