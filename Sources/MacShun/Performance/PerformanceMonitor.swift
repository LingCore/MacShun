// SPDX-License-Identifier: MIT

import AppKit
import Combine

/// 主线程发布读数；硬件访问在串行低优先级队列。关掉、睡眠、息屏、锁屏或切用户时暂停采样；低电量模式自动降频。
final class PerformanceMonitor: ObservableObject {
    struct Cadence: Equatable {
        let interval: DispatchTimeInterval
        let leeway: DispatchTimeInterval
        let temperatureInterval: TimeInterval
    }

    static func samplingCadence(
        for refreshInterval: PerformanceRefreshInterval = PerformanceConfig().refreshInterval,
        lowPowerMode: Bool
    ) -> Cadence {
        switch refreshInterval {
        case .twoSeconds:
            if lowPowerMode {
                return Cadence(interval: .seconds(5), leeway: .seconds(1), temperatureInterval: 10)
            }
            return Cadence(interval: .seconds(2), leeway: .milliseconds(500), temperatureInterval: 6)
        case .fiveSeconds:
            if lowPowerMode {
                return Cadence(interval: .seconds(10), leeway: .seconds(2), temperatureInterval: 20)
            }
            return Cadence(interval: .seconds(5), leeway: .seconds(1), temperatureInterval: 10)
        case .tenSeconds:
            if lowPowerMode {
                return Cadence(interval: .seconds(15), leeway: .seconds(3), temperatureInterval: 30)
            }
            return Cadence(interval: .seconds(10), leeway: .seconds(2), temperatureInterval: 20)
        }
    }

    static let shared = PerformanceMonitor()
    @Published private(set) var snapshot = PerformanceSnapshot()
    private(set) var history = PerformanceHistory()
    private let worker = DispatchQueue(label: "com.macshun.performance", qos: .utility)
    private struct SamplingRequest: Equatable {
        var metrics: [PerformanceMetric] = []
        var readsFans = false
    }
    private let activeRequest = Locked(SamplingRequest())
    private let temperatureMinInterval = Locked<TimeInterval>(
        samplingCadence(lowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled).temperatureInterval
    )
    private var timer: DispatchSourceTimer?
    private var sampler: SystemMetricsSampler? // 只在 worker 访问
    private var barMetrics: [PerformanceMetric] = []
    private var enabled = false
    private var menuVisible = false
    private var refreshInterval: PerformanceRefreshInterval = PerformanceConfig().refreshInterval
    private var generation = 0
    private var asleep = false
    private var screenAsleep = false
    private var screenLocked = false
    private var sessionInactive = false
    private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var paused: Bool { asleep || screenAsleep || screenLocked || sessionInactive }
    private var observers: [NSObjectProtocol] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var powerObserver: NSObjectProtocol?

