import GitWolfCore
import SwiftUI

struct ExtensionsPanel: View {
    let manager: ExtensionManager
    let runtime: ExtensionHostController
    let selected: String?
    let onSelect: (ExtensionTarget) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("EXTENSIONS").font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
                Spacer()
                Button { manager.installFile() } label: {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 12, weight: .medium)).frame(width: 24, height: 24)
                        .modifier(RowHighlight(selected: false, fill: .clear, capsule: true))
                }
                .buttonStyle(.plain).foregroundStyle(.secondary).help("Install from a .vsix file")
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 4)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search Open VSX", text: $text).textFieldStyle(.plain).focused($focused)
                    .onSubmit { manager.search(text) }
                    .onChange(of: text) { _, value in manager.search(value) }
                if manager.searching { ProgressView().controlSize(.small) }
                else if !text.isEmpty {
                    Button { text = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12).frame(height: 32)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .padding(.horizontal, 10).padding(.top, 6).padding(.bottom, 6)

            if let message = manager.message {
                Text(message).font(.system(size: 11.5)).foregroundStyle(.orange).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 6)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if text.trimmingCharacters(in: .whitespaces).isEmpty {
                        header("Installed")
                        if manager.installed.isEmpty {
                            Text("Search above, or install a .vsix file.").font(.system(size: 12)).foregroundStyle(.secondary)
                                .padding(.horizontal, 16).padding(.vertical, 6)
                        }
                        ForEach(manager.installed) { installedRow($0) }
                        header("Popular themes")
                        registryRows
                    } else {
                        header("Open VSX")
                        registryRows
                    }
                }
                .padding(.horizontal, 6).padding(.bottom, 12)
            }
        }
        .task { if manager.results.isEmpty { manager.search("") } }
    }

    private static func count(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    private func header(_ title: String) -> some View {
        Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).tracking(0.5).foregroundStyle(.secondary)
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 4)
    }

    @ViewBuilder private var registryRows: some View {
        ForEach(manager.results.filter { item in !manager.isInstalled(item) }) { item in
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(item.displayName).font(.system(size: 12.5, weight: .semibold)).lineLimit(1)
                    Text(item.version).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                    Spacer(minLength: 4)
                    if manager.busy.contains(item.id) { ProgressView().controlSize(.small) }
                    else { pillButton("Install") { manager.install(item) } }
                }
                Text(item.summary).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
                Text("\(item.namespace) · \(Self.count(item.downloads)) downloads")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .modifier(RowHighlight(selected: selected == item.id, fill: Theme.brand.opacity(0.16)))
            .contentShape(Rectangle())
            .onTapGesture { onSelect(.registry(item)) }
        }
        if manager.results.isEmpty && !manager.searching {
            Text("No extensions found.").font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.vertical, 6)
        }
    }

    private func installedRow(_ item: InstalledExtension) -> some View {
        let on = !manager.disabled.contains(item.id)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(item.displayName).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).opacity(on ? 1 : 0.5)
                Text(item.version).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                Spacer(minLength: 4)
                if !on { Text("Disabled").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary) }
            }
            if !item.summary.isEmpty { Text(item.summary).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2) }
            if !item.supportedSummary.isEmpty {
                Text("Provides " + item.supportedSummary.joined(separator: ", ")).font(.system(size: 10.5)).foregroundStyle(Theme.brand)
            }
            if item.hasUnsupported { runtimeLine(item) }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .modifier(RowHighlight(selected: selected == item.id, fill: Theme.brand.opacity(0.16)))
        .contentShape(Rectangle())
        .onTapGesture { onSelect(.installed(item)) }
    }

    @ViewBuilder private func runtimeLine(_ item: InstalledExtension) -> some View {
        let missing = runtime.info(for: item.id).unsupported.count
        switch runtime.summary(for: item) {
        case .unavailable:
            Text("This extension also runs code, which this build of GitWolf cannot run. Its themes, languages, syntax and icons still work.")
                .font(.system(size: 10.5)).foregroundStyle(.orange)
        case .needsApproval, .declined:
            Text("Runs code. Waiting for your approval.").font(.system(size: 10.5)).foregroundStyle(.orange)
        case .state(let state, let error):
            switch state {
            case "active": Text(missing == 0 ? "Running in the extension host" : "Running. \(missing) API call\(missing == 1 ? "" : "s") not supported yet.")
                .font(.system(size: 10.5)).foregroundStyle(missing == 0 ? Color.green : .orange)
            case "activating": Text("Starting…").font(.system(size: 10.5)).foregroundStyle(.secondary)
            case "failed": Text("Failed to start: \(error ?? "unknown error")").font(.system(size: 10.5)).foregroundStyle(.red).lineLimit(2)
            case "stopped": Text("Extension host stopped").font(.system(size: 10.5)).foregroundStyle(.red)
            default: Text("Runs code. Starts when you open a matching file.").font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
        }
    }

    private func pillButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: .medium)).padding(.horizontal, 9).frame(height: 22)
                .background(Color.primary.opacity(0.08), in: Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Messages from extensions (`window.showInformationMessage` and friends), shown over the editor.
struct ExtensionNotices: View {
    let host: ExtensionHostController

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ForEach(host.notices) { notice in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: notice.level == "error" ? "xmark.octagon.fill" : notice.level == "warning" ? "exclamationmark.triangle.fill" : "info.circle.fill")
                            .foregroundStyle(notice.level == "error" ? Color.red : notice.level == "warning" ? .orange : Theme.brand)
                        Text(notice.text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Button { host.dismiss(notice.id, choice: nil) } label: { Image(systemName: "xmark").font(.system(size: 9, weight: .bold)) }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                    if !notice.items.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(notice.items, id: \.self) { item in
                                Button(item) { host.dismiss(notice.id, choice: item) }.buttonStyle(.bordered).controlSize(.small)
                            }
                        }
                    }
                    Text(notice.extensionID).font(.system(size: 10)).foregroundStyle(.tertiary)
                }
                .padding(12).frame(width: 320, alignment: .leading)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.18), radius: 8, y: 2)
            }
        }
    }
}
