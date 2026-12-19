// SPDX-License-Identifier: MIT

import AppKit
import CoreGraphics

/// 轻量操作提示音：剪贴板复制轻响（#704/v0.94.0）与截图快门声（#727）。
/// 音频数据用纯 PCM 在首次播放时生成，不额外依赖外部资源拷贝，且在自测模式下静默。
@MainActor
final class FeedbackSound: NSObject, NSSoundDelegate {
    static let shared = FeedbackSound()

    private static let copyDebounce: TimeInterval = 0.30
    private static let copyIdleLimit: TimeInterval = 5.0
    private static let systemShutterPath = "/System/Library/Components/CoreAudio.component/Contents/SharedSupport/SystemSounds/system/Grab.aif"

    private var lastCopyAt: TimeInterval = 0
    private var copyWavData: Data?
    private var shutterWavData: Data?
    private var playingSounds: [NSSound] = []

    private override init() { super.init() }

    /// 剪贴板记录新复制时调用。`preview` 为 true 时跳过空闲与防抖检查（设置页试听）。
    func playCopy(preview: Bool = false) {
        guard !SelfTest.isRequested else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if !preview {
            guard now - lastCopyAt >= Self.copyDebounce else { return }
            let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .null)
            guard idle.isFinite, idle <= Self.copyIdleLimit else { return }
        }
        lastCopyAt = now
        let data = copyWavData ?? {
            let built = Self.synthesizeSoftPop()
            copyWavData = built
            return built
        }()
        play(data: data, volume: 0.45)
    }

    /// 截图复制或保存完成时调用。优先使用系统快门声，不可用时回退到合成机械快门声。
    func playShutter() {
        guard !SelfTest.isRequested else { return }
        if FileManager.default.isReadableFile(atPath: Self.systemShutterPath),
           let sound = NSSound(contentsOfFile: Self.systemShutterPath, byReference: true) {
            start(sound, volume: 0.55)
            return
        }
        let data = shutterWavData ?? {
            let built = Self.synthesizeShutter()
            shutterWavData = built
            return built
        }()
        play(data: data, volume: 0.55)
    }

    private func play(data: Data, volume: Float) {
        guard let sound = NSSound(data: data) else { return }
        start(sound, volume: volume)
    }

    private func start(_ sound: NSSound, volume: Float) {
        sound.volume = volume
        sound.delegate = self
        playingSounds.append(sound)
        if !sound.play() {
            playingSounds.removeAll { $0 === sound }
        }
    }

    nonisolated func sound(_ sound: NSSound, didFinishPlaying flag: Bool) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.playingSounds.removeAll { $0 === sound }
            }
        }
    }

    /// 约 55 ms 的柔和气垫轻响（双谐波上升下滑包络），清脆不刺耳。
    static func synthesizeSoftPop() -> Data {
        let sampleRate = 44_100
        let count = Int(Double(sampleRate) * 0.055)
        var samples = [Int16](repeating: 0, count: count)
        var phase1 = 0.0
        var phase2 = 0.0
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            let progress = Double(i) / Double(count)
            let attack = min(1.0, t / 0.004)
            let decay = exp(-t * 58.0)
            let env = attack * decay
            let freq = 660.0 + 420.0 * (1.0 - progress)
            phase1 += 2.0 * .pi * freq / Double(sampleRate)
            phase2 += 2.0 * .pi * (freq * 1.98) / Double(sampleRate)
            let signal = (sin(phase1) * 0.78 + sin(phase2) * 0.22) * env
            samples[i] = Int16(max(-1.0, min(1.0, signal)) * 24_000.0)
        }
        return SoundClip.wav(samples, channels: 1, sampleRate: sampleRate)
    }

    /// 约 80 ms 的清脆双段机械快门声（前帘 + 后帘短脉冲）。
    static func synthesizeShutter() -> Data {
        let sampleRate = 44_100
        let count = Int(Double(sampleRate) * 0.080)
        var samples = [Int16](repeating: 0, count: count)
        var rng: UInt64 = 0x5A17_C10C_9E37_79B9
        func nextNoise() -> Double {
            rng = rng &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(Int32(bitPattern: UInt32(truncatingIfNeeded: rng >> 32))) / Double(Int32.max)
        }
        var lastNoise = 0.0
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            let white = nextNoise()
            let highPassed = white - lastNoise * 0.55
            lastNoise = white
            let click1 = exp(-t * 210.0) * (0.65 * highPassed + 0.35 * sin(2.0 * .pi * 1500.0 * t))
            let t2 = t - 0.026
            let click2 = t2 >= 0
                ? exp(-t2 * 165.0) * (0.55 * highPassed + 0.45 * sin(2.0 * .pi * 920.0 * t2))
                : 0.0
            let value = (click1 + click2 * 0.8) * 0.75
            samples[i] = Int16(max(-1.0, min(1.0, value)) * 26_000.0)
        }
        return SoundClip.wav(samples, channels: 1, sampleRate: sampleRate)
    }
}