    init(snapshot: PerformanceSnapshot = PerformanceSnapshot()) {
        self.snapshot = snapshot
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setPausedState { $0.asleep = true }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setPausedState { $0.asleep = false }
        })
        observers.append(center.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setPausedState { $0.screenAsleep = true }
        })
        observers.append(center.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setPausedState { $0.screenAsleep = false }
        })
        observers.append(center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setPausedState { $0.sessionInactive = true }
        })
        observers.append(center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.setPausedState { $0.sessionInactive = false }
        })
        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(
            forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.setPausedState { $0.screenLocked = true }
        })
        distributedObservers.append(distributed.addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            self?.setPausedState { $0.screenLocked = false }
        })
        powerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            self?.handlePowerStateChange()
        }
    }

    deinit {
        timer?.cancel()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in distributedObservers { DistributedNotificationCenter.default().removeObserver(observer) }
        if let powerObserver { NotificationCenter.default.removeObserver(powerObserver) }
    }

    func apply(_ config: PerformanceConfig) {
        precondition(Thread.isMainThread)
        let intervalChanged = refreshInterval != config.refreshInterval
        enabled = config.enabled
        barMetrics = config.enabled ? config.metrics : []
        refreshInterval = config.refreshInterval
        refreshSampling(intervalChanged: intervalChanged)
    }

    func setMenuVisible(_ visible: Bool) {
        precondition(Thread.isMainThread)
        guard visible != menuVisible else { return }
        menuVisible = visible
        refreshSampling(intervalChanged: false)
    }

    private func refreshSampling(intervalChanged: Bool) {
        let includeDashboard = enabled && menuVisible
        let request = SamplingRequest(metrics: includeDashboard ? PerformanceMetric.allCases : barMetrics, readsFans: includeDashboard)
        let previous = activeRequest.get()
        guard previous != request || intervalChanged else { return }
        activeRequest.set(request)
        if request.metrics.isEmpty {
            tearDown(resetData: true)
            return
        }
        guard !paused else { return }
        // 复用同一个采样器与 CPU 基线。菜单收起后按原间隔继续采集菜单栏勾选的项目。
        let closingMenu = previous.readsFans && !request.readsFans
        startTimer(immediate: timer == nil || (request != previous && !closingMenu))
    }

    func stop() {
        precondition(Thread.isMainThread)
        enabled = false
        menuVisible = false
        barMetrics = []
        activeRequest.set(SamplingRequest())
        tearDown(resetData: true)
    }

    private func handlePowerStateChange() {
        let nowLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard nowLowPower != lowPowerMode else { return }
        lowPowerMode = nowLowPower
        let cadence = Self.samplingCadence(for: refreshInterval, lowPowerMode: nowLowPower)
        temperatureMinInterval.set(cadence.temperatureInterval)
        if timer != nil {
            // 低电量模式切换时仅更新定时器频率，不重置历史或硬件连接。
            startTimer(immediate: false)
        }
    }

    private func setPausedState(_ update: (PerformanceMonitor) -> Void) {
        let wasPaused = paused
        update(self)
        let nowPaused = paused
        guard wasPaused != nowPaused else { return }
        if nowPaused {
            tearDown(resetData: false)
        } else if !activeRequest.get().metrics.isEmpty {
            startTimer()
        }
    }

    private func tearDown(resetData: Bool) {
        generation += 1
        timer?.cancel()
        timer = nil
        if resetData {
            history = PerformanceHistory()
            snapshot = PerformanceSnapshot()
        }
        worker.async { [weak self] in self?.sampler = nil }
    }

    private func startTimer(immediate: Bool = true) {
        generation += 1
        let currentGeneration = generation
        timer?.cancel()
        timer = nil
        guard !activeRequest.get().metrics.isEmpty, !paused else { return }

        let cadence = Self.samplingCadence(for: refreshInterval, lowPowerMode: lowPowerMode)
        temperatureMinInterval.set(cadence.temperatureInterval)
        let source = DispatchSource.makeTimerSource(queue: worker)
        let deadline: DispatchTime = immediate ? .now() : .now() + cadence.interval
        source.schedule(deadline: deadline, repeating: cadence.interval, leeway: cadence.leeway)
        source.setEventHandler { [weak self] in
            self?.sampleOnce(generation: currentGeneration)
        }
        timer = source
        source.resume()
    }

    private func sampleOnce(generation currentGeneration: Int) {
        let request = activeRequest.get()
        guard !request.metrics.isEmpty else { return }
        if sampler == nil { sampler = SystemMetricsSampler() }
        guard let sample = sampler?.sample(metrics: request.metrics, temperatureMinInterval: temperatureMinInterval.get(),
                                           readsFans: request.readsFans) else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == currentGeneration else { return }
            self.history.append(sample)
            self.snapshot = sample
            if sample.cpuPending || sample.networkPending {
                // 首次建立 CPU / 网速基线时尽快补采一次，避免刚开启或展开菜单时干等整个刷新周期。
                let delay: DispatchTimeInterval = request.readsFans ? .milliseconds(400) : .milliseconds(900)
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.generation == currentGeneration else { return }
                    self.worker.async { [weak self] in self?.sampleOnce(generation: currentGeneration) }
                }
            }
        }
    }
}
