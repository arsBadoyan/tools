import AppKit
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import ClipboardKit

/// A single mixed list anchored to the menu bar, with one-click restore.
struct HistoryView: View {
    @ObservedObject var model: HistoryModel
    let takeScreenshot: () -> Void
    @AppStorage("hasRestoredOnce") private var hasRestoredOnce = false

    /// ⌘0…⌘9 follow the visible order, so pinned clips get the first digits.
    private var shortcuts: [UUID: String] {
        var map: [UUID: String] = [:]
        for (index, entry) in model.filteredEntries.prefix(10).enumerated() { map[entry.id] = "⌘\(index)" }
        return map
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Поиск в истории", text: $model.search)
                    .textFieldStyle(.plain)
                if !model.search.isEmpty {
                    Button { model.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, 16).padding(.vertical, 13)
            Picker("Тип записей", selection: $model.filter) {
                ForEach(HistoryModel.ContentFilter.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            Divider().padding(.horizontal, 12)
            if let error = model.error {
                HStack(alignment: .top) {
                    Text(error).font(.caption)
                    Spacer(minLength: 4)
                    Button { model.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }.padding(12).background(Color.orange.opacity(0.12))
            }
            if model.pasteboardDenied || model.pasteboardNeedsPermission {
                Text("Разрешите приложению Tools чтение буфера: Системные настройки → Конфиденциальность и безопасность → Буфер обмена → Всегда разрешать.")
                    .font(.caption).padding(12).background(Color.orange.opacity(0.12))
            }
            if !hasRestoredOnce {
                HStack {
                    Text("Нажмите на запись, чтобы скопировать. Перетащите, чтобы вставить в другое приложение.")
                    Spacer(minLength: 0)
                }.font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 10)
            }
            list
            Divider()
            footer
        }
        .frame(width: 420, height: 520)
        .onChange(of: model.filter) { _, _ in model.selection = nil }
    }

    @ViewBuilder private var list: some View {
        if model.isLoading {
            Spacer(); ProgressView(); Spacer()
        } else if model.filteredEntries.isEmpty {
            VStack(spacing: 10) {
                Spacer()
                Image(systemName: "clipboard").font(.system(size: 28)).foregroundStyle(.tertiary)
                Text(model.entries.isEmpty ? "Пока ничего не скопировано" : "Ничего не найдено").font(.headline)
                Text(model.entries.isEmpty ? "Скопируйте текст или картинку — запись появится здесь." : "Попробуйте другой запрос или тип записей.")
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Spacer()
            }.padding(24)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if !model.visiblePinned.isEmpty {
                            header("Закреплённые")
                            rows(model.visiblePinned)
                        }
                        if !model.visibleRecent.isEmpty {
                            if !model.visiblePinned.isEmpty { header("История") }
                            rows(model.visibleRecent)
                        }
                    }.padding(.horizontal, 7).padding(.bottom, 8)
                }
                .onChange(of: model.selection) { _, id in
                    if let id { proxy.scrollTo(id) }
                }
                .onChange(of: model.search) { _, _ in
                    model.selection = nil
                    if let id = model.filteredEntries.first?.id { proxy.scrollTo(id, anchor: .top) }
                }
            }
            .id(model.filter)
        }
    }

    private func header(_ title: String) -> some View {
        HStack {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            Spacer()
        }.padding(.horizontal, 9).padding(.top, 10).padding(.bottom, 3)
    }

    @ViewBuilder private func rows(_ entries: [HistoryEntry]) -> some View {
        ForEach(entries) { entry in
            ClipRow(entry: entry, imageURL: model.repository.imageURL(for: entry),
                    shortcut: shortcuts[entry.id], selected: model.selection == entry.id,
                    copy: {
                        hasRestoredOnce = true
                        model.copy(entry)
                    },
                    togglePin: { model.togglePin(entry) })
                .id(entry.id)
                .disabled(model.copying)
                .contextMenu {
                    Button("Скопировать") { model.copy(entry) }
                    Button(entry.pinned ? "Открепить" : "Закрепить") { model.togglePin(entry) }
                    Divider()
                    Button("Удалить", role: .destructive) { model.remove(entry) }
                }
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button(action: takeScreenshot) { Label("Скриншот", systemImage: "viewfinder") }
                .buttonStyle(.plain).help("Заморозить экран · ⌘⇧2")
            Spacer()
            Text(model.monitoring ? "\(model.entries.count) записей" : "На паузе")
                .font(.caption).foregroundStyle(.secondary)
        }.font(.system(size: 12)).padding(.horizontal, 16).padding(.vertical, 12)
    }
}

private struct ClipRow: View {
    let entry: HistoryEntry
    let imageURL: URL?
    let shortcut: String?
    let selected: Bool
    let copy: () -> Void
    let togglePin: () -> Void
    @State private var hovered = false
    @State private var previewHovered = false
    @State private var showPreview = false
    @State private var hoverTask: Task<Void, Never>?
    private var highlighted: Bool { hovered || selected }

