import Foundation

/// A budget suspends comparison, never evicts an earlier representative. Every
/// member matches its own representative directly; similarity is not transitive.
struct DeepRepresentativeSearch: Codable, Equatable, Sendable {
    let algorithm: String
    let scope: String
    let orderedIDs: [String]
    private(set) var candidateIndex = 0
    private(set) var anchorIndex = 0
    private(set) var groups: [[String]] = []
    private(set) var skippedIDs: Set<String> = []

    var remaining: Int { max(0, orderedIDs.count - candidateIndex) }
    var complete: Bool { candidateIndex == orderedIDs.count }
    var clusteredIDs: [[String]] { groups.filter { $0.count > 1 } }

    func isCurrent(algorithm: String, scope: String, ids: [String]) -> Bool {
        let processed = Set(ids.prefix(max(0, min(candidateIndex, ids.count))))
        return self.algorithm == algorithm && self.scope == scope && orderedIDs == ids
            && candidateIndex >= 0 && candidateIndex <= ids.count && anchorIndex >= 0 && anchorIndex <= groups.count
            && groups.allSatisfy { !$0.isEmpty && $0.allSatisfy(processed.contains) }
            && Set(groups.flatMap { $0 }).count == groups.reduce(0) { $0 + $1.count }
            && Set(orderedIDs).count == orderedIDs.count
            && Set(groups.flatMap { $0 }).isDisjoint(with: skippedIDs)
            && Set(groups.flatMap { $0 }).union(skippedIDs) == processed
    }

    mutating func nextPair(ready: Set<String>, terminal: Set<String>) -> (anchor: String, candidate: String)? {
        while candidateIndex < orderedIDs.count {
            let candidate = orderedIDs[candidateIndex]
            if terminal.contains(candidate) { skippedIDs.insert(candidate); advance(); continue }
            guard ready.contains(candidate) else { return nil }
            if anchorIndex == groups.count {
                groups.append([candidate]); advance(); continue
            }
            return (groups[anchorIndex][0], candidate)
        }
        return nil
    }

    mutating func record(matches: Bool) {
        guard candidateIndex < orderedIDs.count, anchorIndex < groups.count else { return }
        if matches { groups[anchorIndex].append(orderedIDs[candidateIndex]); advance() }
        else { anchorIndex += 1 }
    }

    private mutating func advance() { candidateIndex += 1; anchorIndex = 0 }
}
