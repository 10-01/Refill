import Foundation

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        failures += 1
        FileHandle.standardError.write(Data("FAIL: \(message)\n".utf8))
    }
}

expect(Set(Provider.allCases.map(\.logoResourceName)).count == Provider.allCases.count,
       "Every provider should have a distinct logo resource")

let codex: [String: Any] = [
    "result": [
        "rateLimits": [
            "primary": ["usedPercent": 42.0, "windowDurationMins": 300, "resetsAt": 1_800_000_000],
            "secondary": ["usedPercent": 73.0, "windowDurationMins": 10_080, "resetsAt": 1_800_500_000],
        ],
    ],
]
let codexUsage = UsageAPI.parseCodexRateLimits(codex)
expect(codexUsage?.windows.count == 2, "Codex should expose both quota windows")
expect(codexUsage?.windows.first?.remainingPercent == 58, "Remaining quota should be derived from used quota")
expect(codexUsage?.windows.last?.label == "Weekly", "The 7-day Codex window should be labeled Weekly")

let claude: [String: Any] = [
    "limits": [
        ["kind": "session", "percent": 42.0, "resets_at": "2026-09-02T22:20:00Z"],
        ["kind": "weekly_all", "percent": 61.0, "resets_at": "2026-09-09T07:00:00Z"],
        [
            "kind": "weekly_scoped",
            "percent": 100.0,
            "resets_at": "2026-09-09T07:00:00Z",
            "scope": ["model": ["display_name": "Fable"]],
        ],
    ],
]
let claudeUsage = UsageAPI.parseClaudeUsage(claude)
expect(claudeUsage?.windows.count == 3, "Claude should expose session, weekly, and scoped model windows")
expect(claudeUsage?.windows.last?.label == "Fable", "Claude should label its scoped Fable window")
expect(claudeUsage?.windows.last?.remainingPercent == 0, "A fully used Fable limit should show zero left")
expect(claudeUsage?.windows.last?.resetsAt != nil, "Fable should include its reset time")

let legacyClaude: [String: Any] = [
    "five_hour": ["utilization": 10.0, "resets_at": "2026-09-02T22:20:00Z"],
    "seven_day": ["utilization": 20.0, "resets_at": "2026-09-09T07:00:00Z"],
    "seven_day_fable": ["utilization": 30.0, "resets_at": "2026-09-09T07:00:00Z"],
]
expect(UsageAPI.parseClaudeUsage(legacyClaude)?.windows.last?.label == "Fable",
       "Claude's legacy Fable field should remain supported")

let grok = "Weekly limit: 64%\nNext reset: September 7, 14:30\n"
let grokUsage = UsageAPI.parseGrokTerminal(grok)
expect(grokUsage?.windows.first?.usedPercent == 64, "Grok terminal output should parse")
expect(grokUsage?.windows.first?.remainingPercent == 36, "Grok remaining quota should be derived")

let currentGrok = "Weekly limit (SuperGrok Heavy)     5%     Resets: September 4, 06:22"
expect(UsageAPI.parseGrokTerminal(currentGrok)?.windows.first?.usedPercent == 5,
       "Current Grok usage dialog output should parse")
expect(UsageAPI.parseGrokTerminal(currentGrok)?.windows.first?.resetsAt != nil,
       "Current Grok reset time should parse")

let paintedGrok = "Weekly limit (SuperGrok Heavy)\u{001B}[8;57H5%\u{001B}[9;25H\u{001B}[2mResets: September 4, 06:22"
expect(UsageAPI.parseGrokTerminal(paintedGrok)?.windows.first?.resetsAt != nil,
       "Grok cursor-painted reset time should parse")

let exhaustedGrokWarning = "Weekly limit left: 0% · 1.4K/256K"
expect(UsageAPI.parseGrokTerminal(exhaustedGrokWarning) == nil,
       "Grok's remaining-quota warning must not be mistaken for used quota or stop the usage request")
