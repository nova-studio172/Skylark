import ActivityKit
import SwiftUI
import WidgetKit

@main
struct SkylarkWidgetsBundle: WidgetBundle {
    var body: some Widget {
        DownloadLiveActivity()
    }
}

struct DownloadLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DownloadActivityAttributes.self) { context in
            // Lock Screen / banner presentation.
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: iconName(context.state.state))
                        .foregroundStyle(.blue)
                    Text(context.attributes.fileName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(percentText(context.state))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: max(0, min(1, context.state.progress)))
                    .tint(.blue)
                Text(detailText(context.state))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(14)
            .activityBackgroundTint(Color.black.opacity(0.55))
            .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: iconName(context.state.state))
                        .foregroundStyle(.blue)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(percentText(context.state))
                        .font(.headline.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.fileName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: max(0, min(1, context.state.progress)))
                            .tint(.blue)
                        Text(detailText(context.state))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            } compactLeading: {
                Image(systemName: iconName(context.state.state))
                    .foregroundStyle(.blue)
            } compactTrailing: {
                Text(percentText(context.state))
                    .font(.caption.monospacedDigit())
            } minimal: {
                Image(systemName: iconName(context.state.state))
                    .foregroundStyle(.blue)
            }
        }
    }

    private func iconName(_ state: String) -> String {
        switch state {
        case "finished": return "checkmark.circle.fill"
        case "failed": return "exclamationmark.triangle.fill"
        case "paused": return "pause.circle.fill"
        default: return "arrow.down.circle.fill"
        }
    }

    private func percentText(_ state: DownloadActivityAttributes.ContentState) -> String {
        if state.state == "finished" { return "100%" }
        guard state.progress >= 0 else { return "…" }
        return "\(Int((state.progress * 100).rounded()))%"
    }

    private func detailText(_ state: DownloadActivityAttributes.ContentState) -> String {
        let written = ByteCountFormatter.string(fromByteCount: state.bytesWritten, countStyle: .file)
        switch state.state {
        case "finished":
            return String(localized: "Download finished") + " · \(written)"
        case "failed":
            return String(localized: "Download failed")
        case "paused":
            return String(localized: "Paused") + " · \(written)"
        default:
            var parts = [written]
            if state.totalBytes > 0 {
                parts[0] += " / " + ByteCountFormatter.string(fromByteCount: state.totalBytes, countStyle: .file)
            }
            if state.speed > 0 {
                parts.append(ByteCountFormatter.string(fromByteCount: Int64(state.speed), countStyle: .file) + "/s")
            }
            if let eta = state.etaSeconds, eta.isFinite, eta > 0 {
                parts.append(etaText(eta))
            }
            return parts.joined(separator: " · ")
        }
    }

    private func etaText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \((total % 3600) / 60)m"
    }
}
