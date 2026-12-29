#if canImport(CloudKit)
import CryptoKit
import Foundation
import Forked

#if canImport(ForkedModel)
import ForkedMerge
import ForkedModel

/// The merge rules of the track list in a shipping app: an array of identifiable values, each with plain fields.
@ForkedModel(version: 0)
struct Playlist: Codable, Equatable {
    var language: String = "en"
    @Merged(using: .arrayOfIdentifiableMerge) var tracks: [Track] = []
}

@ForkedModel(version: 0)
struct Track: Equatable, Codable, Identifiable {
    var creationDate: Date = .init(timeIntervalSinceReferenceDate: 0)
    var id: UUID = .init()
    var title: String = ""
    var utterances: [String] = []
}

extension Track {
    /// The same title gives the same track.
    init(titled title: String) {
        self.init()
        id = Insecure.MD5.hash(data: Data(title.utf8)).withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
        self.title = title
        utterances = ["The text of \(title)"]
    }
}

extension Playlist: NoteModel {
    init(_ items: Set<String>) {
        self.init()
        tracks = items.sorted().map(Track.init(titled:))
    }
    
    var items: Set<String> { Set(tracks.map(\.title)) }
}

typealias RealModel = Playlist
#else
typealias RealModel = OneSideNotes
#endif
#endif
