// What an agent's account and conversation have used, as each harness says
// it, in EphemeralState's terms (spent, plan, limits). Ported from Visor's
// host path (ClaudeOutput.spent and windows, CodexOutput's RateLimits and
// planName), so a session says the same under the wrapper as on the host.

import AgentProtocol
import Foundation

public enum AccountUsage {
    // MARK: Claude

    /// A result's running total: its models' tokens (cache reads and
    /// writes counted as sent) and its cost. Nil without `modelUsage`.
    static func claudeSpent(_ result: [String: Any]) -> AgentProtocol_V1_Usage? {
        guard let models = result["modelUsage"] as? [String: [String: Any]], !models.isEmpty else { return nil }
        var usage = AgentProtocol_V1_Usage()
        for model in models.values {
            let cached = Int64(model["cacheReadInputTokens"] as? Int ?? 0)
            usage.input += Int64(model["inputTokens"] as? Int ?? 0) + cached + Int64(model["cacheCreationInputTokens"] as? Int ?? 0)
            usage.cached += cached
            usage.output += Int64(model["outputTokens"] as? Int ?? 0)
        }
        if let cost = result["total_cost_usd"] as? Double { usage.cost = cost }
        return usage
    }

    /// How Claude is paid for, from its init's `apiKeySource`: "none" is a
    /// subscription's sign-in; anything else a key, paid by the token.
    static func claudePlan(apiKeySource: String) -> (plan: String, subscription: Bool) {
        apiKeySource == "none" ? ("Subscription", true) : ("API key", false)
    }

    /// A subscription's rolling windows, from a rate-limit event's
    /// `rate_limit_info`: each window's share used and when it resets, the
    /// five-hour and the weekly first, then any others (a model's week).
    static func claudeLimits(_ info: [String: Any]) -> [AgentProtocol_V1_UsageLimit] {
        var windows = info["unifiedWindows"] as? [String: [String: Any]] ?? [:]
        // An older event names only the window it is about.
        if windows.isEmpty, let type = info["rateLimitType"] as? String {
            windows[type] = ["utilization": info["utilization"] as Any, "resetsAt": info["resetsAt"] as Any]
        }
        let order = ["five_hour", "seven_day"]
        let keys = windows.keys.sorted { (order.firstIndex(of: $0) ?? order.count, $0) < (order.firstIndex(of: $1) ?? order.count, $1) }
        return keys.compactMap { key in
            guard let window = windows[key], let used = window["utilization"] as? Double else { return nil }
            var limit = AgentProtocol_V1_UsageLimit()
            limit.name = windowName(key)
            limit.used = used
            if let resets = window["resetsAt"] as? Double { limit.resets = resets }
            return limit
        }
    }

