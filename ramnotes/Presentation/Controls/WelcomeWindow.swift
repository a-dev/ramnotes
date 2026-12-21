import AppKit
import SwiftUI

@MainActor
final class WelcomeWindow: NSObject, NSWindowDelegate {
    private let panel = NSPanel(contentRect: .zero, styleMask: [.titled, .closable, .fullSizeContentView],
                                backing: .buffered, defer: false)

    init(migrating: Bool) {
        super.init()
        panel.title = String(localized: "Welcome to RAMnotes", comment: "First launch heading. Keep RAMnotes unchanged.")
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        let content = NSHostingView(rootView: WelcomeView(migrating: migrating))
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        panel.center()
    }

    func run() -> Bool {
        defer { panel.orderOut(nil) }
        return NSApp.runModal(for: panel) == .OK
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.stopModal(withCode: .cancel)
        return false
    }
}

private struct WelcomeView: View {
    let migrating: Bool

    var body: some View {
        VStack(spacing: 0) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 88, height: 88).accessibilityHidden(true)
            Text(String(localized: "Welcome to RAMnotes", comment: "First launch heading. Keep RAMnotes unchanged."))
                .font(.title.bold()).padding(.top, 10)
            VStack(spacing: 6) {
                Text(String(localized: "Choose a new or existing folder for your notes. RAMnotes saves each note as a separate file in this folder.", comment: "Welcome window folder instructions. Keep RAMnotes unchanged."))
                if migrating {
                    Text(String(localized: "RAMnotes will move your existing notes there."))
                }
                Text(String(localized: "You can change the folder later in Settings.", comment: "First launch settings hint"))
            }
            .font(.system(size: NSFont.systemFontSize + 1))
            .foregroundStyle(.primary)
            .padding(.top, 20)
            Divider().padding(.vertical, 20)
            HStack {
                Button(String(localized: "Quit RAMnotes")) { NSApp.stopModal(withCode: .cancel) }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button(String(localized: "Choose Notes Folder…", comment: "Open the macOS folder picker")) {
                    NSApp.stopModal(withCode: .OK)
                }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 32).padding(.top, 26).padding(.bottom, 22)
        .frame(width: 480).fixedSize(horizontal: false, vertical: true)
    }
}
