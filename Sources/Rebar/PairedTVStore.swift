import Foundation

/// A Google TV Rebar is paired with, remembered between launches.
struct PairedTV: Codable, Equatable, Identifiable, Sendable {
    /// The Bonjour service name (or host when paired by IP), used to find the TV again if its address changes.
    var serviceName: String
    var displayName: String
    var host: String

    var id: String { serviceName }
}

/// Holds all paired TVs and tracks which one is active, with UserDefaults persistence and migration
/// from earlier single-TV storage.
struct PairedTVStore: Equatable, Sendable {
    private(set) var tvs: [PairedTV]
    private(set) var activeServiceName: String?

    init(tvs: [PairedTV] = [], activeServiceName: String? = nil) {
        var seen: Set<String> = []
        self.tvs = tvs.filter { seen.insert($0.serviceName).inserted }
        self.activeServiceName = activeServiceName
        normalizeActive()
    }

    var activeTV: PairedTV? {
        if let activeServiceName, let match = tvs.first(where: { $0.serviceName == activeServiceName }) {
            return match
        }
        return tvs.first
    }

    mutating func addOrUpdate(_ tv: PairedTV, activate: Bool = true) {
        let resultingServiceName: String
        if let index = tvs.firstIndex(where: { $0.serviceName == tv.serviceName }) {
            tvs[index] = tv
            resultingServiceName = tv.serviceName
        } else if tv.serviceName != tv.host,
                  let index = tvs.firstIndex(where: {
                      $0.serviceName == $0.host && $0.host == tv.host
                          && ($0.displayName == tv.displayName || $0.displayName == $0.host)
                  }) {
            let oldServiceName = tvs[index].serviceName
            tvs[index] = tv
            if activeServiceName == oldServiceName {
                activeServiceName = tv.serviceName
            }
            resultingServiceName = tv.serviceName
        } else if tv.serviceName == tv.host,
                  let index = tvs.firstIndex(where: {
                      $0.host == tv.host && $0.displayName == tv.displayName
                  }) {
            tvs[index].displayName = tv.displayName
            tvs[index].host = tv.host
            resultingServiceName = tvs[index].serviceName
        } else {
            tvs.append(tv)
            resultingServiceName = tv.serviceName
        }

        if activate {
            activeServiceName = resultingServiceName
        }
        normalizeActive()
    }

    @discardableResult
    mutating func select(serviceName: String) -> PairedTV? {
        guard let tv = tvs.first(where: { $0.serviceName == serviceName }) else { return nil }
        activeServiceName = tv.serviceName
        return tv
    }

    mutating func remove(serviceName: String) {
        guard let index = tvs.firstIndex(where: { $0.serviceName == serviceName }) else { return }
        tvs.remove(at: index)
        if activeServiceName == serviceName {
            activeServiceName = tvs.isEmpty ? nil : tvs[min(index, tvs.count - 1)].serviceName
        }
        normalizeActive()
    }

    @discardableResult
    mutating func updateHost(_ host: String, forServiceName serviceName: String) -> Bool {
        guard let index = tvs.firstIndex(where: { $0.serviceName == serviceName }),
              tvs[index].host != host else {
            return false
        }
        tvs[index].host = host
        return true
    }

    /// Finds an already-paired TV matching a Bonjour discovery entry, including TVs originally paired by IP.
    func match(serviceName: String, resolvedHost: String?) -> PairedTV? {
        if let exact = tvs.first(where: { $0.serviceName == serviceName }) {
            return exact
        }
        if let resolvedHost, !resolvedHost.isEmpty {
            return tvs.first { $0.serviceName == $0.host && $0.host == resolvedHost }
        }
        return nil
    }

    /// Upgrades an IP-paired TV to its discovered Bonjour service name so IP changes can be resolved later.
    mutating func promoteBonjourIdentity(for existingServiceName: String, newServiceName: String, host: String?) {
        guard existingServiceName != newServiceName,
              let index = tvs.firstIndex(where: { $0.serviceName == existingServiceName }),
              !tvs.contains(where: { $0.serviceName == newServiceName }) else {
            return
        }
        tvs[index].serviceName = newServiceName
        if let host, !host.isEmpty {
            tvs[index].host = host
        }
        if activeServiceName == existingServiceName {
            activeServiceName = newServiceName
        }
    }

    /// Distinguishes TVs that share the same display name by appending their IP address.
    func menuTitle(for tv: PairedTV) -> String {
        let hasDuplicateName = tvs.filter { $0.displayName == tv.displayName }.count > 1
        return hasDuplicateName ? "\(tv.displayName) (\(tv.host))" : tv.displayName
    }

    private mutating func normalizeActive() {
        guard !tvs.isEmpty else {
            activeServiceName = nil
            return
        }
        if let activeServiceName, tvs.contains(where: { $0.serviceName == activeServiceName }) {
            return
        }
        activeServiceName = tvs.first?.serviceName
    }

    // MARK: Persistence

    static let legacyPairedTVKey = "pairedTV"
    static let pairedTVsKey = "pairedTVs"
    static let activeTVKey = "activeTV"

    static func load(from defaults: UserDefaults = .standard) -> PairedTVStore {
        if let data = defaults.data(forKey: pairedTVsKey),
           let decoded = try? JSONDecoder().decode([PairedTV].self, from: data) {
            return PairedTVStore(tvs: decoded, activeServiceName: defaults.string(forKey: activeTVKey))
        }
        if let data = defaults.data(forKey: legacyPairedTVKey),
           let legacy = try? JSONDecoder().decode(PairedTV.self, from: data) {
            let store = PairedTVStore(tvs: [legacy], activeServiceName: legacy.serviceName)
            store.save(to: defaults)
            return store
        }
        return PairedTVStore()
    }

    func save(to defaults: UserDefaults = .standard) {
        if tvs.isEmpty {
            defaults.removeObject(forKey: Self.pairedTVsKey)
            defaults.removeObject(forKey: Self.activeTVKey)
        } else if let data = try? JSONEncoder().encode(tvs) {
            defaults.set(data, forKey: Self.pairedTVsKey)
            if let activeServiceName {
                defaults.set(activeServiceName, forKey: Self.activeTVKey)
            } else {
                defaults.removeObject(forKey: Self.activeTVKey)
            }
        }
        defaults.removeObject(forKey: Self.legacyPairedTVKey)
    }
}
