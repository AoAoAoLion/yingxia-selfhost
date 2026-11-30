import Foundation

/// Stands in for Sources/TVCore/Diagnostics.swift, which pulls in the rest of the module. The harness
/// copies this next to CloudSync.swift and ServerSyncStore.swift; only the two calls those files make
/// are modelled.
public enum LogLevel { case info, warning }

public final class Diagnostics: @unchecked Sendable {
    public static let shared = Diagnostics()
    public func record(_ level: LogLevel = .info, _ category: String, _ message: String) {}
    public func failure(_ category: String, _ context: String, _ error: Error) {}
}
