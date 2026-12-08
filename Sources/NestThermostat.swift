import Foundation
import SwiftUI

/// A Nest thermostat (Gen 2) freed by No Longer Evil, read and set through
/// its hosted API (https://docs.nolongerevil.com). The key is the account's
/// own (`nle_…`, read and write), kept in ~/.config/nle/api_key and never in
/// this repository; without that file there is no Nest card.
/// The thermostat drives the boiler through its Heat Link, so it heats the
/// whole house, not just the room it hangs in.
@MainActor
final class NestThermostat: ObservableObject {
    static let name = "Living room"
    /// Nest's own range for heating setpoints.
    static let targetRange = 9.0...32.0

    struct Status: Equatable {
        var room: Double
        var humidity: Double?
        var target: Double
        var isOn: Bool
        var isHeating: Bool
        var isEco: Bool
        /// Away by Nest's Auto-Away, when its motion sensor saw no one for a
        /// while: the only away the thermostat acts on here (see parse).
        var isAway: Bool
        /// The motion sensor's own state, whether or not Auto-Away is on:
        /// true when it has seen no one for a while, nil when not reported.
        var sensorSeesNoOne: Bool?
        /// When the thermostat itself last reported: it sleeps between its
        /// check-ins, so a change can take a few minutes to reach it.
        var reportedAt: Date?
        /// The weekly schedule, Monday first: each day's setpoints as
        /// (seconds after midnight, °C), in order.
        var schedule: [[(time: Int, temp: Double)]] = []
        /// When Nest expects to reach the target, while heating.
        var reachesTargetAt: Date?
        /// Nest's leaf threshold, learned from past settings (about 19° here):
        /// a heating target below it earns the leaf.
        var leafThreshold: Double?
        /// The eco temperature set on the thermostat.
        var ecoTemperature: Double = 15
        /// Wi-Fi signal in dBm.
        var signal: Int?
        /// Whether Nest's Auto-Away (from its motion sensor) is switched on.
        var autoAwayEnabled = false

        /// The next step of the program, whatever its temperature.
        func nextStep(after now: Date = Date()) -> Date? {
            guard schedule.count == 7 else { return nil }
            let calendar = Calendar.current
            let midnight = calendar.startOfDay(for: now)
            let seconds = Int(now.timeIntervalSince(midnight))
            let today = (calendar.component(.weekday, from: now) + 5) % 7
            for offset in 0..<8 {
                if let entry = schedule[(today + offset) % 7].first(where: { offset > 0 || $0.time > seconds }) {
                    return calendar.date(byAdding: .day, value: offset, to: midnight)!
                        .addingTimeInterval(TimeInterval(entry.time))
                }
            }
            return nil
        }

        /// Nest's leaf, worked out from the target shown, so it follows a
        /// change at once instead of the thermostat's next check-in.
        var hasLeaf: Bool { isOn && leafThreshold.map { target < $0 } ?? false }

        /// What the program asks for at this moment.
        func programTemperature(at now: Date = Date()) -> Double? {
            program(on: now).last { $0.time <= now }?.temp
        }

        /// The program for one day (Monday first in `schedule`), from midnight
        /// on: the day before's last setpoint carries over to the first one.
        func program(on day: Date) -> [(time: Date, temp: Double)] {
            guard schedule.count == 7 else { return [] }
            let calendar = Calendar.current
            let start = calendar.startOfDay(for: day)
            let index = (calendar.component(.weekday, from: day) + 5) % 7
            let round = { (t: Double) in (t * 2).rounded() / 2 }
            var steps: [(time: Date, temp: Double)] = []
            if let carried = schedule[(index + 6) % 7].last { steps.append((start, round(carried.temp))) }
            for entry in schedule[index] {
                steps.append((start.addingTimeInterval(TimeInterval(entry.time)), round(entry.temp)))
            }
            return steps
        }

        static func == (a: Status, b: Status) -> Bool {
            a.room == b.room && a.humidity == b.humidity && a.target == b.target && a.isOn == b.isOn
                && a.isHeating == b.isHeating && a.isEco == b.isEco && a.isAway == b.isAway
        }

        /// The program's next `count` changes of temperature, e.g. 19° at
        /// 22:30 then 20° at 07:00, looking up to a week ahead.
        func upcomingSteps(after now: Date = Date(), count: Int = 2) -> [(time: Date, temp: Double)] {
            guard schedule.count == 7 else { return [] }
            var result: [(time: Date, temp: Double)] = []
            var last = programTemperature(at: now)
            for offset in 0..<8 {
                let day = Calendar.current.date(byAdding: .day, value: offset, to: now)!
                for step in program(on: day).dropFirst() where step.time > now && step.temp != last {
                    result.append(step)
                    last = step.temp
                    if result.count == count { return result }
                }
            }
            return result
        }

        /// The next scheduled setpoint that changes the target, e.g. 19° at
        /// 19:45, looking up to a week ahead.
        func nextChange(after now: Date = Date()) -> (date: Date, temp: Double)? {
            guard schedule.count == 7 else { return nil }
            let calendar = Calendar.current
            let midnight = calendar.startOfDay(for: now)
            let seconds = Int(now.timeIntervalSince(midnight))
            // Calendar weekday: 1 Sunday … 7 Saturday; the schedule starts on Monday.
            let today = (calendar.component(.weekday, from: now) + 5) % 7
            for offset in 0..<8 {
                let day = schedule[(today + offset) % 7]
                for entry in day where offset > 0 || entry.time > seconds {
                    let temp = (entry.temp * 2).rounded() / 2
                    guard temp != target else { continue }
                    let start = calendar.date(byAdding: .day, value: offset, to: midnight)!
                    return (start.addingTimeInterval(TimeInterval(entry.time)), temp)
                }
            }
            return nil
        }
    }

    @Published private(set) var status: Status?
    /// When the motion sensor's state last changed, if seen since launch.
    @Published private(set) var sensorChangedAt: Date?
    @Published private(set) var problem: String?
    /// The Netatmo station's living-room reading (its CO₂), set by the store.
    @Published var indoor: NetatmoStation.Indoor? { didSet { noteFire() } }
    /// Since when a wood fire seems lit in the living room, see `noteFire`.
    @Published private(set) var fireSince = UserDefaults.standard.object(forKey: NestThermostat.fireSinceKey) as? Date
    /// The living room's warmest since the fire was lit, per sensor.
    private var firePeaks = UserDefaults.standard.dictionary(forKey: NestThermostat.firePeaksKey) as? [String: Double] ?? [:]
    private static let fireSinceKey = "nestFireSince", firePeaksKey = "nestFirePeaks"
    /// The Netatmo living-room temperatures of the last 3 hours, oldest first.
    private var livingRoomTemps: [(at: Date, temp: Double)] = []
    private var livingRoomSeeded = false
    /// The Netatmo living room's temperature, while the station's reading is recent.
    var netatmoRoom: Double? {
        guard let indoor, Date().timeIntervalSince(indoor.measuredAt) < NetatmoStation.maxAge else { return nil }
        return indoor.temperature
    }
    /// The living room's CO₂ in ppm, while the station's reading is recent.
    var co2: Int? {
        guard let indoor, Date().timeIntervalSince(indoor.measuredAt) < NetatmoStation.maxAge else { return nil }
        return indoor.co2
    }
    /// A week of minutes for the graph, in its own file beside the heaters'.
    @Published private(set) var history = HeaterHistory.load("nest-history.json")
    static let historyID = "nest"

    private let key: String
    private var deviceID: String?
    private var timer: Timer?
    private var recordTimer: Timer?
    private var phoneTimer: Timer?
    private var lastFetched: Date?
    /// A setpoint just sent, shown until the thermostat reports it back.
    private var pendingTarget: (value: Double, until: Date)?
    private var targetSend: Task<Void, Never>?
    /// The shared bucket's fields as last reported, see `parse`.
    private var sharedSeen: [String: Any] = [:]

