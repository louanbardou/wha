import Foundation
import BraceletCore

enum ExportKind: String { case wav, ogg }

/// Readable copies, created on demand in a temporary folder (never backed up)
/// and deleted at launch, when the sheet closes and on every deletion.
enum AudioExports {
    private static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Exports", isDirectory: true)
    }

    static func make(from segment: URL, kind: ExportKind) throws -> URL {
        let contents = try SegmentReader.read(segment)
        let data: Data
        switch kind {
        case .ogg: data = OggOpusWriter.data(packets: contents.frames)
        case .wav: data = WAVWriter.data(samples: try OpusDecoder.decodePCM16(packets: contents.frames))
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(segment.deletingPathExtension().lastPathComponent)
            .appendingPathExtension(kind.rawValue)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try RecordingStore.excludeFromBackup(url)
        return url
    }

    static func removeAll() {
        try? FileManager.default.removeItem(at: directory)
    }
}
