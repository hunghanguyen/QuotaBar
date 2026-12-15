import SwiftUI

public struct PopoverView: View {
    @ObservedObject private var store: QuotaStore
    private let onQuit: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    public init(store: QuotaStore, onQuit: @escaping () -> Void) {
        self.store = store
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TimelineView(.periodic(from: .now, by: 30)) { context in
                VStack(alignment: .leading, spacing: 10) {
                    headerView(now: context.date)

                    Divider()

                    ProviderCardView(
                        title: "Claude",
                        badge: store.claude.quota?.planLabel,
                        state: store.claude,
                        now: context.date,
                        isDark: colorScheme == .dark
                    )

                    ProviderCardView(
                        title: "Antigravity",
                        badge: "Gemini",
                        state: store.antigravity,
                        now: context.date,
                        isDark: colorScheme == .dark
                    )
                }
            }

            Divider()

            controlsSection

            Divider()

            footerSection
        }
        .padding(12)
        .frame(width: 310)
    }

    private func headerView(now: Date) -> some View {
        HStack(spacing: 8) {
            Text("QuotaBar")
                .font(.headline)

            Spacer()

            Text(QuotaFormatting.relativeUpdatedText(from: store.lastUpdatedAt, now: now))
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Button {
                Task {
                    await store.refresh(manual: true)
                }
            } label: {
                RefreshButtonIcon(isRefreshing: store.isRefreshing)
            }
            .buttonStyle(.borderless)
            .disabled(store.isRefreshing)
            .help("Làm mới")
            .accessibilityLabel("Làm mới")
        }
    }

    private var controlsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Hiện % trên menu bar", isOn: $store.showPercentageInMenuBar)
                .toggleStyle(.switch)
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 2) {
                Toggle(
                    "Mở cùng macOS",
                    isOn: Binding(
                        get: { store.launchAtLoginEnabled },
                        set: { store.setLaunchAtLogin($0) }
                    )
                )
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(!store.isLaunchAtLoginSupported)

                if !store.isLaunchAtLoginSupported {
                    Text("Cần chạy từ QuotaBar.app")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .font(.subheadline)
    }

    private var footerSection: some View {
        HStack {
            Spacer()
            Button("Thoát") {
                onQuit()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }
}

private struct RefreshButtonIcon: View {
    let isRefreshing: Bool
    @State private var angle: Double = 0

    var body: some View {
        Image(systemName: "arrow.clockwise")
            .font(.system(size: 13, weight: .medium))
            .rotationEffect(.degrees(angle))
            .frame(width: 20, height: 20)
            .onChange(of: isRefreshing, initial: true) { _, refreshing in
                if refreshing {
                    angle = 0
                    withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                        angle = 360
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.2)) {
                        angle = 0
                    }
                }
            }
    }
}

private struct ProviderCardView: View {
    let title: String
    let badge: String?
    let state: ProviderState
    let now: Date
    let isDark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 7, height: 7)

                Text(title)
                    .font(.subheadline.weight(.semibold))

                if let badge, !badge.isEmpty {
                    Text(badge)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(
                            Capsule()
                                .fill(Color.secondary.opacity(0.14))
                        )
                }

                Spacer()

                if state.isLoading && state.quota == nil {
                    ProgressView()
                        .controlSize(.mini)
                }
            }

            if let quota = state.quota {
                let fiveHourResetText: String? = quota.weekly.roundedPercent == 0
                    ? "Đã hết hạn mức tuần"
                    : QuotaFormatting.resetText(
                        for: quota.fiveHour,
                        now: now,
                        includeClockTime: false
                    )

                QuotaRowView(
                    label: "5h limit",
                    window: quota.fiveHour,
                    resetText: fiveHourResetText,
                    isDark: isDark
                )

                QuotaRowView(
                    label: "Weekly limit",
                    window: quota.weekly,
                    resetText: QuotaFormatting.resetText(
                        for: quota.weekly,
                        now: now,
                        includeClockTime: true
                    ),
                    isDark: isDark
                )
            } else if state.isLoading {
                Text("Đang tải dữ liệu...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if state.errorMessage == nil {
                Text("Chưa có dữ liệu")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let errorMessage = state.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .padding(.top, 1)

                    Text(errorMessage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(isDark ? 0.06 : 0.04))
        )
    }

    private var statusDotColor: Color {
        guard let quota = state.quota else {
            return state.errorMessage != nil ? .orange : .secondary.opacity(0.5)
        }
        let dominantSeverity = maxSeverity(quota.fiveHour.severity, quota.weekly.severity)
        return Color(
            nsColor: MenuBarRingRenderer.color(
                for: dominantSeverity,
                isDarkAppearance: isDark
            )
        )
    }

    private func maxSeverity(_ lhs: QuotaSeverity, _ rhs: QuotaSeverity) -> QuotaSeverity {
        switch (lhs, rhs) {
        case (.critical, _), (_, .critical):
            return .critical
        case (.warning, _), (_, .warning):
            return .warning
        default:
            return .normal
        }
    }
}

private struct QuotaRowView: View {
    let label: String
    let window: QuotaWindow
    let resetText: String?
    let isDark: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                Spacer()

                Text("\(window.roundedPercent)% còn lại")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
            }

            GeometryReader { geometry in
                let clamped = window.remainingPercent.isFinite
                    ? min(max(window.remainingPercent, 0), 100)
                    : 0
                let fraction = CGFloat(clamped / 100.0)
                let fillWidth = max(fraction > 0 ? 4 : 0, geometry.size.width * fraction)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(isDark ? 0.12 : 0.10))

                    if fillWidth > 0 {
                        Capsule()
                            .fill(barColor)
                            .frame(width: min(fillWidth, geometry.size.width))
                    }
                }
            }
            .frame(height: 6)

            if let resetText {
                Text(resetText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var barColor: Color {
        Color(
            nsColor: MenuBarRingRenderer.color(
                for: window.severity,
                isDarkAppearance: isDark
            )
        )
    }
}
