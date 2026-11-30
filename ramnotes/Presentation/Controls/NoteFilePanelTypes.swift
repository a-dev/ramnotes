import ramnotesDomain
import AppKit
import UniformTypeIdentifiers

@MainActor
enum NoteFilePanelTypes {
    static let supported: [UTType] = NoteFileExtension.allCases.compactMap {
        UTType(filenameExtension: $0.rawValue)
    }

    static func configureSavePanel(
        _ panel: NSSavePanel,
        sourceURL: URL,
        defaultFormat: NoteFileExtension,
        suggestedBaseName: String
    ) {
        let sourceExtension = NoteFileExtension(urlPathExtension: sourceURL.pathExtension) == nil
            ? defaultFormat.rawValue : sourceURL.pathExtension
        panel.allowedContentTypes = [UTType(filenameExtension: sourceExtension) ?? .plainText]
        panel.nameFieldStringValue = "\(suggestedBaseName).\(sourceExtension)"
    }

    static func configure(_ panel: NSOpenPanel) {
        panel.allowedContentTypes = supported
    }
}
