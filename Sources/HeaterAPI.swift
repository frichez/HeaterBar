import Combine
import Foundation

/// HeaterBar's AppLink API (AppLink.swift), for the other apps on this Mac (CommandBridge, …).
///
///   get HeaterBar              the heaters, the Nest, the bedroom and outdoor readings
///   do  HeaterBar set_power    {"heater": "Office", "on": true}       (name or id; answers once the heater accepted)
///   do  HeaterBar set_target   {"heater": "Office", "target": 20}    (5–37 °C)
///   do  HeaterBar set_eco      {"heater": "Office", "on": true, "by": "CommandBridge"}
///                              eco until "on": false. A Philips heater: its Eco setting (the leaf menu: lower
///                              1°/2° or switch off), then put back. The Nest: its eco temperature held across the
///                              schedule's steps, then back to the program. The answer adds {"done": what happened}.
///   The living room's Nest is the heater "Living room" (state key living_room): set_power / set_target too
///   (9–32 °C, halves allowed).
///   Its set_power off is away, not off: the eco temperature (15°) held across the schedule's steps until
///   set_power on, which goes back to the program. The house never gets cold, and the program comes back.
///
///   event heating              {"heater": "Living room", "heating": true, "room_temperature", "target"}
///                              when the Nest's boiler starts (true) or stops (false) heating
///   event air                  {"room": "living room" | "bedroom", "co2": 1530, "high": true}
///                              Netatmo CO2 reaching 1500 ppm (high) or back under 1000 (not high)
///   event fire                 {"fire": true, "room_temperature": 21.3}   a wood fire noticed lit (true) or out (false)
///   event power                {"heater": "Bathroom", "on": true, "by": "heater", "reason": null, "room_temperature": 18}
///                              a Philips heater reporting it switched on or off. by: "heater" (its button or the
///                              Philips app), "timer" (its timer ran out) or "HeaterBar" (reason: "you" in the
///                              panel, "AppLink", "auto-off: …", Eco when away, …)
///   event frost                {"frost": true, "temperature": -0.4}
///                              outside reaching 0° (frost) or back to 1° (not frost)
///   None of these is sent at launch: only changes.
///
/// Actions switch real devices at once; whether to confirm with a person first is the caller's choice.
@MainActor
final class HeaterAPI {
    private let store: HeaterStore
    private let nest: NestThermostat?
    private var nestWatch: AnyCancellable?
    private var nestHeating: Bool?
    private var watches: [AnyCancellable] = []
    private var airHigh: [String: Bool] = [:], frost: Bool?

    /// CO2 in ppm: the air needs renewing from `airBad`, and is fine again under `airGood`.
    static let airBad = 1500, airGood = 1000

    init(store: HeaterStore, nest: NestThermostat?) { self.store = store; self.nest = nest }

    /// AppLink keeps the handlers, and with them this object, for the life of the app.
    func start() {
        AppLink.serve(get: { [self] _ in state() }, perform: { [self] action, args, reply in perform(action, args, reply) })
        // The Nest's boiler starting or stopping, from its status (read once a minute). Not at launch: only changes.
        nestWatch = nest?.$status.sink { [weak self] status in
            guard let self, let s = status else { return }
            defer { nestHeating = s.isHeating }
            guard let before = nestHeating, before != s.isHeating else { return }
            AppLink.send(event: "heating", ["heater": NestThermostat.name, "heating": s.isHeating,
                                            "room_temperature": s.room, "target": s.target])
        }
        watchReadings()
        store.onPowerChange = { [weak self] c in
            let room = self.flatMap { api in api.store.heaters.first { $0.name == c.heater }.flatMap {
                api.store.desk(for: $0)?.temperature ?? $0.roomTemperature } }
            AppLink.send(event: "power", ["heater": c.heater, "on": c.isOn, "by": c.by.rawValue,
                                          "reason": c.reason ?? NSNull(), "room_temperature": room ?? NSNull()])
        }
    }

    /// The air, fire and frost events, from the readings HeaterBar already gets (Netatmo every 10 minutes).
    private func watchReadings() {
        store.$bedroom.sink { [weak self] b in self?.air("bedroom", b?.co2) }.store(in: &watches)
        nest?.$indoor.sink { [weak self] i in self?.air("living room", i?.co2) }.store(in: &watches)
        nest?.$fireSince.map { $0 != nil }.removeDuplicates().dropFirst().sink { [weak self] lit in
            AppLink.send(event: "fire", ["fire": lit,
                                         "room_temperature": self?.nest?.indoor?.temperature ?? self?.nest?.status?.room ?? NSNull()])
        }.store(in: &watches)
        store.$outdoor.sink { [weak self] o in
            guard let self, let t = o?.temperature else { return }
            guard let was = frost else { frost = t <= 0; return }
            let now = was ? t < 1 : t <= 0
            guard now != was else { return }
            frost = now
            AppLink.send(event: "frost", ["frost": now, "temperature": t])
        }.store(in: &watches)
    }

    private func air(_ room: String, _ co2: Int?) {
        guard let co2 else { return }
        guard let was = airHigh[room] else { airHigh[room] = co2 >= Self.airBad; return }
        let now = was ? co2 >= Self.airGood : co2 >= Self.airBad
        guard now != was else { return }
        airHigh[room] = now
        AppLink.send(event: "air", ["room": room, "co2": co2, "high": now])
    }

