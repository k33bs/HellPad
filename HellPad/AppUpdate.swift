import CryptoKit
import Foundation
import Security
import os.log

private nonisolated let logger = Logger(subsystem: "com.hellpad.app", category: "app-update")

/// a HellPad release newer than the running app
nonisolated struct AppUpdate: Sendable {
    let version: DataVersion
    let notes: String
    let assetURL: URL?  // nil when the release has no app zip; then only the download page helps
    let sha256: String?

    private struct GitHubRelease: Decodable {
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            let digest: String?  // "sha256:<hex>"
        }
        let tag_name: String
        let body: String?
        let assets: [Asset]?
    }

    /// nil when `data` describes a release that isn't newer than `current`
    static func parse(_ data: Data, current: String) throws -> AppUpdate? {
        let gh = try JSONDecoder().decode(GitHubRelease.self, from: data)
        guard let latest = DataVersion(gh.tag_name) else { throw StratagemRelease.ParseError.badTag(gh.tag_name) }
        guard let installed = DataVersion(current), latest > installed else { return nil }
        let asset = gh.assets?.first { $0.name.hasPrefix("HellPad-") && $0.name.hasSuffix(".zip") }
        return AppUpdate(
            version: latest,
            notes: StratagemRelease.plainText(gh.body ?? ""),
            assetURL: asset?.browser_download_url,
            sha256: asset?.digest.flatMap { $0.hasPrefix("sha256:") ? String($0.dropFirst(7)) : nil }
        )
    }
}

/// replaces the running app's bundle with a downloaded release. the signature check is what makes
/// this safe: only a bundle signed with HellPad's own certificate is ever installed.
nonisolated enum AppInstaller {
    enum InstallError: LocalizedError {
        case unpackFailed, wrongSignature(OSStatus), wrongVersion(String), needsNewerMac(String), backupFailed

        var errorDescription: String? {
            switch self {
            case .unpackFailed: return "The download could not be unpacked."
            case .wrongSignature(let status): return "The download is not signed by HellPad (\(status))."
            case .wrongVersion(let found): return "The download contains version \(found)."
            case .needsNewerMac(let why): return "This version doesn't run on this Mac (\(why))."
            case .backupFailed: return "The current version could not be backed up."
            }
        }
    }

    /// the previous app, zipped so macOS doesn't see a second HellPad. unzip it to go back by hand.
    static var backupURL: URL { StratagemDataStore.appSupportDirectory.appendingPathComponent("HellPad.previous.zip") }

    /// false when macOS runs a quarantined copy from a read-only location (App Translocation), or
    /// when this user can't write to the folder HellPad is in
    static func canReplace(_ app: URL) -> Bool {
        !app.path.contains("/AppTranslocation/")
            && FileManager.default.isWritableFile(atPath: app.path)
            && FileManager.default.isWritableFile(atPath: app.deletingLastPathComponent().path)
    }

    /// unpack → back up → verify → swap. throws leave the installed app as it was.
    static func install(zipURL: URL, version: DataVersion, replacing app: URL) throws {
        try withUnpackedApp(from: zipURL, for: app) { newApp in
            // when the target version is already in place (a retry after a failed relaunch), the kept
            // backup is still the one worth having
            if bundleVersion(of: app).flatMap(DataVersion.init) != version { try backUp(app) }

            // checked last, so nothing slow sits between the checks and the swap
            try verifySignature(of: newApp)
            let found = bundleVersion(of: newApp) ?? "?"
            // a validly signed but older release must not pass as the new one
            guard DataVersion(found) == version else { throw InstallError.wrongVersion(found) }
            try checkCompatibility(of: newApp)

            _ = try FileManager.default.replaceItemAt(app, withItemAt: newApp)
        }
        logger.info("Installed HellPad \(version.description, privacy: .public)")
    }

    /// puts the backed up version back, for when the new one doesn't start
    static func restoreBackup(replacing app: URL) throws {
        try withUnpackedApp(from: backupURL, for: app) { oldApp in
            try verifySignature(of: oldApp)
            _ = try FileManager.default.replaceItemAt(app, withItemAt: oldApp)
        }
        logger.info("Restored the previous HellPad")
    }

    /// unpacks on the same volume as `app`, so swapping it in is a rename
    private static func withUnpackedApp(from zip: URL, for app: URL, _ body: (URL) throws -> Void) throws {
        let fm = FileManager.default
        let staging = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: app, create: true)
        defer { try? fm.removeItem(at: staging) }

        guard try ditto(["-x", "-k", zip.path, staging.path]) else { throw InstallError.unpackFailed }
        // a user may have renamed their copy, so take the one app that is there. never follow a link.
        let apps = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isSymbolicLinkKey])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1, let unpacked = apps.first,
              try unpacked.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw InstallError.unpackFailed
        }
        try body(unpacked)
    }

    private static func backUp(_ app: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: StratagemDataStore.appSupportDirectory, withIntermediateDirectories: true)
        // finish the new backup before giving up the old one
        let partial = backupURL.appendingPathExtension("partial")
        try? fm.removeItem(at: partial)
        // no resource forks or attributes: plain `unzip` would leave those as files inside the app
        // and break its signature
        guard try ditto(["-c", "-k", "--norsrc", "--noextattr", "--keepParent", app.path, partial.path]) else {
            try? fm.removeItem(at: partial)
            throw InstallError.backupFailed
        }
        try? fm.removeItem(at: backupURL)
        try fm.moveItem(at: partial, to: backupURL)
    }

    private static func infoPlist(of app: URL) -> NSDictionary? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    }

    private static func bundleVersion(of app: URL) -> String? {
        infoPlist(of: app)?["CFBundleShortVersionString"] as? String
    }

    private static func checkCompatibility(of app: URL) throws {
        if let minimum = infoPlist(of: app)?["LSMinimumSystemVersion"] as? String, let needed = DataVersion(minimum) {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            guard let current = DataVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"), current >= needed else {
                throw InstallError.needsNewerMac("needs macOS \(minimum)")
            }
        }
        #if arch(arm64)
            let architecture = NSBundleExecutableArchitectureARM64
        #else
            let architecture = NSBundleExecutableArchitectureX86_64
        #endif
        guard Bundle(url: app)?.executableArchitectures?.contains(NSNumber(value: architecture)) == true else {
            throw InstallError.needsNewerMac("different processor")
        }
    }

    static func verifySignature(of app: URL) throws {
        var code: SecStaticCode?
        var requirement: SecRequirement?
        var status = SecStaticCodeCreateWithPath(app as CFURL, [], &code)
        if status == errSecSuccess {
            status = SecRequirementCreateWithString(HBConstants.AppRelease.signingRequirement as CFString, [], &requirement)
        }
        if status == errSecSuccess, let code, let requirement {
            let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
            status = SecStaticCodeCheckValidity(code, flags, requirement)
        }
        guard status == errSecSuccess else { throw InstallError.wrongSignature(status) }
    }

    private static func ditto(_ arguments: [String]) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
