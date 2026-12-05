import SwiftUI
import AppKit
import PDFKit
import CZCommanderCore

public struct QuickViewPaneView: View {
    @ObservedObject var viewModel: CommanderViewModel
    @State private var previewMode: ListerMode = .text

    private var palette: CommanderThemePalette { viewModel.themePalette }
    private var focusedItem: FileItem? { viewModel.activePanel.focusedItem }

    public init(viewModel: CommanderViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "eye.fill")
                    .foregroundColor(palette.activeHeaderText.swiftUIColor)
                Text("Quick View (Cmd+Y)")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(palette.activeHeaderText.swiftUIColor)
                Spacer()
                SquarePicker("", selection: $previewMode, options: ListerMode.allCases.map { m in (value: m, title: m.displayName) }, kind: .segmented)
                .frame(width: 280)

                Button {
                    viewModel.isQuickViewActive = false
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(palette.activeHeaderText.swiftUIColor)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(palette.activeHeaderBackground.swiftUIColor)

            CursorObserving(viewModel.activePanel.cursorSignal) {
                if let item = focusedItem {
                    quickContent(for: item)
                } else {
                    Spacer()
                    Text("No item focused")
                        .foregroundColor(palette.inactiveHeaderText.swiftUIColor)
                    Spacer()
                }
            }
        }
        .background(palette.panelBackground.swiftUIColor)
        .overlay(
            Rectangle()
                .stroke(palette.dividerColor.swiftUIColor, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func quickContent(for item: FileItem) -> some View {
        if item.isParentDirectoryEntry {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "folder.fill")
                    .font(.system(size: 40))
                    .foregroundColor(palette.directoryText.swiftUIColor)
                Text(item.fullPath)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundColor(palette.regularFileText.swiftUIColor)
                Spacer()
            }
        } else if item.isDirectory {
            directoryQuickSummary(for: item)
        } else if item.category == .image && previewMode != .hex && previewMode != .binary,
                  let nsImg = NSImage(contentsOfFile: item.fullPath) {
            VStack(spacing: 8) {
                Image(nsImage: nsImg)
                    .resizable()
                    .scaledToFit()
                    .padding(12)
                Text("\(item.name) — \(Int(nsImg.size.width)) × \(Int(nsImg.size.height)) px — \(item.formattedSize(format: .dynamicKMGT))")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(palette.regularFileText.swiftUIColor)
                    .padding(.bottom, 8)
            }
        } else {
            fileDataQuickPreview(for: item)
        }
    }

    private func directoryQuickSummary(for item: FileItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .font(.system(size: 32))
                    .foregroundColor(palette.directoryText.swiftUIColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(palette.directoryText.swiftUIColor)
                    Text(item.fullPath)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(palette.inactiveHeaderText.swiftUIColor)
                }
            }
            Divider()
            QuickDirectoryCountsView(path: item.fullPath, color: palette.regularFileText.swiftUIColor)
            Text("Permissions: \(item.permissionsString) (\(item.octalPermissionsString))")
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(palette.regularFileText.swiftUIColor)
            Spacer()
        }
        .padding(16)
    }

    private func fileDataQuickPreview(for item: FileItem) -> some View {
        let loaded = (try? ListerEngine.loadFilePreviewData(atPath: item.fullPath, maxBytes: 128 * 1024)) ?? (Data(), 0)
        let data = loaded.0
        let displayStr: String = {
            switch previewMode {
            case .hex:
                return ListerEngine.formatHexDumpText(data: data, maxRows: 512)
            case .binary:
                return ListerEngine.formatBinaryDump(data: data, width: 72)
            default:
                return ListerEngine.decodeText(data: data, encoding: .utf8)
            }
        }()

        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("\(item.name) (\(item.formattedSize(format: .dynamicKMGT)))")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundColor(palette.directoryText.swiftUIColor)
                Spacer()
                Text(item.permissionsString)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(palette.inactiveHeaderText.swiftUIColor)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(palette.toolbarBackground.swiftUIColor)

            ScrollView {
                Text(displayStr)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundColor(palette.regularFileText.swiftUIColor)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .textSelection(.enabled)
            }
        }
    }
}

/// Counts of a folder's direct contents for Quick View. The folder is listed in the background:
/// the pane is redrawn on every cursor move, and a large or network folder listed in the view body
/// would freeze the app each time.
private struct QuickDirectoryCountsView: View {
    let path: String
    let color: Color

    private struct Counts: Sendable {
        var dirs = 0
        var files = 0
        var bytes: Int64 = 0
    }

    @State private var counts: Counts?
    @State private var countsPath: String?

    var body: some View {
        let shown = countsPath == path ? counts : nil
        VStack(alignment: .leading, spacing: 10) {
            Text("Subdirectories: \(shown.map { String($0.dirs) } ?? "…")")
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(color)
            Text("Direct files: \(shown.map { String($0.files) } ?? "…")")
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(color)
            Text("Direct files size: \(shown.map { FileItem.formatByteCount($0.bytes, format: .dynamicKMGT) } ?? "…")")
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(color)
        }
        .task(id: path) {
            let target = path
            let result = await Task.detached(priority: .userInitiated) { () -> Counts in
                let subItems = (try? FileSystemEngine.listDirectory(at: target, showHidden: true, includeParentEntry: false)) ?? []
                var c = Counts()
                for sub in subItems {
                    if sub.isDirectory { c.dirs += 1 } else { c.files += 1 }
                    c.bytes += sub.size
                }
                return c
            }.value
            if !Task.isCancelled {
                counts = result
                countsPath = target
            }
        }
    }
}
