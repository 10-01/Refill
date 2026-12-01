# Changelog

All notable changes are documented here.

## Unreleased

- Added Gemini quota. Refill reads the Antigravity CLI's Google login and shows Gemini Pro, Gemini Flash, and the shared Claude and GPT five-hour and weekly windows for Google AI Pro, Ultra, and free accounts.
- Added Muse Code quota. Refill shows the five-hour and weekly windows from the local Muse login. macOS prompts once so Refill can read that login from Keychain.
- Grouped provider modules on cool chrome, with white sheets and sentence-case window labels.
- Quota bars fill in ink. Orange is reserved for windows that are running low.
- Provider modules arrive one after another when the popover opens, and bars draw on first paint. Both skip when Reduce Motion is on.
- Launch at login fills in ink when it is on. A stale account is marked in amber, not orange.

## 1.0.1 - 2026-09-02

- Renamed the app from Leftbar to Refill.
- Added automatic migration for existing account metadata and cached quota values.

## 1.0.0 - 2026-09-02

- Added a native macOS menu-bar view for Claude, Codex, and Grok quota.
- Named the app Leftbar and added generated repository artwork from the native UI.
- Added Claude, Codex, and Grok logos to the provider section headers.
- Added multi-account discovery from T3 and local provider homes.
- Added Claude model-scoped limits, including a separate Fable row and reset time.
- Added stale-value caching, local JSON export, launch at login, and five-minute refreshes.
- Added account rename, removal, isolated sign-in, and reauthentication flows.
- Added native and universal builds, macOS 13 deployment verification, and release packaging.
