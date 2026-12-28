// SPDX-License-Identifier: MIT

import AppKit
import Darwin
import Foundation
import Testing
@testable import MacShun

@Suite("性能监控")
struct PerformanceTests {
    @Test func cpuUsesIntervalInsteadOfLifetime() throws {
        let previous = CPUCounters(user: 500, system: 200, idle: 1000, nice: 10)
        let current = CPUCounters(user: 510, system: 205, idle: 1060, nice: 15)
        #expect(try #require(current.usage(since: previous)) == 25)
        #expect(previous.usage(since: previous) == nil)
    }

    @Test func cpuCounterWrap() throws {
        let previous = CPUCounters(user: .max - 4, system: 0, idle: 0, nice: 0)
        let current = CPUCounters(user: 5, system: 0, idle: 30, nice: 0)
        #expect(try #require(current.usage(since: previous)) == 25)
    }

    @Test func memoryExcludesReclaimableCache() throws {
        let usage = try #require(MemoryUsage.calculate(total: 1000, pageSize: 10, active: 20, inactive: 15,
                                                       speculative: 5, wired: 10, compressed: 5, purgeable: 4, external: 6))
        #expect(usage.used == 450)
        #expect(usage.percent == 45)
        #expect(MemoryUsage.calculate(total: 0, pageSize: 10, active: 0, inactive: 0,
                                     speculative: 0, wired: 0, compressed: 0, purgeable: 0, external: 0) == nil)
    }

    @Test func memoryHandlesInconsistentCountersWithoutOverflow() throws {
        let over = try #require(MemoryUsage.calculate(total: 1000, pageSize: 16384, active: .max, inactive: .max,
                                                      speculative: .max, wired: .max, compressed: .max, purgeable: 0, external: 0))
        let under = try #require(MemoryUsage.calculate(total: 1000, pageSize: 16384, active: 0, inactive: 0,
                                                       speculative: 0, wired: 0, compressed: 0, purgeable: .max, external: .max))
        #expect(over.percent == 100)
        #expect(under.percent == 0)
    }

    @Test func gpuDistinguishesIdleFromUnavailable() {
        #expect(SystemMetricsSampler.gpuUsage(["Device Utilization %": 0]) == 0)
        #expect(SystemMetricsSampler.gpuUsage([:]) == nil)
        #expect(SystemMetricsSampler.gpuUsage(["Renderer Utilization %": 10]) == nil)
        #expect(SystemMetricsSampler.gpuUsage(["Device Utilization %": -1, "GPU Activity(%)": 23]) == 23)
        #expect(SystemMetricsSampler.gpuUsage(["Device Utilization %": Double.nan]) == nil)
        #expect(SystemMetricsSampler.gpuUsage(["GPU Activity(%)": 101]) == nil)
    }

    @Test func cpuBaselineIsPendingRatherThanUnavailable() {
        let snapshot = PerformanceSnapshot(sampledAt: Date(), cpuPending: true)
        #expect(snapshot.text(.cpu) == L("正在读取…"))
        #expect(snapshot.text(.cpu, compact: true) == "—")
        #expect(snapshot.text(.gpu) == L("暂不可用"))
    }

    @Test func smcABIMatchesKernelProtocol() {
        #expect(MemoryLayout<SMCReadPacket>.stride == 80)
        #expect(MemoryLayout<SMCReadPacket>.offset(of: \.info) == 28)
        #expect(MemoryLayout<SMCReadPacket>.offset(of: \.command) == 42)
        #expect(MemoryLayout<SMCReadPacket>.offset(of: \.bytes) == 48)
    }

    @Test func smcDecodesBothTemperatureFormats() {
        #expect(ChipTemperatureReader.decode(type: ChipTemperatureReader.code("sp78"), bytes: [42, 128]) == 42.5)
        let bits = Float(54.25).bitPattern
        let bytes = (0..<4).map { UInt8(truncatingIfNeeded: bits >> ($0 * 8)) }
        #expect(ChipTemperatureReader.decode(type: ChipTemperatureReader.code("flt "), bytes: bytes) == 54.25)
    }

    @Test func fanRPMUsesTheSMCEncodingAndPreservesZero() {
        func rpm(_ type: String, _ bytes: [UInt8]) -> Int? {
            bytes.withUnsafeBytes { ChipTemperatureReader.decodeFanRPM(type: ChipTemperatureReader.code(type), bytes: $0) }
        }
        #expect(rpm("fpe2", [0x13, 0x88]) == 1250)
        #expect(rpm("fpe2", [0, 0]) == 0)
        let bits = Float(1002.4).bitPattern
        #expect(rpm("flt ", (0..<4).map { UInt8(truncatingIfNeeded: bits >> (8 * $0)) }) == 1002)
        #expect(rpm("flt ", [0, 0, 192, 127]) == nil)
        #expect(rpm("fpe2", [0]) == nil)
        #expect(rpm("sp78", [0, 0]) == nil)
    }

    @Test @MainActor func dashboardSamplesOnlyWhileRequestedWhenBarMetricsAreOff() async throws {
        var config = PerformanceConfig()
        config.cpu = false
        config.memory = false
        let monitor = PerformanceMonitor()
        defer { monitor.stop() }
        monitor.apply(config)
        #expect(monitor.snapshot.sampledAt == nil)
        monitor.setMenuVisible(true)
        let deadline = ContinuousClock.now + .seconds(3)
        while !monitor.snapshot.sampledForMenu, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(monitor.snapshot.sampledForMenu)
        monitor.setMenuVisible(false)
        #expect(monitor.snapshot.sampledAt == nil)
        config.enabled = false
        monitor.apply(config)
        monitor.setMenuVisible(true)
        try await Task.sleep(for: .milliseconds(500))
        #expect(monitor.snapshot.sampledAt == nil)
    }

    @Test func intelTemperatureUsesDirectReadingsBeforeVirtualTemperature() {
        let keys = ChipTemperatureReader.sensorKeys(forCPU: "Intel(R) Core(TM) i5 CPU")
        func readings(_ values: [String: Double]) -> [(key: String, value: Double)] {
            ChipTemperatureReader.chipReadings(from: keys) { values[$0] }
        }
        let sample = readings(["TC1C": 46, "TC2C": 49, "TCGC": 42, "TC0E": 98, "TC0F": 101, "Tp0P": 101])
        #expect(sample.map(\.value).max() == 49)
        let hotKeys = ChipTemperatureReader.selectHotKeys(from: sample)
        #expect(hotKeys == ["TC2C", "TC1C", "TCGC"])
        let next = ChipTemperatureReader.chipReadings(from: hotKeys) { $0 == "TCGC" ? 101 : 49 }
        #expect(next.map(\.value).max() == 101)
        #expect(readings(["TC1C": 101, "TC0E": 55]).first?.value == 101)
        #expect(readings(["TC1C": 49, "TCGC": 101]).map(\.value).max() == 101)
        #expect(readings(["TCGC": 43, "TC0E": 58]).map(\.value).max() == 58)
        #expect(readings(["TC0F": 101, "Tp0T": 101]).isEmpty)
    }

    @Test func temperatureKeysAreSpecificToTheChip() {
        for brand in ["Intel(R)", "Apple M1", "Apple M2 Ultra", "Apple M3", "Apple M4", "Apple M4 Pro",
                      "Apple M5 Max", "Apple M6", "Apple A18 Pro"] {
            let keys = ChipTemperatureReader.sensorKeys(forCPU: brand)
            #expect(!keys.isEmpty && keys.allSatisfy { $0.utf8.count == 4 })
            #expect(Set(keys).count == keys.count)
            #expect(!keys.contains("TB0T"))
        }
        #expect(ChipTemperatureReader.sensorKeys(forCPU: "Apple M4").contains("Tg0G"))
        #expect(!ChipTemperatureReader.sensorKeys(forCPU: "Apple M4 Max").contains("Tg0G"))
        #expect(ChipTemperatureReader.sensorKeys(forCPU: "Apple M4 Max").contains("Tg1U"))
        #expect(!ChipTemperatureReader.sensorKeys(forCPU: "Apple M5 Max").contains("Tf04"))
        #expect(ChipTemperatureReader.sensorKeys(forCPU: "Apple M10").isEmpty)
        #expect(ChipTemperatureReader.sensorKeys(forCPU: "").isEmpty)
    }

    @Test func smcRejectsInvalidTemperatures() {
        let type = ChipTemperatureReader.code("sp78")
        #expect(ChipTemperatureReader.decode(type: type, bytes: [0, 0]) == nil)
        #expect(ChipTemperatureReader.decode(type: type, bytes: [255, 0]) == nil)
        #expect(ChipTemperatureReader.decode(type: type, bytes: [42]) == nil)
        #expect(ChipTemperatureReader.decode(type: ChipTemperatureReader.code("flt "), bytes: [0, 0, 192, 127]) == nil)
        #expect(ChipTemperatureReader.decode(type: ChipTemperatureReader.code("ui16"), bytes: [42, 0]) == nil)
        #expect(ChipTemperatureReader.sensorKeys.allSatisfy { $0.utf8.count == 4 })
        #expect(Set(ChipTemperatureReader.sensorKeys).count == ChipTemperatureReader.sensorKeys.count)
        #expect(!ChipTemperatureReader.sensorKeys.contains("TB0T")) // 不以电池温度冒充芯片温度
    }

    private static func allMetricsConfig(
        style: PerformanceMenuBarStyle = .text,
        combineProcessors: Bool = true,
        includeNetwork: Bool = false
    ) -> PerformanceConfig {
        var config = PerformanceConfig()
        config.cpu = true
        config.gpu = true
        config.memory = true
        config.temperature = true
        config.network = includeNetwork
        config.menuBarStyle = style
        config.combineProcessors = combineProcessors
        return config
    }

    @Test func olderConfigAndPartialPreferencesSurvive() throws {
        let old = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"keyboard":{"enabled":false}}"#.utf8))
        #expect(!old.keyboard.enabled)
        #expect(old.performance == PerformanceConfig())
        #expect(old.performance.metrics == [.cpu, .memory])
        #expect(old.performance.refreshInterval == .fiveSeconds)
        // 老版本已显式保存四项全开的配置文件时，升级后保留原选择，同时刷新间隔落到默认省电档位。
        let legacyAllOn = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"performance":{"cpu":true,"gpu":true,"memory":true,"temperature":true}}"#.utf8)
        )
        #expect(legacyAllOn.performance.metrics == [.cpu, .gpu, .memory, .temperature])
        #expect(legacyAllOn.performance.refreshInterval == .fiveSeconds)
        let config = try JSONDecoder().decode(AppConfig.self, from: Data(#"{"performance":{"gpu":false,"temperature":false}}"#.utf8))
        #expect(config.performance.metrics == [.cpu, .memory])
        #expect(config.performance.menuBarStyle == .text)
        var updated = config
        updated.performance.menuBarStyle = .trend
        updated.performance.combineProcessors = false
        updated.performance.refreshInterval = .tenSeconds
        #expect(try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(updated)) == updated)
        let future = try JSONDecoder().decode(
            PerformanceConfig.self,
            from: Data(#"{"menuBarStyle":"unknown","refreshInterval":999,"cpu":false}"#.utf8)
        )
        #expect(future.menuBarStyle == .text)
        #expect(future.refreshInterval == .fiveSeconds)
        #expect(!future.cpu)
    }

    @Test func disablingEveryMetricStopsSampling() {
        var config = PerformanceConfig()
        config.enabled = false
        #expect(!config.isActive)
        config.enabled = true
        config.cpu = false
        config.gpu = false
        config.memory = false
        config.temperature = false
        config.network = false
        #expect(!config.isActive)
        config.network = true
        #expect(config.isActive)
        #expect(config.metrics == [.network])
    }

    @Test func historyKeepsTheLatestTenSamplesAndMissingReadings() {
        var history = PerformanceHistory()
        for index in 0..<15 {
            history.append(PerformanceSnapshot(cpu: Double(index), gpu: index == 10 ? nil : Double(index)))
        }
        #expect(history.values(for: .cpu) == (5..<15).map { Double($0) as Double? })
        #expect(history.values(for: .gpu) == (5..<15).map { $0 == 10 ? nil : Double($0) })
    }

    @Test @MainActor func barKeepsWidthWhenValuesChange() {
        let loaded = PerformanceSnapshot(
            cpu: 100, gpu: 0, memory: MemoryUsage(used: 100, total: 100), temperature: 110,
            network: NetworkSpeed(downloadBytesPerSecond: 98.5 * 1024 * 1024, uploadBytesPerSecond: 12.4 * 1024 * 1024)
        )
        let variants: [(PerformanceMenuBarStyle, Bool, Bool, CGFloat)] = [
            (.text, true, false, 164),
            (.icons, true, false, 78),
            (.icons, false, false, 98),
            (.trend, true, false, 153),
            (.trend, false, false, 164),
            (.text, true, true, 214),
            (.icons, true, true, 98),
            (.icons, false, true, 118),
            (.trend, true, true, 222),
            (.trend, false, true, 233),
        ]
        for (style, combined, includeNetwork, width) in variants {
            let config = Self.allMetricsConfig(style: style, combineProcessors: combined, includeNetwork: includeNetwork)
            let pending = PerformanceMenuBarImage.make(snapshot: PerformanceSnapshot(), configuration: config, needsAttention: false)
            let full = PerformanceMenuBarImage.make(snapshot: loaded, configuration: config, needsAttention: true)
            #expect(pending.size == NSSize(width: width, height: 22))
            #expect(pending.size == full.size)
            #expect(full.isTemplate)
        }
        // 默认只开 CPU + 内存时宽度更紧凑（21 + 33 + 3 + 33 = 90）。
        #expect(PerformanceMenuBarImage.width(for: PerformanceConfig()) == 90)
        #expect(loaded.text(.gpu, compact: true) == "0%")
        #expect(PerformanceSnapshot().text(.gpu, compact: true) == "—")
        #expect(loaded.text(.network, compact: true) == "↑12.4M/s ↓98.5M/s")
        #expect(PerformanceSnapshot().text(.network, compact: true) == "—")
    }

    @Test @MainActor func disablingEitherProcessorLeavesTheOtherAsAnIndividualMetric() {
        let snapshot = PerformanceSnapshot(cpu: 17, gpu: 28)
        for style in [PerformanceMenuBarStyle.icons, .trend] {
            for cpuEnabled in [true, false] {
                var config = PerformanceConfig()
                config.menuBarStyle = style
                config.cpu = cpuEnabled
                config.gpu = !cpuEnabled
                #expect(!config.canCombineProcessors)
                let combined = PerformanceMenuBarImage.make(snapshot: snapshot, configuration: config, needsAttention: false)
                config.combineProcessors = false
                let separate = PerformanceMenuBarImage.make(snapshot: snapshot, configuration: config, needsAttention: false)
                #expect(combined.size == separate.size)
            }
        }
    }

    @Test func smcDecodesRawBufferWithoutAllocation() {
        let sp78: [UInt8] = [55, 64]
        let decodedSP78 = sp78.withUnsafeBytes {
            ChipTemperatureReader.decode(type: ChipTemperatureReader.code("sp78"), bytes: $0)
        }
        #expect(decodedSP78 == 55.25)
        var flt = Float(68.5).bitPattern.littleEndian
        let decodedFlt = withUnsafeBytes(of: &flt) {
            ChipTemperatureReader.decode(type: ChipTemperatureReader.code("flt "), bytes: $0)
        }
        #expect(decodedFlt == 68.5)
    }

    @Test @MainActor func menuBarImageRasterizesAcrossAllStyles() throws {
        var history = PerformanceHistory()
        for step in 1...6 {
            history.append(PerformanceSnapshot(
                cpu: Double(step * 12),
                gpu: Double(step * 8),
                memory: MemoryUsage(used: Double(step) * 2_000_000_000, total: 16_000_000_000),
                temperature: 45 + Double(step * 3),
                network: NetworkSpeed(
                    downloadBytesPerSecond: Double(step) * 800_000,
                    uploadBytesPerSecond: Double(step) * 120_000
                )
            ))
        }
        let latest = PerformanceSnapshot(
            cpu: 72, gpu: 48,
            memory: MemoryUsage(used: 12_000_000_000, total: 16_000_000_000),
            temperature: 63,
            network: NetworkSpeed(downloadBytesPerSecond: 4.8 * 1024 * 1024, uploadBytesPerSecond: 512 * 1024)
        )
        for style in [PerformanceMenuBarStyle.text, .icons, .trend] {
            for combined in [true, false] {
                let config = Self.allMetricsConfig(style: style, combineProcessors: combined, includeNetwork: true)
                let image = PerformanceMenuBarImage.make(
                    snapshot: latest, history: history, configuration: config, needsAttention: !combined
                )
                let w = Int(image.size.width * 2)
                let h = Int(image.size.height * 2)
                let rep = try #require(NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
                ))
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
                image.draw(in: NSRect(origin: .zero, size: NSSize(width: w, height: h)))
                NSGraphicsContext.restoreGraphicsState()
                // 确认实际绘制出了非空模板像素
                let data = try #require(rep.bitmapData)
                let count = rep.bytesPerRow * h
                let hasInk = UnsafeBufferPointer(start: data, count: count).contains(where: { $0 != 0 })
                #expect(hasInk)
            }
        }
    }

    @Test func smcHotKeySelectionCoversEachFamilyAndCapsCount() {
        let readings: [(key: String, value: Double)] = [
            ("Tp00", 68.4), ("Tp04", 63.7), ("Tp0C", 69.9), ("Tp0G", 63.8),
            ("Tg0U", 47.0), ("Tg0X", 47.3), ("Tg1Y", 47.6), ("Tg0a", 47.6),
            ("Tf04", 50.4), ("Tf14", 55.5), ("Tf19", 55.5),
        ]
        let selected = ChipTemperatureReader.selectHotKeys(from: readings, perFamily: 2)
        #expect(selected == ["Tp0C", "Tp00", "Tg1Y", "Tg0a", "Tf14", "Tf19"])
        #expect(ChipTemperatureReader.selectHotKeys(from: [], perFamily: 2).isEmpty)
    }

    @Test @MainActor func visualKeySkipsRedrawWhenRenderedPixelsMatch() {
        let textConfig = Self.allMetricsConfig(style: .text)
        var textConfigSlow = textConfig
        textConfigSlow.refreshInterval = .tenSeconds
        let first = PerformanceSnapshot(
            cpu: 12.1, gpu: 3.2,
            memory: MemoryUsage(used: 50, total: 100),
            temperature: 48.1,
            sampledAt: Date(timeIntervalSince1970: 100)
        )
        let second = PerformanceSnapshot(
            cpu: 12.4, gpu: 3.1,
            memory: MemoryUsage(used: 50, total: 100),
            temperature: 48.4,
            sampledAt: Date(timeIntervalSince1970: 102)
        )
        let changed = PerformanceSnapshot(
            cpu: 14.0, gpu: 3.1,
            memory: MemoryUsage(used: 50, total: 100),
            temperature: 48.4,
            sampledAt: Date(timeIntervalSince1970: 104)
        )
        #expect(PerformanceMenuBarImage.visualKey(snapshot: first, configuration: textConfig, needsAttention: false, scale: 2)
                == PerformanceMenuBarImage.visualKey(snapshot: second, configuration: textConfig, needsAttention: false, scale: 2))
        // 仅切换刷新间隔不改变菜单栏视觉输出，VisualKey 保持一致。
        #expect(PerformanceMenuBarImage.visualKey(snapshot: first, configuration: textConfig, needsAttention: false, scale: 2)
                == PerformanceMenuBarImage.visualKey(snapshot: first, configuration: textConfigSlow, needsAttention: false, scale: 2))
        #expect(PerformanceMenuBarImage.visualKey(snapshot: first, configuration: textConfig, needsAttention: false, scale: 2)
                != PerformanceMenuBarImage.visualKey(snapshot: changed, configuration: textConfig, needsAttention: false, scale: 2))

        let iconConfig = Self.allMetricsConfig(style: .icons)
        let iconA = PerformanceSnapshot(cpu: 12.0, gpu: 10.0, memory: MemoryUsage(used: 50, total: 100), temperature: 48.0)
        let iconB = PerformanceSnapshot(cpu: 13.0, gpu: 10.0, memory: MemoryUsage(used: 50, total: 100), temperature: 48.0)
        let iconJump = PerformanceSnapshot(cpu: 35.0, gpu: 10.0, memory: MemoryUsage(used: 50, total: 100), temperature: 48.0)
        #expect(PerformanceMenuBarImage.visualKey(snapshot: iconA, configuration: iconConfig, needsAttention: false, scale: 2)
                == PerformanceMenuBarImage.visualKey(snapshot: iconB, configuration: iconConfig, needsAttention: false, scale: 2))
        #expect(PerformanceMenuBarImage.visualKey(snapshot: iconA, configuration: iconConfig, needsAttention: false, scale: 2)
                != PerformanceMenuBarImage.visualKey(snapshot: iconJump, configuration: iconConfig, needsAttention: false, scale: 2))
        #expect(PerformanceMenuBarImage.width(for: iconConfig) == 78)
        #expect(PerformanceMenuBarImage.width(for: textConfig) == 164)
    }

    @Test func networkInterfaceFilterAndSpeedCalculation() throws {
        #expect(SystemMetricsSampler.isPhysicalInterface("en0"))
        #expect(SystemMetricsSampler.isPhysicalInterface("en1"))
        #expect(SystemMetricsSampler.isPhysicalInterface("en12"))
        #expect(SystemMetricsSampler.isPhysicalInterface("pdp_ip0"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("lo0"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("utun0"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("utun4"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("bridge0"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("bridge100"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("vmenet0"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("awdl0"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("llw0"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("anpi0"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("en"))
        #expect(!SystemMetricsSampler.isPhysicalInterface("en0a"))

        let prev: [String: InterfaceByteCounters] = [
            "en0": InterfaceByteCounters(inBytes: 1_000, outBytes: 2_000),
            "en1": InterfaceByteCounters(inBytes: 5_000, outBytes: 1_000),
        ]
        // en0 增长，en1 计数回退（如驱动复位）跳过，en5 新出现不产生假峰值。
        let curr: [String: InterfaceByteCounters] = [
            "en0": InterfaceByteCounters(inBytes: 1_000 + 20_480, outBytes: 2_000 + 4_096),
            "en1": InterfaceByteCounters(inBytes: 100, outBytes: 100),
            "en5": InterfaceByteCounters(inBytes: 9_999_999, outBytes: 9_999_999),
        ]
        let speed = try #require(NetworkSpeed.calculate(current: curr, previous: prev, elapsed: 2.0))
        #expect(speed.downloadBytesPerSecond == 10_240)
        #expect(speed.uploadBytesPerSecond == 2_048)
        #expect(NetworkSpeed.calculate(current: curr, previous: prev, elapsed: 0.01) == nil)
    }

    @Test func networkSpeedFormattingAvoidsBoundaryOverflow() {
        #expect(NetworkSpeed.formatCompact(0) == "0B/s")
        #expect(NetworkSpeed.formatCompact(512) == "512B/s")
        #expect(NetworkSpeed.formatCompact(999.4) == "999B/s")
        #expect(NetworkSpeed.formatCompact(999.6) == "1.0K/s")
        #expect(NetworkSpeed.formatCompact(1536) == "1.5K/s")
        #expect(NetworkSpeed.formatCompact(12 * 1024) == "12K/s")
        #expect(NetworkSpeed.formatCompact(999 * 1024) == "999K/s")
        #expect(NetworkSpeed.formatCompact(1000 * 1024) == "1.0M/s")
        #expect(NetworkSpeed.formatCompact(12.5 * 1024 * 1024) == "12.5M/s")
        #expect(NetworkSpeed.formatCompact(120 * 1024 * 1024) == "120M/s")
        #expect(NetworkSpeed.formatCompact(1.5 * 1024 * 1024 * 1024) == "1.5G/s")
        #expect(NetworkSpeed.formatCompact(.nan) == "—")

        #expect(NetworkSpeed.formatDetailed(0) == "0 B/s")
        #expect(NetworkSpeed.formatDetailed(999.6) == "1.0 KB/s")
        #expect(NetworkSpeed.formatDetailed(4.8 * 1024 * 1024) == "4.8 MB/s")
        #expect(NetworkSpeed.logActivityLevel(0) == 0)
        #expect(NetworkSpeed.logActivityLevel(10 * 1024) > 15)
        #expect(NetworkSpeed.logActivityLevel(100 * 1024 * 1024) == 100)
    }

    @Test func networkPendingAndVisualKeyDeduplication() {
        let pending = PerformanceSnapshot(sampledAt: Date(), networkPending: true)
        #expect(pending.text(.network) == L("正在读取…"))
        #expect(pending.text(.network, compact: true) == "—")

        var cfg = PerformanceConfig()
        cfg.cpu = false
        cfg.memory = false
        cfg.network = true
        let idleA = PerformanceSnapshot(network: NetworkSpeed(downloadBytesPerSecond: 0, uploadBytesPerSecond: 0))
        let idleB = PerformanceSnapshot(network: NetworkSpeed(downloadBytesPerSecond: 0.2, uploadBytesPerSecond: 0.1))
        let active = PerformanceSnapshot(network: NetworkSpeed(downloadBytesPerSecond: 12_000, uploadBytesPerSecond: 0))

        cfg.menuBarStyle = .text
        #expect(PerformanceMenuBarImage.visualKey(snapshot: idleA, configuration: cfg, needsAttention: false, scale: 2)
                == PerformanceMenuBarImage.visualKey(snapshot: idleB, configuration: cfg, needsAttention: false, scale: 2))
        #expect(PerformanceMenuBarImage.visualKey(snapshot: idleA, configuration: cfg, needsAttention: false, scale: 2)
                != PerformanceMenuBarImage.visualKey(snapshot: active, configuration: cfg, needsAttention: false, scale: 2))

        cfg.menuBarStyle = .icons
        let high = PerformanceSnapshot(network: NetworkSpeed(downloadBytesPerSecond: 10_000_000, uploadBytesPerSecond: 0))
        #expect(PerformanceMenuBarImage.visualKey(snapshot: idleA, configuration: cfg, needsAttention: false, scale: 2)
                == PerformanceMenuBarImage.visualKey(snapshot: idleA, configuration: cfg, needsAttention: false, scale: 2))
        #expect(PerformanceMenuBarImage.visualKey(snapshot: idleA, configuration: cfg, needsAttention: false, scale: 2)
                != PerformanceMenuBarImage.visualKey(snapshot: high, configuration: cfg, needsAttention: false, scale: 2))

        cfg.menuBarStyle = .trend
        var history = PerformanceHistory()
        history.append(idleA)
        history.append(active)
        #expect(PerformanceMenuBarImage.visualKey(snapshot: active, history: history, configuration: cfg, needsAttention: false, scale: 2)
                != PerformanceMenuBarImage.visualKey(snapshot: high, history: history, configuration: cfg, needsAttention: false, scale: 2))

        // 50ms 内连续重采网速时不应把待机基线错误标成“暂不可用”
        let sampler = SystemMetricsSampler()
        let first = sampler.sample(metrics: [.network])
        let immediate = sampler.sample(metrics: [.network])
        if first.networkPending {
            #expect(immediate.networkPending || immediate.network != nil)
        }
    }

    @Test func parseInterfaceListValidatesFramesFlagsAndBounds() {
        func makeFrame(name: String, flags: Int32, inBytes: UInt64, outBytes: UInt64, family: UInt8 = UInt8(AF_LINK), declaredNameLen: UInt8? = nil) -> [UInt8] {
            var ifm2 = if_msghdr2()
            var sdl = sockaddr_dl()
            let nameBytes = Array(name.utf8)
            let sdlSize = max(MemoryLayout<sockaddr_dl>.stride, (MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8) + nameBytes.count)
            let total = MemoryLayout<if_msghdr2>.stride + sdlSize
            ifm2.ifm_msglen = UInt16(total)
            ifm2.ifm_type = UInt8(RTM_IFINFO2)
            ifm2.ifm_flags = flags
            ifm2.ifm_data.ifi_ibytes = inBytes
            ifm2.ifm_data.ifi_obytes = outBytes
            sdl.sdl_family = family
            sdl.sdl_nlen = declaredNameLen ?? UInt8(nameBytes.count)

            var bytes = [UInt8](repeating: 0, count: total)
            withUnsafeBytes(of: ifm2) { bytes.replaceSubrange(0..<MemoryLayout<if_msghdr2>.stride, with: $0) }
            withUnsafeBytes(of: sdl) { bytes.replaceSubrange(MemoryLayout<if_msghdr2>.stride..<(MemoryLayout<if_msghdr2>.stride + MemoryLayout<sockaddr_dl>.stride), with: $0) }
            let nameStart = MemoryLayout<if_msghdr2>.stride + (MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8)
            bytes.replaceSubrange(nameStart..<(nameStart + nameBytes.count), with: nameBytes)
            return bytes
        }

        let activeFlags = IFF_UP | IFF_RUNNING
        var payload: [UInt8] = []
        payload += makeFrame(name: "en0", flags: activeFlags, inBytes: 123_456_789_012, outBytes: 98_765_432_100)
        payload += makeFrame(name: "lo0", flags: activeFlags | IFF_LOOPBACK, inBytes: 999, outBytes: 999)
        payload += makeFrame(name: "utun4", flags: activeFlags, inBytes: 888, outBytes: 888)
        payload += makeFrame(name: "en1", flags: IFF_UP, inBytes: 777, outBytes: 777) // 未 RUNNING
        payload += makeFrame(name: "en2", flags: activeFlags, inBytes: 666, outBytes: 666, declaredNameLen: 250) // 越界 sdl_nlen
        // 尾随一个短于 4 字节的非法帧头（msglen = 2）应安全终止而不越界崩溃
        payload += [2, 0, 0, UInt8(RTM_IFINFO2)]

        let parsed = payload.withUnsafeBytes { SystemMetricsSampler.parseInterfaceList($0) }
        #expect(parsed.count == 1)
        #expect(parsed["en0"] == InterfaceByteCounters(inBytes: 123_456_789_012, outBytes: 98_765_432_100))

        // 截断缓冲安全返回空表
        let truncated = Array(payload.prefix(12))
        #expect(truncated.withUnsafeBytes { SystemMetricsSampler.parseInterfaceList($0) }.isEmpty)
    }

    @Test @MainActor func menuBarHiderGeometryAndConfigRoundTrip() throws {
        // 分隔线在折叠按钮左侧且同一菜单栏行时才允许折叠
        let sep = NSRect(x: 940, y: 1050, width: 30, height: 30)
        let toggle = NSRect(x: 970, y: 1050, width: 36, height: 30)
        #expect(MenuBarHider.canCollapse(separatorFrame: sep, toggleFrame: toggle))
        // 顺序颠倒（分隔线在右侧）拒绝折叠，防止隐藏折叠按钮本身
        #expect(!MenuBarHider.canCollapse(separatorFrame: toggle, toggleFrame: sep))
        // 不同屏幕高度行拒绝折叠
        #expect(!MenuBarHider.canCollapse(separatorFrame: NSRect(x: 940, y: 800, width: 30, height: 30), toggleFrame: toggle))
        #expect(!MenuBarHider.canCollapse(separatorFrame: nil, toggleFrame: toggle))

        // macOS 14-15 使用 10000；macOS 26+ 按最小屏幕半宽钳位避免被 WindowServer 忽略
        #expect(MenuBarHider.collapseLength(screenWidths: [1920], isTahoeOrNewer: false) == 10_000)
        #expect(MenuBarHider.collapseLength(screenWidths: [1920], isTahoeOrNewer: true) == 940)
        #expect(MenuBarHider.collapseLength(screenWidths: [2560, 1512], isTahoeOrNewer: true) == 736)

        // 辅助补位项紧贴分隔线左侧判定
        let adjacentSpacer = NSRect(x: 645, y: 1050, width: 17, height: 30)
        let collapsedSep = NSRect(x: 662, y: 1050, width: 316, height: 30)
        let farSpacer = NSRect(x: 500, y: 1050, width: 17, height: 30)
        #expect(MenuBarHider.isSpacerAdjacent(spacerFrame: adjacentSpacer, separatorFrame: collapsedSep))
        #expect(!MenuBarHider.isSpacerAdjacent(spacerFrame: farSpacer, separatorFrame: collapsedSep))

        // MenuBarConfig 编解码与旧配置兼容
        let legacy = try JSONDecoder().decode(AppConfig.self, from: Data(#"{}"#.utf8))
        #expect(legacy.menuBar == MenuBarConfig())
        #expect(legacy.menuBar.showAppIcon)
        #expect(!legacy.menuBar.foldIcons)
        #expect(legacy.menuBar.autoHideDelay == .tenSeconds)

        var updated = legacy
        updated.menuBar.showAppIcon = false
        updated.menuBar.foldIcons = true
        updated.menuBar.autoHideDelay = .thirtySeconds
        #expect(try JSONDecoder().decode(AppConfig.self, from: JSONEncoder().encode(updated)) == updated)

        let unknownDelay = try JSONDecoder().decode(MenuBarConfig.self, from: Data(#"{"autoHideDelay":999,"foldIcons":true}"#.utf8))
        #expect(unknownDelay.foldIcons)
        #expect(unknownDelay.autoHideDelay == .tenSeconds)
    }

    @Test @MainActor func lowPowerModeAndBackgroundPermissionPollingThrottleWakeups() {
        let fastNormal = PerformanceMonitor.samplingCadence(for: .twoSeconds, lowPowerMode: false)
        let fastLowPower = PerformanceMonitor.samplingCadence(for: .twoSeconds, lowPowerMode: true)
        #expect(fastNormal.interval == .seconds(2) && fastNormal.temperatureInterval == 6)
        #expect(fastLowPower.interval == .seconds(5) && fastLowPower.temperatureInterval == 10)

        let defaultNormal = PerformanceMonitor.samplingCadence(lowPowerMode: false)
        let defaultLowPower = PerformanceMonitor.samplingCadence(lowPowerMode: true)
        #expect(defaultNormal.interval == .seconds(5) && defaultNormal.temperatureInterval == 10)
        #expect(defaultLowPower.interval == .seconds(10) && defaultLowPower.temperatureInterval == 20)

        let slowNormal = PerformanceMonitor.samplingCadence(for: .tenSeconds, lowPowerMode: false)
        let slowLowPower = PerformanceMonitor.samplingCadence(for: .tenSeconds, lowPowerMode: true)
        #expect(slowNormal.interval == .seconds(10) && slowNormal.temperatureInterval == 20)
        #expect(slowLowPower.interval == .seconds(15) && slowLowPower.temperatureInterval == 30)

        let normalClip = ClipboardWatcher.pollCadence(lowPowerMode: false)
        let lowPowerClip = ClipboardWatcher.pollCadence(lowPowerMode: true)
        #expect(normalClip.interval >= 1.5 && normalClip.tolerance >= 0.5)
        #expect(lowPowerClip.interval > normalClip.interval)

        let steadyBeacon = SyncDiscovery.beaconCadence(highFrequency: false)
        let pairingBeacon = SyncDiscovery.beaconCadence(highFrequency: true)
        #expect(steadyBeacon.interval == .seconds(15))
        #expect(pairingBeacon.interval == .seconds(5))

        // 剪贴板未授权但设置窗口关闭时，不能陷入永久 1 秒轮询。
        #expect(AppDelegate.permissionPollingInterval(
            allGood: true, clipboardNeedsPermission: true, settingsVisible: false,
            guideActive: false, selfTest: false, uptimeSinceLaunch: 600
        ) == 60)
        #expect(AppDelegate.permissionPollingInterval(
            allGood: true, clipboardNeedsPermission: true, settingsVisible: true,
            guideActive: false, selfTest: false, uptimeSinceLaunch: 600
        ) == 1)
        #expect(AppDelegate.permissionPollingInterval(
            allGood: false, clipboardNeedsPermission: false, settingsVisible: false,
            guideActive: false, selfTest: false, uptimeSinceLaunch: 600
        ) == 15)
        #expect(AppDelegate.permissionPollingInterval(
            allGood: false, clipboardNeedsPermission: false, settingsVisible: false,
            guideActive: true, selfTest: false, uptimeSinceLaunch: 600
        ) == 1)
    }
}
