import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Privacy-first usage tracking that sends events to your own Supabase database, and nowhere else.
///
/// - Each install gets a random ID. Events never carry names, emails or other personal details.
/// - Events wait in a small queue and go out in batches: when 20 are waiting, when the app goes to the
///   background, and at the next launch. There are no timers, so it costs no battery while the app is idle.
/// - Off until the person turns it on (`isEnabled = true`). Turning it off empties the queue and nothing more is sent.
/// - Events are never linked to an account. Only when someone sends a bug report (`sendBugReport`) is their
///   install ID linked to their account, so you can look at what happened around that bug.
///
/// ```swift
/// Tracker.shared.configure(.init(supabaseURL: url, apiKey: publishableKey))
/// Tracker.shared.track("play_added", screen: "home")
/// ```
@MainActor
public final class Tracker {
    public static let shared = Tracker()

    public struct Config {
        /// Your Supabase project, for example https://abcd.supabase.co
        public var supabaseURL: URL
        /// The project's publishable (anon) key. It is public by design; never put a service role key in an app.
        public var apiKey: String
        /// Returns the signed-in person's access token. Used only by `sendBugReport`; events never carry it.
        public var accessToken: (@MainActor () async -> String?)?
        /// Send once this many events are waiting.
        public var batchSize = 20
        /// Your app's version, sent with each batch (defaults to CFBundleShortVersionString).
        public var appVersion: String?
        /// The database function that receives batches (see supabase/schema.sql).
        public var function = "tracking_send"
        /// The database function that receives bug reports.
        public var bugReportFunction = "tracking_bug_report"

        public init(supabaseURL: URL, apiKey: String, accessToken: (@MainActor () async -> String?)? = nil) {
            self.supabaseURL = supabaseURL
            self.apiKey = apiKey
            self.accessToken = accessToken
        }
    }

    public struct Event: Codable, Equatable {
        public var name: String
        public var screen: String?
        public var value: Double?
        public var props: [String: String]
        public var at: Date
    }

    private var config: Config?
    private var queue: [Event] = []
    private var sending = false
    private let defaults: UserDefaults
    private let fileURL: URL
    private let session: URLSession

    /// When this object was created (create it early, for example in your App's init, to time app start-up).
    public let startedAt = Date()

    public init(defaults: UserDefaults = .standard, directory: URL? = nil, session: URLSession = .shared) {
        self.defaults = defaults
        self.session = session
        let dir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appending(path: "app-tracking-queue.json")
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode([Event].self, from: data) {
            queue = saved
        }
    }

    /// Whether usage data is shared. Off until the person turns it on (opt-in); show a switch for it in your settings.
    public var isEnabled: Bool {
        get { defaults.object(forKey: "AppTracking.enabled") as? Bool ?? false }
        set {
            defaults.set(newValue, forKey: "AppTracking.enabled")
            if !newValue { queue.removeAll(); persist() }
        }
    }

