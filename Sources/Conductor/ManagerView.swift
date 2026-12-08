import AppKit
import SwiftUI

struct ManagerView: View {
    @ObservedObject var model: BarModel
    @State private var launchAtLogin = LoginItem.isEnabled

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()

            if !model.accessibilityGranted {
                permissionBanner
                Divider()
            }

            iconList

            if let message = model.statusMessage {
                Divider()
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            footer
        }
        .frame(width: 340, height: 460)
        .onAppear { launchAtLogin = LoginItem.isEnabled }
        .overlay {
            if model.isBusy {
                ZStack {
                    Color.black.opacity(0.15)
                    ProgressView("Moving icon…")
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.15), value: model.isBusy)
    }

    // MARK: - Sections

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "menubar.rectangle")
                .foregroundStyle(.secondary)
            Text("Conductor")
                .font(.headline)
            Spacer()
            if model.usesNativeHiding || model.supportsSeparatorHiding {
                Toggle(isOn: Binding(
                    get: { model.isCollapsed },
                    set: { model.setCollapsed($0) }
                )) {
                    Text(model.usesNativeHiding ? "Hide" : "Collapse")
                        .font(.caption)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .help(model.usesNativeHiding
                      ? "Hide or temporarily reveal all icons in the Hidden section"
                      : "Collapse hides everything left of the ❘ separator")
            }

            Button {
                Task {
                    await model.refreshOffMain()
                    await model.loadPreviews()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Rescan the menu bar")

            Button {
                model.quit()
            } label: {
                Image(systemName: "power")
            }
            .buttonStyle(.borderless)
            .help("Quit Conductor")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var permissionBanner: some View {
        Button {
            model.requestAccessibility()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Accessibility access needed")
                        .font(.caption.bold())
                    Text("Conductor moves icons with simulated ⌘-drags. Click to grant.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var iconList: some View {
        List {
            Section {
                ForEach(model.visibleIcons) { icon in
                    IconRow(model: model, icon: icon)
                }
                .onMove { source, destination in
                    model.reorder(in: .visible, from: source, to: destination)
                }
                if model.visibleIcons.isEmpty {
                    emptyRow("No visible icons found.")
                }
            } header: {
                sectionHeader("Visible", systemImage: "eye")
            }

            if model.usesNativeHiding || model.supportsSeparatorHiding {
                Section {
                    if model.supportsSeparatorHiding {
                        ForEach(model.hiddenIcons) { icon in
                            IconRow(model: model, icon: icon)
                        }
                        .onMove { source, destination in
                            model.reorder(in: .hidden, from: source, to: destination)
                        }
                    } else {
                        ForEach(model.hiddenIcons) { icon in
                            IconRow(model: model, icon: icon)
                        }
                    }
                    if model.hiddenIcons.isEmpty {
                        emptyRow("Nothing hidden yet — click an eye to hide an icon.")
                    }
                } header: {
                    sectionHeader("Hidden", systemImage: "eye.slash")
                }
            }
        }
        .listStyle(.inset)
        .disabled(model.isBusy)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(model.usesNativeHiding || model.supportsSeparatorHiding
                     ? "Drag rows to reorder · click the eye to show/hide"
                     : "Drag rows to reorder icons in the menu bar")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if !model.supportsSeparatorHiding {
                    Spacer()
                    Button("Settings…") {
                        model.openMenuBarSettings()
                    }
                    .buttonStyle(.link)
                    .font(.caption2)
                    .help("Open macOS Menu Bar Settings")
                }
            }
            Toggle(isOn: Binding(
                get: { launchAtLogin },
                set: { newValue in
                    if let error = LoginItem.setEnabled(newValue) {
                        model.statusMessage = error
                    }
                    launchAtLogin = LoginItem.isEnabled
                }
            )) {
                Text("Launch at login")
                    .font(.caption2)
            }
            .toggleStyle(.checkbox)
            .controlSize(.small)
            if !model.screenRecordingGranted {
                Button("Enable real icon previews (Screen Recording)…") {
                    model.requestPreviews()
                }
                .buttonStyle(.link)
                .font(.caption2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func sectionHeader(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.caption.bold())
            .foregroundStyle(.secondary)
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .padding(.vertical, 2)
    }
}

private struct IconRow: View {
    @ObservedObject var model: BarModel
    let icon: MenuBarIcon

    var body: some View {
        HStack(spacing: 10) {
            iconThumbnail
            HStack(spacing: 6) {
                Text(icon.appName)
                    .font(.callout)
                    .lineLimit(1)
                if let detail = icon.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            Spacer()
            if !icon.isMovable {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.tertiary)
                    .help("macOS pins this item in place — it can't be hidden or moved.")
            } else if icon.isSelf {
                Text("This app")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .help("Conductor's own icon — drag to reorder, always kept visible.")
            } else if model.usesNativeHiding {
                if icon.nativeHideTarget != nil {
                    Button {
                        model.setHidden(icon, hidden: !icon.isHidden)
                    } label: {
                        Image(systemName: icon.isHidden ? "eye" : "eye.slash")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(icon.isHidden ? "Show this icon" : "Hide this icon")
                } else if icon.isUnlistedControlCenterExtra {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundStyle(.tertiary)
                        .help("macOS hides this Control Center extra automatically while Hide is on — manage it in Menu Bar Settings.")
                }
            } else if model.supportsSeparatorHiding {
                Button {
                    model.setHidden(icon, hidden: !icon.isHidden)
                } label: {
                    Image(systemName: icon.isHidden ? "eye" : "eye.slash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(icon.isHidden ? "Show this icon" : "Hide this icon")
            }
        }
        .padding(.vertical, 1)
    }

    @ViewBuilder
    private var iconThumbnail: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color(nsColor: .darkGray).opacity(0.85))
                .frame(width: 26, height: 20)
            if let preview = model.previews[icon.id] {
                Image(nsImage: preview)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 24, maxHeight: 18)
            } else if let systemItemIcon = icon.systemItemIcon {
                Image(nsImage: systemItemIcon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .foregroundStyle(.white)
                    .frame(width: 16, height: 16)
            } else if let appIcon = icon.appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .frame(width: 16, height: 16)
            } else {
                Image(systemName: "app.dashed")
                    .font(.system(size: 11))
                    .foregroundStyle(.white)
            }
        }
    }
}
