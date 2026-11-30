import Combine
import Foundation

/// HeaterBar's AppLink API (AppLink.swift), for the other apps on this Mac (CommandBridge, …).
///
///   get HeaterBar              the heaters, the Nest, the bedroom and outdoor readings
///   do  HeaterBar set_power    {"heater": "Office", "on": true}       (name or id; answers once the heater accepted)
///   do  HeaterBar set_target   {"heater": "Office", "target": 20}    (5–37 °C)
///   The Nest is the heater "Living room" (or "nest"): set_power / set_target too (9–32 °C, halves allowed).
///   Its set_power off is away, not off: the eco temperature (15°) held across the schedule's steps until
///   set_power on, which goes back to the program. The house never gets cold, and the program comes back.
///
///   event heating              {"heater": "Living room", "heating": true, "room_temperature", "target"}
///                              when the Nest's boiler starts (true) or stops (false) heating
///
/// Actions switch real devices at once; whether to confirm with a person first is the caller's choice.
@MainActor
final class HeaterAPI {
    private let store: HeaterStore
    private let nest: NestThermostat?
    private var nestWatch: AnyCancellable?
    private var nestHeating: Bool?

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
    }

    private func state() -> [String: Any] {
        let heaters: [[String: Any]] = store.heaters.map { h in
            ["id": h.id, "name": h.name, "model": h.model,
             "on": h.isOn ?? NSNull(), "target": h.target ?? NSNull(),
             "room_temperature": (store.desk(for: h)?.temperature ?? h.roomTemperature) ?? NSNull(),
             "heating": h.isHeating, "mode": h.mode.map { "\($0)" } ?? NSNull(),
             "stale": h.isStale, "problem": h.problem ?? NSNull()]
        }
        var j: [String: Any] = ["heaters": heaters,
                                "target_range": [HeaterStore.targetRange.lowerBound, HeaterStore.targetRange.upperBound]]
        if let s = nest?.status {
            j["nest"] = ["name": NestThermostat.name, "room_temperature": s.room, "target": s.target, "on": s.isOn,
                         "target_range": [NestThermostat.targetRange.lowerBound, NestThermostat.targetRange.upperBound],
                         "heating": s.isHeating, "eco": s.isEco, "away": s.isAway || nest?.isPhoneAway == true || nest?.isAwayHeld == true,
                         "away_held": nest?.isAwayHeld == true, "eco_temperature": s.ecoTemperature,
                         "humidity": orNull(s.humidity)]
        }
        if let b = store.bedroom, let t = b.temperature {
            j["bedroom"] = ["name": b.name, "temperature": t, "humidity": orNull(b.humidity)]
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
        default:
            reply(.failed("unknown action \(action): use set_power or set_target"))
        }
    }

    private func orNull(_ v: Any?) -> Any { v ?? NSNull() }

    private func perform(_ action: String, _ args: [String: Any], _ reply: @escaping @MainActor (AppLink.Response) -> Void) {
        let key = args["heater"] as? String ?? ""
        if let nest, key.lowercased() == NestThermostat.name.lowercased() || key.lowercased() == "nest" {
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
        default:
            reply(.failed("unknown action \(action): use set_power or set_target"))
        }
    }
}