    private func state() -> [String: Any] {
        let heaters: [[String: Any]] = store.heaters.map { h in
            ["id": h.id, "name": h.name, "model": h.model,
             "on": h.isOn ?? NSNull(), "target": h.target ?? NSNull(),
             "room_temperature": (store.desk(for: h)?.temperature ?? h.roomTemperature) ?? NSNull(),
             "heating": h.isHeating, "mode": h.mode.map { "\($0)" } ?? NSNull(),
             "humidity": orNull(store.desk(for: h)?.humidity),
             "eco": store.isEcoActive(h.id), "eco_held": store.ecoRequested.contains(h.id),
             "stale": h.isStale, "problem": h.problem ?? NSNull()]
        }
        var j: [String: Any] = ["heaters": heaters,
                                "target_range": [HeaterStore.targetRange.lowerBound, HeaterStore.targetRange.upperBound]]
        if let s = nest?.status {
            j["living_room"] = ["name": NestThermostat.name, "room_temperature": s.room, "target": s.target, "on": s.isOn,
                         "target_range": [NestThermostat.targetRange.lowerBound, NestThermostat.targetRange.upperBound],
                         "heating": s.isHeating,
                         // At the eco temperature for any reason; eco_held: by set_eco, until set_eco off.
                         "eco": s.isEco || s.isAway || nest?.isEcoHeld == true || nest?.isPhoneAway == true || nest?.isAwayHeld == true,
                         "eco_held": nest?.isPhoneAway == true, "away_held": nest?.isAwayHeld == true,
                         "humidity": orNull(s.humidity),
                         // CO2 in ppm from the Netatmo main module, in the living room, while recent.
                         "co2": orNull(nest?.indoor.flatMap { Date().timeIntervalSince($0.measuredAt) < NetatmoStation.maxAge ? $0.co2 : nil })]
        }
        if let b = store.bedroom, let t = b.temperature {
            j["bedroom"] = ["name": b.name, "temperature": t, "humidity": orNull(b.humidity), "co2": orNull(b.co2)]
        }
        if let o = store.outdoor { j["outdoor"] = ["temperature": o.temperature, "humidity": orNull(o.humidity)] }
        return j
    }

    private func performNest(_ nest: NestThermostat, _ action: String, _ args: [String: Any],
                             _ reply: @escaping @MainActor (AppLink.Response) -> Void) {
        let range = NestThermostat.targetRange
        switch action {
        case "set_power":
            guard let on = args["on"] as? Bool else { return reply(.failed("set_power needs \"on\": true or false")) }
            Task {
                let ok = on ? await nest.resumeProgram(by: "AppLink") : await nest.holdAway(by: "AppLink")
                reply(ok ? .ok(state()) : .failed("the Nest did not accept the command"))
            }
        case "set_target":
            guard let t = (args["target"] as? NSNumber)?.doubleValue, range.contains(t) else {
                return reply(.failed("set_target needs \"target\" between \(Int(range.lowerBound)) and \(Int(range.upperBound))"))
            }
            Task { reply(await nest.setTarget(t, by: "AppLink") ? .ok(state()) : .failed("the Nest did not accept the command")) }
        case "set_eco":
            guard let on = args["on"] as? Bool else { return reply(.failed("set_eco needs \"on\": true or false")) }
            let done = nest.setEcoHeld(on, by: args["by"] as? String ?? "AppLink")
            reply(.ok(state().merging(["done": done]) { $1 }))
        default:
            reply(.failed("unknown action \(action): use set_power, set_target or set_eco"))
        }
    }

    private func orNull(_ v: Any?) -> Any { v ?? NSNull() }

    private func perform(_ action: String, _ args: [String: Any], _ reply: @escaping @MainActor (AppLink.Response) -> Void) {
        let key = args["heater"] as? String ?? ""
        if let nest, key.lowercased() == NestThermostat.name.lowercased() {
            return performNest(nest, action, args, reply)
        }
        guard let heater = store.heaters.first(where: { $0.id == key || $0.name.lowercased() == key.lowercased() }) else {
            return reply(.failed("no heater \"\(key)\": use one of " + store.heaters.map(\.name).joined(separator: ", ")))
        }
        let done: (Bool) -> Void = { [self] ok in
            Task { @MainActor in reply(ok ? .ok(state()) : .failed("\(heater.name) did not accept the command")) }
        }
        switch action {
        case "set_power":
            guard let on = args["on"] as? Bool else { return reply(.failed("set_power needs \"on\": true or false")) }
            store.setPower(on, for: heater.id, reason: "AppLink", completion: done)
        case "set_target":
            guard let t = args["target"] as? Int, HeaterStore.targetRange.contains(t) else {
                return reply(.failed("set_target needs \"target\" between \(HeaterStore.targetRange.lowerBound) and \(HeaterStore.targetRange.upperBound)"))
            }
            store.setTarget(t, for: heater.id, reason: "AppLink", completion: done)
        case "set_eco":
            guard let on = args["on"] as? Bool else { return reply(.failed("set_eco needs \"on\": true or false")) }
            let result = store.setEcoRequested(on, for: heater.id, by: args["by"] as? String ?? "AppLink")
            reply(.ok(state().merging(["done": result]) { $1 }))
        default:
            reply(.failed("unknown action \(action): use set_power, set_target or set_eco"))
        }
    }
}
