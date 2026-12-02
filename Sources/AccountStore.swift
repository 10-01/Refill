import CryptoKit
import Darwin
import Foundation
import LocalAuthentication
import Security

enum AccountStore {
    private static let applicationSupportRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support", isDirectory: true)
    private static let legacyApplicationSupports = ["Leftbar", "Quota"].map {
        applicationSupportRoot.appendingPathComponent($0, isDirectory: true)
    }
    static let applicationSupport: URL = {
        let current = applicationSupportRoot.appendingPathComponent("Refill", isDirectory: true)
        if !FileManager.default.fileExists(atPath: current.path),
           let legacy = legacyApplicationSupports.first(where: {
               FileManager.default.fileExists(atPath: $0.path)
           }) {
            try? FileManager.default.moveItem(at: legacy, to: current)
        }
        return current
    }()
    static let registryURL = applicationSupport.appendingPathComponent("accounts.json")
    static let exportURL = applicationSupport.appendingPathComponent("refill.json")

    static func accounts() -> [AccountProfile] {
        guard let data = try? Data(contentsOf: registryURL),
              let profiles = try? JSONDecoder().decode([AccountProfile].self, from: data)
        else {
            let profiles = discoverAccounts()
            try? save(profiles)
            return profiles
        }
        var normalized: [String: AccountProfile] = [:]
        for profile in profiles {
            let migratedPath = profile.homePath.map(migrateLegacyPath)
            let path = migratedPath?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanPath = path?.isEmpty == true ? nil : path
            let clean = AccountProfile(
                id: stableID(provider: profile.provider, path: cleanPath),
                provider: profile.provider,
                name: profile.name,
                homePath: cleanPath,
                source: ["leftbar", "quota"].contains(profile.source) ? "refill" : profile.source
            )
            if normalized[clean.id] == nil || clean.source == "T3" { normalized[clean.id] = clean }
        }
        let result = sort(Array(normalized.values))
        if result != profiles { try? save(result) }
        return result
    }

