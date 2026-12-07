import Foundation
import OSLog
import BridgeShared

public final class EventJournal {
    private let logger = Logger(subsystem: "com.btconsole.BTConsoleBridge", category: "session")
    public private(set) var entries: [LogEntry] = []
    public init() {}
    /// Callers use fixed event descriptions or framework errors. Never pass buffers or pairing replies.
    public func record(_ message: String, address: String? = nil) {
        entries.append(LogEntry(address: address, message: message))
        if entries.count > 200 { entries.removeFirst(entries.count - 200) }
        logger.info("\(message, privacy: .public) device=\(address ?? "-", privacy: .private(mask: .hash))")
    }
}
