import Perception
import OpenScreensCore
import SwiftUI

/// The library's sidebar: built-in sections, the user's groups and tags.
struct LibrarySidebar: View {
    @Environment(AppModel.self) private var model
    @Binding var filter: LibraryFilter?

    @State private var renamingGroup: ComputerGroup?
    @State private var groupName = ""
    @State private var showsNewGroup = false

    var body: some View {
        WithPerceptionTracking {
            List(selection: $filter) {
                Section {
                    row(.all, count: model.library.computers.count)
                    row(.favorites, count: model.library.favorites.count)
                    row(.recents, count: model.library.recents.count)
                }

                Section("Groups") {
                    ForEach(model.library.groups) { group in
                        groupRow(group)
                    }
                    .onMove { offsets, destination in
                        model.library.moveGroups(fromOffsets: offsets, toOffset: destination)
                    }

                    Button("New Group", systemImage: "plus") {
                        groupName = ""
                        showsNewGroup = true
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                }

                let tags = model.library.allTags
                if !tags.isEmpty {
                    Section("Tags") {
                        ForEach(tags, id: \.self) { tag in
                            Label(tag, systemImage: "number")
                                .tag(LibraryFilter.tag(tag))
                        }
                    }
                }

                if model.settings.showsNearbyComputers || model.showsTailscale {
                    Section("Discover") {
                        if model.settings.showsNearbyComputers {
                            row(.nearby, count: model.nearbyComputers.count)
                        }
                        if model.showsTailscale {
                            row(.tailscale, count: model.tailnetComputers.filter(\.isOnline).count)
                        }
                    }
                }
            }
            .onValueChange(of: model.settings.showsNearbyComputers) { _, shows in
                if !shows, filter == .nearby { filter = .all }
            }
            .onValueChange(of: model.showsTailscale) { _, shows in
                if !shows, filter == .tailscale { filter = .all }
            }
            .navigationTitle("OpenScreens")
            .alert("New Group", isPresented: $showsNewGroup) {
                TextField("Name", text: $groupName)
                Button("Create") {
                    let name = groupName.trimmingCharacters(in: .whitespaces)
                    guard !name.isEmpty else { return }
                    let group = model.library.addGroup(named: name)
                    filter = .group(group.id)
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert(
                "Rename Group",
                isPresented: Binding(
                    get: { renamingGroup != nil },
                    set: { if !$0 { renamingGroup = nil } })
            ) {
                TextField("Name", text: $groupName)
                Button("Rename") {
                    let name = groupName.trimmingCharacters(in: .whitespaces)
                    if var group = renamingGroup, !name.isEmpty {
                        group.name = name
                        model.library.update(group)
                    }
                    renamingGroup = nil
                }
                Button("Cancel", role: .cancel) {
                    renamingGroup = nil
                }
            }
        }
    }

    private func groupRow(_ group: ComputerGroup) -> some View {
        Label(group.name, systemImage: group.symbolName)
            .badge(model.library.computers(in: group.id).count)
            .tag(LibraryFilter.group(group.id))
            .contextMenu {
                Button("Rename…", systemImage: "pencil") {
                    groupName = group.name
                    renamingGroup = group
                }
                Button(role: .destructive) {
                    if filter == .group(group.id) { filter = .all }
                    model.library.deleteGroup(group.id)
                } label: {
                    Label("Delete Group", systemImage: "trash")
                }
            }
            .dropDestination(for: String.self, action: { items, _ in
                move(items, to: group.id)
            }, isTargeted: { _ in })
    }

    private func row(_ item: LibraryFilter, count: Int) -> some View {
        Label(item.title(in: model.library), systemImage: item.symbolName)
            .badge(count)
            .tag(item)
    }

    /// Handles computers dropped on a group. The payload is the computer's ID.
    private func move(_ items: [String], to group: UUID) -> Bool {
        let ids = items.compactMap(UUID.init(uuidString:))
        for id in ids {
            model.library.update(id) { $0.groupID = group }
        }
        return !ids.isEmpty
    }
}

/// The menu for one computer, used as a context menu and from the "more" button.
struct ComputerMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.libraryActions) private var actions
    let computer: Computer

    var body: some View {
        WithPerceptionTracking {
            Button("Connect", systemImage: "play.fill") {
                actions.connect(computer, nil)
            }

            Menu("Connect Using", systemImage: "slider.horizontal.3") {
                ForEach(QualityMode.allCases) { quality in
                    if quality != .highPerformance || computer.kind.isApple {
                        Button(quality.title, systemImage: quality.symbolName) {
                            actions.connect(computer) { $0.quality = quality }
                        }
                    }
                }
                Divider()
                Button("Observe Only", systemImage: "eye") {
                    actions.connect(computer) { $0.observeOnly = true }
                }
            }

            #if os(macOS)
            // A broadcast on the local network, which iOS does not let an app
            // send without an entitlement Apple grants case by case.
            if let address = computer.macAddress.flatMap({ MACAddress($0) }) {
                Button("Wake", systemImage: "power") {
                    Task {
                        // Best effort: a sleeping computer cannot say whether
                        // the signal reached it.
                        try? await WakeOnLAN.wake(address)
                    }
                }
            }
            #endif

            Button("Browse Files…", systemImage: "folder") {
                actions.browseFiles(computer)
            }

            Divider()

            Button("Edit…", systemImage: "pencil") {
                actions.edit(computer)
            }
            Button("Duplicate", systemImage: "plus.square.on.square") {
                model.library.duplicate(computer.id)
            }
            Button(
                computer.isFavorite ? "Remove from Favorites" : "Add to Favorites",
                systemImage: computer.isFavorite ? "star.slash" : "star"
            ) {
                model.library.toggleFavorite(computer.id)
            }

            if !model.library.groups.isEmpty {
                Menu("Move to Group", systemImage: "folder") {
                    // A computer can name a group that is not here; it is then
                    // in none.
                    let current = model.library.group(of: computer)?.id
                    Button("None") {
                        model.library.update(computer.id) { $0.groupID = nil }
                    }
                    .disabled(current == nil)
                    Divider()
                    ForEach(model.library.groups) { group in
                        Button(group.name, systemImage: group.symbolName) {
                            model.library.update(computer.id) { $0.groupID = group.id }
                        }
                        .disabled(current == group.id)
                    }
                }
            }

            Divider()

            Button("Copy Address", systemImage: "doc.on.doc") {
                Pasteboard.copy(computer.displayAddress)
            }
            if let url = ConnectionTarget.url(for: computer) {
                ShareLink("Share Link", item: url)
            }

            Divider()

            Button("Delete…", systemImage: "trash", role: .destructive) {
                actions.delete([computer.id])
            }
        }
    }
}

/// Minimal cross-platform pasteboard access.
enum Pasteboard {
    static func copy(_ string: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
        #else
        UIPasteboard.general.string = string
        #endif
    }

    static var string: String? {
        #if os(macOS)
        NSPasteboard.general.string(forType: .string)
        #else
        UIPasteboard.general.string
        #endif
    }
}
