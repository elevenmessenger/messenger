import Foundation

public enum PinnedChatOrder {
    /// Only ids in the pinned section are accepted. Removing the source before
    /// calculating the destination makes upward/downward and adjacent drops symmetric.
    public static func moving(_ source: String, relativeTo target: String, after: Bool,
                              in ids: [String]) -> [String]? {
        guard source != target, ids.contains(source), ids.contains(target),
              Set(ids).count == ids.count else { return nil }
        var result = ids.filter { $0 != source }
        guard let index = result.firstIndex(of: target) else { return nil }
        result.insert(source, at: index + (after ? 1 : 0))
        return result == ids ? nil : result
    }
}
