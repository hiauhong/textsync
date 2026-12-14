import Foundation

struct SyncComputer: Codable, Hashable, Identifiable {
    var name = ""
    var host: String
    var port: Int
    var serviceID: String?

    var address: String { host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)" }
    var id: String { address.lowercased() }
    var title: String { name.isEmpty ? address : name }

    static func hostInput(_ value: String) -> String {
        let host = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.hasPrefix("["), host.hasSuffix("]") {
            return host.dropFirst().dropLast().trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return host
    }

    init(name: String = "", host: String, port: Int, serviceID: String? = nil) {
        self.name = name
        self.host = Self.hostInput(host)
        self.port = port
        self.serviceID = serviceID
    }

    init?(legacyAddress: String) {
        guard let separator = legacyAddress.lastIndex(of: ":"),
              let port = Int(legacyAddress[legacyAddress.index(after: separator)...]),
              (1...65535).contains(port) else { return nil }
        self.init(host: String(legacyAddress[..<separator]), port: port)
        guard !host.isEmpty else { return nil }
    }
}

struct ComputerPreferences: Codable {
    var saved: [SyncComputer] = []
    var selected: SyncComputer?
    var autoSelect = true

    init(legacyAddress: String?) {
        if let legacyAddress, let computer = SyncComputer(legacyAddress: legacyAddress) {
            saved = [computer]
            selected = computer
            autoSelect = false
        }
    }

    static func load(from defaults: UserDefaults) -> Self {
        if let data = defaults.data(forKey: "computers"),
           let preferences = try? JSONDecoder().decode(Self.self, from: data) {
            return preferences
        }
        let preferences = Self(legacyAddress: defaults.string(forKey: "lastServerAddress"))
        preferences.write(to: defaults)
        return preferences
    }

    func write(to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: "computers")
        }
    }
}
