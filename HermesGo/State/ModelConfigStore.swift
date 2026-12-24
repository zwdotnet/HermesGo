import AgentAppCore
import Foundation

/// Isolated model catalog, reasoning effort, approval mode, and cron jobs state domain.
@MainActor
final class ModelConfigStore: ObservableObject {
    private enum Keys {
        static let approvalMode = "hermesgo.approvalMode.v2"
        static let reasoningEffort = "hermesgo.reasoningEffort.v1"
        static let showAllModels = "hermesgo.showAllModels.v1"
    }

    @Published var modelProviders: [ModelProviderGroup] = []
    @Published var visibleModelKeys: Set<String>? = nil
    @Published var modelEffortPresets: [String: String] = [:]
    @Published var currentModel: String = ""
    @Published var currentProvider: String = ""
    @Published var isLoadingModels: Bool = false
    @Published var modelSearchText: String = ""
    @Published var showAllModels: Bool = false {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(showAllModels, forKey: Keys.showAllModels)
        }
    }
    @Published var reasoningEffort: ReasoningEffortLevel = .medium {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(reasoningEffort.rawValue, forKey: Keys.reasoningEffort)
        }
    }
    @Published var approvalMode: ApprovalModeOption = .smart {
        didSet {
            guard !isHydrating else { return }
            UserDefaults.standard.set(approvalMode.rawValue, forKey: Keys.approvalMode)
        }
    }

    @Published var cronJobs: [CronJobItem] = []
    @Published var isLoadingCron: Bool = false

    private var isHydrating = false

    init() {
        isHydrating = true
        defer { isHydrating = false }
        let defaults = UserDefaults.standard
        showAllModels = defaults.bool(forKey: Keys.showAllModels)
        if let rawApproval = defaults.string(forKey: Keys.approvalMode),
           let mode = ApprovalModeOption(rawValue: rawApproval) {
            approvalMode = mode
        }
        if let rawEffort = defaults.string(forKey: Keys.reasoningEffort),
           let effort = ReasoningEffortLevel.parse(rawEffort) {
            reasoningEffort = effort
        }
    }

    var currentModelShortName: String {
        if currentModel.isEmpty { return "选择模型" }
        return Self.shortModelName(currentModel)
    }

    static func shortModelName(_ model: String) -> String {
        if let slash = model.lastIndex(of: "/") {
            return String(model[model.index(after: slash)...])
        }
        return model
    }

    func isModelSelected(provider: String, model: String) -> Bool {
        guard currentModel == model else { return false }
        if currentProvider.isEmpty { return true }
        return currentProvider == provider
    }

    var currentModelCapabilities: ModelCapabilities? {
        if let group = modelProviders.first(where: { $0.slug == currentProvider }) {
            return group.capabilities?[currentModel]
        }
        return nil
    }

    var currentModelSupportsReasoning: Bool {
        if let cap = currentModelCapabilities, let r = cap.reasoning {
            return r
        }
        return true
    }

    var supportedEffortsForCurrentModel: [ReasoningEffortLevel] {
        let cap = currentModelCapabilities
        if let declared = cap?.reasoningEfforts, !declared.isEmpty {
            let parsed = declared.compactMap { ReasoningEffortLevel.parse($0) }
            if !parsed.isEmpty {
                var unique: [ReasoningEffortLevel] = []
                for level in ReasoningEffortLevel.allCases where parsed.contains(level) {
                    unique.append(level)
                }
                if !unique.isEmpty { return unique }
            }
        }
        if cap?.canDisableReasoning == false {
            return [.low, .medium, .high, .max]
        }
        return ReasoningEffortLevel.standardLadder
    }

    var displayModelProviders: [ModelProviderGroup] {
        if showAllModels {
            return modelProviders
        }
        if let visible = visibleModelKeys, !visible.isEmpty {
            return modelProviders.compactMap { group in
                let sentinel = "\(group.slug)::"
                let hasSentinel = visible.contains(sentinel)
                let kept = group.models.filter { model in
                    if isModelSelected(provider: group.slug, model: model) {
                        return true
                    }
                    let key = "\(group.slug)::\(model)"
                    if visible.contains(key) { return true }
                    if hasSentinel { return false }
                    return false
                }
                guard !kept.isEmpty else { return nil }
                return ModelProviderGroup(
                    slug: group.slug,
                    name: group.name,
                    models: kept,
                    isCurrent: group.isCurrent,
                    isUserDefined: group.isUserDefined,
                    source: group.source,
                    authenticated: group.authenticated,
                    freeTier: group.freeTier,
                    featuredModels: group.featuredModels,
                    capabilities: group.capabilities
                )
            }
        }
        return modelProviders.filter { group in
            if group.slug == currentProvider { return true }
            if group.slug.lowercased() == "nous" || group.freeTier == true { return false }
            return true
        }
    }

    func clampReasoningEffortToCurrentModel() {
        let supported = supportedEffortsForCurrentModel
        guard !supported.contains(reasoningEffort) else { return }
        if let med = supported.first(where: { $0 == .medium }) {
            reasoningEffort = med
        } else if let first = supported.first {
            reasoningEffort = first
        }
    }

    func resetForServerSwitch() {
        modelProviders = []
        visibleModelKeys = nil
        modelEffortPresets = [:]
        currentModel = ""
        currentProvider = ""
        modelSearchText = ""
        cronJobs = []
        isLoadingModels = false
        isLoadingCron = false
    }
}
