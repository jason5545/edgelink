import Foundation

/// Which EdgeLinkMac instance this process is.
///
/// The installed app is `com.edgelink.mac`. AGENTS.md asks for a different
/// bundle ID suffix whenever a debug build is launched directly (e.g.
/// `com.edgelink.mac.calltest`). Such a build must not share anything with
/// the installed app that would make the two fight:
/// - the relay identity (same hostId → RelayDO replaces the installed app's
///   host socket, `closeReplacedRoleSockets`),
/// - the pinned-peer file (the installed app connects to the newest peer, so
///   pairing a test phone would silently retarget it),
/// - the diagnostics log.
/// Every suffixed instance therefore gets its own Keychain service and
/// Application Support directory, and leaves the Xiaomi integrations (mDNS
/// publisher, cast channel, mirror RTSP listener, relay announcer) off — they
/// bind fixed ports and announce a device identity to the LAN.
enum EdgeLinkInstance {
    static let productionBundleIdentifier = "com.edgelink.mac"

    /// nil for the installed app (and for unit tests, which have no app
    /// bundle ID); otherwise a filesystem-safe suffix such as "calltest".
    static func isolationSuffix(bundleIdentifier: String?) -> String? {
        guard let bundleIdentifier,
              bundleIdentifier.hasPrefix(productionBundleIdentifier + "."),
              bundleIdentifier.count > productionBundleIdentifier.count + 1 else {
            return nil
        }
        let raw = bundleIdentifier.dropFirst(productionBundleIdentifier.count + 1)
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
        return cleaned.isEmpty ? nil : cleaned
    }

    static func applicationSupportDirectoryName(suffix: String?) -> String {
        suffix.map { "EdgeLink-\($0)" } ?? "EdgeLink"
    }

    static func identityKeychainService(suffix: String?) -> String {
        suffix.map { "com.edgelink.identity.\($0)" } ?? "com.edgelink.identity"
    }

    static let current: String? = isolationSuffix(bundleIdentifier: Bundle.main.bundleIdentifier)

    static var isIsolated: Bool { current != nil }

    static var applicationSupportDirectoryName: String {
        applicationSupportDirectoryName(suffix: current)
    }

    static var identityKeychainService: String {
        identityKeychainService(suffix: current)
    }

    /// Xiaomi integrations stay off in isolated instances (see type comment).
    static var xiaomiIntegrationsEnabled: Bool { !isIsolated }

    /// Test-only call-audio hooks (WAV in/out, test dial, test pairing)
    /// exist only when the build was compiled with EDGELINK_TEST_INSTANCE,
    /// which is never set by default: it has to be passed explicitly on the
    /// xcodebuild command line (EDGELINK_EXTRA_SWIFT_CONDITIONS). The
    /// installed app is a Debug build too, so `#if DEBUG` alone would not
    /// keep recordings out of it. A hooks build is for a test session only;
    /// ship a build without the flag afterwards.
    static var callAudioTestHooksEnabled: Bool {
        #if EDGELINK_TEST_INSTANCE
        return true
        #else
        return false
        #endif
    }
}
