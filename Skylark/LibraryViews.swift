import SwiftUI
import UIKit

struct HistoryView: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.history) { entry in
                    Button {
                        store.openInNewTab(entry.urlString)
                        dismiss()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.title.isEmpty ? entry.urlString : entry.title)
                                .lineLimit(1)
                            Text(entry.urlString)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .onDelete { offsets in
                    store.history.remove(atOffsets: offsets)
                    store.persist()
                }
            }
            .overlay {
                if store.history.isEmpty {
                    ContentUnavailableView("No History", systemImage: "clock")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("History")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("Clear", role: .destructive) { store.clearHistory() }
                        .disabled(store.history.isEmpty)
                }
            }
        }
    }
}

struct BookmarksView: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.bookmarks) { bookmark in
                    Button {
                        store.openInNewTab(bookmark.urlString)
                        dismiss()
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bookmark.title).lineLimit(1)
                                Text(bookmark.folder.map { "\($0) · \(bookmark.urlString)" }
                                     ?? bookmark.urlString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if bookmark.quickDial == true {
                                Image(systemName: "pin.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel(Text("Quick Dial"))
                            }
                        }
                    }
                    .contextMenu {
                        Button {
                            store.toggleQuickDial(bookmark)
                        } label: {
                            Label(bookmark.quickDial == true
                                  ? "Remove from Quick Dial"
                                  : "Add to Quick Dial",
                                  systemImage: bookmark.quickDial == true
                                  ? "pin.slash" : "pin")
                        }
                        Button {
                            UIPasteboard.general.string = bookmark.urlString
                        } label: {
                            Label("Copy Link", systemImage: "doc.on.doc")
                        }
                    }
                }
                .onDelete { offsets in
                    store.bookmarks.remove(atOffsets: offsets)
                    store.persist()
                }
                .onMove { source, destination in
                    store.bookmarks.move(fromOffsets: source, toOffset: destination)
                    store.persist()
                }
            }
            .overlay {
                if store.bookmarks.isEmpty {
                    ContentUnavailableView("No Bookmarks", systemImage: "bookmark")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Bookmarks")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) { EditButton() }
            }
        }
    }
}

