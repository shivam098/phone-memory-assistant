import Foundation

public enum NotebookSection: String, CaseIterable, Identifiable, Sendable {
    case intentional = "Intentional"
    case companion = "Companion"
    case other = "Other"
    public var id: Self { self }
}

extension Source {
    public var notebookSection: NotebookSection {
        if importedAudio == true { return .other }
        switch origin {
        case .quickCapture, .dictaphone: return .intentional
        case .listening: return .companion
        case .note, .import, .transcript: return .other
        }
    }

    public var isRecorderTranscript: Bool {
        importedAudio != true && (origin == .dictaphone || origin == .listening)
    }
}

extension PendingAudioRecord {
    public var notebookSection: NotebookSection {
        importedAudio == true ? .other : (mode == .companion ? .companion : .intentional)
    }
}

/// Read-only classifications, not personal list entries. In particular there is no alert time,
/// inferred owner, or operation that can schedule a notification.
public struct RecordingFiling: Equatable, Codable, Sendable {
    public struct Item: Equatable, Codable, Sendable, Identifiable {
        public let id: UUID
        public let kind: OrganizedItemKind
        public let title: String
        public let evidence: [EvidenceSpan]
    }

    public let engine: OrganizerEngineKind?
    public let reason: String
    public let items: [Item]

    public init(needsAttention reason: String) {
        self.engine = nil
        self.reason = reason
        self.items = []
    }

    fileprivate init(engine: OrganizerEngineKind, reason: String, items: [Item]) {
        self.engine = engine
        self.reason = reason
        self.items = items
    }
}

/// Apple's batch ASR may return one segment per word. Classify connected speech, but map *all*
/// supporting Unicode scalars back to the original segment IDs rather than citing only the first word.
public struct RecordingTranscript {
    public let text: String
    private let sourceId: UUID
    private let revision: Int64
    private let pieces: [(id: UUID, range: Range<Int>)]
    private let scalarCount: Int

    public init(_ source: Source) {
        sourceId = source.id
        revision = source.revision
        var joined = ""
        var cursor = 0
        var offsets: [(UUID, Range<Int>)] = []
        var previousEnd: Int64?
        for segment in source.segments where !segment.text.isEmpty {
            if !joined.isEmpty {
                let pause = previousEnd.flatMap { end in segment.startMs.map { $0 - end } } ?? 0
                joined += pause >= 1_500 ? "\n" : " "
                cursor += 1
            }
            let end = cursor + segment.text.unicodeScalars.count
            offsets.append((segment.id, cursor..<end))
            joined += segment.text
            cursor = end
            previousEnd = segment.endMs
        }
        text = joined
        pieces = offsets
        scalarCount = cursor
    }

    public func filing(_ output: OrganizerOutput, reason: String) -> RecordingFiling {
        let items: [RecordingFiling.Item] = output.candidates.compactMap { candidate in
            let r = candidate.evidenceRange
            guard !r.isEmpty, r.lowerBound >= 0, r.upperBound <= scalarCount else { return nil }
            // Find the first supporting word without rescanning a long recording for each item.
            var low = 0, high = pieces.count
            while low < high {
                let mid = low + (high - low) / 2
                if pieces[mid].range.upperBound <= r.lowerBound { low = mid + 1 } else { high = mid }
            }
            let spans = pieces[low...].prefix { $0.range.lowerBound < r.upperBound }.map { id, piece in
                return EvidenceSpan(source: sourceId, revision: revision, segment: id,
                                    from: max(piece.lowerBound, r.lowerBound) - piece.lowerBound,
                                    until: min(piece.upperBound, r.upperBound) - piece.lowerBound)
            }
            guard !spans.isEmpty else { return nil }
            return RecordingFiling.Item(id: UUID(), kind: candidate.kind, title: candidate.title, evidence: spans)
        }
        return RecordingFiling(engine: output.engine, reason: reason, items: items)
    }
}
