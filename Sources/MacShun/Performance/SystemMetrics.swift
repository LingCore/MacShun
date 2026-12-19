// SPDX-License-Identifier: MIT
// GPU property names and memory accounting adapted from exelban/stats.
// Copyright (c) 2019 Serhiy Mytrovtsiy. See THIRD_PARTY_NOTICES.md.

import Darwin
import Foundation
import IOKit

enum PerformanceMetric: CaseIterable, Identifiable {
    case cpu, gpu, memory, temperature, network
    var id: Self { self }

    var title: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: L("内存")
        case .temperature: L("芯片温度")
        case .network: L("网速")
        }
    }

    var barLabel: String {
        switch self {
        case .cpu: "CPU"
        case .gpu: "GPU"
        case .memory: "RAM"
        case .temperature: "TEMP"
        case .network: "NET"
        }
    }
}

struct InterfaceByteCounters: Equatable {
    let inBytes: UInt64
    let outBytes: UInt64
}

struct NetworkSpeed: Equatable {
    let downloadBytesPerSecond: Double
    let uploadBytesPerSecond: Double

    var totalBytesPerSecond: Double { downloadBytesPerSecond + uploadBytesPerSecond }

    /// 仅累计两次采样均存在且单调递增的物理网卡字节差，避免插拔网卡或驱动复位产生假峰值。
    static func calculate(
        current: [String: InterfaceByteCounters],
        previous: [String: InterfaceByteCounters],
        elapsed: TimeInterval
    ) -> NetworkSpeed? {
        guard elapsed.isFinite, elapsed >= 0.05 else { return nil }
        var deltaIn: UInt64 = 0
        var deltaOut: UInt64 = 0
        for (name, cur) in current {
            guard let prev = previous[name] else { continue }
            if cur.inBytes >= prev.inBytes {
                deltaIn &+= (cur.inBytes - prev.inBytes)
            }
            if cur.outBytes >= prev.outBytes {
                deltaOut &+= (cur.outBytes - prev.outBytes)
            }
        }
        return NetworkSpeed(
            downloadBytesPerSecond: Double(deltaIn) / elapsed,
            uploadBytesPerSecond: Double(deltaOut) / elapsed
        )
    }

    /// 紧凑格式（菜单栏用）：最长不超过 7 字符（如 `99.9M/s`、`999K/s`、`0B/s`），宽度稳定不抖动。
    static func formatCompact(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return "—" }
        let kb = 1024.0
        let mb = kb * 1024.0
        let gb = mb * 1024.0
        if bytesPerSecond < 999.5 {
            return String(format: "%.0fB/s", bytesPerSecond)
        }
        let kVal = bytesPerSecond / kb
        if kVal < 9.95 {
            return String(format: "%.1fK/s", kVal)
        }
        if kVal < 999.5 {
            return String(format: "%.0fK/s", kVal)
        }
        let mVal = bytesPerSecond / mb
        if mVal < 99.95 {
            return String(format: "%.1fM/s", mVal)
        }
        if mVal < 999.5 {
            return String(format: "%.0fM/s", mVal)
        }
        let gVal = bytesPerSecond / gb
        if gVal < 99.95 {
            return String(format: "%.1fG/s", gVal)
        }
        return String(format: "%.0fG/s", gVal)
    }

    /// 完整格式（设置页、仪表盘、悬停提示用），如 `0 B/s`、`12.5 KB/s`、`4.8 MB/s`。
    static func formatDetailed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond >= 0 else { return "—" }
        let kb = 1024.0
        let mb = kb * 1024.0
        let gb = mb * 1024.0
        if bytesPerSecond < 999.5 {
            return String(format: "%.0f B/s", bytesPerSecond)
        }
        let kVal = bytesPerSecond / kb
        if kVal < 99.95 {
            return String(format: "%.1f KB/s", kVal)
        }
        if kVal < 999.5 {
            return String(format: "%.0f KB/s", kVal)
        }
        let mVal = bytesPerSecond / mb
        if mVal < 99.95 {
            return String(format: "%.1f MB/s", mVal)
        }
        if mVal < 999.5 {
            return String(format: "%.0f MB/s", mVal)
        }
        let gVal = bytesPerSecond / gb
        if gVal < 99.95 {
            return String(format: "%.2f GB/s", gVal)
        }
        return String(format: "%.1f GB/s", gVal)
    }

    /// 对数活动强度（0...100，用于纯图标仪表）：0 B/s → 0，10 KB/s ≈ 20，1 MB/s ≈ 60，100 MB/s → 100。
    static func logActivityLevel(_ bytesPerSecond: Double) -> Double {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return 0 }
        return min(100, max(0, log10(1 + bytesPerSecond / 1024.0) / 5.0 * 100.0))
    }

    var compactUpload: String { Self.formatCompact(uploadBytesPerSecond) }
    var compactDownload: String { Self.formatCompact(downloadBytesPerSecond) }
    var detailedDescription: String { "↑ \(Self.formatDetailed(uploadBytesPerSecond))  ↓ \(Self.formatDetailed(downloadBytesPerSecond))" }
}

