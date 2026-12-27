import ActivityKit
import SharedModels
import SwiftUI
import WidgetKit

@main
struct RemoteSessionLiveActivityBundle: WidgetBundle {
    var body: some Widget {
        RemoteSessionLiveActivityWidget()
    }
}

struct RemoteSessionLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RemoteSessionActivityAttributes.self) { context in
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(accentColor(for: context).opacity(0.16))
                            .frame(width: 50, height: 50)
                        Image(systemName: context.state.isReconnecting ? "arrow.triangle.2.circlepath" : "desktopcomputer")
                            .font(.system(size: 22, weight: .semibold))
                            .foregroundStyle(accentColor(for: context))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .center, spacing: 8) {
                            Text(context.state.hostDisplayName)
                                .font(.headline.weight(.semibold))
                                .lineLimit(1)
                            statusBadge(for: context)
                            Spacer(minLength: 8)
                            liveElapsedText(context.state.startedAt, font: .headline.monospacedDigit())
                        }

                        HStack(spacing: 12) {
                            metricPill(systemImage: "wifi", text: context.state.qualitySummary)
                            metricPill(
                                systemImage: context.state.isReconnecting ? "arrow.clockwise" : "lock.shield",
                                text: context.state.isReconnecting ? "Restoring" : "Connected"
                            )
                        }
                    }
                }

                Text(context.state.isReconnecting ? "Trying to restore your remote session." : "Remote session is active and ready.")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.72))
                    .lineLimit(2)

                if let summary = context.state.agentSummary, !summary.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: context.state.pendingApprovalCount > 0 ? "exclamationmark.triangle.fill" : "sparkles")
                            .foregroundStyle(context.state.pendingApprovalCount > 0 ? Color.orange : Color.white.opacity(0.75))
                        Text(context.state.pendingApprovalCount > 0
                             ? "\(summary) · \(context.state.pendingApprovalCount) pending"
                             : summary)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(1)
                    }
                }
            }
            .padding(16)
            .widgetURL(URL(string: "vampcontrol://session"))
            .activityBackgroundTint(Color(red: 0.08, green: 0.08, blue: 0.11).opacity(0.96))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(context.state.hostDisplayName)
                            .font(.headline)
                            .lineLimit(1)
                        statusBadge(for: context)
                    }
                }
                DynamicIslandExpandedRegion(.trailing) {
                    VStack(alignment: .trailing, spacing: 5) {
                        liveElapsedText(context.state.startedAt, font: .headline.monospacedDigit())
                        Label(context.state.qualitySummary, systemImage: "wifi")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        Label(
                            context.state.isReconnecting ? "Reconnecting to host" : "Remote session active",
                            systemImage: context.state.isReconnecting ? "arrow.triangle.2.circlepath" : "display"
                        )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(context.state.isReconnecting ? .orange : .primary)
                        Spacer()
                        Text(context.state.isReconnecting ? "Hold tight" : "Live session")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            } compactLeading: {
                HStack(spacing: 4) {
                    Image(systemName: context.state.isReconnecting ? "wifi.slash" : "desktopcomputer")
                    Text(compactQualityText(context.state.qualitySummary))
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                .foregroundStyle(accentColor(for: context))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(accessibleQualityLabel(context.state.qualitySummary, isReconnecting: context.state.isReconnecting))
            } compactTrailing: {
                liveElapsedText(context.state.startedAt, font: .caption2.monospacedDigit())
                    .frame(maxWidth: 46, alignment: .trailing)
                    .minimumScaleFactor(0.7)
                    .lineLimit(1)
            } minimal: {
                Image(systemName: context.state.isReconnecting ? "wifi.slash" : "display")
                    .accessibilityLabel(context.state.isReconnecting ? Text("Reconnecting") : Text("Remote session active"))
            }
            .widgetURL(URL(string: "vampcontrol://session"))
            .keylineTint(accentColor(for: context))
        }
    }

    @ViewBuilder
    private func liveElapsedText(_ startedAt: Date, font: Font) -> some View {
        Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
            .font(font)
            .foregroundStyle(.white.opacity(0.94))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
    }

    private func compactQualityText(_ summary: String) -> String {
        switch summary.lowercased() {
        case "excellent":
            return String(localized: "EX")
        case "good":
            return String(localized: "GD")
        case "fair":
            return String(localized: "OK")
        case "poor":
            return String(localized: "LOW")
        default:
            return summary.prefix(2).uppercased()
        }
    }

    private func accessibleQualityLabel(_ summary: String, isReconnecting: Bool) -> Text {
        if isReconnecting {
            return Text("Reconnecting, signal quality \(summary)")
        }
        switch summary.lowercased() {
        case "excellent":
            return Text("Connection quality excellent")
        case "good":
            return Text("Connection quality good")
        case "fair":
            return Text("Connection quality fair")
        case "poor":
            return Text("Connection quality poor")
        default:
            return Text("Connection quality \(summary)")
        }
    }

    private func accentColor(for context: ActivityViewContext<RemoteSessionActivityAttributes>) -> Color {
        context.state.isReconnecting ? .orange : .green
    }

    private func statusBadge(for context: ActivityViewContext<RemoteSessionActivityAttributes>) -> some View {
        Text(context.state.isReconnecting ? "Restoring" : "Live")
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(accentColor(for: context).opacity(0.18), in: Capsule())
            .foregroundStyle(accentColor(for: context))
    }

    private func metricPill(systemImage: String, text: String) -> some View {
        Label(text, systemImage: systemImage)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white.opacity(0.88))
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(.white.opacity(0.08), in: Capsule())
    }
}