expect(UsageAPI.parseGrokTerminal("Weekly limit left: 8%") == nil,
       "Partially remaining Grok quota must not be mistaken for used quota")

let exhaustedGrok = exhaustedGrokWarning
    + "\u{001B}[8;25HWeekly limit (SuperGrok Heavy)││"
    + "\u{001B}[9;25H██████████████████████████████100%││"
    + "\u{001B}[10;25HResets: September 7, 14:30"
expect(UsageAPI.parseGrokTerminal(exhaustedGrok)?.windows.first?.remainingPercent == 0,
       "An exhausted Grok usage dialog after a startup warning must show zero left")
expect(UsageAPI.parseGrokTerminal(exhaustedGrok)?.windows.first?.resetsAt != nil,
       "The exhausted Grok dialog should retain its reset time")

let repaintedGrok = "Weekly limit: 5%\nNext reset: September 6, 12:00\n"
    + "Weekly limit: 100%\nNext reset: September 7, 14:30\n"
let latestGrok = UsageAPI.parseGrokTerminal(repaintedGrok)
expect(latestGrok?.windows.first?.remainingPercent == 0,
       "Grok terminal repaints should use the latest usage value")
expect(latestGrok?.windows.first?.resetsAt == grokUsage?.windows.first?.resetsAt,
       "Grok's reset time must come from the same repaint as its usage value")
expect(UsageAPI.parseGrokTerminal("Weekly limit: loading\nContext usage: 25%") == nil,
       "An incomplete Grok limit must not consume an unrelated percentage")

let muse: [String: Any] = [
    "api_key": "not-a-quota-field",
    "is_subs_active": true,
    "subs_usage": [
        "window": ["used_percent": 12.5, "resets_at": 1_800_000_000, "window_duration_mins": 300],
        "weekly": ["used_percent": 40, "resets_at": 1_800_500_000],
    ],
]
let museUsage = UsageAPI.parseMuseUsage(muse)
expect(museUsage?.windows.count == 2, "Muse should expose the rolling and weekly windows")
expect(museUsage?.windows.first?.label == "5 hours", "A 300-minute Muse window should be labeled 5 hours")
expect(museUsage?.windows.first?.remainingPercent == 87.5, "Muse remaining quota should be derived from used percent")
expect(museUsage?.windows.first?.resetsAt != nil, "Muse should keep the rolling window reset time")
expect(museUsage?.windows.last?.label == "Weekly", "Muse weekly usage should be labeled Weekly")
expect(museUsage?.windows.last?.remainingPercent == 60, "Muse weekly remaining quota should be derived")
expect(UsageAPI.parseMuseUsage([
    "is_subs_active": false,
    "subs_usage": ["weekly": ["used_percent": 10]],
]) == nil, "An inactive Muse subscription should not publish windows")
expect(UsageAPI.parseMuseUsage([
    "subs_usage": ["window": ["window_duration_mins": 300]],
]) == nil, "A Muse window without a used percent should be ignored")

