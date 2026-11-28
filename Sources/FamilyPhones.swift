import Foundation

/// Who is home, from the family's iPhones on the Wi-Fi, as PresenceBar tells
/// it through AppLink ("get PresenceBar", AppLink.swift; PresenceBar reads the
/// TP-Link Archer router). HeaterBar no longer signs in to the
/// router itself: the router allows one admin session at a time, so two apps
/// reading it shut each other out.
///
/// The reply: {"checked_at": unix, "router_ok": bool, "home": ["Alex", …],
/// "people": [{"who", "home", "last_seen", "since"}], "state", "since"}.
/// Whether a phone that just left the Wi-Fi still counts as home is the
/// service's call.
enum FamilyPhones {
    struct Reading: Equatable {
        /// Who is home, in the service's order.
        var home: [String]
        /// Who is not, with when their phone was last on the Wi-Fi, if ever.
        var away: [Person]
        /// When the service last read the router.
        var checkedAt: Date

        struct Person: Equatable {
            var who: String
            var lastSeen: Date?
        }

        var nobodyHome: Bool { home.isEmpty }
    }

    /// A reply the service hasn't refreshed for this long is not trusted
    /// (its router reads stuck).
    private static let maxAge: TimeInterval = 25 * 60

    /// The service runs on this Mac, so there's nothing to configure.
    static let isConfigured = true

    /// Nil when the service doesn't answer, can't read the router, or its
    /// reply is stale: then nothing should be decided from it.
    static func read(now: Date = Date()) async -> Reading? {
        let response = await AppLink.get("PresenceBar", timeout: 10)
        guard let object = response.body else {
            lastError = response.error == "not running" ? "service not running" : "PresenceBar: \(response.error ?? "?")"
            return nil
        }
        guard let checked = (object["checked_at"] as? NSNumber)?.doubleValue,
              let people = object["people"] as? [[String: Any]] else {
            lastError = "unreadable reply"
            return nil
        }
        guard object["router_ok"] as? Bool != false else { lastError = "the service can't read the router"; return nil }
        let checkedAt = Date(timeIntervalSince1970: checked)
        guard now.timeIntervalSince(checkedAt) < maxAge else {
            lastError = "reply \(Int(now.timeIntervalSince(checkedAt) / 60)) min old"
            return nil
        }
        lastError = nil
        var reading = Reading(home: [], away: [], checkedAt: checkedAt)
        for person in people {
            guard let who = person["who"] as? String else { continue }
            if person["home"] as? Bool == true {
                reading.home.append(who)
            } else {
                let last = (person["last_seen"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                reading.away.append(.init(who: who, lastSeen: last))
            }
        }
        return reading
    }

    /// Why the last read failed, for the event log.
    nonisolated(unsafe) static var lastError: String?
}
