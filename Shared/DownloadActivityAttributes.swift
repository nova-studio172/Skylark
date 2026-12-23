import ActivityKit
import Foundation

/// Shared between the app and the SkylarkWidgets extension (both targets
/// include the Shared/ folder in project.yml).
struct DownloadActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// 0...1, or -1 when total size is unknown.
        var progress: Double
        var bytesWritten: Int64
        var totalBytes: Int64
        /// Bytes per second, 0 when unknown.
        var speed: Double
        var etaSeconds: Double?
        /// "downloading" | "paused" | "finished" | "failed"
        var state: String
    }

    var fileName: String
    var downloadID: String
}
