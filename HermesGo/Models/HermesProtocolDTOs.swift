import AgentAppCore
import Foundation

// MARK: - Hermes Gateway HTTP Protocol DTOs (Hermes-Specific Adapter Layer)

struct HealthResponse: Codable {
    let ok: Bool
    let version: String?
    let displayVersion: String?
    let commit: String?
    let authRequired: Bool?

    enum CodingKeys: String, CodingKey {
        case ok, version, displayVersion, commit
        case authRequired = "auth_required"
    }
}

struct AuthProvidersResponse: Codable {
    let providers: [AuthProviderItem]
}

struct AuthProviderItem: Codable, Identifiable {
    let name: String
    let displayName: String?
    let supportsPassword: Bool?

    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name
        case displayName = "display_name"
        case supportsPassword = "supports_password"
    }
}

struct AuthMeResponse: Codable {
    let userId: String?
    let email: String?
    let displayName: String?
    let provider: String?

    enum CodingKeys: String, CodingKey {
        case userId = "user_id"
        case email
        case displayName = "display_name"
        case provider
    }
}

struct WSTicketResponse: Codable {
    let ticket: String
    let ttlSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case ticket
        case ttlSeconds = "ttl_seconds"
    }
}

struct ModelInfoResponse: Codable {
    let model: String?
    let provider: String?
    let effectiveContextLength: Int?

    enum CodingKeys: String, CodingKey {
        case model, provider
        case effectiveContextLength = "effective_context_length"
    }
}

struct SessionListResponse: Codable {
    let sessions: [SessionSummary]
    let total: Int?
}