    /// Nil when no API key is saved on this Mac.
    init?() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/nle/api_key")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.hasPrefix("nle_") else { return nil }
        // A fire lit before a relaunch shows from its start on the graph.
        if let since = fireSince { history.markFire(from: since, for: Self.historyID) }
        refresh()
        // The hosted API once a minute (the thermostat itself only checks in
        // every few minutes, and the service limits requests); the last
        // reading is recorded twice a minute, so no minute of the graph or
        // the archive is skipped.
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        recordTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.recordMinute() }
        }
        if FamilyPhones.isConfigured {
            // The first read waits for the thermostat's first status, which
            // the decision needs.
            Task {
                try? await Task.sleep(for: .seconds(15))
                checkPhones()
            }
            // A local read costs nothing, so every minute: away then follows
            // the presence service's own router check (every 10 minutes)
            // with almost no added delay.
            phoneTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkPhones() }
            }
        }
    }

    func refresh() {
        Task { await load() }
    }

    /// The target in 0.5° steps, sent once the clicks stop, so three quick
    /// clicks make one change on the thermostat.
    func adjustTarget(by step: Double) {
        guard let current = status?.target else { return }
        endAway(because: "target set by you")
        let target = min(max(current + step, Self.targetRange.lowerBound), Self.targetRange.upperBound)
        status?.target = target
        pendingTarget = (target, Date().addingTimeInterval(600))
        targetSend?.cancel()
        targetSend = Task {
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            await command("temperature", ["value": target, "mode": "heat", "scale": "C"],
                          log: String(format: "target %.1f", target))
        }
    }

    /// Nest's Eco on a Gen 2 is "away": the thermostat holds its eco
    /// temperature (15° here) until set back.
    /// Eco: the target lowered to the eco temperature until the program's
    /// next step, which then takes over by itself. (The hosted API's "away"
    /// only arms the thermostat's own motion-based Eco, which may never come.)
    /// Remembered across restarts.
    @Published private(set) var ecoUntil: Date? = UserDefaults.standard.object(forKey: "nestEcoUntil") as? Date

    var isEcoHeld: Bool { ecoUntil.map { $0 > Date() } ?? false }

    func setEco(_ isEco: Bool) {
        guard let status else { return }
        endAway(because: isEco ? "eco set by you" : "eco switched off by you")
        targetSend?.cancel()
        let target: Double
        if isEco {
            target = status.ecoTemperature
            setEcoUntil(status.nextStep() ?? Date().addingTimeInterval(12 * 3600))
        } else {
            target = status.programTemperature() ?? status.target
            setEcoUntil(nil)
        }
        self.status?.target = target
        pendingTarget = (target, Date().addingTimeInterval(600))
        Task {
            await command("temperature", ["value": target, "mode": "heat", "scale": "C"],
                          log: String(format: isEco ? "eco on: target %.1f" : "eco off: target %.1f (program)", target))
        }
    }

    private func setEcoUntil(_ date: Date?) {
        ecoUntil = date
        UserDefaults.standard.set(date, forKey: "nestEcoUntil")
    }

    func setOn(_ isOn: Bool) {
        endAway(because: isOn ? "heating switched on by you" : "heating switched off by you")
        status?.isOn = isOn
        if !isOn { status?.isHeating = false }
        Task { await command("mode", ["mode": isOn ? "heat" : "off"], log: isOn ? "heat on" : "heat off") }
    }

    /// For other apps (HeaterAPI, AppLink): an absolute target, sent at once, like the panel's buttons.
    /// True once No Longer Evil accepted it.
    func setTarget(_ target: Double, by who: String) async -> Bool {
        guard status != nil else { return false }
        endAway(because: "target set by \(who)")
        let value = min(max(target, Self.targetRange.lowerBound), Self.targetRange.upperBound)
        targetSend?.cancel()
        status?.target = value
        pendingTarget = (value, Date().addingTimeInterval(600))
        return await command("temperature", ["value": value, "mode": "heat", "scale": "C"],
                             log: String(format: "target %.1f", value), by: who)
    }

    /// For other apps (HeaterAPI, AppLink): heating on or off, like the panel's switch.
    func setOn(_ isOn: Bool, by who: String) async -> Bool {
        guard status != nil else { return false }
        endAway(because: isOn ? "heating switched on by \(who)" : "heating switched off by \(who)")
        status?.isOn = isOn
        if !isOn { status?.isHeating = false }
        return await command("mode", ["mode": isOn ? "heat" : "off"], log: isOn ? "heat on" : "heat off", by: who)
    }

    // MARK: - Away until switched on again

    /// Heating "off" asked by another app (CommandBridge's "éteins le chauffage du salon"): the eco
    /// temperature (15°), held across the schedule's steps like phone away, until heating is switched on
    /// again, which goes back to the program. The thermostat itself stays on, so the house never falls
    /// below the eco temperature, and nobody has to remember that a real off never ends by itself.
    /// A target set by hand also ends it. Remembered across restarts.
    @Published private(set) var isAwayHeld = UserDefaults.standard.bool(forKey: "nestAwayHeld")

    private func setAwayHeld(_ held: Bool) {
        isAwayHeld = held
        UserDefaults.standard.set(held, forKey: "nestAwayHeld")
    }

    /// For other apps (HeaterAPI): away until switched on again. True once No Longer Evil accepted it.
    func holdAway(by who: String) async -> Bool {
        guard let status else { return false }
        endAway(because: "away held by \(who)")
        setAwayHeld(true)
        targetSend?.cancel()
        setEcoUntil(nil)
        let target = status.ecoTemperature
        self.status?.isOn = true
        self.status?.target = target
        pendingTarget = (target, Date().addingTimeInterval(600))
        lastHoldSent = Date()
        if !status.isOn, !(await command("mode", ["mode": "heat"], log: "heat on", by: who)) { return false }
        return await command("temperature", ["value": target, "mode": "heat", "scale": "C"],
                             log: String(format: "away until switched on again: target %.1f", target), by: who)
    }

    /// For other apps (HeaterAPI): heating on and back to the program, ending any away or eco.
    func resumeProgram(by who: String) async -> Bool {
        guard let status else { return false }
        endAway(because: "heating switched on by \(who)")
        targetSend?.cancel()
        setEcoUntil(nil)
        let target = status.programTemperature() ?? status.target
        self.status?.isOn = true
        self.status?.target = target
        pendingTarget = (target, Date().addingTimeInterval(600))
        if !status.isOn, !(await command("mode", ["mode": "heat"], log: "heat on", by: who)) { return false }
        return await command("temperature", ["value": target, "mode": "heat", "scale": "C"],
                             log: String(format: "heat on: target %.1f (program)", target), by: who)
    }

    // MARK: - Away by the family's phones

    /// Who is home, from the family's iPhones on the Wi-Fi.
    @Published private(set) var phones: FamilyPhones.Reading?
    /// Whether the phones send the Nest away and back (the house icon).
    @Published private(set) var followsPhones = UserDefaults.standard.bool(forKey: "nestFollowsPhones")
    /// Whether the phones sent it away and it is still away. On this Gen 2
    /// the hosted API's "away" only arms the motion-based Eco, so away is the
    /// target lowered to the eco temperature (15°), held across the
    /// schedule's steps, and home is the program's temperature again.
    @Published private(set) var isPhoneAway = UserDefaults.standard.bool(forKey: "nestPhoneAway")
    private var checkingPhones = false
    private var phoneFailures = 0
    private var lastHoldSent: Date?

    func setFollowsPhones(_ on: Bool) {
        followsPhones = on
        UserDefaults.standard.set(on, forKey: "nestFollowsPhones")
        StatusLog().recordEvent("nest phone away \(on ? "on" : "off") (you)", heater: Self.name)
        if on {
            // A fresh read right away; nobody home then counts as a change,
            // so the Nest goes away at once.
            UserDefaults.standard.set(false, forKey: "nestNobodyHome")
            checkPhones()
        } else {
            // Who is home is only read while this is on.
            phones = nil
            if isPhoneAway { comeHome(log: "home: phone away switched off, target %.1f (program)") }
        }
    }

    /// Phone away only acts while Nest's own Auto-Away is off: with it on,
    /// the thermostat goes away and back by itself.
    var phoneAwayActive: Bool { followsPhones && status?.autoAwayEnabled != true }

    func checkPhones() {
        guard phoneAwayActive, !checkingPhones else { return }
        checkingPhones = true
        Task {
            defer { checkingPhones = false }
            // No reading (the presence service not running, unable to read
            // the router, or stale): nothing is decided, the Nest stays as it is.
            guard let reading = await FamilyPhones.read(), phoneAwayActive else {
                guard phoneAwayActive else { return }
                phoneFailures += 1
                if phoneFailures == 1 || phoneFailures.isMultiple(of: 60) {
                    StatusLog().recordEvent("presence read failed (\(FamilyPhones.lastError ?? "no reply")), try \(phoneFailures)",
                                            heater: Self.name)
                }
                return
            }
            if phoneFailures > 0 {
                StatusLog().recordEvent("presence read again after \(phoneFailures) failed reads", heater: Self.name)
            }
            phoneFailures = 0
            if phones?.home != reading.home {
                StatusLog().recordEvent("phones home: " + (reading.home.isEmpty ? "nobody" : reading.home.joined(separator: ", ")),
                                        heater: Self.name)
            }
            phones = reading
            // Wait for the thermostat's first reading before deciding.
            guard status != nil else { return }
            // Only a change acts, so a target set by hand while the phones
            // say nobody is home (a guest without one) is left alone.
            let wasNobody = UserDefaults.standard.bool(forKey: "nestNobodyHome")
            UserDefaults.standard.set(reading.nobodyHome, forKey: "nestNobodyHome")
            guard followsPhones else { return }
            if reading.nobodyHome, !wasNobody, !isPhoneAway {
                goAway()
            } else if !reading.nobodyHome, isPhoneAway {
                comeHome(log: "home: " + reading.home.joined(separator: ", ") + " back, target %.1f (program)")
            }
        }
    }

    private func setPhoneAway(_ away: Bool) {
        isPhoneAway = away
        UserDefaults.standard.set(away, forKey: "nestPhoneAway")
    }

    private func goAway() {
        guard let status, status.isOn else { return }
        // Already held away (switched "off" by another app): nothing to lower,
        // but from now on the phones decide, so the first phone back brings the
        // schedule back. (2026-12-05: "off" by voice at 12:31, everybody out at
        // 19:58, back at 23:33 and 08:28, and the Nest still held 15° the next
        // morning.)
        if isAwayHeld {
            setAwayHeld(false)
            setPhoneAway(true)
            StatusLog().recordEvent("nest away now follows the phones: nobody home", heater: Self.name)
            return
        }
        setPhoneAway(true)
        targetSend?.cancel()
        setEcoUntil(nil)
        let target = status.ecoTemperature
        self.status?.target = target
        pendingTarget = (target, Date().addingTimeInterval(600))
        lastHoldSent = Date()
        Task {
            await command("temperature", ["value": target, "mode": "heat", "scale": "C"],
                          log: String(format: "away: no family phone on the Wi-Fi, target %.1f", target), by: "phones")
        }
    }

    private func comeHome(log: String) {
        setPhoneAway(false)
        guard let status, status.isOn else { return }
        targetSend?.cancel()
        let target = status.programTemperature() ?? status.target
        guard abs(target - status.target) >= 0.05 else { return }
        self.status?.target = target
        pendingTarget = (target, Date().addingTimeInterval(600))
        Task {
            await command("temperature", ["value": target, "mode": "heat", "scale": "C"],
                          log: String(format: log, target), by: "phones")
        }
    }

    /// Something else changed the target while the phones (or another app's
    /// "off") hold it away: the schedule's next step (undone, at most every
    /// 15 minutes), or a hand on the dial (then someone wants heat, and away ends).
    private func holdPhoneAway(_ next: Status) {
        guard isPhoneAway || isAwayHeld, pendingTarget == nil, next.isOn, abs(next.target - next.ecoTemperature) >= 0.3 else { return }
        if let program = next.programTemperature(), abs(next.target - program) < 0.3 {
            guard lastHoldSent.map({ Date().timeIntervalSince($0) > 900 }) ?? true else { return }
            lastHoldSent = Date()
            let target = next.ecoTemperature
            status?.target = target
            pendingTarget = (target, Date().addingTimeInterval(600))
            Task {
                await command("temperature", ["value": target, "mode": "heat", "scale": "C"],
                              log: String(format: "away held over the schedule's step, target %.1f", target),
                              by: isPhoneAway ? "phones" : "held")
            }
        } else {
            endAway(because: String(format: "target %.1f set on the thermostat", next.target))
        }
    }

    /// Ends phone away and an away held for another app.
    private func endAway(because reason: String) {
        if isAwayHeld {
            setAwayHeld(false)
            StatusLog().recordEvent("nest away ended: \(reason)", heater: Self.name)
        }
        guard isPhoneAway else { return }
        setPhoneAway(false)
        StatusLog().recordEvent("nest phone away ended: \(reason)", heater: Self.name)
    }

    // MARK: - API

    private func load() async {
        do {
            if deviceID == nil {
                let list = try await request("devices")
                deviceID = ((list["devices"] as? [[String: Any]])?.first?["id"]) as? String
                guard deviceID != nil else { problem = "No thermostat on this account"; return }
            }
            let object = try await request("thermostat/\(deviceID!)/status")
            guard var next = Self.parse(object, seen: &sharedSeen) else {
                if problem != "Unexpected reply" { StatusLog().recordEvent("nest reply not usable (no room temperature or target)", heater: Self.name) }
                problem = "Unexpected reply"
                return
            }
            if let pending = pendingTarget {
                if abs(next.target - pending.value) < 0.05 || Date() > pending.until {
                    pendingTarget = nil
                } else {
                    next.target = pending.value
                }
            }
            if let previous = status {
                if previous.isHeating != next.isHeating {
                    StatusLog().recordEvent(next.isHeating ? "boiler heating" : "boiler stopped", heater: Self.name)
                    if next.isHeating, fireSince != nil {
                        setFire(nil, log: "fire out: the boiler heats again, the room fell to the target")
                    }
                }
                if let seesNoOne = next.sensorSeesNoOne, previous.sensorSeesNoOne != nil,
                   previous.sensorSeesNoOne != seesNoOne {
                    sensorChangedAt = Date()
                    StatusLog().recordEvent(seesNoOne ? "nest sensor: no one seen" : "nest sensor: someone seen", heater: Self.name)
                }
            }
            status = next
            problem = nil
            lastFetched = Date()
            if next.autoAwayEnabled {
                if isPhoneAway { comeHome(log: "home: Nest's Auto-Away switched on, it manages away itself, target %.1f (program)") }
                phones = nil
            }
            holdPhoneAway(next)
            // Eco ends at the program's next step, or when someone sets
            // another target (on the thermostat, say).
            if let until = ecoUntil, Date() >= until || (pendingTarget == nil && next.target != next.ecoTemperature) {
                setEcoUntil(nil)
            }
            recordMinute()
            // The fire needs the boiler state, which the first Netatmo reading
            // after a launch can come before.
            noteFire()
            if failures > 0 {
                StatusLog().recordEvent("nest reachable again after \(failures) failed reads", heater: Self.name)
            }
            failures = 0
        } catch {
            failed(error)
        }
    }

    private var failures = 0
    private var retry: Task<Void, Never>?

    /// One failed read is common (the Mac just woke, the Wi-Fi or the service
    /// hiccuped): the card keeps its last reading and tries again 10 seconds
    /// later. Only with nothing for 3 minutes does it say so.
    private func failed(_ error: Error) {
        failures += 1
        let reason = (error as? NestError)?.description ?? (error as? URLError).map { "network error \($0.code.rawValue)" }
            ?? error.localizedDescription
        if failures == 1 || failures.isMultiple(of: 10) {
            StatusLog().recordEvent("nest read failed (\(reason)), try \(failures)", heater: Self.name)
        }
        if lastFetched.map({ Date().timeIntervalSince($0) > 180 }) ?? (failures >= 2) {
            problem = "Not reachable"
        }
        if failures < 3 {
            retry?.cancel()
            retry = Task {
                try? await Task.sleep(for: .seconds(10))
                guard !Task.isCancelled else { return }
                await load()
            }
        }
    }

    /// The minute last written to the archive. It starts at the history's
    /// last minute (both are written together), so a relaunch within the
    /// same minute does not write that minute again.
    private lazy var lastArchived: Date? = history.samples[Self.historyID]?.last
        .map { Date(timeIntervalSince1970: ($0.time.timeIntervalSince1970 / 60).rounded(.down) * 60) }

    /// The latest reading into this minute of the graph and the archive,
    /// unless it is too old to stand for it (the service unreachable).
    private func recordMinute(now: Date = Date()) {
        guard let status, problem == nil, let fetched = lastFetched, now.timeIntervalSince(fetched) < 180 else { return }
        archive(status, now: now)
        if history.record(room: status.room, target: status.target, isHeating: status.isHeating,
                          isEco: status.isEco || status.isAway, energyWh: 0, outdoor: nil, humidity: status.humidity,
                          isOn: status.isOn, isPresent: false, isFire: fireSince != nil, for: Self.historyID, at: now) {
            history.save()
        }
    }

    /// One line a minute in the minute archive, next to the heaters'.
    private func archive(_ status: Status, now: Date = Date()) {
        let minute = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.down) * 60)
        guard lastArchived != minute else { return }
        lastArchived = minute
        MinuteArchive.append(heater: Self.name, at: minute, values: [
            "room": String(format: "%.1f", status.room),
            "target": String(format: "%.1f", status.target),
            "heating": status.isHeating ? "1" : "0",
            "eco": status.isEco || status.isAway ? "1" : "0",
            "on": status.isOn ? "1" : "0",
            "room_humidity": status.humidity.map { String(format: "%.0f", $0) } ?? "",
            // The motion sensor, Auto-Away on or off: 1 someone seen
            // recently, 0 no one seen for a while.
            "nest_sensor": status.sensorSeesNoOne.map { $0 ? "0" : "1" } ?? "",
            // The phones, the same way: 1 someone home, 0 nobody; empty when
            // not read (phone away off) or the reading is stale. To compare
            // the two ways of telling whether anyone is home.
            "phones_home": phonesHomeField(now: now),
            "fire": fireSince == nil ? "0" : "1",
        ])
    }

    // MARK: - Fire

    /// The wood fire in the living room, told from how fast the room warms
    /// with the boiler off. The Netatmo station is optional, so the Nest's
    /// own temperature does it without one; with one, its main module does,
    /// being finer (0.1° steps) and quicker: the Nest only reports a change
    /// once the room moved about 0.5° (19.2/19.3, 19.7/19.8, 20.2/20.3…), and
    /// on 2026-11-28 it stayed at 19.7° for the fire's first 50 minutes while
    /// the Netatmo rose 0.9°.
    ///
    /// Lit, Netatmo: up 0.5° in about 30 minutes, the boiler off for the hour
    /// before. Over 3 days with the boiler off, the room never rose more than
    /// 0.3° in 30 minutes without a fire.
    /// Lit, Nest: up 0.9° (two of its steps) within an hour, the boiler off
    /// for the hour before that. Without a fire it never moved more than one
    /// step in an hour (2026-11-25 to 28).
    /// Out: the room below its warmest since by 0.5° (Netatmo) or 1° (Nest):
    /// the fire burned down; or the boiler heating again: the room fell to
    /// the target.
    private func noteFire() {
        let now = Date()
        let netatmo = netatmoLivingRoom()
        let nest = status.flatMap { status in
            problem == nil && lastFetched.map { now.timeIntervalSince($0) < 180 } == true ? status.room : nil
        }
        if fireSince != nil {
            for (sensor, temp) in [("Netatmo", netatmo?.temp), ("Nest", nest)] {
                guard let temp else { continue }
                firePeaks[sensor] = max(firePeaks[sensor] ?? temp, temp)
            }
            UserDefaults.standard.set(firePeaks, forKey: Self.firePeaksKey)
            if let temp = netatmo?.temp, let peak = firePeaks["Netatmo"], temp <= peak - 0.5 + 0.001 {
                setFire(nil, log: String(format: "fire out: living room %.1f°, 0.5° below its %.1f° (Netatmo)", temp, peak))
            } else if netatmo == nil, let temp = nest, let peak = firePeaks["Nest"], temp <= peak - 1 + 0.001 {
                setFire(nil, log: String(format: "fire out: living room %.1f°, 1° below its %.1f° (Nest)", temp, peak))
            }
            return
        }
        if let netatmo {
            let before = livingRoomTemps
                .filter { (25 * 60...45 * 60).contains(netatmo.at.timeIntervalSince($0.at)) }
                .min { abs(netatmo.at.timeIntervalSince($0.at) - 1800) < abs(netatmo.at.timeIntervalSince($1.at) - 1800) }
            guard let before, netatmo.temp - before.temp >= 0.5 - 0.001, boilerOff(for: 3600, before: netatmo.at) else { return }
            lightFire(netatmo: netatmo.temp, nest: nest,
                      log: String(format: "fire lit: living room up %.1f° to %.1f° in %ld min with the boiler off (Netatmo)",
                                  netatmo.temp - before.temp, netatmo.temp, Int(netatmo.at.timeIntervalSince(before.at) / 60)))
        } else if let nest {
            let hour = (history.samples[Self.historyID] ?? []).filter { now.timeIntervalSince($0.time) <= 3600 }
            guard let first = hour.first, now.timeIntervalSince(first.time) >= 45 * 60,
                  let low = hour.min(by: { $0.room < $1.room }), nest - low.room >= 0.9 - 0.001,
                  boilerOff(for: 7200, before: now) else { return }
            lightFire(netatmo: nil, nest: nest,
                      log: String(format: "fire lit: living room up %.1f° to %.1f° within the hour with the boiler off (Nest)",
                                  nest - low.room, nest))
        }
    }

    /// The Netatmo living room's latest temperature while recent, kept in
    /// `livingRoomTemps` (3 hours of history fetched first, so a relaunch
    /// need not wait 30 minutes).
    private func netatmoLivingRoom() -> (at: Date, temp: Double)? {
        guard let indoor, let temp = indoor.temperature,
              Date().timeIntervalSince(indoor.measuredAt) < NetatmoStation.maxAge else { return nil }
        if !livingRoomSeeded, let station = indoor.stationID {
            livingRoomSeeded = true
            Task {
                let past = await NetatmoStation.livingRoomTemperatures(stationID: station, hours: 3)
                let oldest = livingRoomTemps.first?.at ?? .distantFuture
                livingRoomTemps.insert(contentsOf: past.filter { $0.at < oldest }, at: 0)
                noteFire()
            }
        }
        if livingRoomTemps.last.map({ $0.at < indoor.measuredAt }) ?? true {
            livingRoomTemps.append((indoor.measuredAt, temp))
        }
        livingRoomTemps.removeAll { indoor.measuredAt.timeIntervalSince($0.at) > 3 * 3600 }
        return (indoor.measuredAt, temp)
    }

    private func lightFire(netatmo: Double?, nest: Double?, log: String) {
        firePeaks = [:]
        if let netatmo { firePeaks["Netatmo"] = netatmo }
        if let nest { firePeaks["Nest"] = nest }
        setFire(Date(), log: log)
    }

    /// Whether the boiler has not heated for `span` before `date`, as far as
    /// the minutes recorded tell: for the Netatmo, the 30-minute rise and the
    /// 30 minutes before it, when the room never rose more than 0.3° without a
    /// fire. A run under 5 minutes doesn't count: it can't warm the room, and
    /// on 2026-12-05 one (the boiler had just started when the heating was
    /// switched off by voice at 12:31) held back a fire lit at 12:45 until 14:28.
    private func boilerOff(for span: TimeInterval, before date: Date) -> Bool {
        guard status?.isHeating == false else { return false }
        // From 5 minutes earlier, so a run that began before the span is measured whole.
        let samples = (history.samples[Self.historyID] ?? []).filter { $0.time > date - span - 300 && $0.time <= date }
        guard samples.filter({ $0.time > date - span }).count >= 4 else { return false }
        var run = 0
        for sample in samples {
            run = sample.isHeating ? run + 1 : 0
            if run >= 5 { return false }
        }
        return true
    }

    private func setFire(_ since: Date?, log: String) {
        fireSince = since
        UserDefaults.standard.set(since, forKey: Self.fireSinceKey)
        UserDefaults.standard.set(firePeaks, forKey: Self.firePeaksKey)
        StatusLog().recordEvent(log, heater: Self.name)
    }

    private func phonesHomeField(now: Date) -> String {
        guard let phones, now.timeIntervalSince(phones.checkedAt) < 25 * 60 else { return "" }
        return phones.nobodyHome ? "0" : "1"
    }

    /// Whether No Longer Evil accepted it (callers that don't need it ignore it).
    @discardableResult
    private func command(_ path: String, _ body: [String: Any], log: String, by who: String = "you") async -> Bool {
        guard let deviceID else { return false }
        var ok = false
        do {
            let reply = try await request("thermostat/\(deviceID)/\(path)", body: body)
            ok = reply["success"] as? Bool == true
            StatusLog().recordEvent("nest \(log) (\(who)): \(ok ? "accepted" : "refused")", heater: Self.name)
            if !ok { problem = "Command refused" }
        } catch {
            StatusLog().recordEvent("nest \(log) (\(who)): no reply", heater: Self.name)
            problem = "Command not sent"
        }
        try? await Task.sleep(for: .seconds(3))
        await load()
        return ok
    }

    private func request(_ path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://nolongerevil.com/api/v1/" + path)!)
        request.timeoutInterval = 20
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw NestError.http(code) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw NestError.badReply }
        return object
    }

    /// The status reply holds the thermostat's buckets: `shared.<serial>`
    /// (temperatures, heating), `device.<serial>` (humidity, eco) and
    /// `structure.<id>` (away).
    /// `seen` is the shared bucket as far as earlier replies told it.
    /// No Longer Evil sometimes rebuilds that bucket from the thermostat's
    /// last partial update, which only carries what changed (2026-11-27
    /// 22:32: only the two temperatures; 2026-11-28 09:40: no target), and
    /// the thermostat resends the rest only as it changes. So each field
    /// missing from a reply keeps its last value, as the No Longer Evil app
    /// does.
    private static func parse(_ object: [String: Any], seen: inout [String: Any]) -> Status? {
        guard let state = object["state"] as? [String: Any] else { return nil }
        func bucket(_ prefix: String) -> [String: Any]? {
            state.first { $0.key.hasPrefix(prefix + ".") }.flatMap { ($0.value as? [String: Any])?["value"] as? [String: Any] }
        }
        guard let fresh = bucket("shared") else { return nil }
        seen.merge(fresh) { _, new in new }
        let shared = seen
        guard let room = (shared["current_temperature"] as? NSNumber)?.doubleValue else { return nil }
        let reportedTarget = (shared["target_temperature"] as? NSNumber)?.doubleValue
        let target = reportedTarget ?? 0
        let device = bucket("device")
        let eco = (device?["eco"] as? [String: Any])?["mode"] as? String
        // schedule.<serial>: days "0" (Monday) to "6", each a set of entries;
        // the "continuation" at midnight only carries the day before on.
        var schedule: [[(time: Int, temp: Double)]] = []
        if let days = bucket("schedule")?["days"] as? [String: Any] {
            schedule = (0..<7).map { index in
                ((days[String(index)] as? [String: Any]) ?? [:]).values
                    .compactMap { $0 as? [String: Any] }
                    .filter { $0["entry_type"] as? String == "setpoint" }
                    .compactMap { entry -> (time: Int, temp: Double)? in
                        guard let time = (entry["time"] as? NSNumber)?.intValue,
                              let temp = (entry["temp"] as? NSNumber)?.doubleValue else { return nil }
                        return (time, temp)
                    }
                    .sorted { $0.time < $1.time }
            }
        }
        let stamp = (state.first { $0.key.hasPrefix("device.") }?.value as? [String: Any])?["object_timestamp"] as? NSNumber
        // Only Nest's own Auto-Away counts: `auto_away` in shared, read-only,
        // 0 home, 2 away (No Longer Evil's docs), so above 0 is away. Away set
        // by hand (the No Longer Evil app writes `away` in the device bucket,
        // the API's /away the user bucket's) never reaches this Gen 2: tested
        // 2026-11-26, its screen kept 20° and no away, and the device flag
        // stayed set on the server after the app showed home again. The
        // thermostat has no away of its own on its menu either.
        //
        // The sensor's flag is set even while Auto-Away is switched off, and
        // the thermostat then does nothing with it (2026-11-27: auto_away 1,
        // target 20, eco "schedule"), so it only counts while Auto-Away is on.
        // Auto-Away only acts once Nest trusts its sensor ("ready").
        let autoAwayEnabled = device?["auto_away_enable"] as? Bool == true
            && (shared["auto_away_learning"] as? String).map { $0 == "ready" } ?? true
        let autoAway = autoAwayEnabled && ((shared["auto_away"] as? NSNumber)?.intValue ?? 0) > 0
        var status = Status(room: room,
                      humidity: (device?["current_humidity"] as? NSNumber)?.doubleValue,
                      target: (target * 2).rounded() / 2,
                      isOn: (shared["target_temperature_type"] as? String) != "off",
                      isHeating: shared["hvac_heater_state"] as? Bool == true,
                      isEco: eco.map { $0 != "schedule" } ?? false,
                      isAway: autoAway,
                      sensorSeesNoOne: (shared["auto_away"] as? NSNumber).map { $0.intValue > 0 },
                      reportedAt: stamp.map { Date(timeIntervalSince1970: $0.doubleValue) },
                      schedule: schedule,
                      reachesTargetAt: (device?["time_to_target"] as? NSNumber).flatMap { value in
                          // A Unix time, 0 when there is nothing to reach.
                          let date = Date(timeIntervalSince1970: value.doubleValue)
                          return value.doubleValue > 1_000_000_000 && date > Date() ? date : nil
                      },
                      leafThreshold: (device?["leaf_threshold_heat"] as? NSNumber)?.doubleValue,
                      ecoTemperature: ((device?["away_temperature_low"] as? NSNumber)?.doubleValue).map { ($0 * 2).rounded() / 2 } ?? 15,
                      signal: (device?["rssi"] as? NSNumber).map { value in
                          // Nest reports the strength without its sign.
                          let rssi = value.intValue
                          return rssi > 0 ? -rssi : rssi
                      },
                      autoAwayEnabled: autoAwayEnabled)
        if reportedTarget == nil {
            // Not known since the server lost it: what the program asks for
            // now, which is right unless someone set another target.
            guard let program = status.programTemperature() else { return nil }
            status.target = program
        }
        return status
    }
}

