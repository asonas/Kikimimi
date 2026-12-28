import AppKit
import RecorderCore
import SwiftUI

enum LicenseSelection {
    static let key = "licenses.selectedDocument"
}

extension OpenWindowAction {
    func openLicense(_ document: String) {
        UserDefaults.standard.set(document, forKey: LicenseSelection.key)
        self(id: "licenses")
    }
}

struct LicensesCommand: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View { Button("ライセンス") { openWindow(id: "licenses") } }
}

struct LicensesWindow: View {
    @AppStorage(LicenseSelection.key) private var selection = "NOTICE"
    private let catalog = Result {
        guard let resources = Bundle.main.resourceURL else { throw CocoaError(.fileNoSuchFile) }
        return try LicenseCatalog(resources: resources)
    }
    var body: some View { LicensesView(catalog: catalog, selection: $selection) }
}

struct LicensesView: View {
    let catalog: Result<LicenseCatalog, Error>
    @Binding var selection: String

    var body: some View {
        Group {
            switch catalog {
            case .failure(let error):
                Notice(tone: .danger, title: "ライセンスの一覧を読み込めませんでした", message: error.localizedDescription).padding(24)
            case .success(let catalog):
                HSplitView {
                    LicenseList(catalog: catalog, selection: $selection).frame(width: 250)
                    if let document = catalog.documents.first(where: { $0.id == selection }) ?? catalog.documents.first(where: { $0.id == "NOTICE" }) {
                        LicenseDetail(document: document).frame(minWidth: 420)
                    } else {
                        Notice(tone: .danger, title: "ライセンスがありません", message: "同梱された一覧を確認してください。")
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(KikimimiColor.ink).background(KikimimiColor.paper)
        .frame(minWidth: 760, minHeight: 480)
    }
}

private struct LicenseDetail: View {
    let document: LicenseCatalog.Document
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text(document.title).kikimimiText(.heading)
                if let subtitle = document.subtitle { Text(subtitle).kikimimiText(.small) }
                if let license = document.license {
                    Text(license).kikimimiText(.small)
                }
                if let name = document.packageName, let version = document.version {
                    Text("\(name) \(version) の \(document.source)").font(KikimimiFont.small.font)
                        .textSelection(.enabled).foregroundStyle(KikimimiColor.secondary)
                }
                if document.isExcerpt {
                    Text("ソースのコメントから抜き出した部分です。").kikimimiText(.small)
                }
                if let url = document.packageURL { Link(destination: url) { Text(url.absoluteString).underline() }.font(KikimimiFont.small.font) }
            }.padding(.horizontal, 20).padding(.top, 20)
            switch Result(catching: document.readText) {
            case .success(let text): LicenseTextView(documentID: document.id, text: text)
            case .failure(let error):
                Notice(tone: .danger, title: "ライセンス本文を読み込めませんでした", message: error.localizedDescription).padding(20)
                Spacer()
            }
        }
    }
}

struct LicenseTextView: NSViewRepresentable {
    let documentID: String
    let text: String
    final class Coordinator { var documentID: String? }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        let view = NSTextView()
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        view.textColor = .textColor
        view.backgroundColor = NSColor(named: "Kikimimi/paper") ?? .textBackgroundColor
        view.textContainerInset = NSSize(width: 20, height: 16)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: .greatestFiniteMagnitude)
        view.setAccessibilityLabel("ライセンス本文、原文")
        scroll.documentView = view
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if context.coordinator.documentID != documentID {
            view.string = text
            view.setSelectedRange(NSRange(location: 0, length: 0))
            view.scrollRangeToVisible(NSRange(location: 0, length: 0))
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            context.coordinator.documentID = documentID
        }
    }
}

private struct LicenseList: View {
    let catalog: LicenseCatalog
    @Binding var selection: String
    @FocusState private var focused: Bool
    private var chosen: String { catalog.documents.contains { $0.id == selection } ? selection : "NOTICE" }
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(catalog.sections) { section in
                        Text(section.title).font(KikimimiFont.small.font).foregroundStyle(KikimimiColor.secondary)
                            .padding(.top, 12).padding(.horizontal, 8)
                        ForEach(section.documents) { document in
                            Button { selection = document.id; focused = true } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(document.title).font(KikimimiFont.label.font).foregroundStyle(KikimimiColor.ink)
                                    if let license = document.license {
                                        Text(license).font(KikimimiFont.small.font).foregroundStyle(KikimimiColor.secondary)
                                    }
                                }.frame(maxWidth: .infinity, alignment: .leading).padding(8)
                                    .background(chosen == document.id ? KikimimiColor.selected : .clear,
                                                in: RoundedRectangle(cornerRadius: 8))
                            }.buttonStyle(.plain).id(document.id)
                                .accessibilityAddTraits(chosen == document.id ? [.isSelected] : [])
                        }
                    }
                }.padding(8)
            }.background(KikimimiColor.surface).focusable().focused($focused)
                .focusEffectDisabled()
                .overlay { if focused { RoundedRectangle(cornerRadius: 8).stroke(KikimimiColor.focus, lineWidth: 2).padding(2) } }
                .onMoveCommand { direction in
                    let ids = catalog.documents.map(\.id)
                    guard let index = ids.firstIndex(of: chosen), direction == .up || direction == .down else { return }
                    selection = ids[min(max(index + (direction == .down ? 1 : -1), 0), ids.count - 1)]
                }
                .onChange(of: chosen, initial: true) { _, id in proxy.scrollTo(id) }
        }
    }
}
