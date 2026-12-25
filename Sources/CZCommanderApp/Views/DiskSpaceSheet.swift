import SwiftUI
import AppKit
import CZCommanderCore

/// Disk Space Analyzer: what takes the room in a folder, as a map (area = size) or a list.
public struct DiskSpaceAnalyzerSheetView: View {
    @ObservedObject var viewModel: CommanderViewModel
    @State private var currentPath: String
    @State private var totalBytes: Int64 = 0
    @State private var entries: [DiskSpaceEntry] = []
    @State private var isScanning = true
    @State private var problem: String?
    @State private var pointed: DiskSpaceEntry?
    @State private var scanTask: Task<Void, Never>?
    @AppStorage("diskSpaceShowsMap") private var showsMap = true

    public init(viewModel: CommanderViewModel, path: String) {
        self.viewModel = viewModel
        self._currentPath = State(initialValue: path)
    }

    private func size(_ bytes: Int64) -> String { FileItem.formatByteCount(bytes) }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(currentPath).font(.headline).lineLimit(1).truncationMode(.middle)
                Spacer()
                if isScanning { ProgressView().controlSize(.small) }
                Text(size(totalBytes)).font(.system(size: 15, weight: .bold).monospacedDigit())
                SquareTabBar(titles: ["Map", "List"], selection: Binding(get: { showsMap ? 0 : 1 }, set: { showsMap = $0 == 0 }))
                    .fixedSize()
            }
            Group {
                if let problem {
                    Text(problem).foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if entries.isEmpty {
                    Text(isScanning ? "Measuring…" : "Empty folder").foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if showsMap {
                    map
                } else {
                    list
                }
            }
            .frame(width: 900, height: 470)
            Text(pointed.map { "\($0.name)   \(size($0.sizeBytes))   \(String(format: "%.1f%%", $0.percentageOfParent))   \($0.fileCount) file(s)" }
                 ?? "Double-click a folder to look inside.")
                .font(.system(size: 12).monospacedDigit()).lineLimit(1).truncationMode(.middle)
                .foregroundColor(pointed == nil ? .secondary : .primary)
            HStack {
                Button("Parent Folder (..)") { open((currentPath as NSString).deletingLastPathComponent) }
                    .disabled(currentPath == "/")
                Button("Show in Panel") {
                    viewModel.activePanel.navigateTo(path: currentPath)
                    CommanderDialog.close(viewModel)
                }
                Spacer()
                Button("Close") { CommanderDialog.close(viewModel) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .onAppear { scan() }
        .onDisappear { scanTask?.cancel() }
    }

    // MARK: Map

    private struct Tile {
        let entry: DiskSpaceEntry
        let rect: CGRect
        let color: Color
    }

    private func tiles(in size: CGSize) -> [Tile] {
        // Smaller ones would be thinner than their border.
        let shown = Array(entries.filter { $0.sizeBytes > 0 }.prefix(400))
        let rects = Treemap.layout(shown.map { Double($0.sizeBytes) }, in: CGRect(origin: .zero, size: size))
        return zip(shown, rects).enumerated().map { index, pair in
            let hue = (0.58 + Double(index) * 0.381966).truncatingRemainder(dividingBy: 1)
            return Tile(entry: pair.0, rect: pair.1,
                        color: pair.0.isDirectory ? Color(hue: hue, saturation: 0.42, brightness: 0.72) : Color(white: 0.6))
        }
    }

    private var map: some View {
        GeometryReader { geo in
            let tiles = self.tiles(in: geo.size)
            Canvas { context, _ in
                for tile in tiles {
                    let rect = tile.rect.insetBy(dx: 0.75, dy: 0.75)
                    guard rect.width > 0.5, rect.height > 0.5 else { continue }
                    context.fill(Path(roundedRect: rect, cornerRadius: min(4, rect.width / 4, rect.height / 4)), with: .color(tile.color))
                    drawInside(tile, rect, &context)
                    if tile.entry.id == pointed?.id {
                        context.stroke(Path(roundedRect: rect, cornerRadius: 4), with: .color(.primary), lineWidth: 2)
                    }
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let point) = phase { pointed = tiles.first { $0.rect.contains(point) }?.entry } else { pointed = nil }
            }
            .gesture(SpatialTapGesture(count: 2).onEnded { tap in
                if let entry = tiles.first(where: { $0.rect.contains(tap.location) })?.entry { enter(entry) }
            })
        }
    }

    /// The name and size, and below them the biggest things in the folder.
    private func drawInside(_ tile: Tile, _ rect: CGRect, _ context: inout GraphicsContext) {
        guard rect.width > 46, rect.height > 18 else { return }
        var inner = context
        inner.clip(to: Path(rect.insetBy(dx: 4, dy: 2)))
        inner.draw(Text(tile.entry.name).font(.system(size: 12, weight: .semibold)).foregroundColor(.black),
                   at: CGPoint(x: rect.minX + 6, y: rect.minY + 3), anchor: .topLeading)
        guard rect.height > 34 else { return }
        inner.draw(Text(size(tile.entry.sizeBytes)).font(.system(size: 11)).foregroundColor(.black.opacity(0.75)),
                   at: CGPoint(x: rect.minX + 6, y: rect.minY + 18), anchor: .topLeading)
        let area = CGRect(x: rect.minX + 4, y: rect.minY + 34, width: rect.width - 8, height: rect.height - 38)
        guard area.width > 40, area.height > 24, tile.entry.children.count > 1 else { return }
        // The rest (files beyond the listed children) keeps its share as plain background.
        let listed = tile.entry.children.reduce(0) { $0 + $1.sizeBytes }
        let share = Double(listed) / Double(max(1, tile.entry.sizeBytes))
        let used = CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height * share)
        for (child, childRect) in zip(tile.entry.children, Treemap.layout(tile.entry.children.map { Double($0.sizeBytes) }, in: used)) {
            let box = childRect.insetBy(dx: 0.75, dy: 0.75)
            guard box.width > 2, box.height > 2 else { continue }
            inner.fill(Path(roundedRect: box, cornerRadius: 2), with: .color(.white.opacity(0.28)))
            guard box.width > 50, box.height > 15 else { continue }
            var clipped = inner
            clipped.clip(to: Path(box))
            clipped.draw(Text(child.name).font(.system(size: 10.5)).foregroundColor(.black.opacity(0.85)),
                         at: CGPoint(x: box.minX + 4, y: box.minY + 2), anchor: .topLeading)
        }
    }

    // MARK: List

    private var list: some View {
        List(entries) { entry in
            HStack(spacing: 10) {
                Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill")
                    .foregroundColor(entry.isDirectory ? .yellow : .blue)
                Text(entry.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                SquareProgressBar(fraction: min(100, max(0, entry.percentageOfParent)) / 100).frame(width: 180)
                Text(String(format: "%.1f%%", entry.percentageOfParent)).frame(width: 55, alignment: .trailing)
                Text(size(entry.sizeBytes)).fontWeight(.semibold).frame(width: 90, alignment: .trailing)
                Text("\(entry.fileCount) files").foregroundColor(.secondary).frame(width: 100, alignment: .trailing)
            }
            .font(.system(size: 12).monospacedDigit())
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { enter(entry) }
        }
    }

    // MARK: Scan

    private func enter(_ entry: DiskSpaceEntry) {
        if entry.isDirectory { open(entry.fullPath) }
    }

    private func open(_ path: String) {
        guard !path.isEmpty else { return }
        currentPath = path
        pointed = nil
        scan()
    }

    private func scan() {
        scanTask?.cancel()
        let path = currentPath
        isScanning = true
        problem = nil
        entries = []
        totalBytes = 0
        scanTask = Task.detached(priority: .userInitiated) {
            let result = Result { try DiskSpaceAnalyzerEngine.analyzeDirectory(at: path, shouldStop: { Task.isCancelled }) }
            if Task.isCancelled { return }
            await MainActor.run {
                guard currentPath == path else { return }
                isScanning = false
                switch result {
                case .success(let found): totalBytes = found.totalBytes; entries = found.entries
                case .failure(let error): problem = error.localizedDescription
                }
            }
        }
    }
}
