import Foundation

/// Persists the configured media servers. Passwords are kept in the Keychain.
struct MediaServerStore {
    private let defaultsKey = "apphone.mediaServers"
    private var defaults: UserDefaults { .standard }

    func load() -> [MediaServerConfig] {
        guard let data = defaults.data(forKey: defaultsKey),
              let configs = try? JSONDecoder().decode([MediaServerConfig].self, from: data) else { return [] }
        return configs
    }

    private func save(_ configs: [MediaServerConfig]) {
        if let data = try? JSONEncoder().encode(configs) { defaults.set(data, forKey: defaultsKey) }
    }

    /// Adds a server, or replaces the one with the same id (editing).
    func add(_ config: MediaServerConfig, password: String) {
        var configs = load().filter { $0.id != config.id }
        configs.append(config)
        save(configs)
        if password.isEmpty { Keychain.delete(account: config.passwordAccount) }
        else { Keychain.setPassword(password, for: config.passwordAccount) }
    }

    func remove(id: UUID) {
        let configs = load()
        save(configs.filter { $0.id != id })
        if let config = configs.first(where: { $0.id == id }) { Keychain.delete(account: config.passwordAccount) }
    }

    func password(for config: MediaServerConfig) -> String {
        Keychain.password(for: config.passwordAccount) ?? ""
    }
}
