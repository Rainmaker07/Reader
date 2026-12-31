import SwiftUI
import UniformTypeIdentifiers

struct ExtensionsView: View {
    @Environment(SourceManager.self) private var manager
    @State private var addingRepo = false
    @State private var repoURL = ""
    @State private var adding = false
    @State private var working: Set<String> = []
    @State private var alert: String?
    @State private var importingFile = false
    @State private var uninstalling: InstalledExtension?
    @AppStorage("content.showAdult") private var showAdult = false
    private let access = ContentAccess.shared

    var body: some View {
        List {
            Section {
                ForEach(manager.repositories) { repo in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(repo.name).font(.body.weight(.medium))
                            KindBadge(kind: repo.kind)
                        }
                        Text(repo.url.absoluteString).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .swipeActions {
                        Button("Remove", role: .destructive) { manager.removeRepository(repo) }
                    }
                }
                if adding {
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Adding repository…").foregroundStyle(.secondary)
                    }
                } else {
                    Button("Add Repository", systemImage: "plus.circle.fill") { addingRepo = true }
                }
            } header: {
                Text("Repositories")
            } footer: {
                Text("Hardback includes no third-party sources. Add a Paperback (versioning.json) or Aidoku (index.min.json) repository you trust. Only use sources you have the rights to read.")
            }

            let installedList = manager.installed.filter { access.allows(sourceInfo: $0.info) }
            if !installedList.isEmpty {
                Section("Installed") {
                    ForEach(installedList) { ext in
                        HStack(spacing: 12) {
                            SourceIcon(info: ext.info, size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(ext.info.name)
                                    KindBadge(kind: ext.info.kind)
                                    TelemetryBadge(sourceId: ext.info.id)
                                }
                                if let error = manager.loadErrors[ext.id] {
                                    Text(error).font(.caption).foregroundStyle(.red).lineLimit(3)
                                } else {
                                    Text("v\(ext.info.version)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Uninstall") { uninstalling = ext }.tint(.red)
                        }
                    }
                }
            }

            let available = manager.available.filter { (showAdult && !access.restricted) || !$0.isNSFW }
            ForEach(manager.repositories) { repo in
                let items = available.filter { $0.repository == repo.url }
                if !items.isEmpty {
                    Section(repo.name) {
                        ForEach(items) { ext in availableRow(ext) }
                    }
                }
            }
        }
        .modifier(UninstallDialog(uninstalling: $uninstalling))
        .navigationTitle("Extensions")
        .refreshable { await manager.refreshRepositories() }
        .task { if manager.available.isEmpty { await manager.refreshRepositories() } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Add Repository", systemImage: "plus") { addingRepo = true }.disabled(adding)
                    Button("Install from File", systemImage: "doc.badge.plus") { importingFile = true }
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await manager.refreshRepositories() } }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
        }
        .alert("Add Repository", isPresented: $addingRepo) {
            TextField("https://…", text: $repoURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("Cancel", role: .cancel) { repoURL = "" }
            Button("Add") {
                let url = repoURL
                repoURL = ""
                adding = true
                Task {
                    defer { adding = false }
                    do { try await manager.addRepository(url) } catch { alert = error.localizedDescription }
                }
            }
        } message: {
            Text("Paste the base URL of a Paperback or Aidoku repository.")
        }
        .alert("Extensions", isPresented: Binding(get: { alert != nil }, set: { if !$0 { alert = nil } })) {
            Button("OK") { alert = nil }
        } message: {
            Text(alert ?? "")
        }
        .fileImporter(isPresented: $importingFile, allowedContentTypes: [UTType(filenameExtension: "aix") ?? .zip, .javaScript]) { result in
            guard case .success(let url) = result else { return }
            Task {
                do { try await manager.installFile(url) } catch { alert = error.localizedDescription }
            }
        }
    }

    private func availableRow(_ ext: AvailableExtension) -> some View {
        let installed = manager.isInstalled(ext)
        let updatable = installed.map { $0.info.version != ext.version } ?? false
        return HStack(spacing: 12) {
            SourceIcon(info: SourceInfo(id: ext.sourceId, name: ext.name, version: ext.version, iconURL: ext.iconURL, kind: ext.kind), size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(ext.name)
                HStack(spacing: 6) {
                    Text("v\(ext.version)")
                    if let lang = ext.language { Text(lang.uppercased()) }
                    if ext.isNSFW { Text("18+").foregroundStyle(.red) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if working.contains(ext.id) {
                ProgressView()
            } else if installed == nil || updatable {
                Button(updatable ? "Update" : "Get") { install(ext) }
                    .buttonStyle(.glass)
                    .font(.subheadline.weight(.semibold))
            } else {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
    }

    private func install(_ ext: AvailableExtension) {
        working.insert(ext.id)
        Task {
            defer { working.remove(ext.id) }
            do { try await manager.install(ext) } catch { alert = "\(ext.name): \(error.localizedDescription)" }
        }
    }
}
