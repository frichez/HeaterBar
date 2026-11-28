import Foundation

/// "Alexa, température…" / "Alexa, chauffage…" through AlexaBridge (AlexaLink.swift). Without AlexaBridge, nothing.
/// Temperatures are read-only. A heater command (Philips heaters only, not the Nest) is repeated back first and
/// only done after "Alexa, chauffage oui" within a minute: it switches a real device.
@MainActor
final class HeaterVoice {
    private let store: HeaterStore
    private let nest: NestThermostat?
    private var pending: (what: String, expires: Date, run: () -> Void)?

    /// Heater or sensor names (as HeaterBar shows them) -> what is said and heard in French.
    private static let rooms: [(name: String, spoken: String, of: String, heard: [String])] = [
        ("Office", "bureau", "du bureau", ["bureau"]),
        ("Bathroom", "salle de bain", "de la salle de bain", ["salle de bain", "salle de bains", "salle d'eau"]),
        (NestThermostat.name, "salon", "du salon", ["salon", "sejour", "living"]),
        ("bedroom", "chambre", "de la chambre", ["chambre"]),
        ("outdoor", "dehors", "dehors", ["dehors", "exterieur"]),
    ]

    init(store: HeaterStore, nest: NestThermostat?) { self.store = store; self.nest = nest }

    func answer(_ text: String) -> String {
        // One word matches the start of a heard word ("allum" -> "allume"); several words match as they are.
        let heard = text.split(separator: " ").map(String.init)
        let has = { (words: [String]) in
            words.contains { w in w.contains(" ") ? text.contains(w) : heard.contains { $0.hasPrefix(w) } }
        }
        if let p = pending, Date() > p.expires { pending = nil }
        if has(["oui", "confirm", "d'accord", "vas y", "ok"]), let p = pending {
            pending = nil
            p.run()
            return "D'accord : \(p.what)."
        }
        if has(["non", "annule", "laisse"]), pending != nil { pending = nil; return "Annulé, je ne change rien." }
        if has(["oui", "confirm"]) && pending == nil { return "Il n'y a rien à confirmer." }

        let room = Self.rooms.first { r in has(r.heard) }
        let heater = room.flatMap { r in store.heaters.first { $0.name == r.name } }
        let on = has(["allum", "demarr", "mets en marche", "en route"])
        let off = has(["etein", "arret", "coupe", "stop"])
        let degrees = Self.number(in: text)

        if on || off || (degrees != nil && text.contains("chauffage")) {
            if let room, heater == nil, room.name != "Office", room.name != "Bathroom" {
                return "Je ne commande que les chauffages du bureau et de la salle de bain."
            }
            guard let heater else {
                let names = store.heaters.compactMap { h in Self.rooms.first { $0.name == h.name }?.spoken }
                return "Pour quel chauffage ? " + (names.isEmpty ? "Je ne vois aucun chauffage." : "Dites par exemple : chauffage \(names[0]) allumé.")
            }
            let r = room!.of, id = heater.id
            if let t = degrees, !on, !off {
                guard HeaterStore.targetRange.contains(t) else { return "La consigne doit être entre 5 et 37 degrés." }
                return ask("chauffage \(r) à \(t) degrés") { [store] in store.setTarget(t, for: id, reason: "Alexa") }
            }
            let at = on ? degrees.flatMap { HeaterStore.targetRange.contains($0) ? " à \($0) degrés" : nil } ?? "" : ""
            return ask("chauffage \(r) \(on ? "allumé" : "éteint")\(at)") { [store] in
                store.setPower(on, for: id, reason: "Alexa") { ok in
                    if !ok { AlexaLink.say("Le chauffage \(r) n'a pas répondu.") }
                }
                if on, let t = degrees, HeaterStore.targetRange.contains(t) { store.setTarget(t, for: id, reason: "Alexa") }
            }
        }
        return temperatures(only: room?.name)
    }

    private func ask(_ what: String, run: @escaping () -> Void) -> String {
        pending = (what, Date().addingTimeInterval(60), run)
        return "\(what.prefix(1).uppercased() + what.dropFirst()) ? Pour confirmer, dites : Alexa, chauffage oui."
    }

    /// "Salon 20,5 degrés, consigne 20. Bureau 16,7 degrés, éteint. … Dehors 5 degrés."
    private func temperatures(only: String?) -> String {
        var parts: [String] = []
        for r in Self.rooms where only == nil || only == r.name {
            let label = r.spoken.prefix(1).uppercased() + r.spoken.dropFirst()
            switch r.name {
            case NestThermostat.name:
                guard let s = nest?.status else { continue }
                parts.append("\(label) \(Self.deg(s.room))" + (s.isOn ? ", consigne \(Self.num(s.target))" + (s.isHeating ? ", il chauffe" : "") : ", éteint"))
            case "bedroom":
                guard let t = store.bedroom?.temperature else { continue }
                parts.append("\(label) \(Self.deg(t))")
            case "outdoor":
                guard let t = store.outdoor?.temperature else { continue }
                parts.append("\(label) \(Self.deg(t))")
            default:
                guard let h = store.heaters.first(where: { $0.name == r.name }) else { continue }
                let t = store.desk(for: h)?.temperature ?? h.roomTemperature
                let state = h.isStale || h.isOn == nil ? "injoignable"
                    : h.isOn! ? "allumé" + (h.target.map { ", consigne \($0)" } ?? "") + (h.isHeating ? ", il chauffe" : "") : "éteint"
                parts.append("\(label) " + (t.map(Self.deg) ?? "température inconnue") + ", chauffage \(state)")
            }
        }
        if parts.isEmpty { return only == nil ? "HeaterBar n'a pas encore de mesure." : "Je n'ai pas de mesure pour cette pièce." }
        return parts.joined(separator: ". ") + "."
    }

    private static func num(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        return r == r.rounded() ? "\(Int(r))" : String(format: "%.1f", r).replacingOccurrences(of: ".", with: ",")
    }
    private static func deg(_ v: Double) -> String { "\(num(v)) degrés" }

    /// "20", "a 20 degres" or "vingt et un" -> 20 / 21.
    private static func number(in text: String) -> Int? {
        if let r = text.range(of: #"\b\d{1,2}\b"#, options: .regularExpression) { return Int(text[r]) }
        let units = ["un": 1, "deux": 2, "trois": 3, "quatre": 4, "cinq": 5, "six": 6, "sept": 7, "huit": 8, "neuf": 9]
        let teens = ["dix": 10, "onze": 11, "douze": 12, "treize": 13, "quatorze": 14, "quinze": 15, "seize": 16,
                     "dix sept": 17, "dix huit": 18, "dix neuf": 19]
        let w = " " + text + " "
        for (word, v) in teens.sorted(by: { $0.key.count > $1.key.count }) where w.contains(" \(word) ") { return v }
        for (tens, base) in [("trente", 30), ("vingt", 20)] where w.contains(" \(tens)") {
            for (u, n) in units where w.contains(" \(tens) et \(u) ") || w.contains(" \(tens) \(u) ") { return base + n }
            return base
        }
        for (u, n) in units where n >= 5 && w.contains(" \(u) degre") { return n }
        return nil
    }
}
