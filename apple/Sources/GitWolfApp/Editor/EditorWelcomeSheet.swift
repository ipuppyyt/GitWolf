import GitWolfCore
import SwiftUI

struct EditorWelcomeSheet: View {
    @Bindable var settings: EditorSettings
    let isFirstRun: Bool
    let done: () -> Void
    @State private var installed: [String: Bool] = [:]

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(isFirstRun ? "Welcome to the GitWolf Editor" : "Editor Settings")
                            .font(.system(size: 22, weight: .semibold, design: .rounded))
                        Text(isFirstRun ? "A small, fast editor for your repository. Choose how it looks and works. You can change this later."
                                        : "Changes apply right away.")
                            .foregroundStyle(.secondary)
                    }
                    themeSection
                    iconSection
                    editingSection
                    if !FolderAccess.isSandboxed { assistantSection }
                }
                .padding(26)
            }
            Divider()
            HStack {
                Spacer()
                Button(isFirstRun ? "Get Started" : "Done") { settings.welcomed = true; done() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
        .frame(width: 600, height: 640)
        .task { await detectAssistants() }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title.uppercased()).font(.system(size: 10.5, weight: .semibold)).tracking(0.6).foregroundStyle(.secondary)
            content()
        }
    }

    private var themeSection: some View {
        section("Theme") {
            let _ = ExtensionManager.shared.revision
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                ForEach(EditorTheme.all) { theme in
                    let selected = settings.themeID == theme.id
                    Button { settings.themeID = theme.id } label: {
                        VStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color(nsColor: theme.backgroundColor))
                                .frame(height: 46)
                                .overlay(alignment: .leading) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 4) {
                                            Capsule().fill(Color(nsColor: theme.keywordColor)).frame(width: 18, height: 4)
                                            Capsule().fill(Color(nsColor: theme.foregroundColor)).frame(width: 26, height: 4)
                                        }
                                        HStack(spacing: 4) {
                                            Capsule().fill(Color(nsColor: theme.stringColor)).frame(width: 24, height: 4)
                                            Capsule().fill(Color(nsColor: theme.numberColor)).frame(width: 12, height: 4)
                                        }
                                        Capsule().fill(Color(nsColor: theme.commentColor)).frame(width: 34, height: 4)
                                    }
                                    .padding(.leading, 10)
                                }
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.primary.opacity(0.14)))
                            Text(theme.name).font(.caption).lineLimit(1)
                        }
                        .padding(6)
                        .background(selected ? Theme.brand.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? Theme.brand : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var iconSection: some View {
        section("File and folder icons") {
            let _ = ExtensionManager.shared.revision
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                ForEach(IconPack.allCases) { pack in
                    let selected = settings.iconPack == pack && settings.iconThemeID.isEmpty
                    Button { settings.iconPack = pack; settings.iconThemeID = "" } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                PackIcon(pack: pack, path: "src/", isFolder: true, size: 18, allowExtensionTheme: false)
                                PackIcon(pack: pack, path: "main.swift", isFolder: false, size: 18, allowExtensionTheme: false)
                                PackIcon(pack: pack, path: "README.md", isFolder: false, size: 18, allowExtensionTheme: false)
                                PackIcon(pack: pack, path: "app.tsx", isFolder: false, size: 18, allowExtensionTheme: false)
                            }
                            .frame(height: 20)
                            Text(pack.name).fontWeight(.medium)
                            Text(pack.detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading).padding(12)
                        .background(selected ? Theme.brand.opacity(0.14) : Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? Theme.brand : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                ForEach(ExtensionManager.shared.iconThemes) { theme in
                    let selected = settings.iconThemeID == theme.id
                    Button { settings.iconThemeID = theme.id } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                ForEach(["src/", "main.swift", "README.md", "app.tsx"], id: \.self) { sample in
                                    if let icon = ExtensionManager.shared.icon(themeID: theme.id, name: (sample as NSString).lastPathComponent, isFolder: sample.hasSuffix("/"), expanded: false) {
                                        ThemedIcon(icon: icon, size: 18)
                                    }
                                }
                            }
                            .frame(height: 20)
                            Text(theme.label).fontWeight(.medium)
                            Text(theme.extensionName).font(.caption).foregroundStyle(.secondary)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading).padding(12)
                        .background(selected ? Theme.brand.opacity(0.14) : Color.primary.opacity(0.04),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(selected ? Theme.brand : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var editingSection: some View {
        section("Editing") {
            VStack(spacing: 0) {
                row("Font size") {
                    Stepper(value: $settings.fontSize, in: 10...24, step: 1) { Text("\(Int(settings.fontSize)) pt").monospacedDigit() }
                }
                Divider()
                row("Tab size") {
                    Picker("", selection: $settings.tabSize) {
                        ForEach([2, 4, 8], id: \.self) { Text("\($0) spaces").tag($0) }
                    }
                    .labelsHidden().frame(width: 120)
                }
                Divider()
                row("Word wrap") { Toggle("", isOn: $settings.wordWrap).labelsHidden().toggleStyle(.switch) }
                Divider()
                row("Save automatically") { Toggle("", isOn: $settings.autoSave).labelsHidden().toggleStyle(.switch) }
            }
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder _ trailing: () -> Content) -> some View {
        HStack { Text(title); Spacer(); trailing() }.padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var assistantSection: some View {
        section("AI assistants") {
            VStack(alignment: .leading, spacing: 8) {
                Text("Pick the ones you use. Each gets a button that opens its command-line tool in Terminal at this repository.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    ForEach(Array(AIAssistant.all.enumerated()), id: \.element.id) { index, assistant in
                        if index > 0 { Divider() }
                        HStack {
                            Toggle(isOn: Binding(
                                get: { settings.assistants.contains(assistant.id) },
                                set: { if $0 { settings.assistants.insert(assistant.id) } else { settings.assistants.remove(assistant.id) } })) {
                                Text(assistant.name)
                            }
                            Spacer()
                            if let found = installed[assistant.command] {
                                Text(found ? "Installed" : "Not found")
                                    .font(.caption).foregroundStyle(found ? Color.green : .secondary)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 8)
                    }
                }
                .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }

    private func detectAssistants() async {
        for assistant in AIAssistant.all {
            installed[assistant.command] = await AIAssistant.isInstalled(assistant.command)
        }
    }
}
