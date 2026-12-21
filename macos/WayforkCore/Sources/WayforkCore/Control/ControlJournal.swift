import Foundation

public enum ControlJournalLoadResult: Sendable, Equatable {
    case none
    case valid(PendingControlChange)
    case corrupt(String)
}

/// Atomic `0600` persistence for `control-pending.json`. Never removes a corrupt journal.
public struct ControlJournal: Sendable {
    public let url: URL

    public init(url: URL = ControlPaths.pending()) {
        self.url = url
    }

    public func load() -> ControlJournalLoadResult {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return .none
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .corrupt(
                "cannot read \(url.lastPathComponent): \(error.localizedDescription)")
        }
        do {
            let pending = try JSONCoding.decoder.decode(PendingControlChange.self, from: data)
            return .valid(pending)
        } catch {
            return .corrupt(
                "\(url.lastPathComponent) could not be parsed; all writes are blocked until inspected (\(error.localizedDescription))."
            )
        }
    }

    public func save(_ pending: PendingControlChange) throws {
        let data = try JSONCoding.prettyEncoder.encode(pending)
        try data.write(to: url, options: [.atomic])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public func remove() throws {
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}