    static func save(_ profiles: [AccountProfile]) throws {
        try FileManager.default.createDirectory(
            at: applicationSupport,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(sort(profiles)).write(to: registryURL, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: registryURL.path
        )
    }

    static func rescan() throws -> [AccountProfile] {
        var merged = Dictionary(uniqueKeysWithValues: accounts().map { ($0.id, $0) })
        for profile in discoverAccounts() where merged[profile.id] == nil {
            merged[profile.id] = profile
        }
        let result = sort(Array(merged.values))
        try save(result)
        return result
    }

    static func includeDiscovered(_ provider: Provider) throws -> [AccountProfile] {
        var merged = Dictionary(uniqueKeysWithValues: accounts().map { ($0.id, $0) })
        var changed = false
        for profile in discoverAccounts() where profile.provider == provider && merged[profile.id] == nil {
            merged[profile.id] = profile
            changed = true
        }
        let result = sort(Array(merged.values))
        if changed { try save(result) }
        return result
    }

    static func remove(_ profile: AccountProfile) throws -> [AccountProfile] {
        let result = accounts().filter { $0.id != profile.id }
        try save(result)
        return result
    }

    static func rename(_ profile: AccountProfile, to name: String) throws -> [AccountProfile] {
        var result = accounts()
        guard let index = result.firstIndex(where: { $0.id == profile.id }) else { return result }
        result[index].name = name
        try save(result)
        return sort(result)
    }

    static func addCurrent(_ provider: Provider, name: String) throws -> [AccountProfile] {
        var result = accounts()
        let profile = AccountProfile(
            id: stableID(provider: provider, path: nil),
            provider: provider,
            name: name,
            homePath: nil,
            source: "local"
        )
        if let index = result.firstIndex(where: { $0.id == profile.id }) { result[index] = profile }
        else { result.append(profile) }
        try save(result)
        return sort(result)
    }

    static func addIsolated(_ provider: Provider, name: String) throws -> (AccountProfile, [AccountProfile]) {
        guard provider.supportsIsolatedLogin else {
            throw NSError(domain: "Refill", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "\(provider.title) keeps one login on this Mac. Use the current login instead.",
            ])
        }
        let identifier = UUID().uuidString.lowercased()
        var home = applicationSupport
            .appendingPathComponent("Providers", isDirectory: true)
            .appendingPathComponent(provider.rawValue, isDirectory: true)
            .appendingPathComponent(identifier, isDirectory: true)
        if provider == .muse {
            home = home.appendingPathComponent("muse", isDirectory: true)
        }
        try FileManager.default.createDirectory(
            at: home,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let profile = AccountProfile(
            id: stableID(provider: provider, path: home.path),
            provider: provider,
            name: name,
            homePath: home.path,
            source: "refill"
        )
        var result = accounts()
        result.append(profile)
        try save(result)
        return (profile, sort(result))
    }

    static func discoverAccounts() -> [AccountProfile] {
        var profiles = discoverT3Accounts()
        let providers = Set(profiles.map(\.provider))

        if !providers.contains(.claude), isSignedIn(AccountProfile(
            id: "probe", provider: .claude, name: "Claude", homePath: nil, source: "local"
        )) {
            profiles.append(AccountProfile(
                id: stableID(provider: .claude, path: nil),
                provider: .claude,
                name: "Claude",
                homePath: nil,
                source: "local"
            ))
        }
        if !profiles.contains(where: { $0.provider == .codex && $0.homePath == nil }),
           fileExists(provider: .codex, homePath: nil, name: "auth.json") {
            profiles.append(AccountProfile(
                id: stableID(provider: .codex, path: nil),
                provider: .codex,
                name: "Codex",
                homePath: nil,
                source: "local"
            ))
        }
        if fileExists(provider: .grok, homePath: nil, name: "auth.json") {
            profiles.append(AccountProfile(
                id: stableID(provider: .grok, path: nil),
                provider: .grok,
                name: "Grok",
                homePath: nil,
                source: "local"
            ))
        }
        if !profiles.contains(where: { $0.provider == .muse && $0.homePath == nil }),
           museCredentialPresent(AccountProfile(
               id: "probe", provider: .muse, name: "Muse", homePath: nil, source: "local"
           )) {
            profiles.append(AccountProfile(
                id: stableID(provider: .muse, path: nil),
                provider: .muse,
                name: "Muse",
                homePath: nil,
                source: "local"
            ))
        }
        if geminiCredentialPresent() {
            profiles.append(AccountProfile(
                id: stableID(provider: .gemini, path: nil),
                provider: .gemini,
                name: "Gemini",
                homePath: nil,
                source: "local"
            ))
        }

        var unique: [String: AccountProfile] = [:]
        profiles.forEach { unique[$0.id] = $0 }
        return sort(Array(unique.values))
    }

    private static func discoverT3Accounts() -> [AccountProfile] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let settings = home.appendingPathComponent(".t3/userdata/settings.json")
        guard let data = try? Data(contentsOf: settings),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let instances = root["providerInstances"] as? [String: Any]
        else { return [] }

        var profiles: [AccountProfile] = []
        for (instanceID, rawValue) in instances {
            guard let value = rawValue as? [String: Any],
                  let driver = value["driver"] as? String
            else { continue }
            let provider: Provider
            switch driver {
            case "claudeAgent": provider = .claude
            case "codex": provider = .codex
            case "muse": provider = .muse
            default: continue
            }
            if let enabled = value["enabled"] as? Bool, !enabled { continue }

            let config = value["config"] as? [String: Any] ?? [:]
            let rawPath = (config["homePath"] as? String)
                ?? (config["shadowHomePath"] as? String)
            let expandedPath = rawPath.map(expandTilde)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let path = expandedPath?.isEmpty == true ? nil : expandedPath
            let configuredName = value["displayName"] as? String
            let name = configuredName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? configuredName!
                : discoveredName(provider: provider, instanceID: instanceID)

            profiles.append(AccountProfile(
                id: stableID(provider: provider, path: path),
                provider: provider,
                name: name,
                homePath: path,
                source: "T3"
            ))
        }
        return profiles
    }

    private static func discoveredName(provider: Provider, instanceID: String) -> String {
        let cache = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/caches/\(instanceID).json")
        if let data = try? Data(contentsOf: cache),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let auth = root["auth"] as? [String: Any],
           let email = auth["email"] as? String,
           let domain = email.split(separator: "@").last?.split(separator: ".").first {
            return "\(domain.capitalized) \(provider.title)"
        }
        return provider.title
    }

