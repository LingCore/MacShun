// SPDX-License-Identifier: MIT

import AppKit
import SwiftUI

/// NSMenu 以自定义视图的 frame 为准。风扇数变化时重新量高度，其余刷新只更新读数。
final class PerformanceDashboardHost: NSHostingView<PerformanceDashboard> {
    init(snapshot: PerformanceSnapshot) {
        super.init(rootView: PerformanceDashboard(snapshot: snapshot))
        autoresizingMask = [.width]
        setFrameSize(fittingSize)
    }

    @MainActor required init(rootView: PerformanceDashboard) { super.init(rootView: rootView) }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    func update(_ snapshot: PerformanceSnapshot) {
        let previousRows = rootView.fanRows
        rootView = PerformanceDashboard(snapshot: snapshot)
        if rootView.fanRows != previousRows {
            setFrameSize(NSSize(width: frame.width, height: fittingSize.height))
        }
    }
}

struct PerformanceDashboard: View {
    let snapshot: PerformanceSnapshot
    var fanRows: Int { max(1, snapshot.fanSpeeds?.count ?? 0) }

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 10) {
                gauge(.cpu, color: .blue)
                gauge(.gpu, color: .indigo)
                gauge(.memory, color: .teal)
            }
            Divider()
            VStack(spacing: 5) {
                reading(L("内存用量"), symbol: "memorychip", value: snapshot.memory?.description ?? missing(.memory))
                reading(L("网速"), symbol: "arrow.up.arrow.down", value: snapshot.network?.detailedDescription ?? missing(.network))
                reading(L("芯片温度"), symbol: "thermometer.medium", value: snapshot.temperature == nil ? missing(.temperature) : snapshot.text(.temperature))
                if let speeds = snapshot.fanSpeeds, !speeds.isEmpty {
                    ForEach(speeds.indices, id: \.self) { index in
                        reading(speeds.count == 1 ? L("风扇") : L("风扇 %ld", index + 1), symbol: "fan",
                                value: speeds[index].map { "\($0) RPM" } ?? L("暂不可用"))
                    }
                } else {
                    reading(L("风扇"), symbol: "fan", value: snapshot.fanSpeeds != nil ? L("无风扇") : missingReading)
                }
            }
        }
        .padding(.horizontal, 15)
        .padding(.top, 8)
        .padding(.bottom, 7)
        .frame(minWidth: 296)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var missingReading: String { snapshot.sampledForMenu ? L("暂不可用") : L("正在读取…") }

    private func missing(_ metric: PerformanceMetric) -> String {
        if (metric == .cpu && snapshot.cpuPending) || (metric == .network && snapshot.networkPending) {
            return L("正在读取…")
        }
        return missingReading
    }

    private func gauge(_ metric: PerformanceMetric, color: Color) -> some View {
        let value = snapshot.value(metric)
        let stroke = StrokeStyle(lineWidth: 4, lineCap: .round)
        let arc = 0.77
        return VStack(spacing: 0) {
            ZStack {
                Circle().trim(from: 0, to: arc)
                    .stroke(color.opacity(0.20), style: stroke)
                    .rotationEffect(.degrees(131.4))
                if let value, value > 0 {
                    Circle().trim(from: 0, to: arc * min(value, 100) / 100)
                        .stroke(color, style: stroke)
                        .rotationEffect(.degrees(131.4))
                }
                Text(snapshot.text(metric, compact: true))
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
            }
            .frame(width: 48, height: 48)
            Text(metric.title).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(metric.title)
        .accessibilityValue(value == nil ? missing(metric) : snapshot.text(metric))
    }

    private func reading(_ title: String, symbol: String, value: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: symbol).frame(width: 15).foregroundStyle(.secondary).accessibilityHidden(true)
            Text(title)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 10)
            Text(value)
                .monospacedDigit()
                .lineLimit(1)
        }
        .font(.callout)
        .accessibilityElement(children: .combine)
    }
}
