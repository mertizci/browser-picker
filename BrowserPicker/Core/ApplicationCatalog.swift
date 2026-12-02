import AppKit

struct InstalledApplication: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let url: URL

    init?(url: URL) {
        guard url.pathExtension.lowercased() == "app",
              !url.deletingLastPathComponent().pathComponents.contains(where: { $0.hasSuffix(".app") }),
              let bundle = Bundle(url: url),
              let identifier = bundle.bundleIdentifier, !identifier.isEmpty else { return nil }
        guard bundle.object(forInfoDictionaryKey: "LSBackgroundOnly") as? Bool != true else { return nil }
        // System implementation helpers are not apps users can choose as link sources.
        if url.path.hasPrefix("/System/Library/"),
           !url.path.hasPrefix("/System/Library/CoreServices/Applications/"),
           identifier != "com.apple.finder" { return nil }
        id = identifier
        name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url.deletingPathExtension().lastPathComponent
        self.url = url
    }

    func matches(search: String) -> Bool {
        let terms = search.split(whereSeparator: \.isWhitespace)
        return terms.allSatisfy { term in
            name.localizedStandardContains(String(term)) || id.localizedStandardContains(String(term))
        }
    }
}

@MainActor
final class ApplicationCatalog: ObservableObject {
    static let shared = ApplicationCatalog()
    @Published private(set) var applications: [InstalledApplication] = []
    @Published private(set) var isLoading = false

    private let query = NSMetadataQuery()
    private var observers: [NSObjectProtocol] = []
    private var scanned: [InstalledApplication] = []
    private var indexed: [InstalledApplication] = []
    private var isReadingIndex = false
    private var needsIndexRead = false

    func refresh() {
        if observers.isEmpty {
            query.predicate = NSPredicate(format: "kMDItemContentType == %@", "com.apple.application-bundle")
            query.searchScopes = [NSMetadataQueryLocalComputerScope]
            for notification in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
                observers.append(NotificationCenter.default.addObserver(forName: notification, object: query, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.readIndex() }
                })
            }
            query.start()
        }
        guard !isLoading else { return }
        isLoading = true
        // Scan standard folders too, so choosing apps works when Spotlight indexing is disabled.
        let runningURLs = NSWorkspace.shared.runningApplications.compactMap(\.bundleURL)
        Task {
            scanned = await Task.detached(priority: .userInitiated) {
                runningURLs.compactMap(InstalledApplication.init) + Self.scanStandardFolders()
            }.value
            mergeApplications()
            isLoading = false
        }
    }

    private func readIndex() {
        // Coalesce updates while resolving a snapshot. Slow bundles must not stall
        // the UI or start overlapping full scans for successive Spotlight updates.
        guard !isReadingIndex else {
            needsIndexRead = true
            return
        }
        isReadingIndex = true
        Task {
            repeat {
                needsIndexRead = false
                query.disableUpdates()
                let paths = query.results.compactMap {
                    ($0 as? NSMetadataItem)?.value(forAttribute: NSMetadataItemPathKey) as? String
                }
                query.enableUpdates()
                indexed = await Task.detached(priority: .utility) {
                    paths.compactMap { InstalledApplication(url: URL(fileURLWithPath: $0, isDirectory: true)) }
                }.value
                mergeApplications()
            } while needsIndexRead
            isReadingIndex = false
        }
    }

    private func mergeApplications() {
        var byID: [String: InstalledApplication] = [:]
        for app in scanned + indexed where byID[app.id] == nil {
            byID[app.id] = app
        }
        applications = byID.values.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    nonisolated private static func scanStandardFolders() -> [InstalledApplication] {
        let roots = [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                     URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
                     URL(fileURLWithPath: "/System/Library/CoreServices/Applications")]
        return roots.flatMap { root -> [InstalledApplication] in
            guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
            return enumerator.compactMap { ($0 as? URL).flatMap(InstalledApplication.init) }
        }
    }
}
