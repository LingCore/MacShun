// SPDX-License-Identifier: MIT
// 只在临时副本替换 App/MacShunMain.swift 后做 Release 构建，见 docs/interaction-performance.md。
import AppKit
import SwiftUI

@main enum Probe {
  @MainActor static func measure(_ name: String, _ n: Int = 15, _ body: () -> Int) {
    var times = [Double]()
    var last = 0
    for _ in 0..<n {
      let start = DispatchTime.now().uptimeNanoseconds
      last = body()
      times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
    }
    let sorted = times.sorted()
    print(
      name, "n", n, "result", last,
      String(
        format: "first %.2f med %.2f p95 %.2f max %.2f", times[0], sorted[n / 2],
        sorted[Int(ceil(Double(n) * 0.95)) - 1], sorted.last!))
    fflush(stdout)
  }
  @MainActor static func main() throws {
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.prohibited)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    let scrollOnly = CommandLine.arguments.contains("--scroll-only")
    for count in scrollOnly ? [1000] : [200, 1000] {
      let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      var rows: [ClipboardItem] = []
      for i in 0..<count {
        let d = Date(timeIntervalSince1970: Double(1_700_000_000 + i))
        let t =
          String(repeating: "项目计划第\(i)期，周四交付。请确认需求范围和测试时间。 ", count: 4)
          + (i % 10 == 0 ? "合同编号" : "记录")
        rows.append(
          ClipboardItem(
            id: UUID(), kind: .text, text: t, extraFiles: [:], fingerprint: "\(i)", created: d,
            lastUsed: d, pinned: false))
      }
      print("clip length", rows.last!.text!.count)
      let encoder = JSONEncoder()
      encoder.dateEncodingStrategy = .iso8601
      try encoder.encode(rows).write(to: dir.appendingPathComponent("history.json"))
      let store = ClipboardStore(directory: dir)
      precondition(store.items.count == count)
      if scrollOnly {
        try panelTest(store, board)
        return
      }
      for q in ["", "合同", "htbh", "zzz"] {
        measure("clip \(count) \(q)") { store.search(q).count }
      }
      var stores = (0..<7).map { _ in ClipboardStore(directory: dir) }
      stores.forEach { _ = $0.sortedItems }
      measure("clip \(count) cold htbh", 7) { stores.removeLast().search("htbh").count }
      if count == 1000 { try panelTest(store, board) }
    }
    for w in [1280, 1920, 3840] {
      let h = w * 9 / 16
      let ctx = CGContext(
        data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
      let r = CGRect(x: 0, y: 0, width: w, height: h)
      ctx.setFillColor(CGColor(gray: 0.95, alpha: 1))
      ctx.fill(r)
      for y in stride(from: 0, to: h, by: 24) {
        for x in stride(from: 0, to: w, by: 128) {
          ctx.setFillColor(
            CGColor(red: Double(x % 233) / 233, green: Double(y % 197) / 197, blue: 0.55, alpha: 1))
          ctx.fill(CGRect(x: x, y: y, width: 20 + ((x + y) % 105), height: 12))
        }
      }
      let photo = CaptureImage(image: ctx.makeImage()!, size: r.size)
      let raw = photo.render(r, marks: [])!
      measure("render rounded \(w)") { photo.render(r, marks: [], cornerRadius: 12)!.width }
      measure("png \(w)") { CaptureImage.pngData(raw)!.count }
      if w == 3840 {
        let clipboard = CaptureClipboard(pasteboard: board)
        measure("copy offer 4K", 11) {
          #if OPTIMIZED_PROBE
            let ok = clipboard.copy(PreparedPNG(raw))
          #else
            let ok = clipboard.copy(CaptureImage.pngData(raw)!)
          #endif
          return ok ? 1 : 0
        }
        measure("copy + immediate read 4K", 11) {
          #if OPTIMIZED_PROBE
            precondition(clipboard.copy(PreparedPNG(raw)))
          #else
            precondition(clipboard.copy(CaptureImage.pngData(raw)!))
          #endif
          return board.data(forType: .png)!.count
        }
        measure("pin prepare 4K", 11) {
          #if OPTIMIZED_PROBE
            let pin = PinPicture(cgImage: raw)
          #else
            let pin = PinPicture(cgImage: raw, png: CaptureImage.pngData(raw)!)!
          #endif
          return pin.cgImage.width
        }
      }
    }
    var folders = IndexedFolders()
    for i in 0..<5000 {
      var entries: [FileEntry] = []
      for j in 0..<100 {
        let stem = [
          "asset", "draft", "report", "image", "design", "sample", "合同", "计划", "record", "index",
        ][j % 10]
        let ext = j % 10 == 2 ? "pdf" : "txt"
        entries.append(
          FileEntry(name: "\(stem)-\(i)-\(j).\(ext)", isDirectory: false, isPackage: false))
      }
      folders["/synthetic/project-\(i)"] = FolderEntries(entries)
    }
    print("files", folders.fileCount)
    for (q, limit) in [
      ("report-3210", 61), ("report", 61), ("report", 121), ("report", 601), ("合同", 61), ("ht", 61),
      (".pdf", 61), ("ext:pdf", 61), ("report 3210", 61),
    ] {
      let request = FileNameSearch(query: .init(q), limit: limit, boosts: [:], preferredFolder: nil)
      let cancel = Locked(false)
      measure("search \(q) \(limit)", 11) {
        request.run(in: folders, isCancelled: cancel.get)!.results.count
      }
    }
    for limit in [61, 121, 601] {
      let request = FileNameSearch(
        query: .init("ext:pdf"), limit: limit, boosts: [:], preferredFolder: nil)
      measure("ext:pdf rank \(limit)", 11) {
        request.run(in: folders, isCancelled: { false })!.results.count
      }
    }
    #if OPTIMIZED_PROBE
      let cache = FileNameCache()
    #endif
    for pattern in [
      ["report-32", "report-321", "report-3210", "report-321", "report-32"], ["ext:pdf"],
    ] {
      #if OPTIMIZED_PROBE
        measure("uncached " + pattern.first!, 15) {
          pattern.reduce(0) { hits, text in
            let search = FileNameSearch(
              query: .init(text), limit: 61, boosts: [:], preferredFolder: nil)
            return hits + search.run(in: folders, isCancelled: { false })!.results.count
          }
        }
      #endif
      measure("revisit " + pattern.first!, 15) {
        var hits = 0
        for text in pattern {
          let request = FileNameSearch(
            query: .init(text), limit: 61, boosts: [:], preferredFolder: nil)
          #if OPTIMIZED_PROBE
            hits += request.run(in: folders, cache: cache, isCancelled: { false })!.results.count
          #else
            hits += request.run(in: folders, isCancelled: { false })!.results.count
          #endif
        }
        return hits
      }
    }
  }

