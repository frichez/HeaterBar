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
        var isAway: Bool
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
    @Published private(set) var problem: String?
    /// The Netatmo station's living-room reading (its CO₂), set by the store.
    @Published var indoor: NetatmoStation.Indoor?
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
    private var lastFetched: Date?
    /// A setpoint just sent, shown until the thermostat reports it back.
    private var pendingTarget: (value: Double, until: Date)?
    private var targetSend: Task<Void, Never>?

    /// Nil when no API key is saved on this Mac.
    init?() {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/nle/api_key")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        key = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.hasPrefix("nle_") else { return nil }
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
    }

    func refresh() {
        Task { await load() }
    }

    /// The target in 0.5° steps, sent once the clicks stop, so three quick
    /// clicks make one change on the thermostat.
    func adjustTarget(by step: Double) {
        guard let current = status?.target else { return }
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
        status?.isOn = isOn
        if !isOn { status?.isHeating = false }
        Task { await command("mode", ["mode": isOn ? "heat" : "off"], log: isOn ? "heat on" : "heat off") }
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
            guard var next = Self.parse(object) else { problem = "Unexpected reply"; return }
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
                }
            }
            status = next
            problem = nil
            lastFetched = Date()
            // Eco ends at the program's next step, or when someone sets
            // another target (on the thermostat, say).
            if let until = ecoUntil, Date() >= until || (pendingTarget == nil && next.target != next.ecoTemperature) {
                setEcoUntil(nil)
            }
            recordMinute()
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
                          isOn: status.isOn, isPresent: false, for: Self.historyID, at: now) {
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
            "co2": co2.map(String.init) ?? "",
        ])
    }

    private func command(_ path: String, _ body: [String: Any], log: String) async {
        guard let deviceID else { return }
        do {
            let reply = try await request("thermostat/\(deviceID)/\(path)", body: body)
            let ok = reply["success"] as? Bool == true
            StatusLog().recordEvent("nest \(log) (you): \(ok ? "accepted" : "refused")", heater: Self.name)
            if !ok { problem = "Command refused" }
        } catch {
            StatusLog().recordEvent("nest \(log) (you): no reply", heater: Self.name)
            problem = "Command not sent"
        }
        try? await Task.sleep(for: .seconds(3))
        await load()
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
    private static func parse(_ object: [String: Any]) -> Status? {
        guard let state = object["state"] as? [String: Any] else { return nil }
        func bucket(_ prefix: String) -> [String: Any]? {
            state.first { $0.key.hasPrefix(prefix + ".") }.flatMap { ($0.value as? [String: Any])?["value"] as? [String: Any] }
        }
        guard let shared = bucket("shared"),
              let room = (shared["current_temperature"] as? NSNumber)?.doubleValue,
              let target = (shared["target_temperature"] as? NSNumber)?.doubleValue else { return nil }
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
        return Status(room: room,
                      humidity: (device?["current_humidity"] as? NSNumber)?.doubleValue,
                      target: (target * 2).rounded() / 2,
                      isOn: (shared["target_temperature_type"] as? String) != "off",
                      isHeating: shared["hvac_heater_state"] as? Bool == true,
                      isEco: eco.map { $0 != "schedule" } ?? false,
                      isAway: bucket("structure")?["away"] as? Bool == true,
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
                      })
    }
}

struct NestCard: View {
    @ObservedObject var nest: NestThermostat
    /// The heater cards' height, so all cards are the same size.
    var height: CGFloat = 0

    @State private var isFlipped = false
    @State private var daysBack = 0
    @State private var showsHumidity = false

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
                        Text(NestThermostat.name).font(.system(.body, weight: .semibold))
                        signalIcon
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
                        Text(status.map { String(format: "%.1f°", $0.room) } ?? "–")
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                            .fixedSize()
                        VStack(alignment: .leading, spacing: 2) {
                            if let humidity = status?.humidity {
                                Label("\(Int(humidity.rounded()))%", systemImage: "humidity.fill")
                                    .foregroundStyle(humidity > 60 ? Color.blue : humidity < 35 ? Color.orange : Color.secondary)
                                    .help("Humidity measured by the thermostat")
                            }
                            if let co2 = nest.co2 {
                                Label("\(co2)", systemImage: "carbon.dioxide.cloud")
                                    .foregroundStyle(co2 > 1200 ? Color.red : co2 > 800 ? Color.orange : Color.secondary)
                                    .help(co2Help(co2))
                            }
                        }
                        .font(.caption2.weight(.medium))
                        .monospacedDigit()
                        .fixedSize()
                    }
                    Text("Room · thermostat").font(.caption2).foregroundStyle(.secondary)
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
                boilerRow(daysBack: 0)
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
        let advice = ppm > 1200 ? "Stale air: open a window for a few minutes."
            : ppm > 800 ? "The air is getting stale: airing soon would help."
            : "Fresh air."
        let at = nest.indoor.map { " at " + $0.measuredAt.formatted(date: .omitted, time: .shortened) } ?? ""
        return "CO₂ in the living room: \(ppm) ppm, from the Netatmo station\(at). \(advice) "
            + "Below 800 ppm is fresh, above 1,200 ppm the room needs airing."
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