    /// "five_hour" → "5-hour", "seven_day" → "Weekly", "seven_day_opus" →
    /// "Weekly (Opus)".
    static func windowName(_ key: String) -> String {
        for (prefix, name) in [("five_hour", "5-hour"), ("seven_day", "Weekly")] where key.hasPrefix(prefix) {
            let rest = key.dropFirst(prefix.count).split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
            return rest.isEmpty ? name : "\(name) (\(rest))"
        }
        let words = key.split(separator: "_").joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    // MARK: Codex

    /// How Codex is paid for, from an `account/read` answer's `account`.
    static func codexPlan(_ account: [String: Any]) -> (plan: String, subscription: Bool)? {
        guard let type = account["type"] as? String else { return nil }
        switch type {
        case "chatgpt": return (planName(account["planType"] as? String ?? "plan"), true)
        case "apiKey": return ("API key", false)
        default: return (type, false)
        }
    }

    /// A ChatGPT plan by its id: "pro" → "ChatGPT Pro".
    static func planName(_ type: String) -> String {
        "ChatGPT " + type.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    // MARK: pi

    /// What one of pi's requests spent, from its assistant message's `usage`:
    /// the input the model was sent (the cache's reads and writes counted as
    /// sent, as Claude's are), its share read from the cache, the output, and
    /// what pi priced the request at (`cost.total`). Nil when the usage has no
    /// split of input and output (there is nothing to add it up from; the
    /// context's reading is `PiLine`'s `messageEnd`).
    static func piSpent(_ usage: [String: Any]) -> AgentProtocol_V1_Usage? {
        guard usage["input"] != nil || usage["output"] != nil else { return nil }
        let read = Int64(usage["cacheRead"] as? Int ?? 0)
        let written = Int64(usage["cacheWrite"] as? Int ?? 0)
        var spent = AgentProtocol_V1_Usage()
        spent.input = Int64(usage["input"] as? Int ?? 0) + read + written
        spent.cached = read
        spent.output = Int64(usage["output"] as? Int ?? 0)
        if let cost = usage["cost"] as? [String: Any], let total = cost["total"] as? Double { spent.cost = total }
        return spent
    }

    /// A thread's total (`thread/tokenUsage/updated`'s `total`).
    static func codexSpent(_ total: [String: Any]) -> AgentProtocol_V1_Usage {
        var usage = AgentProtocol_V1_Usage()
        usage.input = Int64(total["inputTokens"] as? Int ?? 0)
        usage.cached = Int64(total["cachedInputTokens"] as? Int ?? 0)
        usage.output = Int64(total["outputTokens"] as? Int ?? 0)
        return usage
    }

    /// What Codex says of its account's limits: a ChatGPT plan's rolling
    /// windows and its credits. Updates are sparse (a field left out is not
    /// cleared, only not said), so each is laid over what came before.
    public struct CodexLimits: Sendable, Equatable {
        struct Window: Sendable, Equatable {
            let usedPercent: Double
            let minutes: Int?
            let resetsAt: Double?
        }

        var primary: Window?
        var secondary: Window?
        /// The credits left, unless they are unlimited.
        var credits: Double?

        init(_ snapshot: [String: Any]) {
            func window(_ value: Any?) -> Window? {
                guard let object = value as? [String: Any], let used = object["usedPercent"] as? Double else { return nil }
                return Window(usedPercent: used, minutes: object["windowDurationMins"] as? Int, resetsAt: object["resetsAt"] as? Double)
            }
            primary = window(snapshot["primary"])
            secondary = window(snapshot["secondary"])
            if let credits = snapshot["credits"] as? [String: Any], credits["unlimited"] as? Bool != true {
                self.credits = (credits["balance"] as? String).flatMap(Double.init) ?? credits["balance"] as? Double
            }
        }

        /// This update laid over what was said before.
        func merged(over earlier: CodexLimits?) -> CodexLimits {
            var merged = self
            merged.primary = primary ?? earlier?.primary
            merged.secondary = secondary ?? earlier?.secondary
            merged.credits = credits ?? earlier?.credits
            return merged
        }

        var limits: [AgentProtocol_V1_UsageLimit] {
            var limits: [AgentProtocol_V1_UsageLimit] = [primary, secondary].compactMap { $0 }.map { window in
                var limit = AgentProtocol_V1_UsageLimit()
                limit.name = Self.name(minutes: window.minutes)
                limit.used = window.usedPercent / 100
                if let resets = window.resetsAt { limit.resets = resets }
                return limit
            }
            if let credits {
                var limit = AgentProtocol_V1_UsageLimit()
                limit.name = "Credits"
                limit.left = credits
                limit.unit = "credits"
                limits.append(limit)
            }
            return limits
        }

        /// A window by its length: 300 minutes "5-hour", a week "Weekly".
        static func name(minutes: Int?) -> String {
            guard let minutes, minutes > 0 else { return "Limit" }
            switch minutes {
            case 10_080: return "Weekly"
            case 1_440: return "Daily"
            case let m where m % 1_440 == 0: return "\(m / 1_440)-day"
            case let m where m % 60 == 0: return "\(m / 60)-hour"
            default: return "\(minutes)-minute"
            }
        }
    }
}

/// The limits' names, for a test to check (AccountUsage is the module's own).
public enum AccountUsageNames {
    public static func claude(_ key: String) -> String { AccountUsage.windowName(key) }
    public static func codex(_ minutes: Int?) -> String { AccountUsage.CodexLimits.name(minutes: minutes) }
}
