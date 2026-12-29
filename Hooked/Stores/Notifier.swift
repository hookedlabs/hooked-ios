import BackgroundTasks
import Foundation
import UserNotifications

/// Local notifications for sessions that start waiting on you. Without push (free Apple team), they
/// only fire while the app runs, in the ~30 s iOS grants after leaving it, or when iOS wakes it for
/// a background refresh.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = Notifier()
    static let enabledKey = "notificationsEnabled"
    static let refreshTask = "dev.qjoly.hooked.ios.refresh"

    /// Mirrors notifyKeyFor in the web's src/lib/notify.js; ended sessions are left out.
    enum Kind: String {
        case decision, attention, waiting
    }

    /// Opens a tapped notification's session (`hooked://session/<id>?server=<uuid>`).
    var open: ((URL) -> Void)?
    /// The session on screen while the app is active: no banner for it.
    var visibleSession: (() -> String?)?

    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }

    private let center = UNUserNotificationCenter.current()

    override private init() {
        super.init()
        center.delegate = self
    }

    func requestAuthorization() {
        guard Self.enabled else { return }
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    static func kind(_ s: Session) -> Kind? {
        if s.hasQuestion || s.hasPlan || s.hasPr { return .decision }
        if s.state == .attention { return .attention }
        if s.state == .waiting { return .waiting }
        return nil
    }

    /// Compares a fresh list with the last one seen for this server (persisted, so a relaunch from a
    /// background refresh does not replay everything) and notifies what just started waiting.
    func observe(_ sessions: [Session], server: ServerConfig) {
        let key = "notifyKinds.\(server.id.uuidString)"
        let d = UserDefaults.standard
        let before = d.dictionary(forKey: key) as? [String: String]
        let next = sessions.reduce(into: [String: String]()) { m, s in if let k = Self.kind(s) { m[s.id] = k.rawValue } }
        d.set(next, forKey: key)
        // A first pass only records, so connecting does not notify every waiting session at once.
        guard let before, Self.enabled else { return }
        for s in sessions {
            guard let k = next[s.id], k != before[s.id], let kind = Kind(rawValue: k) else { continue }
            post(s, kind: kind, server: server)
        }
        let cleared = before.keys.filter { next[$0] == nil }.map { Self.identifier($0, server: server) }
        if !cleared.isEmpty { center.removeDeliveredNotifications(withIdentifiers: cleared) }
    }

    func clear(_ sessionId: String, server: UUID) {
        center.removeDeliveredNotifications(withIdentifiers: ["\(server.uuidString)/\(sessionId)"])
    }

    private static func identifier(_ id: String, server: ServerConfig) -> String { "\(server.id.uuidString)/\(id)" }

    private func post(_ s: Session, kind: Kind, server: ServerConfig) {
        let c = UNMutableNotificationContent()
        c.title = s.displayTitle
        c.subtitle = s.projectName ?? ""
        c.body = Self.body(s, kind: kind)
        c.sound = .default
        c.threadIdentifier = server.id.uuidString
        c.userInfo = ["url": "hooked://session/\(s.id)?server=\(server.id.uuidString)"]
        center.add(UNNotificationRequest(identifier: Self.identifier(s.id, server: server), content: c, trigger: nil))
    }

    private static func body(_ s: Session, kind: Kind) -> String {
        let reply = (s.lastReply ?? "").replacingOccurrences(of: "\n", with: " ").prefix(180)
        switch kind {
        case .decision:
            if s.hasPlan { return "Plan to approve" }
            if let q = s.question?.questions.first?.question { return q }
            if let pr = s.pr { return "Pull request: \(pr.title.isEmpty ? pr.repo : pr.title)" }
            return "Awaiting your reply"
        case .attention: return reply.isEmpty ? "Action required" : String(reply)
        case .waiting: return reply.isEmpty ? "Finished, waiting for you" : String(reply)
        }
    }

    /// Asks iOS to wake the app later; it decides when (15 min at best, often much later).
    static func scheduleRefresh() {
        guard enabled else { return }
        let r = BGAppRefreshTaskRequest(identifier: refreshTask)
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        let url = notification.request.content.userInfo["url"] as? String
        let shown = await MainActor.run { visibleSession?() }
        if let shown, let url, url.contains("/session/\(shown)?") { return [] }
        return [.banner, .list, .sound]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let s = response.notification.request.content.userInfo["url"] as? String, let url = URL(string: s) else { return }
        await MainActor.run { open?(url) }
    }
}
