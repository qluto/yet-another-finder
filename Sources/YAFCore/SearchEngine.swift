import Foundation

public struct Hit: Sendable, Hashable {
    public let chunk: Int32
    public let index: Int32
    public let score: Int32
    public let length: Int32
}

@inline(__always)
func ranksBefore(_ a: Hit, _ b: Hit) -> Bool {
    if a.score != b.score { return a.score > b.score }
    if a.length != b.length { return a.length < b.length }
    if a.chunk != b.chunk { return a.chunk < b.chunk }
    return a.index < b.index
}

public struct SearchResult: Sendable {
    public let top: [Hit]
    public let total: Int
    public let scanned: Int
    public let elapsed: Double
    public let refined: Bool
}

/// Stateful search over a growing `FileIndex`. Not thread-safe: drive it from one serial queue.
/// When the new query refines the previous one, only previous hits are re-scored and only
/// chunks that arrived since the last search are scanned in full.
public final class SearchSession {
    public let scope: [UInt8]
    private var lastQuery: FuzzyQuery?
    private var lastIndexID: Int?
    private var hitsPerChunk: [[Hit]] = []
    public var limit: Int

    /// - Parameter scope: relative path prefix (without trailing slash) inside the index; empty = whole index.
    public init(scope: String = "", limit: Int = 500) {
        self.scope = scope.isEmpty ? [] : Array(scope.precomposedStringWithCanonicalMapping.utf8) + [UInt8(ascii: "/")]
        self.limit = limit
    }

    public func search(_ query: FuzzyQuery, in snapshot: FileIndex.Snapshot) -> SearchResult {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let chunks = snapshot.chunks
        // Previous hits are chunk positions: only reusable against the same (append-only) index.
        let refine = lastIndexID == snapshot.indexID && (lastQuery.map { query.refines($0) } ?? false)
        if !refine { hitsPerChunk = [] }
        let previous = hitsPerChunk
        var next = [[Hit]](repeating: [], count: chunks.count)
        let scope = self.scope
        let scanned = Atomicish()

        next.withUnsafeMutableBufferPointer { buffer in
            let out = UnsafeSendableBuffer(base: buffer.baseAddress!)
            DispatchQueue.concurrentPerform(iterations: chunks.count) { ci in
                let chunk = chunks[ci]
                let only: [Hit]? = refine && ci < previous.count ? previous[ci] : nil
                // One specialized loop per case mode, rather than a branch per entry.
                let hits = query.caseSensitive
                    ? Self.scan(chunk, ci, only: only, query: query, scope: scope, fold: AsStored.self)
                    : Self.scan(chunk, ci, only: only, query: query, scope: scope, fold: ASCIILower.self)
                scanned.add(only?.count ?? chunk.count)
                out.base[ci] = hits
            }
        }
        hitsPerChunk = next
        lastQuery = query
        lastIndexID = snapshot.indexID

        let top = Self.topK(next, limit)
        let total = next.reduce(0) { $0 + $1.count }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
        return SearchResult(top: top, total: total, scanned: scanned.value, elapsed: elapsed, refined: refine)
    }

    /// Hits in one chunk: every entry, or only the entries in `only` (refining earlier hits).
    private static func scan<F: ByteFold>(_ chunk: IndexChunk, _ ci: Int, only: [Hit]?, query: FuzzyQuery,
                                          scope: [UInt8], fold: F.Type) -> [Hit] {
        let filter = query.filter, hasFilter = !query.filter.isEmpty, hasTerms = query.hasTerms
        var hits: [Hit] = []
        chunk.bytes.withUnsafeBufferPointer { text in
            chunk.starts.withUnsafeBufferPointer { starts in
                func test(_ i: Int) {
                    let s = Int(starts[i]), e = Int(starts[i + 1])
                    var start = s
                    if !scope.isEmpty {
                        guard e - s > scope.count, hasPrefix(text, s, scope) else { return }
                        start = s + scope.count
                    }
                    let base = max(0, Int(chunk.baseOffsets[i]) - (start - s))
                    if hasFilter {
                        let f = chunk.flags[i]
                        let pkg = f.contains(.package)
                        guard filter.matches(name: text[(s + Int(chunk.baseOffsets[i]))..<e],
                                             isFolder: f.contains(.directory) && !pkg, isPackage: pkg,
                                             size: chunk.sizes[i], mtime: chunk.mtimes[i], now: query.now) else { return }
                        if !hasTerms {
                            hits.append(Hit(chunk: Int32(ci), index: Int32(i),
                                            score: filter.rank(size: chunk.sizes[i], mtime: chunk.mtimes[i]), length: Int32(e - start)))
                            return
                        }
                    }
                    if let sc = FuzzyMatcher.score(query, text, start, e, base, fold) {
                        hits.append(Hit(chunk: Int32(ci), index: Int32(i), score: sc, length: Int32(e - start)))
                    }
                }
                if let only {
                    for h in only { test(Int(h.index)) }
                } else {
                    for i in 0..<chunk.count { test(i) }
                }
            }
        }
        return hits
    }

    public func reset() {
        lastQuery = nil
        hitsPerChunk = []
    }

    static func topK(_ perChunk: [[Hit]], _ k: Int) -> [Hit] {
        // Each chunk contributes at most k candidates; chunks are small, so local sorts are cheap.
        var candidates: [Hit] = []
        for hits in perChunk {
            if hits.count <= k {
                candidates.append(contentsOf: hits)
            } else {
                candidates.append(contentsOf: hits.sorted(by: ranksBefore).prefix(k))
            }
        }
        candidates.sort(by: ranksBefore)
        return Array(candidates.prefix(k))
    }
}

@inline(__always)
func hasPrefix(_ text: UnsafeBufferPointer<UInt8>, _ at: Int, _ prefix: [UInt8]) -> Bool {
    for k in 0..<prefix.count where text[at + k] != prefix[k] { return false }
    return true
}

private final class Atomicish: @unchecked Sendable {
    private let lock = NSLock()
    private var v = 0
    func add(_ n: Int) { lock.lock(); v += n; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return v }
}

/// Each concurrentPerform iteration writes a distinct slot, so sharing the base pointer is race-free.
private struct UnsafeSendableBuffer<T>: @unchecked Sendable {
    let base: UnsafeMutablePointer<T>
}