struct DownloadsView: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @State private var shareItem: ShareItem?

    struct ShareItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.downloads) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: iconName(item))
                                .foregroundStyle(item.effectiveState == "failed" ? .red : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.fileName).lineLimit(1)
                                Text(statusText(item))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            controls(item)
                        }
                        if item.effectiveState == "downloading" || item.effectiveState == "paused" {
                            if let progress = item.progress {
                                ProgressView(value: progress)
                            } else {
                                ProgressView()
                            }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            store.removeDownload(item)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .overlay {
                if store.downloads.isEmpty {
                    ContentUnavailableView("No Downloads", systemImage: "arrow.down.circle")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Downloads")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .sheet(item: $shareItem) { item in
                ShareSheet(items: [item.url])
            }
        }
    }

    @ViewBuilder
    private func controls(_ item: DownloadItem) -> some View {
        switch item.effectiveState {
        case "downloading":
            Button { DownloadManager.shared.pause(item.id) } label: {
                Image(systemName: "pause.circle")
            }
            .buttonStyle(.borderless)
            Button { DownloadManager.shared.cancel(item.id) } label: {
                Image(systemName: "xmark.circle")
            }
            .buttonStyle(.borderless)
        case "paused":
            Button { DownloadManager.shared.resume(item.id) } label: {
                Label("Resume", systemImage: "play.circle")
                    .font(.caption.bold())
            }
            .buttonStyle(.borderless)
        case "failed", "cancelled":
            Button { DownloadManager.shared.resume(item.id) } label: {
                Label("Retry", systemImage: "arrow.clockwise.circle")
                    .font(.caption.bold())
            }
            .buttonStyle(.borderless)
        default:
            if !item.failed {
                Button {
                    shareItem = ShareItem(url: URL(fileURLWithPath: item.filePath))
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.borderless)
            }
        }
    }

    private func iconName(_ item: DownloadItem) -> String {
        switch item.effectiveState {
        case "failed": return "exclamationmark.triangle"
        case "finished": return "doc"
        case "paused": return "pause.circle"
        case "cancelled": return "xmark.circle"
        default: return "arrow.down.circle"
        }
    }

    private func statusText(_ item: DownloadItem) -> String {
        switch item.effectiveState {
        case "failed":
            return String(localized: "Failed")
        case "cancelled":
            return String(localized: "Cancelled")
        case "finished":
            return fileSizeText(item)
        case "paused":
            return String(localized: "Paused") + " · " + progressText(item)
        default:
            var parts = [String(localized: "Downloading")]
            let progress = progressText(item)
            if !progress.isEmpty { parts.append(progress) }
            if let speed = item.speedBytesPerSecond, speed > 0 {
                parts.append(ByteCountFormatter.string(
                    fromByteCount: Int64(speed), countStyle: .file) + "/s")
            }
            if let eta = item.etaSeconds, eta.isFinite, eta > 0 {
                parts.append(etaText(eta))
            }
            if let segments = item.segments, segments.count > 1 {
                let done = segments.filter { $0.isFinished }.count
                parts.append("\(done)/\(segments.count) " + String(localized: "segments"))
            }
            return parts.joined(separator: " · ")
        }
    }

    private func progressText(_ item: DownloadItem) -> String {
        let written = item.bytesWritten ?? 0
        var text = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
        if let total = item.totalBytes, total > 0 {
            text += " / " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
            if let progress = item.progress {
                text += " (\(Int((progress * 100).rounded()))%)"
            }
        }
        return text
    }

    private func etaText(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)s" }
        if total < 3600 { return "\(total / 60)m \(total % 60)s" }
        return "\(total / 3600)h \((total % 3600) / 60)m"
    }

    private func fileSizeText(_ item: DownloadItem) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: item.filePath)
        guard let size = (attrs?[.size] as? NSNumber)?.int64Value else { return "" }
        return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

struct UserscriptsView: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @State private var editing: Userscript?

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.userscripts) { script in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(script.name.isEmpty ? String(localized: "Untitled Script") : script.name)
                            Text(script.match.isEmpty ? "*" : script.match)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle("", isOn: Binding(
                            get: { script.enabled },
                            set: { value in
                                var copy = script
                                copy.enabled = value
                                store.saveUserscript(copy)
                            }))
                            .labelsHidden()
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { editing = script }
                    .swipeActions {
                        Button(role: .destructive) {
                            store.deleteUserscript(script)
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                }
            }
            .overlay {
                if store.userscripts.isEmpty {
                    ContentUnavailableView("No Userscripts", systemImage: "curlybraces")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Userscripts")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editing = Userscript(name: "", match: "*", code: "")
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(item: $editing) { script in
                UserscriptEditor(store: store, script: script)
            }
        }
    }
}

struct UserscriptEditor: View {
    @ObservedObject var store: BrowserStore
    @Environment(\.dismiss) private var dismiss
    @State var script: Userscript

    var body: some View {
        NavigationStack {
            Form {
                Section("Script") {
                    TextField("Name", text: $script.name)
                    TextField("Match (host contains, or *)", text: $script.match)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                    Picker("Run At", selection: $script.runAtStart) {
                        Text("Document End").tag(false)
                        Text("Document Start").tag(true)
                    }
                    Toggle("Enabled", isOn: $script.enabled)
                }
                Section("Code") {
                    TextEditor(text: $script.code)
                        .font(.system(.footnote, design: .monospaced))
                        .frame(minHeight: 220)
                        .autocapitalization(.none)
                        .autocorrectionDisabled()
                }
            }
            .navigationTitle(script.name.isEmpty ? String(localized: "New Script") : script.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        store.saveUserscript(script)
                        dismiss()
                    }
                }
            }
        }
    }
}
