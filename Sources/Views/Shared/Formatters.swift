import Foundation

/// 全局缓存格式化器，避免在 SwiftUI body 刷新中重复创建 `DateFormatter`。
enum Formatters {
    private static func makePOSIXFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = format
        return f
    }

    static let timeHMS: DateFormatter = makePOSIXFormatter("HH:mm:ss")

    static let timeHM: DateFormatter = makePOSIXFormatter("HH:mm")

    static let dateYMD: DateFormatter = makePOSIXFormatter("yyyy-MM-dd")

    static let dateShortMD: DateFormatter = makePOSIXFormatter("MM月dd日")

    static let dateTimeFull: DateFormatter = makePOSIXFormatter("yyyy-MM-dd HH:mm:ss")

    static let logTimestamp: DateFormatter = makePOSIXFormatter("yyyy-MM-dd HH:mm:ss.SSS")

    static let byteCount: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.allowedUnits = [.useBytes, .useKB, .useMB, .useGB]
        f.countStyle = .file
        return f
    }()

    static func durationHMS(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    static func durationCompact(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%dh %02dm", h, m)
        } else if m > 0 {
            return String(format: "%dm %02ds", m, s)
        } else {
            return "\(s)s"
        }
    }

    static func bytes(_ count: Int64) -> String {
        byteCount.string(fromByteCount: max(0, count))
    }
}
