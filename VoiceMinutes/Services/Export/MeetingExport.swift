import Foundation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let meetingSRT = UTType(
        exportedAs: "com.voiceminutes.srt",
        conformingTo: .plainText
    )
    static let meetingMarkdown = UTType(
        exportedAs: "com.voiceminutes.markdown",
        conformingTo: .plainText
    )
}

/// The document formats supported by the meeting detail screen.
enum MeetingExportKind: String, CaseIterable, Identifiable {
    case markdown
    case srt
    case pdf
    case m4a

    var id: Self { self }

    var title: String {
        let language = InterfaceLanguage.current

        switch self {
        case .markdown:
            return language.text("export.markdown")
        case .srt:
            return language.text("export.srt")
        case .m4a:
            return language.text("export.m4a")
        case .pdf:
            return language.text("export.pdf")
        }
    }

    var systemImage: String {
        switch self {
        case .markdown:
            return "doc.text"
        case .srt:
            return "captions.bubble"
        case .m4a:
            return "waveform"
        case .pdf:
            return "doc.richtext"
        }
    }

    var contentType: UTType {
        switch self {
        case .markdown:
            return .meetingMarkdown
        case .srt:
            return .meetingSRT
        case .m4a:
            return .mpeg4Audio
        case .pdf:
            return .pdf
        }
    }

    func filename(for title: String) -> String {
        let language = InterfaceLanguage.current

        switch self {
        case .markdown:
            return language.format("export.filenameMinutes", title, "md")
        case .srt:
            return language.format("export.filenameTranscript", title, "srt")
        case .m4a:
            return title + ".m4a"
        case .pdf:
            return language.format("export.filenameMinutes", title, "pdf")
        }
    }
}

struct MeetingExportDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        [.meetingSRT, .meetingMarkdown, .pdf, .mpeg4Audio]
    }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.data = data
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
