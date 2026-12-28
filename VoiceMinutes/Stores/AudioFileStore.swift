import AVFoundation
import AudioToolbox
import CryptoKit
import Foundation

/// Stages a copy on the destination volume. The caller retains the source until commit.
nonisolated enum AudioFileStore {
    static func validName(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        return !ext.isEmpty && ext.count <= 32 && name == "audio." + ext
            && ext.allSatisfy { $0.isLetter || $0.isNumber }
    }

    @concurrent
    static func install(_ source: URL, at destination: URL) async throws -> TimeInterval {
        guard validName(destination.lastPathComponent) else { throw CocoaError(.fileWriteInvalidFileName) }
        let manager = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension(destination.pathExtension)
        defer { try? manager.removeItem(at: staged) }
        // Import the bytes, never a link to a temporary or user-selected original.
        let resolved = source.resolvingSymlinksInPath()
        guard try resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw AudioFileError.invalid
        }
        try manager.copyItem(at: resolved, to: staged)
        return try await commit(staged, at: destination)
    }

    /// Imports and exports share this path. Cloud downloads retain their exact verified bytes.
    @concurrent
    @discardableResult
    static func writeM4A(source: URL, destination: URL) async throws -> TimeInterval {
        let manager = FileManager.default
        let input = source.resolvingSymlinksInPath()
        guard try input.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw AudioFileError.invalid
        }
        let directory = destination.deletingLastPathComponent()
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let staged = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension("m4a")
        defer { try? manager.removeItem(at: staged) }
        try Task.checkCancellation()
        if isM4A(input) {
            try manager.copyItem(at: input, to: staged)
        } else {
            let asset = AVURLAsset(url: input)
            guard try await !asset.loadTracks(withMediaType: .audio).isEmpty,
                  let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A)
            else { throw AudioFileError.invalid }
            try await exporter.export(to: staged, as: .m4a)
        }
        return try await finish(staged, at: destination)
    }

    /// Probe the actual container so a renamed WAV cannot bypass conversion.
    private static func isM4A(_ url: URL) -> Bool {
        var file: AudioFileID?
        guard AudioFileOpenURL(url as CFURL, .readPermission, 0, &file) == noErr, let file else { return false }
        defer { AudioFileClose(file) }
        var type: AudioFileTypeID = 0
        var size = UInt32(MemoryLayout.size(ofValue: type))
        return AudioFileGetProperty(file, kAudioFilePropertyFileFormat, &size, &type) == noErr && type == kAudioFileM4AType
    }

    /// Rename a validated draft in place. A failed validation leaves the draft intact.
    @concurrent
    static func commit(_ staged: URL, at destination: URL) async throws -> TimeInterval {
        guard validName(destination.lastPathComponent) else { throw CocoaError(.fileWriteInvalidFileName) }
        return try await finish(staged, at: destination)
    }

    private static func finish(_ staged: URL, at destination: URL) async throws -> TimeInterval {
        guard try staged.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw AudioFileError.invalid
        }
        let asset = AVURLAsset(url: staged)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0, try await asset.load(.isPlayable),
              try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
            throw AudioFileError.invalid
        }
        try Task.checkCancellation()
        if staged != destination {
            try FileManager.default.moveItem(at: staged, to: destination)
        }
        return duration
    }
}

enum AudioFileError: LocalizedError {
    case invalid
    nonisolated var errorDescription: String? { InterfaceLanguage.current.text("audio.invalidFile") }
}


extension AudioFileStore {
    @concurrent
    static func digest(_ url: URL) async throws -> String {
        try fileDigest(url)
    }

    nonisolated static func fileDigest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let bytes = try file.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            hash.update(data: bytes)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
