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
                        UserscriptIconView(iconURL: script.iconURL, size: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(script.name.isEmpty ? String(localized: "Untitled Script") : script.name)
                            if script.version != nil || script.author != nil {
                                Text([script.version.map { "v\($0)" },
                                      script.author]
                                    .compactMap { $0 }
                                    .joined(separator: " · "))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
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

/// Script icon from @icon: http(s) URL, data: URI, or a
/// placeholder glyph when absent/unloadable.
struct UserscriptIconView: View {
    let iconURL: String?
    var size: CGFloat = 56

    var body: some View {
        Group {
            if let iconURL, iconURL.hasPrefix("data:"),
               let comma = iconURL.firstIndex(of: ","),
               let data = Data(base64Encoded:
                   String(iconURL[iconURL.index(after: comma)...])),
               let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFit()
            } else if let iconURL,
                      let url = URL(string: iconURL),
                      url.scheme == "http" || url.scheme == "https" {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFit()
                } placeholder: {
                    placeholder
                }
            } else {
                placeholder
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22))
    }

    private var placeholder: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.22)
                .fill(Color.accentColor.opacity(0.15))
            Image(systemName: "curlybraces")
                .font(.system(size: size * 0.45))
                .foregroundStyle(Color.accentColor)
        }
    }
}

/// Install sheet for a fetched *.user.js (Greasy Fork /
/// OpenUserJS / raw). Presented from ContentView when
/// store.pendingUserscriptInstall is set; Install/Cancel clear it.
struct UserscriptInstallSheet: View {
    @ObservedObject var store: BrowserStore
    let pending: PendingUserscriptInstall
    @State private var tab = 0 // 0 = overview, 1 = source

    private var script: Userscript { pending.script }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "curlybraces")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 40, height: 40)
                    .background(Color.accentColor.opacity(0.15),
                                in: RoundedRectangle(cornerRadius: 10))
                Text("Userscripts")
                    .font(.title3.weight(.semibold))
                Spacer()
            }
            .padding(.horizontal)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Picker("", selection: $tab) {
                Text("Overview").tag(0)
                Text("Source Code").tag(1)
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)

            if tab == 0 {
                overview
            } else {
                ScrollView([.vertical, .horizontal]) {
                    Text(script.code)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            }

            HStack(spacing: 12) {
                Button("Cancel") {
                    store.cancelPendingUserscriptInstall()
                }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity)
                Button("Install") {
                    store.installPendingUserscript()
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .padding()
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var overview: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .top, spacing: 14) {
                    UserscriptIconView(iconURL: script.iconURL, size: 60)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(script.name)
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        if let version = script.version {
                            detailRow("Version", "v\(version)")
                        }
                        if let author = script.author {
                            detailRow("Author", author)
                        }
                    }
                    Spacer()
                }
                if let description = script.scriptDescription,
                   !description.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Description")
                            .font(.subheadline.weight(.semibold))
                        Text(description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if let matches = script.matches, !matches.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Matches")
                            .font(.subheadline.weight(.semibold))
                        ForEach(Array(matches.enumerated()),
                                id: \.offset) { _, pattern in
                            Text(pattern)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                }
                if let sourceURL = script.sourceURL {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Source")
                            .font(.subheadline.weight(.semibold))
                        Text(sourceURL)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text("Malicious scripts may act against your wishes and violate your privacy! You should only install scripts from sources you trust.")
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(12)
                .background(Color.orange.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 12))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    private func detailRow(_ label: LocalizedStringKey,
                           _ value: String) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
    }
}
