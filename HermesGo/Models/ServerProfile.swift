import Foundation

enum ServerAuthMode: String, Codable, CaseIterable, Identifiable {
    case password
    case bearerToken
    case none

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .password: return "账号密码登录"
        case .bearerToken: return "Session Token"
        case .none: return "无认证"
        }
    }
}

struct ServerProfile: Identifiable, Codable, Equatable {
    var id: UUID
    var name: String
    var baseURLString: String
    var authMode: ServerAuthMode
    var username: String
    var profileName: String

    init(
        id: UUID = UUID(),
        name: String = "我的 NAS",
        baseURLString: String = "",
        authMode: ServerAuthMode = .password,
        username: String = "",
        profileName: String = ""
    ) {
        self.id = id
        self.name = name
        self.baseURLString = baseURLString
        self.authMode = authMode
        self.username = username
        self.profileName = profileName
    }

    var normalizedBaseURL: URL? {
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

    var keychainSecretKey: String {
        "hermesgo.server.secret.\(id.uuidString)"
    }
}
