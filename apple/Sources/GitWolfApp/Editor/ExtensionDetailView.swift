import AppKit
import GitWolfCore
import SwiftUI
import WebKit

enum ExtensionTarget: Equatable, Identifiable {
    case registry(RegistryExtension)
    case installed(InstalledExtension)

    var id: String {
        switch self {
        case .registry(let item): item.id
        case .installed(let item): item.id
        }
    }

    var title: String {
        switch self {
        case .registry(let item): item.displayName
        case .installed(let item): item.displayName
        }
    }
}

private struct ReadmeView: NSViewRepresentable {
    let html: String
    let base: URL?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        view.navigationDelegate = context.coordinator
        view.setValue(false, forKey: "drawsBackground")
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        guard context.coordinator.html != html else { return }
        context.coordinator.html = html
        view.loadHTMLString(html, baseURL: base)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var html = ""

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
            guard action.navigationType == .linkActivated, let url = action.request.url else { return decisionHandler(.allow) }
            if ["http", "https", "mailto"].contains(url.scheme ?? "") { NSWorkspace.shared.open(url) }
            decisionHandler(.cancel)
        }
    }
}

struct ExtensionDetailView: View {
    let target: ExtensionTarget
    let manager: ExtensionManager
    let runtime: ExtensionHostController
    let theme: EditorTheme

    enum Page: String, CaseIterable, Identifiable {
        case details = "Details", features = "Features", changelog = "Changelog"
        var id: String { rawValue }
    }

    @State private var page = Page.details
    @State private var details: ExtensionDetails?
    @State private var readme: String?
    @State private var changelog: String?
    @State private var features: ExtensionFeatures?
    @State private var localIcon: NSImage?
    @State private var loading = true

    private var installed: InstalledExtension? {
        if case .installed(let item) = target { return manager.installed.first { $0.id == item.id } ?? item }
        return manager.installed.first { $0.id == target.id }
    }
    private var registry: RegistryExtension? { if case .registry(let item) = target { item } else { nil } }
    private var name: String { details?.displayName ?? installed?.displayName ?? registry?.displayName ?? target.title }
    private var publisher: String { details?.namespace ?? installed?.publisher ?? registry?.namespace ?? "" }
    private var version: String { installed?.version ?? details?.version ?? registry?.version ?? "" }
    private var summary: String { details?.summary ?? installed?.summary ?? registry?.summary ?? "" }
    private var iconURL: URL? { details?.iconURL ?? registry?.iconURL }
    private var base: URL? { (details?.readmeURL ?? details?.downloadURL)?.deletingLastPathComponent() }

