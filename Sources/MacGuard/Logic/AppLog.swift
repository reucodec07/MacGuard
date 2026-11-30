import Foundation
#if canImport(os)
import os
#endif

/// Tiny logging shim so Foundation-only logic compiles (and can be unit-tested)
/// on non-Apple platforms as well as inside the macOS app.
struct AppLog {
    #if canImport(os)
    private let logger: Logger
    init(_ category: String) {
        logger = Logger(subsystem: "com.macguard", category: category)
    }
    func debug(_ message: String)   { logger.debug("\(message, privacy: .public)") }
    func info(_ message: String)    { logger.info("\(message, privacy: .public)") }
    func warning(_ message: String) { logger.warning("\(message, privacy: .public)") }
    func error(_ message: String)   { logger.error("\(message, privacy: .public)") }
    #else
    private let category: String
    init(_ category: String) { self.category = category }
    func debug(_ message: String)   {}
    func info(_ message: String)    { print("[\(category)] \(message)") }
    func warning(_ message: String) { print("[\(category)] WARN \(message)") }
    func error(_ message: String)   { print("[\(category)] ERROR \(message)") }
    #endif
}