struct CPUCounters {
    let user: UInt32
    let system: UInt32
    let idle: UInt32
    let nice: UInt32

    /// 首次采样只建立基线；UInt32 计数回绕后仍按区间差值计算。
    func usage(since previous: CPUCounters) -> Double? {
        let busy = Double(user &- previous.user) + Double(system &- previous.system) + Double(nice &- previous.nice)
        let total = busy + Double(idle &- previous.idle)
        return total > 0 ? busy / total * 100 : nil
    }
}

struct MemoryUsage {
    let used: Double
    let total: Double
    var percent: Double { total > 0 ? used / total * 100 : 0 }

    /// 与活动监视器相同的口径：应用、联动和压缩内存，不把可回收的文件缓存算作占用。
    static func calculate(total: Double, pageSize: Double, active: UInt32, inactive: UInt32,
                          speculative: UInt32, wired: UInt32, compressed: UInt32,
                          purgeable: UInt32, external: UInt32) -> MemoryUsage? {
        guard total.isFinite, total > 0, pageSize.isFinite, pageSize > 0 else { return nil }
        let occupied = Double(active) + Double(inactive) + Double(speculative) + Double(wired) + Double(compressed)
        let reclaimable = Double(purgeable) + Double(external)
        return MemoryUsage(used: min(total, max(0, (occupied - reclaimable) * pageSize)), total: total)
    }

    private static let formatter = Locked<ByteCountFormatter>({
        let f = ByteCountFormatter()
        f.countStyle = .memory
        f.allowedUnits = [.useGB, .useMB]
        return f
    }())

    var description: String {
        Self.formatter.withLock { formatter in
            let usedText = formatter.string(fromByteCount: Int64(used))
            let totalText = formatter.string(fromByteCount: Int64(total))
            return "\(usedText) / \(totalText)"
        }
    }
}

struct PerformanceSnapshot {
    var cpu: Double?
    var gpu: Double?
    var gpuCount = 0
    var memory: MemoryUsage?
    var temperature: Double?
    var network: NetworkSpeed?
    var sampledAt: Date?
    var cpuPending = false
    var networkPending = false
    /// nil 表示无法读取，空数组表示硬件报告零个风扇；单个缺失值表示对应转速不可用。
    var fanSpeeds: [Int?]?
    var sampledForMenu = false

    func value(_ metric: PerformanceMetric) -> Double? {
        switch metric {
        case .cpu: cpu
        case .gpu: gpu
        case .memory: memory?.percent
        case .temperature: temperature
        case .network: network?.totalBytesPerSecond
        }
    }

    func text(_ metric: PerformanceMetric, compact: Bool = false) -> String {
        if metric == .network {
            guard let network else {
                if compact { return "—" }
                return sampledAt == nil || networkPending ? L("正在读取…") : L("暂不可用")
            }
            return compact ? "↑\(network.compactUpload) ↓\(network.compactDownload)" : network.detailedDescription
        }
        guard let value = value(metric), value.isFinite else {
            if compact { return "—" }
            return sampledAt == nil || (metric == .cpu && cpuPending) ? L("正在读取…") : L("暂不可用")
        }
        return String(format: metric == .temperature ? "%.0f°C" : "%.0f%%", value)
    }
}

struct PerformanceHistory {
    static let capacity = 10
    private var samples: [PerformanceSnapshot] = []

    mutating func append(_ snapshot: PerformanceSnapshot) {
        if samples.count == Self.capacity { samples.removeFirst() }
        samples.append(snapshot)
    }

    func values(for metric: PerformanceMetric) -> [Double?] {
        samples.map { $0.value(metric) }
    }

    func networkDownloads() -> [Double?] {
        samples.map { $0.network?.downloadBytesPerSecond }
    }

    func networkUploads() -> [Double?] {
        samples.map { $0.network?.uploadBytesPerSecond }
    }
}

/// 仅在 PerformanceMonitor 的串行工作队列使用，不启动进程，不写硬件，也不请求管理员权限。
final class SystemMetricsSampler {
    private let host = mach_host_self()
    private let pageSize: Double
    private let totalMemory = Double(ProcessInfo.processInfo.physicalMemory)
    private var previousCPU: CPUCounters?
    private var previousNetwork: (timestamp: TimeInterval, interfaces: [String: InterfaceByteCounters])?
    private var lastNetworkSpeed: NetworkSpeed?
    private var temperatureReader: ChipTemperatureReader?
    private var gpuServices: [io_service_t] = []
    private var gpuServicesLoaded = false
    private var gpuRetryAfter: TimeInterval = 0

