import Foundation
import Observation

/// Tiny shared, on-screen log. Newest entries first; capped ring buffer.
@Observable final class AppLog {
    static let shared = AppLog()
    private(set) var lines: [String] = []
    private let cap = 200
    @ObservationIgnored private var startTime: TimeInterval?

    func log(_ msg: String) {
        DispatchQueue.main.async {
            let now = ProcessInfo.processInfo.systemUptime
            if self.startTime == nil { self.startTime = now }
            let t = now - (self.startTime ?? now)
            self.lines.insert(String(format: "%6.2f  %@", t, msg), at: 0)
            if self.lines.count > self.cap { self.lines.removeLast(self.lines.count - self.cap) }
        }
    }
    func clear() { DispatchQueue.main.async { self.lines.removeAll(); self.startTime = nil } }
}