  @MainActor static func panelTest(_ store: ClipboardStore, _ board: NSPasteboard) throws {
    let model = ClipboardPanelModel(store: store, pasteboard: board)
    model.prepareForShow()
    let panel = ClipboardPanel()
    panel.allowKey = false
    let host = NSHostingView(rootView: ClipboardPanelView(model: model))
    host.sizingOptions = []
    host.safeAreaRegions = []
    panel.contentView = host
    panel.setFrame(CGRect(x: -9000, y: 0, width: 480, height: 520), display: false)
    panel.orderFrontRegardless()
    defer { panel.orderOut(nil) }
    func settle() {
      RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.035))
      host.layoutSubtreeIfNeeded()
    }
    func scrollView(_ view: NSView) -> ClipboardHistoryScrollView? {
      if let scroll = view as? ClipboardHistoryScrollView { return scroll }
      for child in view.subviews { if let found = scrollView(child) { return found } }
      return nil
    }
    settle()
    var index = 0
    measure("panel query + layout", 25) {
      index += 1
      model.query = index.isMultiple(of: 2) ? "计划" : "jh"
      #if OPTIMIZED_PROBE
        let deadline = Date(timeIntervalSinceNow: 3)
        while model.searchPending && Date() < deadline {
          RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.0005))
        }
        precondition(!model.searchPending)
      #endif
      host.layoutSubtreeIfNeeded()
      precondition(model.results.count == 1000)
      return model.results.count
    }
    settle()
    let scroll = scrollView(host)!
    let clip = scroll.contentView
    index = 0
    measure("scroll + layout", 120) {
      index += 1
      clip.scroll(to: CGPoint(x: 0, y: CGFloat(index <= 60 ? index : 120 - index) * 105))
      scroll.reflectScrolledClipView(clip)
      host.layoutSubtreeIfNeeded()
      return Int(clip.bounds.origin.y)
    }
    settle()
    guard let screen = NSScreen.main else { return }
    if CommandLine.arguments.contains("--scroll-only") {
      for amplitude in [6, 16] {
        index = 0
        measure("reverse x240 span \(amplitude)", 192) {
          index += 1
          let phase = index % (2 * amplitude)
          let y = min(phase, 2 * amplitude - phase) * 240
          clip.scroll(to: CGPoint(x: 0, y: y))
          scroll.reflectScrolledClipView(clip)
          host.layoutSubtreeIfNeeded()
          return Int(clip.bounds.origin.y)
        }
        settle()
      }
    }
    func sample(_ name: String, advance: @escaping (Int) -> Void) {
      let sampler = DisplaySamples()
      sampler.advance = advance
      let link = screen.displayLink(target: sampler, selector: #selector(DisplaySamples.tick(_:)))
      link.add(to: .main, forMode: .common)
      let deadline = Date(timeIntervalSinceNow: 12)
      while sampler.gaps.count < 120 && Date() < deadline {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.005))
      }
      link.invalidate()
      let gaps = sampler.gaps.sorted()
      precondition(gaps.count >= 120)
      print(
        name, "n", gaps.count, "median", gaps[gaps.count / 2], "p95",
        gaps[Int(ceil(Double(gaps.count) * 0.95)) - 1], "max", gaps.last!, "over 33 ms",
        gaps.filter { $0 > 33 }.count)
    }
    sample("display callback ms") { step in
      if step % 10 == 0 {
        model.query = step.isMultiple(of: 20) ? "计划" : "jh"
      } else {
        clip.scroll(to: CGPoint(x: 0, y: CGFloat(step % 10) * 105))
        scroll.reflectScrolledClipView(clip)
      }
      host.layoutSubtreeIfNeeded()
    }
    if CommandLine.arguments.contains("--scroll-only") {
      settle()
      sample("rapid reversals ms") { step in
        let phase = step % 16
        clip.scroll(to: CGPoint(x: 0, y: min(phase, 16 - phase) * 240))
        scroll.reflectScrolledClipView(clip)
        host.layoutSubtreeIfNeeded()
      }
      settle()
      let terms = ["项", "项目", "项目计", "项目计划", "xm", "xmj", "xmjh", "x", "合同", "ht"]
      sample("typing + reversals ms") { step in
        if step % 6 == 0 { model.query = terms[(step / 6) % terms.count] }
        let phase = step % 14
        clip.scroll(to: CGPoint(x: 0, y: min(phase, 14 - phase) * 220))
        scroll.reflectScrolledClipView(clip)
        host.layoutSubtreeIfNeeded()
      }
      settle()
      precondition(!model.rowState.visibleIDs.isEmpty)
    }
  }
}

// 测量面板更新期间主线程接收真实刷新回调的间隔，不代表合成器实际呈现的帧率。
@MainActor private final class DisplaySamples: NSObject {
  var advance: (Int) -> Void = { _ in }
  var gaps = [Double]()
  private var last: Double?
  @objc func tick(_ link: CADisplayLink) {
    guard gaps.count < 120 else { return }
    let now = CACurrentMediaTime()
    if let last { gaps.append((now - last) * 1000) }
    last = now
    advance(gaps.count)
  }
}