    init() {
        var hostPageSize: vm_size_t = vm_page_size
        _ = host_page_size(host, &hostPageSize)
        self.pageSize = Double(hostPageSize)
    }

    deinit {
        clearGPUServices()
        mach_port_deallocate(mach_task_self_, host)
    }

    func sample(metrics: [PerformanceMetric], temperatureMinInterval: TimeInterval = 6, readsFans: Bool = false) -> PerformanceSnapshot {
        var snapshot = PerformanceSnapshot()
        if metrics.contains(.cpu) {
            if let counters = readCPU() {
                snapshot.cpuPending = previousCPU == nil
                snapshot.cpu = previousCPU.flatMap { counters.usage(since: $0) }
                previousCPU = counters
            } else {
                previousCPU = nil
            }
        } else {
            previousCPU = nil
        }
        if metrics.contains(.memory) { snapshot.memory = readMemory() }
        if metrics.contains(.gpu) {
            let values = readGPU()
            snapshot.gpu = values.max()
            snapshot.gpuCount = values.count
        } else if gpuServicesLoaded {
            clearGPUServices()
        }
        if metrics.contains(.temperature) || readsFans {
            if temperatureReader == nil { temperatureReader = ChipTemperatureReader() }
            if metrics.contains(.temperature) { snapshot.temperature = temperatureReader?.read(minInterval: temperatureMinInterval) }
            if readsFans { snapshot.fanSpeeds = temperatureReader?.readFanSpeeds() }
        } else {
            temperatureReader = nil
        }
        if metrics.contains(.network) {
            let now = ProcessInfo.processInfo.systemUptime
            if let interfaces = readNetworkInterfaces() {
                if let previous = previousNetwork {
                    let elapsed = now - previous.timestamp
                    if elapsed < 0.05 {
                        // 极短间隔内重采（例如刚刷完菜单栏立即展开菜单）保留上次基线与读数，避免闪现“暂不可用”。
                        snapshot.network = lastNetworkSpeed
                        snapshot.networkPending = lastNetworkSpeed == nil
                    } else {
                        let speed = NetworkSpeed.calculate(
                            current: interfaces,
                            previous: previous.interfaces,
                            elapsed: elapsed
                        )
                        snapshot.network = speed
                        lastNetworkSpeed = speed
                        previousNetwork = (now, interfaces)
                    }
                } else {
                    snapshot.networkPending = true
                    previousNetwork = (now, interfaces)
                }
            } else {
                previousNetwork = nil
                lastNetworkSpeed = nil
            }
        } else {
            previousNetwork = nil
            lastNetworkSpeed = nil
        }
        snapshot.sampledAt = Date()
        snapshot.sampledForMenu = readsFans
        return snapshot
    }

