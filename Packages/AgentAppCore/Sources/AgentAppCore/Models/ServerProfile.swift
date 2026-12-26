import Foundation

/// Identifies which protocol adapter handles a configured server profile.
public enum AgentBackendKind: String, Codable, CaseIterable, Identifiable, Equatable, Hashable, Sendable {
    case hermes
    case openAICompatible = "openai_compatible"
    case custom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .hermes: return "Hermes Gateway"
        case .openAICompatible: return "OpenAI Compatible"
        case .custom: return "自定义 Agent"
        }
    }
}

public enum ServerAuthMode: String, Codable, CaseIterable, Identifiable {
    case password
    case bearerToken
    case none

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .password: return "账号密码登录"
        case .bearerToken: return "Session Token"
        case .none: return "无认证"
        }
    }
}

public struct ServerProfile: Identifiable, Codable, Equatable {
    public var id: UUID
    public var name: String
    public var baseURLString: String
    public var authMode: ServerAuthMode
    public var username: String
    public var profileName: String
    public var backendKind: AgentBackendKind

    enum CodingKeys: String, CodingKey {
        case id, name, baseURLString, authMode, username, profileName, backendKind
    }

    public init(
        id: UUID = UUID(),
        name: String = "我的 NAS",
        baseURLString: String = "",
        authMode: ServerAuthMode = .password,
        username: String = "",
        profileName: String = "",
        backendKind: AgentBackendKind = .hermes
    ) {
        self.id = id
        self.name = name
        self.baseURLString = baseURLString
        self.authMode = authMode
        self.username = username
        self.profileName = profileName
        self.backendKind = backendKind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.baseURLString = try c.decode(String.self, forKey: .baseURLString)
        self.authMode = try c.decode(ServerAuthMode.self, forKey: .authMode)
        self.username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        self.profileName = try c.decodeIfPresent(String.self, forKey: .profileName) ?? ""
        // Backward-compatible default so existing v0.1–v0.3 UserDefaults profiles decode cleanly as `.hermes`.
        self.backendKind = try c.decodeIfPresent(AgentBackendKind.self, forKey: .backendKind) ?? .hermes
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(baseURLString, forKey: .baseURLString)
        try c.encode(authMode, forKey: .authMode)
        try c.encode(username, forKey: .username)
        try c.encode(profileName, forKey: .profileName)
        try c.encode(backendKind, forKey: .backendKind)
    }

    public var normalizedBaseURL: URL? {
        var raw = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }
        if !raw.hasPrefix("http://") && !raw.hasPrefix("https://") {
            raw = "http://" + raw
        }
        while raw.hasSuffix("/") {
            raw.removeLast()
        }
        return URL(string: raw)
    }

    public var keychainSecretKey: String {
        "\(AgentAppIdentity.current.keychainSecretPrefix).\(id.uuidString)"
    }

    /// Canonical service + account scope governing whether an existing stored secret may be reused
    /// when editing a server profile with an empty secret field.
    public var credentialScopeIdentity: String? {
        guard let url = normalizedBaseURL,
              let origin = LinkResolver.originKey(for: url) else {
            return nil
        }
        let cleanPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let userPart = (authMode == .password) ? username.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        return "\(backendKind.rawValue)|\(authMode.rawValue)|\(origin)/\(cleanPath)|\(userPart)"
    }

    public func canReuseStoredSecret(from previous: ServerProfile?) -> Bool {
        guard authMode != .none,
              let prev = previous,
              prev.authMode != .none,
              let curScope = credentialScopeIdentity,
              let prevScope = prev.credentialScopeIdentity else {
            return false
        }
        return curScope == prevScope
    }
}