    static func sort(_ profiles: [AccountProfile]) -> [AccountProfile] {
        profiles.sorted {
            let left = Provider.allCases.firstIndex(of: $0.provider) ?? 0
            let right = Provider.allCases.firstIndex(of: $1.provider) ?? 0
            return left == right ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending : left < right
        }
    }

    static func stableID(provider: Provider, path: String?) -> String {
        let value = "\(provider.rawValue)|\(path ?? "default")"
        let digest = SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(provider.rawValue):\(digest.prefix(12))"
    }

    private static func migrateLegacyPath(_ path: String) -> String {
        guard let legacy = legacyApplicationSupports.first(where: {
            path == $0.path || path.hasPrefix($0.path + "/")
        }) else { return path }
        return applicationSupport.path + String(path.dropFirst(legacy.path.count))
    }

    static func expandTilde(_ path: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return FileManager.default.homeDirectoryForCurrentUser.path + String(path.dropFirst())
    }

    static func defaultHome(_ provider: Provider) -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch provider {
        case .claude: return home.appendingPathComponent(".claude")
        case .codex: return home.appendingPathComponent(".codex")
        case .grok: return home.appendingPathComponent(".grok")
        case .muse:
            if let config = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !config.isEmpty {
                return URL(fileURLWithPath: expandTilde(config), isDirectory: true)
                    .appendingPathComponent("muse", isDirectory: true)
            }
            return home.appendingPathComponent(".config/muse", isDirectory: true)
        case .gemini: return home.appendingPathComponent(".gemini/antigravity-cli", isDirectory: true)
        }
    }

    static func effectiveHome(_ profile: AccountProfile) -> URL {
        profile.homePath.map(URL.init(fileURLWithPath:)) ?? defaultHome(profile.provider)
    }

    static func fileExists(provider: Provider, homePath: String?, name: String) -> Bool {
        let home = homePath.map(URL.init(fileURLWithPath:)) ?? defaultHome(provider)
        return FileManager.default.fileExists(atPath: home.appendingPathComponent(name).path)
    }

    static func isSignedIn(_ profile: AccountProfile) -> Bool {
        switch profile.provider {
        case .claude:
            guard let claude = executable("claude") else { return false }
            var environment = providerEnvironment(profile)
            if profile.homePath == nil { environment.removeValue(forKey: "CLAUDE_CONFIG_DIR") }
            let result = run(claude, ["auth", "status", "--json"], environment: environment, timeout: 8)
            guard result.status == 0,
                  let data = result.output.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { return false }
            return value["loggedIn"] as? Bool == true
        case .codex, .grok:
            return fileExists(provider: profile.provider, homePath: profile.homePath, name: "auth.json")
        case .muse:
            return museCredentialPresent(profile)
        case .gemini:
            return geminiCredentialPresent()
        }
    }

    static func executable(_ name: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates: [String]
        switch name {
        case "claude":
            candidates = ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"]
        case "codex":
            candidates = [
                "\(home)/.local/bin/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                "\(home)/Applications/Codex.app/Contents/Resources/codex",
                "/Applications/Codex.app/Contents/Resources/codex",
            ]
        case "grok":
            candidates = ["\(home)/.grok/bin/grok", "\(home)/.local/bin/grok", "/opt/homebrew/bin/grok"]
        case "muse":
            candidates = ["\(home)/.local/bin/muse", "/opt/homebrew/bin/muse", "/usr/local/bin/muse"]
        case "agy":
            candidates = [
                "\(home)/.local/bin/agy", "\(home)/.local/bin/antigravity",
                "/opt/homebrew/bin/agy", "/usr/local/bin/agy",
            ] + t3AntigravityExecutables()
        default:
            candidates = []
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// T3 installs its own Antigravity CLI and records the active release.
    private static func t3AntigravityExecutables() -> [String] {
        let root = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".t3/tools/antigravity-acp", isDirectory: true)
        let platforms = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return platforms.filter { $0.hasPrefix("darwin-") }.sorted().compactMap { platform in
            let directory = root.appendingPathComponent(platform, isDirectory: true)
            guard let data = try? Data(contentsOf: directory.appendingPathComponent("active.json")),
                  let active = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let release = active["releaseId"] as? String,
                  !release.isEmpty, !release.contains("/")
            else { return nil }
            return directory
                .appendingPathComponent("versions/\(release)/antigravity")
                .path
        }
    }

    static func providerEnvironment(_ profile: AccountProfile) -> [String: String] {
        var environment = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        environment["PATH"] = "\(home)/.local/bin:\(home)/.grok/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        if profile.provider == .muse {
            if let path = profile.homePath {
                environment["XDG_CONFIG_HOME"] = URL(fileURLWithPath: path).deletingLastPathComponent().path
            } else {
                environment.removeValue(forKey: "XDG_CONFIG_HOME")
            }
        } else {
            let variable = profile.provider.homeVariable
            if let path = profile.homePath {
                environment[variable] = path
            } else {
                environment.removeValue(forKey: variable)
            }
        }
        if profile.provider == .gemini {
            // The CLI otherwise replaces its own binary in the background,
            // including the copy T3 manages.
            environment["AGY_CLI_DISABLE_AUTO_UPDATE"] = "true"
        }
        environment["TERM"] = "xterm-256color"
        return environment
    }

    static func signInCommand(for profile: AccountProfile, executable: String) -> String {
        func quoted(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        if profile.provider == .muse {
            let environment: String
            if let home = profile.homePath {
                let parent = URL(fileURLWithPath: home).deletingLastPathComponent().path
                environment = "env XDG_CONFIG_HOME=\(quoted(parent))"
            } else {
                environment = "env -u XDG_CONFIG_HOME"
            }
            return "\(environment) \(quoted(executable)) login"
        }
        if profile.provider == .gemini {
            // Antigravity has no login subcommand. Launching it offers Google
            // sign-in when signed out; `/login` inside the CLI signs in again.
            return "env AGY_CLI_DISABLE_AUTO_UPDATE=true \(quoted(executable))"
        }
        let arguments: String
        switch profile.provider {
        case .claude: arguments = "auth login"
        case .codex, .grok: arguments = "login"
        case .muse: arguments = "login"
        case .gemini: arguments = ""
        }
        let environment: String
        if let home = profile.homePath {
            environment = "env \(profile.provider.homeVariable)=\(quoted(home))"
        } else {
            environment = "env -u \(profile.provider.homeVariable)"
        }
        return "\(environment) \(quoted(executable)) \(arguments)"
    }

    static func claudeToken(for profile: AccountProfile) -> String? {
        let service: String
        if let path = profile.homePath {
            let digest = SHA256.hash(data: Data(path.utf8))
                .map { String(format: "%02x", $0) }
                .joined()
            service = "Claude Code-credentials-\(digest.prefix(8))"
        } else {
            service = "Claude Code-credentials"
        }
        let result = run(
            "/usr/bin/security",
            ["find-generic-password", "-w", "-s", service],
            timeout: 8
        )
        guard result.status == 0,
              let data = result.output.trimmingCharacters(in: .whitespacesAndNewlines).data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String,
              !token.isEmpty
        else { return nil }
        return token
    }

    static func museAccessToken(for profile: AccountProfile) -> String? {
        if let token = museFileAccessToken(profile) { return token }
        let storage = museAuthStorage(profile)
        guard storage == "keychain" || (storage == nil && profile.homePath == nil) else { return nil }
        return museKeychainAccessToken()
    }

    static func museCredentialPresent(_ profile: AccountProfile) -> Bool {
        if museFileAccessToken(profile) != nil { return true }
        let storage = museAuthStorage(profile)
        guard storage == "keychain" || (storage == nil && profile.homePath == nil) else { return false }
        return museKeychainItemExists()
    }

    private static func museAuthStorage(_ profile: AccountProfile) -> String? {
        let url = effectiveHome(profile).appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providers = root["providers"] as? [String: Any],
              let meta = providers["meta"] as? [String: Any]
        else { return nil }
        return meta["storage"] as? String
    }

    private static func museFileAccessToken(_ profile: AccountProfile) -> String? {
        let url = effectiveHome(profile).appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providers = root["providers"] as? [String: Any],
              let meta = providers["meta"] as? [String: Any],
              let token = meta["access_token"] as? String
        else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func museKeychainQuery(returnData: Bool, allowPrompt: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "ai.meta.dev.credentials",
            kSecAttrAccount as String: "meta",
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        if returnData { query[kSecReturnData as String] = true }
        if !allowPrompt {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
        }
        return query
    }

    private static func museKeychainItemExists() -> Bool {
        let status = SecItemCopyMatching(museKeychainQuery(returnData: false, allowPrompt: false) as CFDictionary, nil)
        return status == errSecSuccess || status == errSecInteractionNotAllowed
    }

    private static func museKeychainAccessToken() -> String? {
        let read = {
            var item: CFTypeRef?
            let status = SecItemCopyMatching(museKeychainQuery(returnData: true, allowPrompt: true) as CFDictionary, &item)
            guard status == errSecSuccess, let data = item as? Data else { return nil as String? }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = json["access_token"] as? String
            else { return nil }
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if Thread.isMainThread { return read() }
        return DispatchQueue.main.sync(execute: read)
    }

    struct GeminiCredential: Equatable {
        let accessToken: String
        let expiry: Date?

        func isExpired(at date: Date = Date(), margin: TimeInterval = 120) -> Bool {
            guard let expiry else { return false }
            return expiry <= date.addingTimeInterval(margin)
        }
    }

    /// The Antigravity CLI stores its Google login with go-keyring in the
    /// generic password `gemini` / `antigravity`. go-keyring writes through
    /// `/usr/bin/security`, so reading it the same way does not prompt.
    private static let geminiKeychainService = "gemini"
    private static let geminiKeychainAccount = "antigravity"

    static func geminiCredentialPresent() -> Bool {
        run(
            "/usr/bin/security",
            ["find-generic-password", "-s", geminiKeychainService, "-a", geminiKeychainAccount],
            timeout: 8
        ).status == 0
    }

    static func geminiCredential() -> GeminiCredential? {
        let result = run(
            "/usr/bin/security",
            ["find-generic-password", "-w", "-s", geminiKeychainService, "-a", geminiKeychainAccount],
            timeout: 8
        )
        guard result.status == 0 else { return nil }
        return parseGeminiCredential(result.output)
    }

    static func parseGeminiCredential(_ raw: String) -> GeminiCredential? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let data: Data?
        if value.hasPrefix("go-keyring-base64:") {
            data = Data(base64Encoded: String(value.dropFirst("go-keyring-base64:".count)))
        } else if value.hasPrefix("go-keyring-encoded:") {
            let hex = Array(value.dropFirst("go-keyring-encoded:".count))
            var bytes: [UInt8] = []
            var index = 0
            while index + 1 < hex.count, let byte = UInt8(String(hex[index...index + 1]), radix: 16) {
                bytes.append(byte)
                index += 2
            }
            data = bytes.count * 2 == hex.count ? Data(bytes) : nil
        } else {
            data = Data(value.utf8)
        }
        guard let data,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let token = (root["token"] as? [String: Any]) ?? root
        guard let accessToken = (token["access_token"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !accessToken.isEmpty
        else { return nil }
        return GeminiCredential(accessToken: accessToken, expiry: parseRFC3339(token["expiry"] as? String))
    }

    /// Go writes expiry with up to nanosecond precision and a numeric offset.
    static func parseRFC3339(_ value: String?) -> Date? {
        guard let value else { return nil }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: value) { return date }
        guard let match = value.range(of: #"\.[0-9]+"#, options: .regularExpression) else { return nil }
        let fraction = Double("0" + value[match]) ?? 0
        var trimmed = value
        trimmed.removeSubrange(match)
        return plain.date(from: trimmed)?.addingTimeInterval(fraction)
    }

    /// Lets the official CLI refresh an expired Google token. Listing models
    /// signs the CLI in, refreshes the token, and stores it back in Keychain.
    static func refreshGeminiLogin(_ profile: AccountProfile) -> Bool {
        guard let agy = executable(profile.provider.cliName) else { return false }
        return run(agy, ["models"], environment: providerEnvironment(profile), timeout: 30).status == 0
    }

    @discardableResult
    static func run(
        _ path: String,
        _ arguments: [String],
        environment: [String: String]? = nil,
        input: Data? = nil,
        timeout: TimeInterval = 25
    ) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        if input != nil { process.standardInput = Pipe() }
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        if let input, let pipe = process.standardInput as? Pipe {
            try? pipe.fileHandleForWriting.write(contentsOf: input)
            try? pipe.fileHandleForWriting.close()
        }

        let completed = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in completed.signal() }
        if completed.wait(timeout: .now() + timeout) == .timedOut {
            if process.isRunning { process.terminate() }
            if completed.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                Darwin.kill(process.processIdentifier, SIGKILL)
                _ = completed.wait(timeout: .now() + 1)
            }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let status = process.isRunning ? Int32(-1) : process.terminationStatus
        return (status, String(data: data, encoding: .utf8) ?? "")
    }
}

enum ProviderClient {
    static func fetch(_ profile: AccountProfile) -> (ProviderUsage?, String) {
        switch profile.provider {
        case .claude: return fetchClaude(profile)
        case .codex: return fetchCodex(profile)
        case .grok: return fetchGrok(profile)
        case .muse: return fetchMuse(profile)
        case .gemini: return fetchGemini(profile)
        }
    }

    private static func fetchGemini(_ profile: AccountProfile) -> (ProviderUsage?, String) {
        guard var credential = AccountStore.geminiCredential() else {
            return (nil, "Sign in to Antigravity to refresh")
        }
        var refreshed = false
        if credential.isExpired() {
            refreshed = true
            guard AccountStore.refreshGeminiLogin(profile),
                  let renewed = AccountStore.geminiCredential(),
                  !renewed.isExpired(margin: 0)
            else {
                return (nil, AccountStore.executable(profile.provider.cliName) == nil
                    ? "Antigravity CLI not found"
                    : "Sign in to Antigravity to refresh")
            }
            credential = renewed
        }

        switch UsageAPI.fetchGemini(token: credential.accessToken) {
        case .success(let usage):
            return (usage, "")
        case .failure(.unauthorized) where !refreshed:
            guard AccountStore.refreshGeminiLogin(profile),
                  let renewed = AccountStore.geminiCredential(),
                  renewed != credential
            else { return (nil, "Sign in to Antigravity to refresh") }
            switch UsageAPI.fetchGemini(token: renewed.accessToken) {
            case .success(let usage): return (usage, "")
            case .failure(let failure): return (nil, failure.message)
            }
        case .failure(let failure):
            return (nil, failure.message)
        }
    }

    private static func fetchClaude(_ profile: AccountProfile) -> (ProviderUsage?, String) {
        guard let token = AccountStore.claudeToken(for: profile) else {
            return (nil, "Sign in to refresh")
        }
        return UsageAPI.fetchClaude(token: token)
    }

    private static func fetchMuse(_ profile: AccountProfile) -> (ProviderUsage?, String) {
        guard let token = AccountStore.museAccessToken(for: profile) else {
            if AccountStore.museCredentialPresent(profile) {
                return (nil, "Allow Keychain access for Muse")
            }
            return (nil, "Sign in to refresh")
        }
        return UsageAPI.fetchMuse(token: token)
    }

    static func fetchCodex(_ profile: AccountProfile, executable override: String? = nil) -> (ProviderUsage?, String) {
        guard AccountStore.isSignedIn(profile) else { return (nil, "Sign in to refresh") }
        guard let executable = override ?? AccountStore.executable("codex") else {
            return (nil, "Codex CLI not found")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["app-server", "--stdio"]
        process.environment = AccountStore.providerEnvironment(profile)
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = Pipe()

        let lock = NSLock()
        var buffer = ""
        var usage: ProviderUsage?
        var failure = "Codex did not return usage"
        let finished = DispatchSemaphore(value: 0)

        func send(_ object: [String: Any]) {
            guard let data = try? JSONSerialization.data(withJSONObject: object),
                  var line = String(data: data, encoding: .utf8)
            else { return }
            line += "\n"
            try? input.fileHandleForWriting.write(contentsOf: Data(line.utf8))
        }

        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            lock.lock()
            buffer += chunk
            let lines = buffer.components(separatedBy: "\n")
            buffer = lines.last ?? ""
            lock.unlock()

            for line in lines.dropLast() {
                guard let data = line.data(using: .utf8),
                      let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let id = (message["id"] as? NSNumber)?.intValue
                else { continue }
                if id == 1 {
                    send(["jsonrpc": "2.0", "method": "initialized", "params": [:]])
                    send(["jsonrpc": "2.0", "id": 2, "method": "account/rateLimits/read", "params": [:]])
                } else if id == 2 {
                    usage = UsageAPI.parseCodexRateLimits(message)
                    if let error = message["error"] as? [String: Any],
                       let message = error["message"] as? String { failure = message }
                    finished.signal()
                }
            }
        }

        do { try process.run() } catch { return (nil, error.localizedDescription) }
        send([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": [
                "clientInfo": ["name": "refill", "title": "Refill", "version": "1"],
                "capabilities": [:],
            ],
        ])

        let result = finished.wait(timeout: .now() + 15)
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        return result == .success && usage != nil ? (usage, "") : (nil, failure)
    }

    private static func fetchGrok(_ profile: AccountProfile) -> (ProviderUsage?, String) {
        guard AccountStore.isSignedIn(profile) else { return (nil, "Sign in to refresh") }
        guard let executable = AccountStore.executable("grok") else { return (nil, "Grok CLI not found") }

        var masterFD: Int32 = -1
        var slaveFD: Int32 = -1
        var size = winsize(ws_row: 24, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&masterFD, &slaveFD, nil, nil, &size) == 0 else {
            return (nil, "Could not open Grok")
        }
        let master = FileHandle(fileDescriptor: masterFD, closeOnDealloc: true)
        let slave = FileHandle(fileDescriptor: slaveFD, closeOnDealloc: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--no-alt-screen"]
        process.environment = AccountStore.providerEnvironment(profile)
        process.standardInput = slave
        process.standardOutput = slave
        process.standardError = slave

        let lock = NSLock()
        var raw = ""
        var parsed: ProviderUsage?
        var answeredCursor = false
        var completionSent = false
        var firstParsedAt: Date?
        let finished = DispatchSemaphore(value: 0)

        master.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
            var shouldFinish = false
            lock.lock()
            raw += chunk
            let shouldAnswer = !answeredCursor && raw.contains("\u{001B}[6n")
            if shouldAnswer { answeredCursor = true }
            if let latest = UsageAPI.parseGrokTerminal(raw) {
                parsed = latest
                if firstParsedAt == nil { firstParsedAt = Date() }
            }
            let hasReset = parsed?.windows.contains { $0.resetsAt != nil } == true
            if hasReset && !completionSent {
                completionSent = true
                shouldFinish = true
            }
            lock.unlock()

            if shouldAnswer {
                try? master.write(contentsOf: Data("\u{001B}[24;1R".utf8))
            }
            if shouldFinish { finished.signal() }
        }

        do { try process.run() } catch { return (nil, error.localizedDescription) }
        try? slave.close()

        // One cancelable timer drives both startup retries and the no-reset fallback.
        // This avoids retaining several delayed closures after Grok has already replied.
        let retryTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        retryTimer.schedule(deadline: .now() + 0.5, repeating: 4)
        retryTimer.setEventHandler {
            var shouldRequest = false
            var shouldFinish = false
            lock.lock()
            if !completionSent,
               let firstParsedAt,
               Date().timeIntervalSince(firstParsedAt) >= 4 {
                completionSent = true
                shouldFinish = parsed != nil
            } else if answeredCursor && parsed == nil && !completionSent {
                shouldRequest = true
            }
            lock.unlock()

            if shouldRequest {
                try? master.write(contentsOf: Data("\u{0015}/usage\r".utf8))
            }
            if shouldFinish { finished.signal() }
        }
        retryTimer.resume()

        let result = finished.wait(timeout: .now() + 42)
        retryTimer.cancel()
        retryTimer.setEventHandler(handler: nil)
        master.readabilityHandler = nil
        if process.isRunning { process.interrupt() }
        lock.lock()
        let finalUsage = parsed
        lock.unlock()
        return result == .success && finalUsage != nil ? (finalUsage, "") : (nil, "Grok usage is unavailable")
    }
}
