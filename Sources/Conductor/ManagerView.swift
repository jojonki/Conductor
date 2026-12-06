import AppKit
import SwiftUI

struct ManagerView: View {
    @ObservedObject var model: BarModel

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
            Toggle(isOn: Binding(
                get: { model.isCollapsed },
                set: { model.setCollapsed($0) }
            )) {
                Text("Collapse")
                    .font(.caption)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .help("Collapse hides everything left of the ❘ separator")

            Button {
                model.refresh()
                Task { await model.loadPreviews() }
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
                    emptyRow("No visible third-party icons found.")
                }
            } header: {
                sectionHeader("Visible", systemImage: "eye")
            }

            Section {
                ForEach(model.hiddenIcons) { icon in
                    IconRow(model: model, icon: icon)
                }
                .onMove { source, destination in
                    model.reorder(in: .hidden, from: source, to: destination)
                }
                if model.hiddenIcons.isEmpty {
                    emptyRow("Nothing hidden yet — click an eye to hide an icon.")
                }
            } header: {
                sectionHeader("Hidden", systemImage: "eye.slash")
            }
        }
        .listStyle(.inset)
        .disabled(model.isBusy)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Drag rows to reorder · click the eye to show/hide")
                .font(.caption2)
                .foregroundStyle(.secondary)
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
            if icon.isMovable {
                Button {
                    model.setHidden(icon, hidden: !icon.isHidden)
                } label: {
                    Image(systemName: icon.isHidden ? "eye" : "eye.slash")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help(icon.isHidden ? "Show this icon" : "Hide this icon")
            } else {
                Image(systemName: "lock.fill")
                    .foregroundStyle(.tertiary)
                    .help("macOS pins this item in place — it can't be hidden or moved.")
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
