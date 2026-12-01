import Foundation

/// Whether this process runs in the App Sandbox. Ombre doesn't (its
/// downloads would be refused by Gatekeeper, "created by an AppSandbox");
/// the tests' app does, so its container keeps them away from the user's data.
enum AppSandbox {
    nonisolated static let isActive = ProcessInfo.processInfo
        .environment["APP_SANDBOX_CONTAINER_ID"] != nil // not shown
}
