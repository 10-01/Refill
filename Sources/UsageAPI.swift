import Foundation

enum UsageAPI {
    static func parseDate(_ value: Any?) -> Date? {
        if let number = value as? NSNumber {
            return Date(timeIntervalSince1970: number.doubleValue)
        }
        guard let string = value as? String else { return nil }
        if let seconds = Double(string) { return Date(timeIntervalSince1970: seconds) }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }

    private static func get(
        _ urlString: String,
        token: String,
        headers: [String: String] = [:]
    ) -> (Data?, Int, String?) {
        guard let url = URL(string: urlString) else { return (nil, 0, "Invalid endpoint") }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.timeoutInterval = 12

        var result: (Data?, Int, String?) = (nil, 0, "Timed out")
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            result = (data, (response as? HTTPURLResponse)?.statusCode ?? 0, error?.localizedDescription)
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 15)
        return result
    }

    static func fetchClaude(token: String) -> (ProviderUsage?, String) {
        let headers = ["anthropic-beta": "oauth-2025-04-20"]
        let (data, status, error) = get(
            "https://api.anthropic.com/api/oauth/usage",
            token: token,
            headers: headers
        )
        if status == 401 || status == 403 { return (nil, "Sign in again") }
        if let error, data == nil { return (nil, error) }
        guard status == 200,
              let data,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return (nil, status == 0 ? "Offline" : "Service returned \(status)") }

        guard let usage = parseClaudeUsage(json) else { return (nil, "No quota windows returned") }
        return (usage, "")
    }

    static func parseClaudeUsage(_ json: [String: Any], fetchedAt: Date = Date()) -> ProviderUsage? {
        if let limits = json["limits"] as? [[String: Any]] {
            let windows = limits.compactMap { value -> (Int, UsageWindow)? in
                guard let kind = value["kind"] as? String,
                      let percent = (value["percent"] as? NSNumber)?.doubleValue
                else { return nil }

                let label: String
                let shortLabel: String
                let rank: Int
                let duration: Int
                switch kind {
                case "session":
                    label = "5 hours"
                    shortLabel = "5h"
                    rank = 0
                    duration = 300
                case "weekly_all":
                    label = "Weekly"
                    shortLabel = "W"
                    rank = 1
                    duration = 10_080
                case "weekly_scoped":
                    guard let scope = value["scope"] as? [String: Any],
                          let model = scope["model"] as? [String: Any],
                          let displayName = model["display_name"] as? String
                    else { return nil }
                    let cleanName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanName.isEmpty else { return nil }
                    label = cleanName
                    shortLabel = String(cleanName.prefix(1)).uppercased()
                    rank = 2
                    duration = 10_080
                default:
                    return nil
                }

                return (rank, UsageWindow(
                    label: label,
                    shortLabel: shortLabel,
                    usedPercent: max(0, min(100, percent)),
                    resetsAt: parseDate(value["resets_at"]),
                    durationMinutes: duration
                ))
            }.sorted {
                $0.0 == $1.0
                    ? $0.1.label.localizedCaseInsensitiveCompare($1.1.label) == .orderedAscending
                    : $0.0 < $1.0
            }.map(\.1)

            if !windows.isEmpty { return ProviderUsage(windows: windows, fetchedAt: fetchedAt) }
        }

        func legacyWindow(_ key: String, label: String, short: String, minutes: Int) -> UsageWindow? {
            guard let value = json[key] as? [String: Any],
                  let percent = (value["utilization"] as? NSNumber)?.doubleValue
            else { return nil }
            return UsageWindow(
                label: label,
                shortLabel: short,
                usedPercent: max(0, min(100, percent)),
                resetsAt: parseDate(value["resets_at"]),
                durationMinutes: minutes
            )
        }

        let windows = [
            legacyWindow("five_hour", label: "5 hours", short: "5h", minutes: 300),
            legacyWindow("seven_day", label: "Weekly", short: "W", minutes: 10_080),
            legacyWindow("seven_day_fable", label: "Fable", short: "F", minutes: 10_080),
            legacyWindow("seven_day_sonnet", label: "Sonnet", short: "S", minutes: 10_080),
            legacyWindow("seven_day_opus", label: "Opus", short: "O", minutes: 10_080),
        ].compactMap { $0 }

        return windows.isEmpty ? nil : ProviderUsage(windows: windows, fetchedAt: fetchedAt)
    }

    static func fetchMuse(token: String) -> (ProviderUsage?, String) {
        let (data, status, error) = post(
            "https://api.meta.ai/muse-code/key",
            token: token,
            headers: [
                "Accept": "application/json",
                "Content-Type": "application/json",
                "x-api-version": "1.0.0",
            ],
            body: Data("{\"onboard\":false}".utf8)
        )
        if status == 401 || status == 403 { return (nil, "Sign in again") }
        if status == 429 { return (nil, "Muse quota is busy, try again shortly") }
        if let error, data == nil { return (nil, error) }
        guard status == 200,
              let data,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { return (nil, status == 0 ? "Offline" : "Service returned \(status)") }

        if json["is_subs_active"] as? Bool == false {
            return (nil, "Muse subscription is inactive")
        }
        // Keep only the quota fields. The response also carries an API key.
        let quota: [String: Any] = [
            "is_subs_active": json["is_subs_active"] as Any,
            "subs_usage": json["subs_usage"] as Any,
        ]
        guard let usage = parseMuseUsage(quota) else { return (nil, "No quota windows returned") }
        return (usage, "")
    }

    static func parseMuseUsage(_ json: [String: Any], fetchedAt: Date = Date()) -> ProviderUsage? {
        if json["is_subs_active"] as? Bool == false { return nil }
        guard let usage = json["subs_usage"] as? [String: Any] else { return nil }

        let windows = [
            museWindow(usage["window"], weekly: false),
            museWindow(usage["weekly"], weekly: true),
        ].compactMap { $0 }.sorted { ($0.durationMinutes ?? 0) < ($1.durationMinutes ?? 0) }

        return windows.isEmpty ? nil : ProviderUsage(windows: windows, fetchedAt: fetchedAt)
    }

    private static func museWindow(_ value: Any?, weekly: Bool) -> UsageWindow? {
        guard let value = value as? [String: Any],
              let percent = (value["used_percent"] as? NSNumber)?.doubleValue,
              percent.isFinite,
              percent >= 0
        else { return nil }

        let label: String
        let shortLabel: String
        let minutes: Int
        if weekly {
            label = "Weekly"
            shortLabel = "W"
            minutes = 10_080
        } else if let duration = (value["window_duration_mins"] as? NSNumber)?.intValue, duration > 0 {
            let labels = windowLabel(minutes: duration)
            label = labels.0
            shortLabel = labels.1
            minutes = duration
        } else {
            label = "5 hours"
            shortLabel = "5h"
            minutes = 300
        }

        return UsageWindow(
            label: label,
            shortLabel: shortLabel,
            usedPercent: max(0, min(100, percent)),
            resetsAt: parseDate(value["resets_at"]),
            durationMinutes: minutes
        )
    }

    enum GeminiFailure: Error, Equatable {
        case unauthorized
        case other(String)

        var message: String {
            switch self {
            case .unauthorized: return "Sign in again"
            case .other(let message): return message
            }
        }
    }

    /// Google routes Code Assist requests by client. The Antigravity product
    /// key in the user agent selects the consumer Google AI plan; Refill names
    /// itself first so the request stays identifiable.
    private static let geminiHeaders = [
        "Accept": "application/json",
        "Content-Type": "application/json",
        "User-Agent": "Refill/1 (antigravity)",
    ]
    private static let geminiEndpoint = "https://cloudcode-pa.googleapis.com/v1internal:"

    static func fetchGemini(token: String) -> Result<ProviderUsage, GeminiFailure> {
        func call(_ method: String, _ body: [String: Any]) -> Result<[String: Any], GeminiFailure> {
            let payload = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
            let (data, status, error) = post(
                geminiEndpoint + method,
                token: token,
                headers: geminiHeaders,
                body: payload
            )
            if status == 401 { return .failure(.unauthorized) }
            if status == 429 { return .failure(.other("Gemini quota is busy, try again shortly")) }
            if let error, data == nil { return .failure(.other(error)) }
            guard status == 200,
                  let data,
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return .failure(.other(status == 0 ? "Offline" : "Service returned \(status)")) }
            return .success(json)
        }

        let load: [String: Any]
        switch call("loadCodeAssist", [
            "metadata": [
                "ideType": "ANTIGRAVITY",
                "platform": "PLATFORM_UNSPECIFIED",
                "pluginType": "GEMINI",
            ],
        ]) {
        case .success(let value): load = value
        case .failure(let failure): return .failure(failure)
        }
        guard let project = geminiProject(load) else {
            return .failure(.other("Finish Antigravity setup to see Gemini quota"))
        }

        let body = ["project": project]
        let models = call("retrieveUserQuota", body)
        let summary = call("retrieveUserQuotaSummary", body)
        if case .failure(let failure) = models, case .failure = summary {
            return .failure(failure)
        }
        guard let usage = parseGeminiQuota(
            models: try? models.get(),
            summary: try? summary.get()
        ) else {
            return .failure(.other("No quota windows returned"))
        }
        return .success(usage)
    }

    static func geminiProject(_ load: [String: Any]) -> String? {
        let value = load["cloudaicompanionProject"]
        let project = (value as? String) ?? ((value as? [String: Any])?["id"] as? String)
        let trimmed = project?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    /// Builds Gemini rows from Code Assist quota. Per-model buckets become a
    /// Pro row and a Flash row, each showing the tightest model in its family.
    /// Summary groups, such as the shared Claude and GPT pool, add their own
    /// five-hour and weekly rows.
    static func parseGeminiQuota(
        models: [String: Any]?,
        summary: [String: Any]?,
        fetchedAt: Date = Date()
    ) -> ProviderUsage? {
        var windows: [UsageWindow] = []

        struct Bucket {
            let modelID: String
            let remaining: Double
            let reset: Date?
        }
        let buckets = ((models?["buckets"] as? [[String: Any]]) ?? []).compactMap { value -> Bucket? in
            guard let modelID = (value["modelId"] as? String)?.lowercased(),
                  modelID.hasPrefix("gemini-"),
                  let remaining = geminiRemainingFraction(value)
            else { return nil }
            return Bucket(modelID: modelID, remaining: remaining, reset: parseDate(value["resetTime"]))
        }

        func family(_ label: String, _ short: String, _ matches: (String) -> Bool) -> UsageWindow? {
            let members = buckets.filter { matches($0.modelID) }
            guard let tightest = members.map(\.remaining).min() else { return nil }
            let reset = members
                .filter { $0.remaining == tightest }
                .compactMap(\.reset)
                .min()
            return UsageWindow(
                label: label,
                shortLabel: short,
                usedPercent: max(0, min(100, (1 - tightest) * 100)),
                resetsAt: reset,
                durationMinutes: nil
            )
        }

        let pro = family("Pro", "P") { $0.contains("-pro") }
        let flash = family("Flash", "F") {
            $0.contains("flash") && !$0.contains("lite") && !$0.contains("image")
        }
        if let pro { windows.append(pro) }
        if let flash { windows.append(flash) }
        if pro == nil, flash == nil, let any = family("Gemini", "G", { _ in true }) {
            windows.append(any)
        }

        for group in (summary?["groups"] as? [[String: Any]]) ?? [] {
            let groupName = (group["displayName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let prefix = groupName.split(separator: " ").first.map(String.init) ?? "Shared"
            let groupBuckets = ((group["buckets"] as? [[String: Any]]) ?? [])
                .filter { $0["disabled"] as? Bool != true }
            for bucket in groupBuckets {
                guard let remaining = geminiRemainingFraction(bucket) else { continue }
                let window = (bucket["window"] as? String)?.lowercased() ?? ""
                let suffix: String
                let minutes: Int?
                switch window {
                case "5h":
                    suffix = "5h"
                    minutes = 300
                case "weekly":
                    suffix = "wk"
                    minutes = 10_080
                case "daily":
                    suffix = "day"
                    minutes = 1_440
                default:
                    suffix = window.isEmpty ? "" : window
                    minutes = nil
                }
                let label = suffix.isEmpty ? prefix : "\(prefix) \(suffix)"
                guard !windows.contains(where: { $0.label == label }) else { continue }
                windows.append(UsageWindow(
                    label: label,
                    shortLabel: String(prefix.prefix(1)).uppercased() + suffix,
                    usedPercent: max(0, min(100, (1 - remaining) * 100)),
                    resetsAt: parseDate(bucket["resetTime"]),
                    durationMinutes: minutes
                ))
            }
        }

        return windows.isEmpty ? nil : ProviderUsage(windows: windows, fetchedAt: fetchedAt)
    }

    /// Google's JSON omits a zero `remainingFraction`. A bucket that still
    /// carries a reset time but no fraction is exhausted, not unknown.
    private static func geminiRemainingFraction(_ bucket: [String: Any]) -> Double? {
        if let value = (bucket["remainingFraction"] as? NSNumber)?.doubleValue, value.isFinite {
            return max(0, min(1, value))
        }
        return bucket["resetTime"] != nil ? 0 : nil
    }

    private static func post(
        _ urlString: String,
        token: String,
        headers: [String: String] = [:],
        body: Data
    ) -> (Data?, Int, String?) {
        guard let url = URL(string: urlString) else { return (nil, 0, "Invalid endpoint") }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        request.timeoutInterval = 12

        var result: (Data?, Int, String?) = (nil, 0, "Timed out")
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, response, error in
            result = (data, (response as? HTTPURLResponse)?.statusCode ?? 0, error?.localizedDescription)
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 15)
        return result
    }

    static func windowLabel(minutes: Int) -> (String, String) {
        if minutes == 300 { return ("5 hours", "5h") }
        if minutes == 10_080 { return ("Weekly", "W") }
        if minutes % 10_080 == 0 { return ("\(minutes / 10_080) weeks", "\(minutes / 10_080)w") }
        if minutes % 1_440 == 0 { return ("\(minutes / 1_440) days", "\(minutes / 1_440)d") }
        if minutes % 60 == 0 { return ("\(minutes / 60) hours", "\(minutes / 60)h") }
        return ("\(minutes) minutes", "\(minutes)m")
    }

    static func parseCodexRateLimits(_ object: [String: Any]) -> ProviderUsage? {
        let result = (object["result"] as? [String: Any]) ?? object
        var candidates: [[String: Any]] = []
        if let rateLimits = result["rateLimits"] as? [String: Any] {
            if let primary = rateLimits["primary"] as? [String: Any] { candidates.append(primary) }
            if let secondary = rateLimits["secondary"] as? [String: Any] { candidates.append(secondary) }
        }
        if let buckets = result["rateLimitsByLimitId"] as? [String: Any] {
            let preferred = (buckets["codex"] as? [String: Any])
                ?? buckets.values.compactMap { $0 as? [String: Any] }.first
            if let preferred {
                if let primary = preferred["primary"] as? [String: Any] { candidates.append(primary) }
                if let secondary = preferred["secondary"] as? [String: Any] { candidates.append(secondary) }
            }
        }

        var seen = Set<Int>()
        let windows = candidates.compactMap { value -> UsageWindow? in
            guard let duration = (value["windowDurationMins"] as? NSNumber)?.intValue,
                  let percent = (value["usedPercent"] as? NSNumber)?.doubleValue,
                  seen.insert(duration).inserted
            else { return nil }
            let labels = windowLabel(minutes: duration)
            return UsageWindow(
                label: labels.0,
                shortLabel: labels.1,
                usedPercent: percent,
                resetsAt: parseDate(value["resetsAt"]),
                durationMinutes: duration
            )
        }.sorted { ($0.durationMinutes ?? 0) < ($1.durationMinutes ?? 0) }

        return windows.isEmpty ? nil : ProviderUsage(windows: windows, fetchedAt: Date())
    }

    static func parseGrokTerminal(_ raw: String) -> ProviderUsage? {
        let stripped = raw.replacingOccurrences(
            of: "\u{001B}\\[[0-9;?]*[ -/]*[@-~]",
            with: "",
            options: .regularExpression
        )
        // Only accept the used-quota summary/dialog. The startup warning says
        // "Weekly limit left: 0%", which means exhausted, not unused. Ignoring
        // it also lets fetchGrok continue requesting /usage for the reset time.
        // Box drawing and block characters appear between the dialog label
        // and percentage after cursor-position escape sequences are stripped.
        let pattern = #"Weekly limit(?:[ \t]*\([^\r\n)]{0,120}\))?[\s:\x{2500}-\x{259F}]{0,240}([0-9]+(?:\.[0-9]+)?)%"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.matches(
                in: stripped,
                range: NSRange(stripped.startIndex..., in: stripped)
              ).last,
              let percentRange = Range(match.range(at: 1), in: stripped),
              let value = Double(stripped[percentRange]),
              let matchRange = Range(match.range, in: stripped)
        else { return nil }
        let percent = value

        // Terminal output accumulates repaints; pair the latest percentage
        // with the reset printed after it, rather than an earlier screen.
        let resetText = String(stripped[matchRange.upperBound...])
        var reset: Date?
        if let resetRange = resetText.range(
            of: #"(?:Next reset|Resets):\s*[A-Za-z]+\s+[0-9]{1,2},\s*[0-9]{2}:[0-9]{2}"#,
            options: .regularExpression
        ) {
            let value = String(resetText[resetRange])
                .replacingOccurrences(of: "Next reset:", with: "")
                .replacingOccurrences(of: "Resets:", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            // Grok formats this wall-clock time in the local time zone.
            formatter.timeZone = .current
            formatter.dateFormat = "MMMM d, HH:mm"
            if let partial = formatter.date(from: value) {
                let calendar = Calendar.current
                var parts = calendar.dateComponents([.month, .day, .hour, .minute], from: partial)
                parts.year = calendar.component(.year, from: Date())
                reset = calendar.date(from: parts)
                if let candidate = reset, candidate < Date().addingTimeInterval(-86_400) {
                    parts.year = (parts.year ?? 0) + 1
                    reset = calendar.date(from: parts)
                }
            }
        }

        return ProviderUsage(
            windows: [UsageWindow(
                label: "Weekly",
                shortLabel: "W",
                usedPercent: percent,
                resetsAt: reset,
                durationMinutes: 10_080
            )],
            fetchedAt: Date()
        )
    }
}

enum UsageCache {
    private static func key(_ id: String) -> String { "refill-cache-\(id)" }

    static func save(_ id: String, _ usage: ProviderUsage) {
        if let data = try? JSONEncoder().encode(usage) {
            UserDefaults.standard.set(data, forKey: key(id))
        }
    }

    static func load(_ id: String) -> ProviderUsage? {
        let data = UserDefaults.standard.data(forKey: key(id))
            ?? (UserDefaults.standard.persistentDomain(forName: "com.hstrauss.leftbar")?["leftbar-cache-\(id)"] as? Data)
            ?? (UserDefaults.standard.persistentDomain(forName: "com.hstrauss.quota")?["quota-cache-\(id)"] as? Data)
        guard let data else { return nil }
        return try? JSONDecoder().decode(ProviderUsage.self, from: data)
    }
}
