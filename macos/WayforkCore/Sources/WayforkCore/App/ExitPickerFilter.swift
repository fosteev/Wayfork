import Foundation

/// Pure filtering and keyboard-navigation helpers for the searchable exit picker popover.
public enum ExitPickerFilter {
    /// Returns true when every whitespace-separated token in `query` matches at least one of
    /// `fields` (case- and diacritic-insensitive). Empty / whitespace-only queries match all.
    public static func matches(query: String, fields: [String]) -> Bool {
        let tokens =
            query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return true }
        return tokens.allSatisfy { token in
            fields.contains { field in
                field.range(of: token, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }

    /// Moves `current` by `delta` (+1 down, -1 up) within `orderedIDs`, wrapping at edges.
    /// When `current` is nil or not in `orderedIDs`, returns the first item for downward
    /// movement and the last item for upward movement.
    public static func step<ID: Equatable>(
        from current: ID?, delta: Int, in orderedIDs: [ID]
    ) -> ID? {
        guard !orderedIDs.isEmpty else { return nil }
        guard let current, let index = orderedIDs.firstIndex(of: current) else {
            return delta >= 0 ? orderedIDs.first : orderedIDs.last
        }
        let count = orderedIDs.count
        let next = ((index + delta) % count + count) % count
        return orderedIDs[next]
    }
}