struct NestCard: View {
    @ObservedObject var nest: NestThermostat
    /// The heater cards' height, so all cards are the same size.
    var height: CGFloat = 0

    @State private var isFlipped = false
    @State private var daysBack = 0
    @State private var showsHumidity = false
    /// Shared with the heaters' cards: a click shows the total instead of today, on every card.
    @AppStorage("energyShowsTotal") private var energyShowsTotal = false
    /// The boiler on the archived days before `day`, read again once a day.
    @State private var archivedBoiler: (day: Date, minutes: Int, starts: Int, since: Date?)?

    private var status: NestThermostat.Status? { nest.status }
    private var isOn: Bool { status?.isOn == true }
    private var isHeating: Bool { status?.isHeating == true }
    /// Eco held by the card, or the thermostat's own Eco.
    private var isEco: Bool { nest.isEcoHeld || status?.isEco == true }
    private var samples: [TemperatureSample] { nest.history.samples[NestThermostat.historyID] ?? [] }

    var body: some View {
        front
            .frame(minHeight: max(height - 24, 0), alignment: .top)
            .padding(12)
            .opacity(isFlipped ? 0 : 1)
            .allowsHitTesting(!isFlipped)
            .overlay {
                back
                    .padding(12)
                    .opacity(isFlipped ? 1 : 0)
                    .allowsHitTesting(isFlipped)
                    .rotation3DEffect(.degrees(180), axis: (x: 0, y: 1, z: 0))
            }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(isHeating ? Color.orange.opacity(0.18) : Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(isHeating ? Color.orange.opacity(0.6) : isOn ? Color.orange.opacity(0.35) : Color.primary.opacity(0.08),
                              lineWidth: isHeating ? 1.5 : 1))
            .rotation3DEffect(.degrees(isFlipped ? 180 : 0), axis: (x: 0, y: 1, z: 0), perspective: 0.35)
            .animation(.easeOut(duration: 0.2), value: status)
    }