    /// This install's random ID. It is not tied to the device or to anything personal.
    public var installID: UUID {
        if let s = defaults.string(forKey: "AppTracking.installID"), let id = UUID(uuidString: s) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: "AppTracking.installID")
        return id
    }

    /// Starts a new random ID, so later events can't be connected to earlier ones.
    public func resetInstallID() {
        defaults.removeObject(forKey: "AppTracking.installID")
    }

    public func configure(_ config: Config) {
        self.config = config
        #if canImport(UIKit)
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.flushInBackground() }
        }
        #endif
        Task { await flush() }
    }

    /// Records one event. `name` is lower_snake_case (letters, digits, underscores, up to 48 characters).
    public func track(_ name: String, screen: String? = nil, value: Double? = nil, props: [String: String] = [:]) {
        guard isEnabled, Self.validName(name) else { return }
        queue.append(Event(name: name, screen: screen, value: value, props: props, at: Date()))
        if queue.count > 500 { queue.removeFirst(queue.count - 500) }
        persist()
        if queue.count >= (config?.batchSize ?? 20) { Task { await flush() } }
    }

    /// Records how long something took, in milliseconds, from `since` until now.
    public func trackDuration(_ name: String, screen: String? = nil, since: Date, props: [String: String] = [:]) {
        track(name, screen: screen, value: (Date().timeIntervalSince(since) * 1000).rounded(), props: props)
    }

    /// Sends what is waiting. Safe to call any time; it does nothing if a send is already running.
    public func flush() async {
        guard isEnabled, let config, !sending, !queue.isEmpty else { return }
        sending = true
        defer { sending = false }
        let batch = Array(queue.prefix(100))
        do {
            try await send(batch, config: config)
            queue.removeFirst(min(batch.count, queue.count))
            persist()
        } catch {
            // Kept for the next try (next batch, background or launch).
        }
    }

    private func flushInBackground() async {
        #if canImport(UIKit)
        let id = UIApplication.shared.beginBackgroundTask(withName: "AppTracking", expirationHandler: nil)
        await flush()
        UIApplication.shared.endBackgroundTask(id)
        #else
        await flush()
        #endif
    }

    private func send(_ batch: [Event], config: Config) async throws {
        var req = URLRequest(url: config.supabaseURL.appending(path: "rest/v1/rpc/\(config.function)"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(config.apiKey, forHTTPHeaderField: "apikey")
        // Always the public key: events stay anonymous even when someone is signed in.
        req.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        req.httpBody = try Self.body(batch, install: installID, appVersion: config.appVersion ?? Self.bundleVersion, os: Self.osName)
        let (_, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
    }

    public enum BugReportError: LocalizedError {
        case notConfigured, signedOut, failed(String)
        public var errorDescription: String? {
            switch self {
            case .notConfigured: "Tracking isn't set up."
            case .signedOut: "Sign in to send a bug report."
            case .failed(let why): why
            }
        }
    }

    /// Sends a bug report from the signed-in person. This is the only thing that links this install's events to their
    /// account, so the app's makers can look at what happened around the bug. Waiting events are sent first, so the
    /// trail is complete. Works even when usage sharing is off (the report is the person's own choice); in that case
    /// there is simply no trail to look at.
    public func sendBugReport(_ message: String) async throws {
        guard let config else { throw BugReportError.notConfigured }
        guard let token = await config.accessToken?() else { throw BugReportError.signedOut }
        await flush()
        var req = URLRequest(url: config.supabaseURL.appending(path: "rest/v1/rpc/\(config.bugReportFunction)"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(config.apiKey, forHTTPHeaderField: "apikey")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "install": installID.uuidString.lowercased(), "message": String(message.prefix(2000)),
            "app_version": config.appVersion ?? Self.bundleVersion, "os": Self.osName,
        ])
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            let why = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["message"] as? String
            throw BugReportError.failed(why ?? "The report didn't go through. Please try again.")
        }
    }

    static func body(_ batch: [Event], install: UUID, appVersion: String, os: String) throws -> Data {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let events: [[String: Any]] = batch.map { e in
            var d: [String: Any] = ["name": e.name, "at": iso.string(from: e.at), "props": e.props]
            if let s = e.screen { d["screen"] = s }
            if let v = e.value { d["value"] = v }
            return d
        }
        return try JSONSerialization.data(withJSONObject: [
            "install": install.uuidString.lowercased(),
            "app_version": appVersion,
            "os": os,
            "events": events,
        ])
    }

    static func validName(_ name: String) -> Bool {
        name.range(of: "^[a-z][a-z0-9_]{0,47}$", options: .regularExpression) != nil
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(queue) { try? data.write(to: fileURL, options: .atomic) }
    }

    private static var bundleVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    }

    private static var osName: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if os(iOS)
        return "iOS \(v.majorVersion).\(v.minorVersion)"
        #else
        return "macOS \(v.majorVersion).\(v.minorVersion)"
        #endif
    }
}