    var body: some View {
        VStack(spacing: 0) {
            header
            pageBar
            Divider()
            HStack(spacing: 0) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                sideInfo.frame(width: 250)
            }
        }
        .background(Color(nsColor: theme.backgroundColor))
        .task(id: target.id) { await load() }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .top, spacing: 18) {
            icon.frame(width: 92, height: 92)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(name).font(.system(size: 24, weight: .semibold)).lineLimit(1)
                    if !version.isEmpty { Text(version).font(.system(size: 12)).foregroundStyle(.secondary) }
                }
                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        Text(publisher)
                        if details?.verified == true { Image(systemName: "checkmark.seal.fill").foregroundStyle(Theme.brand).help("Verified publisher") }
                    }
                    if let downloads = details?.downloads ?? registry?.downloads {
                        Label(Self.count(downloads), systemImage: "arrow.down.circle")
                    }
                    if let rating = details?.rating, (details?.reviewCount ?? 0) > 0 {
                        Label(String(format: "%.1f (%d)", rating, details?.reviewCount ?? 0), systemImage: "star.fill")
                    }
                }
                .font(.system(size: 12)).foregroundStyle(.secondary)
                Text(summary).font(.system(size: 13.5)).lineLimit(2)
                HStack(spacing: 8) { actions }.padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 16)
    }

    @ViewBuilder private var icon: some View {
        Group {
            if let localIcon { Image(nsImage: localIcon).resizable().scaledToFit() }
            else if let iconURL {
                AsyncImage(url: iconURL) { image in image.resizable().scaledToFit() } placeholder: { placeholder }
            } else { placeholder }
        }
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private var placeholder: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.08))
            .overlay { Image(systemName: "puzzlepiece.extension").font(.system(size: 32)).foregroundStyle(.secondary) }
    }

    @ViewBuilder private var actions: some View {
        if let installed {
            let on = !manager.disabled.contains(installed.id)
            button(on ? "Disable" : "Enable", prominent: false) { manager.setEnabled(installed, !on) }
            button("Uninstall", prominent: false) { manager.uninstall(installed) }
            if !installed.themes.isEmpty {
                Menu {
                    ForEach(installed.themes, id: \.label) { theme in
                        Button(theme.label) { EditorSettings.shared.themeID = "ext:\(installed.id):\(theme.label)" }
                    }
                } label: { menuLabel("Set Color Theme") }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
            }
            if !installed.iconThemes.isEmpty {
                Menu {
                    ForEach(installed.iconThemes) { theme in
                        Button(theme.label) { EditorSettings.shared.iconThemeID = "ext:\(installed.id):\(theme.id)" }
                    }
                } label: { menuLabel("Set File Icon Theme") }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain).fixedSize()
            }
        } else if let registry {
            if manager.busy.contains(registry.id) {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Installing…").font(.system(size: 12.5)) }.frame(height: 30)
            } else {
                button("Install", prominent: true) { manager.install(registry) }
            }
        }
    }

    private func menuLabel(_ title: String) -> some View {
        Text(title).font(.system(size: 12.5, weight: .semibold)).padding(.horizontal, 16).frame(height: 30)
            .background(Color.primary.opacity(0.09), in: Capsule())
    }

    private func button(_ title: String, prominent: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12.5, weight: .semibold)).foregroundStyle(prominent ? Color.white : Color.primary)
                .padding(.horizontal, 16).frame(height: 30)
                .background(prominent ? Theme.brand : Color.primary.opacity(0.09), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var pageBar: some View {
        HStack(spacing: 4) {
            ForEach(Page.allCases) { value in
                let on = page == value
                Button { page = value } label: {
                    Text(value.rawValue).font(.system(size: 12.5, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Theme.brand : .secondary)
                        .padding(.horizontal, 12).frame(height: 28)
                        .modifier(RowHighlight(selected: on, fill: Theme.brand.opacity(0.16), capsule: true))
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 22).padding(.bottom, 10)
    }

    // MARK: Content

    @ViewBuilder private var content: some View {
        switch page {
        case .details: document(readme, empty: "This extension has no README.")
        case .changelog: document(changelog, empty: "This extension has no changelog.")
        case .features: featuresView
        }
    }

    @ViewBuilder private func document(_ text: String?, empty: String) -> some View {
        if let text, !text.isEmpty {
            ReadmeView(html: MarkdownRenderer.document(text, theme: theme), base: base)
        } else if loading {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Text(empty).foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var featuresView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let features {
                    group("Themes", features.themes)
                    group("Languages", features.languages)
                    group("Snippets", Array(Set(features.snippetLanguages)).sorted())
                    if features.commands > 0 { group("Commands", ["\(features.commands) commands"]) }
                    if !features.supported && features.unsupportedParts.isEmpty {
                        Text("This extension does not contribute anything GitWolf can show.").foregroundStyle(.secondary)
                    }
                    if let installed, features.runsCode, runtime.isAvailable {
                        runtimeSection(installed)
                    } else if !features.unsupportedParts.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Not supported in GitWolf yet", systemImage: "exclamationmark.triangle").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.orange)
                            ForEach(features.unsupportedParts, id: \.self) { Text("• " + $0).font(.system(size: 12.5)).foregroundStyle(.secondary) }
                        }
                    }
                } else if loading {
                    ProgressView()
                } else {
                    Text("Could not read this extension's contents.").foregroundStyle(.secondary)
                }
            }
            .padding(28).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private func runtimeSection(_ item: InstalledExtension) -> some View {
        let info = runtime.info(for: item.id)
        let summary = runtime.summary(for: item)
        VStack(alignment: .leading, spacing: 10) {
            Text("EXTENSION HOST").font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
            switch summary {
            case .needsApproval, .declined, .unavailable:
                Text("This extension contains code. It runs in a separate process with the same access to your Mac as any app you open, so GitWolf asks first.")
                    .font(.system(size: 12.5)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                button("Trust and Run", prominent: true) { runtime.grantTrust(item) }
            case .state(let state, let error):
                HStack(spacing: 6) {
                    Circle().fill(Self.color(state)).frame(width: 8, height: 8)
                    Text(Self.label(state)).font(.system(size: 13, weight: .medium))
                }
                if state == "inactive" {
                    Text("It starts when you open a file it handles.").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                if let error {
                    Text(error).font(.system(size: 12)).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    button("Restart Extension Host", prominent: false) { runtime.restart() }
                    button("Stop and Revoke Trust", prominent: false) { runtime.revokeTrust(item) }
                }
            }
            if !info.unsupported.isEmpty {
                Label("Not supported in GitWolf yet", systemImage: "exclamationmark.triangle").font(.system(size: 12.5, weight: .semibold)).foregroundStyle(.orange)
                Text("The extension called these VS Code APIs. Calls to them did nothing, so some of its features may be missing.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(info.unsupported.sorted(), id: \.self) { Text("• " + $0).font(.system(size: 12, design: .monospaced)).textSelection(.enabled) }
            }
            if let log = runtime.output[item.id], !log.isEmpty {
                Text("OUTPUT").font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary).padding(.top, 6)
                ScrollView {
                    Text(log).font(.system(size: 11.5, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220).padding(8).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private static func label(_ state: String) -> String {
        switch state {
        case "active": "Running"
        case "activating": "Starting…"
        case "failed": "Failed to start"
        case "stopped": "Extension host stopped"
        default: "Waiting for a matching file"
        }
    }

    private static func color(_ state: String) -> Color {
        switch state {
        case "active": .green
        case "activating": .yellow
        case "failed", "stopped": .red
        default: .gray
        }
    }

    @ViewBuilder private func group(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
                ForEach(items, id: \.self) { Text($0).font(.system(size: 13)) }
            }
        }
    }

    // MARK: Side info

    private var sideInfo: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let categories = details?.categories, !categories.isEmpty {
                    section("Categories") {
                        FlowChips(items: categories)
                    }
                }
                let links: [(String, URL)] = [("Repository", details?.repository), ("Homepage", details?.homepage)]
                    .compactMap { pair in pair.1.map { (pair.0, $0) } }
                if !links.isEmpty {
                    section("Resources") {
                        ForEach(links, id: \.0) { link in
                            Button(link.0) { NSWorkspace.shared.open(link.1) }.buttonStyle(.link).font(.system(size: 12.5))
                        }
                    }
                }
                section("More info") {
                    info("Identifier", target.id)
                    if !version.isEmpty { info("Version", version) }
                    if let published = details?.published { info("Published", published.formatted(date: .abbreviated, time: .omitted)) }
                    if let license = details?.license, !license.isEmpty { info("License", license) }
                }
                if let tags = details?.tags.prefix(12), !tags.isEmpty {
                    section("Tags") { FlowChips(items: Array(tags)) }
                }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ body: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
            body()
        }
    }

    private func info(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(.secondary).frame(width: 72, alignment: .leading)
            Text(value).textSelection(.enabled).lineLimit(2)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
    }

    private static func count(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    // MARK: Loading

    private func load() async {
        loading = true
        details = nil; readme = nil; changelog = nil; features = nil; localIcon = nil
        page = .details
        let folder = installed?.directory
        if let folder {
            readme = Self.file(folder, ["README.md", "readme.md", "Readme.md"])
            changelog = Self.file(folder, ["CHANGELOG.md", "changelog.md", "Changelog.md"])
            if let data = try? Data(contentsOf: folder.appendingPathComponent("package.json")) {
                features = ExtensionFeatures.parse(data)
                if let json = JSONC.parse(data) as? [String: Any], let icon = json["icon"] as? String {
                    localIcon = NSImage(contentsOf: folder.appendingPathComponent(icon))
                }
            }
        }
        let parts = target.id.split(separator: ".", maxSplits: 1).map(String.init)
        let namespace = registry?.namespace ?? installed?.publisher ?? parts.first ?? ""
        let name = registry?.name ?? installed?.name ?? (parts.count > 1 ? parts[1] : "")
        if let found = try? await OpenVSX.details(namespace: namespace, name: name) {
            details = found
            async let r = OpenVSX.text(found.readmeURL)
            async let c = OpenVSX.text(found.changelogURL)
            async let m = OpenVSX.text(found.manifestURL)
            let (remoteReadme, remoteChangelog, manifest) = await (r, c, m)
            if readme == nil { readme = remoteReadme }
            if changelog == nil { changelog = remoteChangelog }
            if features == nil { features = manifest.flatMap { ExtensionFeatures.parse(Data($0.utf8)) } }
        }
        loading = false
    }

    private static func file(_ folder: URL, _ names: [String]) -> String? {
        for name in names { if let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) { return text } }
        return nil
    }
}

private struct FlowChips: View {
    let items: [String]

    var body: some View {
        FlowLayout(spacing: 6) {
            ForEach(items, id: \.self) { item in
                Text(item).font(.system(size: 11.5)).padding(.horizontal, 9).frame(height: 22)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
        }
    }
}

private struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(proposal.width ?? 200, subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, origin) in arrange(bounds.width, subviews).origins.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(_ width: CGFloat, _ subviews: Subviews) -> (size: CGSize, origins: [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, maxX: CGFloat = 0
        var origins: [CGPoint] = []
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            maxX = max(maxX, x - spacing)
        }
        return (CGSize(width: maxX, height: y + rowHeight), origins)
    }
}