    private var front: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: isHeating ? "flame.fill" : "thermometer.medium")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isHeating ? Color.orange : Color.secondary)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(isHeating ? Color.orange.opacity(0.18) : Color.primary.opacity(0.06)))
                    .help("Nest thermostat (No Longer Evil): it drives the boiler, so it heats the whole house")
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        // On one line: there's room beside the icons, but the
                        // row would otherwise wrap "Living room" first.
                        Text(NestThermostat.name).font(.system(.body, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                        signalIcon
                        sensorIcon
                        fireIcon
                        awayIcon
                    }
                    HStack(spacing: 4) {
                        if status == nil, nest.problem == nil { ProgressView().controlSize(.mini) }
                        Text(subtitle)
                    }
                    .font(.caption)
                    .foregroundStyle(nest.problem == nil ? Color.secondary : Color.red)
                }
                Spacer()
                Toggle("Heating", isOn: Binding(get: { isOn }, set: { nest.setOn($0) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(.orange)
                    .disabled(status == nil)
                    .help("Heating on (following the target) or off")
            }

            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(alignment: .center, spacing: 6) {
                        // The Netatmo station, when there is one, is the room
                        // temperature shown (finer and quicker than the Nest's);
                        // the thermostat's own, which drives the boiler, comes
                        // small underneath.
                        Text((nest.netatmoRoom ?? status?.room).map { String(format: "%.1f°", $0) } ?? "–")
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .fixedSize()
                            .help(roomHelp)
                        VStack(alignment: .leading, spacing: 2) {
                            if let humidity = status?.humidity {
                                Label { Text(verbatim: "\(Int(humidity.rounded()))%") } icon: { Image(systemName: "humidity.fill") }
                                    .foregroundStyle(humidity > 60 ? Color.blue : humidity < 35 ? Color.orange : Color.secondary)
                                    .help("Humidity measured by the thermostat")
                            }
                            if let co2 = nest.co2 {
                                Label { Text(verbatim: String(co2)) } icon: { Image(systemName: "carbon.dioxide.cloud") }
                                    .foregroundStyle(CO2Level.color(co2))
                                    .help(co2Help(co2))
                            }
                        }
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .fixedSize()
                    }
                    Text(nest.netatmoRoom == nil ? "Room · thermostat"
                         : "Room · thermostat " + (status.map { String(format: "%.1f°", $0.room) } ?? "–"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .help(roomHelp)
                }
                Spacer()
                VStack(spacing: 2) {
                    HStack(spacing: 6) {
                        stepButton("minus", step: -0.5)
                        Text(status.map { Self.degrees($0.target) } ?? "–")
                            .font(.system(size: 17, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .frame(minWidth: 36)
                        stepButton("plus", step: 0.5)
                    }

                    HStack(spacing: 3) {
                        if status?.hasLeaf == true {
                            // As on the thermostat's own display.
                            Image(systemName: "leaf.fill")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(Color.green)
                                .help(String(format: "Nest's leaf: this target saves energy (below %.1f°, which Nest learned from your settings)",
                                             status?.leafThreshold ?? 19))
                        }
                        Text(targetCaption.text).font(.caption2).foregroundStyle(.secondary)
                            .monospacedDigit()
                            .help(targetCaption.help)
                    }
                }
                .opacity(isOn && !isEco ? 1 : 0.6)
            }

            // Any spare height goes above the strip, so the leaf stays right
            // above the graph button.
            Spacer(minLength: 0)
            if let status, !status.schedule.isEmpty {
                programStrip(status)
            } else {
                HStack { Spacer(); ecoButton }
            }
            HStack(spacing: 6) {
                boilerTodayRow
                Spacer()
                flipButton("chart.xyaxis.line", help: "Show the temperature graph")
            }
        }
    }

    private var back: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                // "Living room" is longer than the heaters' names: keep it on
                // one line and let the pickers sit closer instead.
                Text(NestThermostat.name).font(.system(.body, weight: .semibold))
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: 4)
                if samples.contains(where: { $0.deskHumidity != nil }) {
                    ScalePicker(showsHumidity: $showsHumidity)
                }
                DayPicker(daysBack: $daysBack, samples: samples)
            }
            TemperatureChart(samples: samples, daysBack: daysBack, showsHumidity: showsHumidity,
                             program: status?.program(on: TemperatureChart.day(daysBack).start) ?? [], chartHeight: 130)
            HStack {
                boilerRow(daysBack: daysBack)
                Spacer()
                flipButton("xmark", help: "Back to the controls")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The front's last line, as on the heaters' cards: the boiler today, or
    /// (a click switches every card) its total since HeaterBar started
    /// following the thermostat, from the minute archive.
    private var boilerTodayRow: some View {
        let today = Calendar.current.startOfDay(for: Date())
        let todayMinutes = nest.history.heatingMinutes(for: NestThermostat.historyID,
                                                       in: DateInterval(start: today, end: Date())) ?? 0
        let text: String, help: String
        if energyShowsTotal {
            if archivedBoiler?.day != today {
                let t = MinuteArchive.heatingTotals(heater: NestThermostat.name, before: today)
                DispatchQueue.main.async { archivedBoiler = (today, t.minutes, t.starts, t.since) }
            }
            let minutes = (archivedBoiler?.minutes ?? 0) + todayMinutes
            let starts = (archivedBoiler?.starts ?? 0) + boilerRuns(in: TemperatureChart.day(0)).count
            let since = archivedBoiler?.since.map { " since " + $0.formatted(date: .abbreviated, time: .omitted) } ?? ""
            text = "Total · boiler \(Self.duration(minutes)) · \(starts) starts"
            help = "Time the boiler heated and how often it started\(since)"
        } else {
            text = "Today · boiler \(Self.duration(todayMinutes))"
            help = "Time the boiler heated today"
        }
        return Button { energyShowsTotal.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: "flame").foregroundStyle(nest.status?.isHeating == true ? Color.orange : Color.secondary)
                Text(text).monospacedDigit().lineLimit(1)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .font(.caption2)
        .foregroundStyle(.secondary)
        .frame(height: 24)
        .help(help + ". Click to switch between today and the total.")
    }

    /// How long the boiler ran that day, from the minutes kept for the graph.
    private func boilerRow(daysBack: Int) -> some View {
        let minutes = nest.history.heatingMinutes(for: NestThermostat.historyID, in: TemperatureChart.day(daysBack))
        let time = minutes.map { $0 >= 60 ? String(format: "%dh%02d", $0 / 60, $0 % 60) : "\($0) min" } ?? "–"
        return Label("\(DayPicker.title(daysBack)) · boiler \(time)", systemImage: "flame")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .lineLimit(1)
            .frame(height: 24)
            .help("Time the boiler heated that day, counted since HeaterBar started following the thermostat")
    }

    /// Today's program as a strip (darker is warmer) with the boiler's runs
    /// under it and a mark at the present, then the next steps, the last run
    /// and the leaf button.
    private func programStrip(_ status: NestThermostat.Status) -> some View {
        let day = TemperatureChart.day(0)
        let steps = status.program(on: day.start)
        let temps = steps.map(\.temp)
        let low = temps.min() ?? 0, high = temps.max() ?? 0
        let runs = boilerRuns(in: day)
        let now = Date()
        let fraction = { (date: Date) in min(max(date.timeIntervalSince(day.start) / day.duration, 0), 1) }

        return VStack(alignment: .leading, spacing: 4) {
            Canvas { context, size in
                let stripHeight: CGFloat = 8
                // The program, one block per step.
                for (index, step) in steps.enumerated() {
                    let end = index + 1 < steps.count ? steps[index + 1].time : day.end
                    let x0 = fraction(step.time) * size.width, x1 = fraction(end) * size.width
                    let level = high > low ? (step.temp - low) / (high - low) : 0.5
                    context.fill(Path(CGRect(x: x0, y: 0, width: max(x1 - x0 - 1, 0.5), height: stripHeight)),
                                 with: .color(Color.orange.opacity(0.15 + 0.65 * level)))
                }
                // The boiler's runs so far.
                for run in runs {
                    let x0 = fraction(run.start) * size.width, x1 = fraction(run.end) * size.width
                    context.fill(Path(roundedRect: CGRect(x: x0, y: stripHeight + 2, width: max(x1 - x0, 1.5), height: 3), cornerRadius: 1),
                                 with: .color(Color.orange))
                }
                // Now.
                let x = fraction(now) * size.width
                context.fill(Path(roundedRect: CGRect(x: x - 1, y: -2, width: 2, height: stripHeight + 9), cornerRadius: 1),
                             with: .color(Color.primary.opacity(0.85)))
            }
            .frame(height: 13)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .help("Today's program, darker is warmer: " + steps.dropFirst()
                .map { $0.time.formatted(date: .omitted, time: .shortened) + " " + Self.degrees($0.temp) }
                .joined(separator: " · ") + ". The orange marks under it are the boiler's runs.")

            HStack(spacing: 0) {
                ForEach(["0", "6", "12", "18", "24"], id: \.self) { hour in
                    Text(hour)
                    if hour != "24" { Spacer(minLength: 0) }
                }
            }
            .font(.system(size: 8))
            .foregroundStyle(.tertiary)
            .padding(.top, -3)

            // The leaf beside the two lines, right above the graph button as
            // on the heaters' cards, without a row of its own.
            HStack(alignment: .bottom, spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(nextStepsText(status))
                    Text(lastRunText(runs, isHeating: status.isHeating))
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                Spacer(minLength: 0)
                ecoButton
            }
        }
    }

    /// "Next 22:30 → 19° · 07:00 → 20°".
    private func nextStepsText(_ status: NestThermostat.Status) -> String {
        let steps = status.upcomingSteps()
        guard !steps.isEmpty else { return "No change in the program" }
        let calendar = Calendar.current
        return "Next " + steps.map { step in
            let time = step.time.formatted(date: .omitted, time: .shortened)
            let when = calendar.isDateInToday(step.time) || calendar.isDateInTomorrow(step.time) ? time
                : step.time.formatted(.dateTime.weekday(.abbreviated)) + " " + time
            return "\(when) → \(Self.degrees(step.temp))"
        }.joined(separator: " · ")
    }

    /// "54h20" or "25 min".
    private static func duration(_ minutes: Int) -> String {
        minutes >= 60 ? String(format: "%dh%02d", minutes / 60, minutes % 60) : "\(minutes) min"
    }

    /// "Last ran 19:40–20:05 · 6 starts today", or "Running since 21:02 …".
    private func lastRunText(_ runs: [DateInterval], isHeating: Bool) -> String {
        guard let last = runs.last else { return "No boiler run today" }
        let time = { (date: Date) in date.formatted(date: .omitted, time: .shortened) }
        let starts = runs.count == 1 ? "1 start today" : "\(runs.count) starts today"
        if isHeating, Date().timeIntervalSince(last.end) < 180 {
            return "Running since \(time(last.start)) · \(starts)"
        }
        return "Last ran \(time(last.start))–\(time(last.end)) · \(starts)"
    }

    /// The boiler's runs within `interval`, from the minutes kept for the
    /// graph; a gap of more than 3 minutes in the readings ends a run.
    private func boilerRuns(in interval: DateInterval) -> [DateInterval] {
        var runs: [DateInterval] = []
        var previous: TemperatureSample?
        for sample in samples where interval.contains(sample.time) {
            let end = sample.time.addingTimeInterval(60)
            if sample.isHeating {
                if let last = runs.last, let previous, previous.isHeating,
                   sample.time.timeIntervalSince(previous.time) <= 180 {
                    runs[runs.count - 1] = DateInterval(start: last.start, end: end)
                } else {
                    runs.append(DateInterval(start: sample.time, end: end))
                }
            }
            previous = sample
        }
        return runs
    }

    private func co2Help(_ ppm: Int) -> String {
        let at = nest.indoor.map { " at " + $0.measuredAt.formatted(date: .omitted, time: .shortened) } ?? ""
        return "CO₂ in the living room: \(ppm) ppm, from the Netatmo station\(at). " + CO2Level.advice(ppm)
    }

    private var ecoButton: some View {
        Button { nest.setEco(!isEco) } label: {
            Image(systemName: isEco ? "leaf.fill" : "leaf")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(isEco ? Color.green : Color.secondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(isEco ? Color.green.opacity(0.15) : Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(status == nil || !isOn)
        .help(isEco ? "Eco on until the program's next step. Click to go back to the program now."
                    : "Eco: lower the target to the eco temperature (\(NestCardFormat.degrees(status?.ecoTemperature ?? 15))) until the program's next step")
    }

    private func flipButton(_ symbol: String, help: String) -> some View {
        Button { withAnimation(.spring(duration: 0.5, bounce: 0.15)) { isFlipped.toggle() } } label: {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    /// "Target", as on the heaters' cards (the program's next steps are under
    /// the strip), with until when the target holds in the help.
    private var targetCaption: (text: String, help: String) {
        let hint = "A change holds until the next change in the thermostat's schedule."
        guard let status, status.isOn, !isEco, let next = status.nextChange() else { return ("Target", hint) }
        let calendar = Calendar.current
        let time = next.date.formatted(date: .omitted, time: .shortened)
        let when = calendar.isDateInToday(next.date) ? time
            : calendar.isDateInTomorrow(next.date) ? "tomorrow \(time)"
            : next.date.formatted(.dateTime.weekday(.abbreviated)) + " " + time
        return ("Target", "This target holds until \(when), when the schedule sets \(Self.degrees(next.temp)). " + hint)
    }

    /// What the Nest's motion sensor says right now, whether or not
    /// Auto-Away is on (it then acts on nothing): someone seen, or no one
    /// seen for a while.
    @ViewBuilder private var sensorIcon: some View {
        if let status, nest.problem == nil, let seesNoOne = status.sensorSeesNoOne {
            Image(systemName: seesNoOne ? "person.slash" : "figure.stand")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.secondary)
                .frame(width: 12)
                .help(sensorHelp(seesNoOne: seesNoOne, autoAwayOn: status.autoAwayEnabled))
        }
    }

    private func sensorHelp(seesNoOne: Bool, autoAwayOn: Bool) -> String {
        var since = ""
        if let changed = nest.sensorChangedAt {
            since = " since " + changed.formatted(date: .omitted, time: .shortened)
        }
        let state = seesNoOne ? "Nest's motion sensor has seen no one for a while"
                              : "Nest's motion sensor has seen someone recently"
        return state + since + "." + (autoAwayOn ? " Auto-Away is on, so no one seen sends the Nest away." : "")
    }

    private var roomHelp: String {
        guard nest.netatmoRoom != nil else { return "Room temperature measured by the thermostat" }
        return "Room temperature from the Netatmo station's main module: in 0.1° steps and every few minutes, "
            + "where the thermostat only reports once the room moved about 0.5°. The thermostat's own "
            + "reading, underneath, is what it heats the house by (on average 0.4° above the Netatmo's)."
    }

    /// A wood fire in the fireplace, while one seems lit.
    @ViewBuilder private var fireIcon: some View {
        if let since = nest.fireSince {
            Image(systemName: "flame.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.orange)
                .frame(width: 12)
                .help("Fire in the fireplace since \(since.formatted(date: .omitted, time: .shortened)): "
                      + "the living room warmed fast with the boiler off (0.5° in 30 minutes on the Netatmo, "
                      + "or without one 0.9° within an hour on the Nest). It counts as out once the room is "
                      + "back below its warmest since (0.5° Netatmo, 1° Nest), or the boiler heats again.")
        }
    }

    /// Home or away. With the family's phones set up, the icon is a button
    /// that lets the phones send the Nest away and back; its help says who
    /// is home.
    @ViewBuilder private var awayIcon: some View {
        if let status, nest.problem == nil {
            let away = status.isAway || nest.isPhoneAway || nest.isAwayHeld
            let icon = Image(systemName: away ? "figure.walk.departure" : "house.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(away ? Color.orange : nest.phoneAwayActive ? Color.accentColor : Color.secondary)
            // With Auto-Away on, the thermostat manages home and away itself,
            // so there's no phone away to switch.
            if FamilyPhones.isConfigured, !status.autoAwayEnabled {
                Button { nest.setFollowsPhones(!nest.followsPhones) } label: {
                    icon.frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(awayHelp(status))
            } else {
                icon.help(awayHelp(status))
            }
        }
    }

    private func awayHelp(_ status: NestThermostat.Status) -> String {
        var lines: [String] = []
        if status.autoAwayEnabled {
            lines.append(status.isAway ? "Away: Nest's Auto-Away saw no one for a while, so it holds the eco temperature."
                                       : "Home: Nest follows its program.")
            lines.append("Nest's Auto-Away is on: the thermostat goes away by itself when its motion sensor sees no one for a while, and back when it sees someone.")
            return lines.joined(separator: "\n")
        }
        if let phones = nest.phones {
            lines.append(phones.home.isEmpty ? "Nobody at home." : "At home: " + phones.home.joined(separator: ", ") + ".")
            if !phones.home.isEmpty, !phones.away.isEmpty {
                lines.append("Out: " + phones.away.map { person in
                    person.who + (person.lastSeen.map { last in
                        " (last on the Wi-Fi " + (Calendar.current.isDateInToday(last)
                            ? last.formatted(date: .omitted, time: .shortened)
                            : last.formatted(.dateTime.weekday(.abbreviated).hour().minute())) + ")"
                    } ?? "")
                }.joined(separator: ", ") + ".")
            }
            lines.append("From the family's phones on the Wi-Fi, checked "
                         + phones.checkedAt.formatted(date: .omitted, time: .shortened) + ".")
        } else if FamilyPhones.isConfigured {
            lines.append(nest.followsPhones ? "Who is home: not known yet (the presence service on this Mac isn't answering)."
                                            : "Who is home is only checked while phone away is on.")
        }
        let eco = Self.degrees(status.ecoTemperature)
        lines.append(nest.isAwayHeld ? "Away: heating was switched off from another app (Alexa, …), so the Nest holds \(eco) until it is switched on again (\"allume le chauffage du salon\"), a target is set, or everybody leaves and comes back."
                     : nest.isPhoneAway ? "Away: no family phone is on the Wi-Fi, so the Nest holds \(eco) until one is back."
                     : "Home: Nest follows its program.")
        if FamilyPhones.isConfigured {
            lines.append(nest.followsPhones
                ? "Phone away is on: as soon as no family phone is on the Wi-Fi, the Nest goes to \(eco), and back to its program as soon as one is back. Click to switch it off."
                : "Phone away is off. Click to switch it on: as soon as no family phone is on the Wi-Fi, the Nest goes to \(eco), and back to its program as soon as one is back.")
        }
        return lines.joined(separator: "\n")
    }

    @ViewBuilder private var signalIcon: some View {
        if nest.problem != nil {
            Image(systemName: "wifi.slash")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .help("No answer from No Longer Evil")
        } else if let dBm = status?.signal {
            // The same bars as the heaters': −55 dBm or better is full.
            let bars: Double = dBm >= -55 ? 1 : dBm >= -67 ? 0.66 : dBm >= -75 ? 0.33 : 0
            let quality = dBm >= -55 ? "excellent" : dBm >= -67 ? "good" : dBm >= -75 ? "fair" : "weak"
            let seen = status?.reportedAt.map { " · last check-in " + $0.formatted(date: .omitted, time: .shortened) } ?? ""
            Image(systemName: "wifi", variableValue: bars)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(bars == 0 ? Color.red : Color.secondary)
                .help("Wi-Fi signal \(dBm) dBm (\(quality))\(seen)")
        }
    }

    private var subtitle: String {
        if let problem = nest.problem { return problem }
        guard let status else { return "Connecting…" }
        var parts = [status.isOn ? (status.isHeating ? "Boiler heating" : "Idle") : "Off"]
        if status.isHeating, let at = status.reachesTargetAt {
            let minutes = max(1, Int(at.timeIntervalSinceNow / 60))
            parts = ["\(Self.degrees(status.target)) in " + (minutes >= 60 ? String(format: "%dh%02d", minutes / 60, minutes % 60) : "\(minutes) min")]
        }
        if nest.isEcoHeld || status.isEco { parts.append("Eco") }
        return parts.joined(separator: " · ")
    }

    private static func degrees(_ value: Double) -> String { NestCardFormat.degrees(value) }

    private func stepButton(_ symbol: String, step: Double) -> some View {
        let target = status?.target
        let limit = step < 0 ? NestThermostat.targetRange.lowerBound : NestThermostat.targetRange.upperBound
        return Button { nest.adjustTarget(by: step) } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .bold))
                .frame(width: 26, height: 26)
                .background(Circle().fill(Color.primary.opacity(0.08)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(target == nil || target == limit || !isOn || isEco)
        .help(step < 0 ? "Lower the target by 0.5°" : "Raise the target by 0.5°")
    }
}

enum NestCardFormat {
    /// "21°" or "20.5°".
    static func degrees(_ value: Double) -> String {
        value.truncatingRemainder(dividingBy: 1) == 0 ? String(format: "%.0f°", value) : String(format: "%.1f°", value)
    }
}

enum NestError: Error, CustomStringConvertible {
    case http(Int), badReply

    var description: String {
        switch self {
        case .http(429): return "HTTP 429, too many requests"
        case .http(let code): return "HTTP \(code)"
        case .badReply: return "unreadable reply"
        }
    }
}
