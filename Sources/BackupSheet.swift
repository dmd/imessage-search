import SwiftUI
import AppKit

struct BackupSheet: View {
    @Bindable var controller: BackupController
    let onOpenBackup: (URL) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.plus")
                    .font(.system(size: 26))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Back Up Messages")
                        .font(.title3)
                        .fontWeight(.semibold)
                    Text("Copies ~/Library/Messages into a new dated folder. Open it later with File > Open Database.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            // Destination
            VStack(alignment: .leading, spacing: 6) {
                Text("Destination")
                    .font(.headline)
                HStack {
                    Text(controller.destinationParent?.path ?? "No folder chosen")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(controller.destinationParent == nil ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 5)
                        .padding(.horizontal, 8)
                        .background(Color(.controlBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                    Button("Choose...") { controller.chooseDestination() }
                        .disabled(controller.isRunning)
                }
            }

            Toggle("Include attachments (photos, videos, files — can be large)",
                   isOn: $controller.includeAttachments)
                .disabled(controller.isRunning)

            statusArea

            HStack {
                Spacer()
                switch controller.phase {
                case .running:
                    Button("Cancel Backup") { controller.cancel() }
                case .done(let url, _):
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    Button("Search This Backup") {
                        onOpenBackup(url)
                    }
                    Button("Done") { onClose() }
                        .keyboardShortcut(.defaultAction)
                default:
                    Button("Close") { onClose() }
                        .keyboardShortcut(.cancelAction)
                    Button("Start Backup") { controller.start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(controller.destinationParent == nil)
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .interactiveDismissDisabled(controller.isRunning)
    }

    @ViewBuilder
    private var statusArea: some View {
        switch controller.phase {
        case .idle:
            EmptyView()
        case .running:
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: controller.progress)
                Text(controller.status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        case .done(let url, let skipped):
            VStack(alignment: .leading, spacing: 4) {
                Label("Backup complete", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text(url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if skipped > 0 {
                    Text("\(skipped) file(s) couldn't be copied and were skipped.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        case .failed(let msg):
            Label(msg, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        case .cancelled:
            Label("Backup cancelled. The partial copy was removed.", systemImage: "xmark.circle")
                .foregroundStyle(.secondary)
        }
    }
}