    private func readCPU() -> CPUCounters? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return CPUCounters(user: info.cpu_ticks.0, system: info.cpu_ticks.1, idle: info.cpu_ticks.2, nice: info.cpu_ticks.3)
    }

    private func readMemory() -> MemoryUsage? {
        var info = vm_statistics64()
        // 使用已支持的 REV1 字段范围，兼容 SDK 比当前系统新时的结构体扩展。
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.offset(of: \.total_uncompressed_pages_in_compressor)! /
                                          MemoryLayout<integer_t>.stride + MemoryLayout<UInt64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return MemoryUsage.calculate(total: totalMemory, pageSize: pageSize,
                                     active: info.active_count, inactive: info.inactive_count, speculative: info.speculative_count,
                                     wired: info.wire_count, compressed: info.compressor_page_count,
                                     purgeable: info.purgeable_count, external: info.external_page_count)
    }

    private func clearGPUServices() {
        for service in gpuServices { IOObjectRelease(service) }
        gpuServices.removeAll()
        gpuServicesLoaded = false
        gpuRetryAfter = 0
    }

    private func reloadGPUServices() {
        for service in gpuServices { IOObjectRelease(service) }
        gpuServices.removeAll()
        gpuServicesLoaded = true
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            gpuRetryAfter = ProcessInfo.processInfo.systemUptime + 60
            return
        }
        defer { IOObjectRelease(iterator) }
        while case let service = IOIteratorNext(iterator), service != 0 {
            gpuServices.append(service)
        }
        if gpuServices.isEmpty {
            gpuRetryAfter = ProcessInfo.processInfo.systemUptime + 60
        }
    }

    private func readGPU() -> [Double] {
        let now = ProcessInfo.processInfo.systemUptime
        if !gpuServicesLoaded || (gpuServices.isEmpty && now >= gpuRetryAfter) {
            reloadGPUServices()
        }
        guard !gpuServices.isEmpty else { return [] }
        let (values, hasStaleService) = readCachedGPUValues()
        if !hasStaleService {
            return values
        }
        // 外接显卡拔插或服务句柄离开 IOService 平面时重新枚举一次。
        reloadGPUServices()
        return readCachedGPUValues().values
    }

    private func readCachedGPUValues() -> (values: [Double], hasStaleService: Bool) {
        var values: [Double] = []
        values.reserveCapacity(gpuServices.count)
        var hasStaleService = false
        for service in gpuServices {
            if IORegistryEntryInPlane(service, kIOServicePlane) == 0 {
                hasStaleService = true
                continue
            }
            // 双显卡机型上休眠的独显可能暂时没有 PerformanceStatistics，跳过该卡，不影响其余存活显卡读数。
            guard let statistics = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [String: Any] else {
                continue
            }
            if let value = Self.gpuUsage(statistics) {
                values.append(value)
            }
        }
        return (values, hasStaleService)
    }

    static func gpuUsage(_ statistics: [String: Any]) -> Double? {
        for key in ["Device Utilization %", "GPU Activity(%)"] {
            if let value = (statistics[key] as? NSNumber)?.doubleValue, value.isFinite, (0...100).contains(value) {
                return value
            }
        }
        return nil
    }

    /// 仅统计物理网卡（以太网/Wi-Fi/USB 网卡 `en*` 及蜂窝 `pdp_ip*`），避免与 `utun*` VPN、`vmenet*`/`bridge*` 虚拟机桥接和 `lo0` 回环重复计量。
    static func isPhysicalInterface(_ name: String) -> Bool {
        if name.hasPrefix("en") {
            let suffix = name.dropFirst(2)
            return !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber }
        }
        if name.hasPrefix("pdp_ip") {
            let suffix = name.dropFirst(6)
            return !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber }
        }
        return false
    }

    /// 解析 `NET_RT_IFLIST2` 返回的 64 位网卡流量计数（规避 `getifaddrs` 32 位计数 4GB 回绕问题）。
    static func parseInterfaceList(_ data: UnsafeRawBufferPointer) -> [String: InterfaceByteCounters] {
        var result: [String: InterfaceByteCounters] = [:]
        let msglenOffset = MemoryLayout<if_msghdr2>.offset(of: \.ifm_msglen) ?? 0
        let msgTypeOffset = MemoryLayout<if_msghdr2>.offset(of: \.ifm_type) ?? 3
        let headerSize = MemoryLayout<if_msghdr2>.stride
        let sdlFamilyOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_family) ?? 1
        let sdlNameLenOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_nlen) ?? 5
        let sdlNameOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8

        var offset = 0
        while offset + max(msglenOffset + 2, msgTypeOffset + 1) <= data.count {
            let msglen = Int(data.loadUnaligned(fromByteOffset: offset + msglenOffset, as: UInt16.self))
            guard msglen >= 4, offset + msglen <= data.count else { break }
            let msgType = data[offset + msgTypeOffset]
            if msgType == UInt8(RTM_IFINFO2), msglen >= headerSize + sdlNameOffset {
                let ifm2 = data.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                let flags = ifm2.ifm_flags
                let active = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0 && (flags & IFF_LOOPBACK) == 0
                if active {
                    let sdlOffset = offset + headerSize
                    let family = data[sdlOffset + sdlFamilyOffset]
                    let nameLen = Int(data[sdlOffset + sdlNameLenOffset])
                    if family == UInt8(AF_LINK), nameLen > 0, sdlOffset + sdlNameOffset + nameLen <= offset + msglen {
                        let nameBytes = data[(sdlOffset + sdlNameOffset)..<(sdlOffset + sdlNameOffset + nameLen)]
                        if let name = String(bytes: nameBytes, encoding: .ascii), isPhysicalInterface(name) {
                            result[name] = InterfaceByteCounters(
                                inBytes: ifm2.ifm_data.ifi_ibytes,
                                outBytes: ifm2.ifm_data.ifi_obytes
                            )
                        }
                    }
                }
            }
            offset += msglen
        }
        return result
    }

    private func readNetworkInterfaces() -> [String: InterfaceByteCounters]? {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var length = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &length, nil, 0) == 0, length > 0 else { return nil }
        var capacity = length + 256
        var buffer = [UInt8](repeating: 0, count: capacity)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &capacity, nil, 0) == 0, capacity > 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            Self.parseInterfaceList(UnsafeRawBufferPointer(rebasing: raw.prefix(capacity)))
        }
    }
}
