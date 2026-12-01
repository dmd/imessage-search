import SwiftUI

@main
struct iMessageSearchApp: App {
    @State private var state = AppState()

    var body: some Scene {
        Window("iMessage Search", id: "main") {
            ContentView(state: state)
                .frame(minWidth: 900, minHeight: 600)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1200, height: 750)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Database...") { state.openDatabasePanel() }
                    .keyboardShortcut("o")
                Button("Use Live Messages") { state.useLiveMessages() }
                    .keyboardShortcut("l", modifiers: [.command, .shift])
                    .disabled(state.source.isLive)
                Divider()
                Button("Back Up Messages...") { state.showBackupSheet = true }
                    .keyboardShortcut("b", modifiers: [.command, .shift])
            }
        }
    }
}
