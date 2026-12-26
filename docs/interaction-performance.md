# 离屏交互性能复测

`Tools/InteractionBench.swift` 使用合成文件名、文字、像素和独立命名的剪贴板。在临时目录替换程序入口，保留生产实现与优化级别。测试面板禁止激活，放在屏幕外，直接驱动模型和滚动视图。基线版本为 `38bfe9d`。

## 复现

在仓库根目录使用 Bash 运行以下命令。基线和当前版本各执行一次。不要在构建或索引等重负载期间比较结果。

```bash
set -eu
work=$(mktemp -d)
for version in 38bfe9d HEAD; do
    target="$work/$version"
    mkdir -p "$target/Tests/MacShunTests"
    touch "$target/Tests/MacShunTests/Empty.swift"
    git archive "$version" Package.swift Sources | tar -x -C "$target"
    cp Tools/InteractionBench.swift "$target/Sources/MacShun/App/MacShunMain.swift"
    (
        cd "$target"
        if [ "$version" = HEAD ]; then
            swift build -c release -j 5 -Xswiftc -DOPTIMIZED_PROBE
        else
            swift build -c release -j 5
        fi
        SWIFT_DETERMINISTIC_HASHING=1 "$(swift build -c release --show-bin-path)/MacShun"
    ) > "$work/$version.txt"
    cat "$work/$version.txt"
done
```

## 指标

- 剪贴板历史包含 200 或 1,000 条约 120 字的文本。冷查询每次创建已加载数据的独立存储，单字拼音表在进程内共享。输入与布局在真实 AppKit 面板上交替查询「计划」和 `jh`，每次均命中 1,000 条。计时包含等待新一轮结果和强制布局。
- 滚动测试在面板内往返 120 步，每步 105 点。随后主屏显示链接每 10 次回调改变一次查询，其余回调滚动列表。记录 120 个主线程回调间隔。P95 取排序后第 114 个间隔。该值会受屏幕刷新率、电源策略和系统负载影响，不能直接推算合成器实际呈现的帧率。
- 截图使用浅底和彩色矩形。分别测圆角渲染、无损 PNG 编码、向独立剪贴板声明图片和声明后马上读取完整 PNG。贴图准备只计构造图片对象，窗口合成、真实屏幕冻结和第三方应用处理均不计时。实际截图启动耗时可从现有 `capture.ready` 日志的 `freezeMs` 和 `totalMs` 查看。
- 搜索基于 5,000 个目录、每个 100 个文件的内存索引，10% 为 PDF。未缓存查询检验匹配与排名，回访查询检验连续输入、退格和重复筛选。前缀序列为 `report-32 → report-321 → report-3210 → report-321 → report-32`。不计磁盘元数据读取、索引构建、全文检索及图标渲染。
- 单位为毫秒。短样本的 P95 可能等于最大值，观察交互尾延迟优先使用 120 步数据。四舍五入显示的 0.00 只意味着低于计时显示精度。