    var body: some View {
        HStack(spacing: 10) {
            if let imageURL {
                StoredImage(url: imageURL, maxPixels: 200)
                    .frame(width: 54, height: 38)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                metadata
            }
            Spacer(minLength: 6)
            if entry.pinned || highlighted {
                Button(action: togglePin) {
                    Image(systemName: entry.pinned ? "pin.fill" : "pin")
                        .font(.system(size: 11))
                        .rotationEffect(.degrees(45))
                }
                .buttonStyle(.plain)
                .opacity(entry.pinned ? 1 : 0.55)
                .help(entry.pinned ? "Открепить" : "Закрепить — запись не вытесняется лимитом")
                .accessibilityLabel(entry.pinned ? "Открепить" : "Закрепить")
            }
            if let shortcut { Text(shortcut).font(.system(size: 11)).opacity(0.5) }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .foregroundStyle(highlighted ? Color.white : Color.primary)
        .background(highlighted ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        .onTapGesture {
            showPreview = false
            copy()
        }
        .onDrag {
            showPreview = false
            return dragProvider()
        }
        .onHover { inside in
            hovered = inside
            updatePreview()
        }
        .background(HoverPreview(isPresented: $showPreview) {
            preview
                .onHover { inside in
                    previewHovered = inside
                    updatePreview()
                }
                .onDisappear { previewHovered = false }
        })
        .onDisappear {
            hoverTask?.cancel()
            showPreview = false
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(entry.title)
        .accessibilityHint("Скопировать в буфер обмена")
    }

    private var metadata: some View {
        HStack(spacing: 4) {
            if let icon = AppIcon.image(for: entry.sourceBundleID) {
                Image(nsImage: icon).resizable().frame(width: 11, height: 11)
            }
            Text(entry.source).lineLimit(1)
            Text("·")
            Text(RelativeTime.label(entry.createdAt))
        }
        .font(.system(size: 10))
        .foregroundStyle(highlighted ? Color.white.opacity(0.75) : Color.secondary)
    }

    @ViewBuilder private var preview: some View {
        if let imageURL {
            StoredImage(url: imageURL, maxPixels: 1200)
                .frame(width: 380, height: 300)
                .padding(10)
        } else if let text = entry.text {
            FullTextPreview(text: text)
        }
    }

    /// Text drags out as text; an image drags out as its stored PNG file.
    private func dragProvider() -> NSItemProvider {
        if let imageURL, let provider = NSItemProvider(contentsOf: imageURL) {
            provider.suggestedName = "Снимок \(RelativeTime.fileStamp(entry.createdAt)).png"
            return provider
        }
        return NSItemProvider(object: (entry.text ?? entry.title) as NSString)
    }

    private func updatePreview() {
        hoverTask?.cancel()
        let shouldShow = hovered || previewHovered
        hoverTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(shouldShow ? 450 : 300)) }
            catch { return }
            guard !Task.isCancelled else { return }
            showPreview = shouldShow
        }
    }
}

/// A preview popover that never swallows clicks. SwiftUI's `.popover` is transient:
/// while it is open, the first click outside it only closes it, so clicking the row
/// under a freshly shown preview did nothing. This one is closed only by the code.
private struct HoverPreview<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    @ViewBuilder let content: () -> Content

    final class Coordinator {
        let popover: NSPopover = {
            let popover = NSPopover()
            popover.behavior = .applicationDefined
            popover.animates = false
            return popover
        }()
        let hosting = NSHostingController(rootView: AnyView(EmptyView()))
        private var observer: NSObjectProtocol?
        init() {
            hosting.sizingOptions = [.preferredContentSize]
            popover.contentViewController = hosting
            // Close together with the Tools panel itself.
            observer = NotificationCenter.default.addObserver(
                forName: MenuBarShell.willHideNotification, object: nil, queue: .main
            ) { [weak popover] _ in
                MainActor.assumeIsolated { popover?.close() }
            }
        }
        deinit { observer.map(NotificationCenter.default.removeObserver) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        let popover = context.coordinator.popover
        if isPresented {
            context.coordinator.hosting.rootView = AnyView(content())
            if !popover.isShown, view.window != nil {
                popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxX)
            }
        } else if popover.isShown {
            popover.close()
        }
    }

    static func dismantleNSView(_ view: NSView, coordinator: Coordinator) {
        coordinator.popover.close()
    }
}

private struct FullTextPreview: View {
    let text: String
    private var height: CGFloat {
        let textHeight = (text as NSString).boundingRect(
            with: NSSize(width: 350, height: 360),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: 13)]).height
        return min(360, max(50, ceil(textHeight) + 28))
    }
    var body: some View {
        ScrollView {
            Text(text).font(.system(size: 13)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        }.frame(width: 380, height: height)
    }
}

private struct StoredImage: View {
    let url: URL
    let maxPixels: Int
    @State private var image: NSImage?
    @State private var failed = false
    var body: some View {
        Group {
            if let image { Image(nsImage: image).resizable().scaledToFit() }
            else if failed { Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary) }
            else { ProgressView().controlSize(.small) }
        }.task(id: url) {
            image = nil
            failed = false
            let result = await Task.detached(priority: .utility) {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil as CGImage? }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixels
                ] as CFDictionary)
            }.value
            guard !Task.isCancelled else { return }
            if let result { image = NSImage(cgImage: result, size: .zero) }
            else { failed = true }
        }
    }
}

@MainActor
enum AppIcon {
    private static var cache: [String: NSImage] = [:]
    static func image(for bundleID: String?) -> NSImage? {
        guard let bundleID else { return nil }
        if let cached = cache[bundleID] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        cache[bundleID] = icon
        return icon
    }
}

enum RelativeTime {
    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private static let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "d MMM"
        return formatter
    }()
    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter
    }()

    static func label(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "только что" }
        if seconds < 3_600 { return "\(Int(seconds / 60)) мин" }
        if calendar.isDateInToday(date) { return time.string(from: date) }
        if calendar.isDateInYesterday(date) { return "вчера" }
        return day.string(from: date)
    }

    static func fileStamp(_ date: Date) -> String { stamp.string(from: date) }
}