let geminiModels: [String: Any] = [
    "buckets": [
        ["modelId": "gemini-2.5-pro", "remainingFraction": 0.25, "resetTime": "2026-09-02T20:00:00Z", "tokenType": "WTUS"],
        ["modelId": "gemini-3-flash", "remainingFraction": 0.9, "resetTime": "2026-09-02T21:00:00Z"],
        ["modelId": "gemini-3.8-flash-tiered", "resetTime": "2026-09-02T19:00:00Z"],
        ["modelId": "gemini-3.5-flash-lite", "remainingFraction": 0.1, "resetTime": "2026-09-02T18:00:00Z"],
        ["modelId": "gemini-3.1-flash-image", "remainingFraction": 0.0, "resetTime": "2026-09-02T18:00:00Z"],
        ["modelId": "claude-opus-5-5-high", "remainingFraction": 0.05, "resetTime": "2026-09-02T18:00:00Z"],
        ["modelId": "tab_flash_lite_preview", "remainingFraction": 1],
    ],
]
let geminiSummary: [String: Any] = [
    "groups": [[
        "displayName": "Claude and GPT models",
        "buckets": [
            ["bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.6, "resetTime": "2026-09-08T16:00:00Z"],
            ["bucketId": "3p-5h", "window": "5h", "remainingFraction": 1, "resetTime": "2026-09-02T21:00:00Z"],
            ["bucketId": "3p-daily", "window": "daily", "disabled": true, "remainingFraction": 1],
        ],
    ]],
]
let geminiUsage = UsageAPI.parseGeminiQuota(models: geminiModels, summary: geminiSummary)
expect(geminiUsage?.windows.map(\.label) == ["Pro", "Flash", "Claude wk", "Claude 5h"],
       "Gemini should show Pro, Flash, and each enabled summary bucket")
expect(geminiUsage?.windows.first?.remainingPercent == 25, "Gemini Pro remaining quota should come from its fraction")
expect(geminiUsage?.windows[1].remainingPercent == 0,
       "A Gemini bucket with a reset time but no fraction is exhausted")
expect(geminiUsage?.windows[1].resetsAt == UsageAPI.parseDate("2026-09-02T19:00:00Z"),
       "Gemini Flash should reset when its tightest model resets")
expect(geminiUsage?.windows[2].remainingPercent == 60, "The weekly summary bucket should keep its fraction")
expect(geminiUsage?.windows[2].durationMinutes == 10_080, "A weekly summary bucket should be weekly")
expect(UsageAPI.parseGeminiQuota(models: ["buckets": [["modelId": "tab_jump", "remainingFraction": 1]]], summary: nil) == nil,
       "Completion-only Gemini buckets should not publish windows")
expect(UsageAPI.parseGeminiQuota(
    models: ["buckets": [["modelId": "gemini-4-neon", "remainingFraction": 0.5]]],
    summary: nil
)?.windows.first?.label == "Gemini", "Unknown Gemini families should fall back to one Gemini row")
expect(UsageAPI.geminiProject(["cloudaicompanionProject": "example-project"]) == "example-project",
       "A string Code Assist project should be used")
expect(UsageAPI.geminiProject(["cloudaicompanionProject": ["id": "example-project"]]) == "example-project",
       "An object Code Assist project should be used")
expect(UsageAPI.geminiProject([:]) == nil, "A missing Code Assist project should be reported")

let geminiCredentialJSON = #"{"token":{"access_token":"not-a-real-token","expiry":"2026-09-02T10:08:59.994334-07:00"},"auth_method":"consumer"}"#
let geminiCredential = AccountStore.parseGeminiCredential(
    "go-keyring-base64:" + Data(geminiCredentialJSON.utf8).base64EncodedString()
)
expect(geminiCredential?.accessToken == "not-a-real-token", "The go-keyring Gemini credential should decode")
expect(geminiCredential?.expiry.map { abs($0.timeIntervalSince1970 - 1_788_368_939.994334) < 0.001 } == true,
       "Go RFC 3339 expiry with microseconds and an offset should parse")
expect(geminiCredential?.isExpired(at: Date(timeIntervalSince1970: 1_788_368_000)) == false,
       "A Gemini token well before expiry should be usable")
expect(geminiCredential?.isExpired(at: Date(timeIntervalSince1970: 1_788_368_900)) == true,
       "A Gemini token inside the refresh margin should be renewed")
let hexCredential = "go-keyring-encoded:" + Data(geminiCredentialJSON.utf8).map { String(format: "%02x", $0) }.joined()
expect(AccountStore.parseGeminiCredential(hexCredential)?.accessToken == "not-a-real-token",
       "The hex go-keyring Gemini credential should decode")
expect(AccountStore.parseGeminiCredential("go-keyring-base64:not base64") == nil,
       "A corrupt Gemini credential should be ignored")
expect(!Provider.gemini.supportsIsolatedLogin, "Gemini has one Keychain login, so isolated sign-in is unavailable")

let tight = UsageWindow(
    label: "Weekly",
    shortLabel: "W",
    usedPercent: 91,
    resetsAt: nil,
    durationMinutes: 10_080
)
expect(tight.isTight, "A window at 91 percent used should be tight")
expect(tight.remainingPercent == 9, "Tight window remaining value should be exact")

let firstID = AccountStore.stableID(provider: .codex, path: "/tmp/example")
let secondID = AccountStore.stableID(provider: .codex, path: "/tmp/example")
let otherID = AccountStore.stableID(provider: .claude, path: "/tmp/example")
expect(firstID == secondID, "Account IDs should be stable")
expect(firstID != otherID, "Provider should contribute to account identity")

expect(UsageState.unavailable("Sign in to refresh").requiresAuthentication,
       "Sign-in errors should offer reauthentication")
expect(!UsageState.unavailable("Offline").requiresAuthentication,
       "Network errors should not offer reauthentication")

let defaultGrok = AccountProfile(
    id: "grok:test",
    provider: .grok,
    name: "Grok",
    homePath: nil,
    source: "test"
)
expect(AccountStore.signInCommand(for: defaultGrok, executable: "/usr/local/bin/grok")
    == "env -u GROK_HOME '/usr/local/bin/grok' login",
    "Default Grok reauthentication should unset GROK_HOME and run login")

let customClaude = AccountProfile(
    id: "claude:test",
    provider: .claude,
    name: "Work",
    homePath: "/tmp/Claude Home",
    source: "test"
)
expect(AccountStore.signInCommand(for: customClaude, executable: "/usr/local/bin/claude")
    == "env CLAUDE_CONFIG_DIR='/tmp/Claude Home' '/usr/local/bin/claude' auth login",
    "Custom Claude reauthentication should preserve its isolated home")

let defaultMuse = AccountProfile(
    id: "muse:test",
    provider: .muse,
    name: "Muse",
    homePath: nil,
    source: "test"
)
expect(AccountStore.signInCommand(for: defaultMuse, executable: "/usr/local/bin/muse")
    == "env -u XDG_CONFIG_HOME '/usr/local/bin/muse' login",
    "Default Muse reauthentication should unset XDG_CONFIG_HOME and run login")

let isolatedMuse = AccountProfile(
    id: "muse:isolated",
    provider: .muse,
    name: "Muse work",
    homePath: "/tmp/muse-home/muse",
    source: "test"
)
expect(AccountStore.signInCommand(for: isolatedMuse, executable: "/usr/local/bin/muse")
    == "env XDG_CONFIG_HOME='/tmp/muse-home' '/usr/local/bin/muse' login",
    "Isolated Muse reauthentication should point XDG_CONFIG_HOME at the parent of its config directory")

let defaultGemini = AccountProfile(
    id: "gemini:test",
    provider: .gemini,
    name: "Gemini",
    homePath: nil,
    source: "test"
)
expect(AccountStore.signInCommand(for: defaultGemini, executable: "/usr/local/bin/agy")
    == "env AGY_CLI_DISABLE_AUTO_UPDATE=true '/usr/local/bin/agy'",
    "Gemini reauthentication should launch Antigravity without its self-updater")
expect(AccountStore.providerEnvironment(defaultGemini)["AGY_CLI_DISABLE_AUTO_UPDATE"] == "true",
    "Gemini token refresh must not let the CLI replace its binary")

let timeoutStarted = Date()
let timeoutResult = AccountStore.run("/bin/sleep", ["5"], timeout: 0.05)
expect(timeoutResult.status != 0, "Timed-out child processes should not report success")
expect(Date().timeIntervalSince(timeoutStarted) < 2,
       "Timed-out child processes should be terminated promptly")

if failures == 0 {
    print("All Refill tests passed")
    exit(0)
}
exit(1)
