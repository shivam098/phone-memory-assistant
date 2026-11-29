import Accelerate
import Foundation

public protocol EmbeddingEngine: Sendable {
    var id: String { get }
    var dimension: Int { get }
    func isAvailable() -> Bool
    func embed(_ text: String, isQuery: Bool) -> [Float]
}

/// Hardware-accelerated vector operations & exact Top-K using Apple `Accelerate` (`vDSP`).
public enum VectorMath {
    public static func l2Normalize(_ vec: [Float]) -> [Float] {
        guard !vec.isEmpty else { return vec }
        var sumSq: Float = 0
        vDSP_svesq(vec, 1, &sumSq, vDSP_Length(vec.count))
        let norm = sqrt(sumSq)
        guard norm > 1e-8 else { return vec }
        var divisor = norm
        var out = [Float](repeating: 0, count: vec.count)
        vDSP_vsdiv(vec, 1, &divisor, &out, 1, vDSP_Length(vec.count))
        return out
    }

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard !a.isEmpty, a.count == b.count else { return 0 }
        let n = vDSP_Length(a.count)
        var dot: Float = 0
        var normA: Float = 0
        var normB: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, n)
        vDSP_svesq(a, 1, &normA, n)
        vDSP_svesq(b, 1, &normB, n)
        let denom = sqrt(normA) * sqrt(normB)
        return denom <= 1e-8 ? 0 : (dot / denom)
    }

    public static func exactTopK(
        queryVector: [Float],
        candidates: [(UUID, [Float])],
        k: Int,
        minSimilarity: Float = 0.25
    ) -> [(UUID, Float)] {
        guard k > 0, !queryVector.isEmpty else { return [] }
        return candidates
            .map { (id, vec) in (id, cosineSimilarity(queryVector, vec)) }
            .filter { $0.1 >= minSimilarity }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                return a.0.uuidString < b.0.uuidString
            }
            .prefix(k)
            .map { $0 }
    }

    public static func encodeFloats(_ vec: [Float]) -> Data {
        var data = Data(capacity: vec.count * 4)
        for v in vec {
            var bits = v.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        return data
    }

    public static func decodeFloats(_ data: Data) -> [Float] {
        guard data.count % 4 == 0 else { return [] }
        let count = data.count / 4
        var out = [Float](repeating: 0, count: count)
        data.withUnsafeBytes { raw in
            for i in 0..<count {
                let offset = i * 4
                let b0 = UInt32(raw[offset])
                let b1 = UInt32(raw[offset + 1]) << 8
                let b2 = UInt32(raw[offset + 2]) << 16
                let b3 = UInt32(raw[offset + 3]) << 24
                out[i] = Float(bitPattern: b0 | b1 | b2 | b3)
            }
        }
        return out
    }

    public static func reciprocalRankFusion(
        rankedLists: [[UUID]],
        rrfK: Int = 60,
        limit: Int = 20
    ) -> [(UUID, Double)] {
        var scores: [UUID: Double] = [:]
        var firstSeenOrder: [UUID: Int] = [:]
        var ordinal = 0
        for list in rankedLists {
            for (idx, id) in list.enumerated() {
                let rank = idx + 1
                scores[id, default: 0.0] += 1.0 / Double(rrfK + rank)
                if firstSeenOrder[id] == nil {
                    firstSeenOrder[id] = ordinal
                    ordinal += 1
                }
            }
        }
        return scores
            .sorted { a, b in
                if a.value != b.value { return a.value > b.value }
                return (firstSeenOrder[a.key] ?? Int.max) < (firstSeenOrder[b.key] ?? Int.max)
            }
            .prefix(limit)
            .map { ($0.key, $0.value) }
    }
}

/// Deterministic multilingual character + cross-script phonetic n-gram feature embedder.
public struct CrossScriptFeatureEmbedder: EmbeddingEngine {
    public let dimension: Int
    public var id: String { "local-cross-script-ngram-\(dimension)" }

    private static let stopTokens: Set<String> = [
        "ka", "ki", "ke", "ko", "hai", "he", "ho", "hoga", "aur",
        "is", "in", "the", "to", "my", "did", "what", "will",
        "kab", "kya", "kahan", "kaunsa", "kitne", "baje"
    ]

    private static let conceptClusters: [[String]] = [
        ["nila", "blue"],
        ["diba", "box", "container"],
        ["sensr", "sensor", "probe"],
        ["shukravar", "friday"],
        ["somvar", "monday"],
        ["kal", "tomorrow", "yesterday"],
        ["lana", "bring", "carry"],
        ["bhej", "send", "share"],
        ["drawer", "daraj", "shelf"],
        ["cable", "tar", "wire"]
    ]

    public init(dimension: Int = 192) {
        self.dimension = dimension
    }

    public func isAvailable() -> Bool { true }

    public func embed(_ text: String, isQuery: Bool = false) -> [Float] {
        var vec = [Float](repeating: 0, count: dimension)
        let rawTokens = HinglishNormalizer.searchKeyTokens(text)
        let filtered = rawTokens.filter { !Self.stopTokens.contains($0) }
        let tokens = filtered.isEmpty ? rawTokens : filtered

        for tok in tokens {
            accumulate(&vec, key: "tok:\(tok)", weight: 2.5)
            for (cIdx, cluster) in Self.conceptClusters.enumerated() where cluster.contains(tok) {
                accumulate(&vec, key: "concept:\(cIdx)", weight: 2.2)
            }
            let padded = Array("^\(tok)$")
            for n in 3...4 where padded.count >= n {
                for i in 0...(padded.count - n) {
                    let ng = String(padded[i..<(i + n)])
                    accumulate(&vec, key: "ng:\(ng)", weight: 1.0)
                }
            }
        }
        return VectorMath.l2Normalize(vec)
    }

    private func accumulate(_ vec: inout [Float], key: String, weight: Float) {
        var h: UInt64 = 14695981039346656037
        for byte in key.utf8 {
            h ^= UInt64(byte)
            h &*= 1099511628211
        }
        let idx = Int(h % UInt64(dimension))
        let sign: Float = ((h >> 32) & 1) == 0 ? 1.0 : -1.0
        vec[idx] += sign * weight
    }
}
