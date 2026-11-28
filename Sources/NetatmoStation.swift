import Foundation
import SwiftUI

/// The Netatmo weather station, from Netatmo's cloud API (the station has no
/// local one): its outdoor module sits sheltered at the house, so it beats the
/// weather model for the outdoor temperature and humidity; its main module
/// gives the living room's CO₂, and an extra indoor module the bedroom's.
///
/// The keys live in ~/.config/netatmo/credentials.json, shared with
/// ~/Projects/netatmo/netatmo.py: {"client_id", "client_secret",
/// "refresh_token"}, plus the "access_token" and "expires_at" either of them
/// last got. Netatmo may hand out a new refresh token on each refresh, so the
/// new one is written back, and the file is read again before each use in
/// case the script refreshed meanwhile.
enum NetatmoStation {
    struct Outdoor {
        var temperature: Double
        var humidity: Double?
        /// When the module last sent it (about every 10 minutes).
        var measuredAt: Date
    }

    /// The main (indoor) module, in the living room.
    struct Indoor: Equatable {
        var co2: Int?
        var noise: Int?
        /// In 0.1° steps, finer than the Nest's: what tells a fire is lit.
        var temperature: Double?
        var measuredAt: Date
        /// The station's id, to ask for its history.
        var stationID: String?
    }

    /// An extra indoor module (NAModule4): the bedroom's, named "Chambre".
    struct Room: Equatable {
        var name: String
        var temperature: Double?
        var humidity: Double?
        var co2: Int?
        var measuredAt: Date
    }

    struct Reading {
        var outdoor: Outdoor?
        var indoor: Indoor?
        var bedroom: Room?
    }

    /// Readings older than this are not shown.
    static let maxAge: TimeInterval = 30 * 60

    private static let api = "https://api.netatmo.com"
    private static let credentials = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/netatmo/credentials.json")

    /// Whether the keys are there at all.
    static var isConfigured: Bool { FileManager.default.fileExists(atPath: credentials.path) }

    static func read() async -> Reading? {
        guard let token = await accessToken() else { return nil }
        var request = URLRequest(url: URL(string: api + "/api/getstationsdata")!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = object["body"] as? [String: Any],
              let devices = body["devices"] as? [[String: Any]],
              let station = devices.first(where: { $0["type"] as? String == "NAMain" }) ?? devices.first else { return nil }
        func number(_ dashboard: [String: Any]?, _ key: String) -> Double? { (dashboard?[key] as? NSNumber)?.doubleValue }
        func time(_ dashboard: [String: Any]?) -> Date? { number(dashboard, "time_utc").map(Date.init(timeIntervalSince1970:)) }

        var reading = Reading()
        let main = station["dashboard_data"] as? [String: Any]
        if let at = time(main) {
            reading.indoor = Indoor(co2: number(main, "CO2").map { Int($0) }, noise: number(main, "Noise").map { Int($0) },
                                    temperature: number(main, "Temperature"), measuredAt: at,
                                    stationID: station["_id"] as? String)
        }
        let modules = station["modules"] as? [[String: Any]] ?? []
        // NAModule1 is the outdoor module.
        let outdoor = modules.first { $0["type"] as? String == "NAModule1" }?["dashboard_data"] as? [String: Any]
        if let temperature = number(outdoor, "Temperature"), let at = time(outdoor) {
            reading.outdoor = Outdoor(temperature: temperature, humidity: number(outdoor, "Humidity"), measuredAt: at)
        }
        // NAModule4 is an extra indoor module: the one named like a bedroom,
        // else the first.
        let indoors = modules.filter { $0["type"] as? String == "NAModule4" }
        let isBedroom = { (module: [String: Any]) in
            ["chambre", "bedroom"].contains { (module["module_name"] as? String)?.lowercased().contains($0) == true }
        }
        if let module = indoors.first(where: isBedroom) ?? indoors.first,
           let dashboard = module["dashboard_data"] as? [String: Any], let at = time(dashboard) {
            reading.bedroom = Room(name: module["module_name"] as? String ?? "Bedroom",
                                   temperature: number(dashboard, "Temperature"), humidity: number(dashboard, "Humidity"),
                                   co2: number(dashboard, "CO2").map { Int($0) }, measuredAt: at)
        }
        return reading
    }

    /// The living room's temperature over the last `hours`, every 5 minutes
    /// (the main module's own measurements), oldest first; empty on failure.
    static func livingRoomTemperatures(stationID: String, hours: Double) async -> [(at: Date, temp: Double)] {
        guard let token = await accessToken() else { return [] }
        var components = URLComponents(string: api + "/api/getmeasure")!
        components.queryItems = [
            .init(name: "device_id", value: stationID), .init(name: "scale", value: "5min"),
            .init(name: "type", value: "temperature"), .init(name: "optimize", value: "false"),
            .init(name: "date_begin", value: String(Int(Date().timeIntervalSince1970 - hours * 3600))),
        ]
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 20
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let body = object["body"] as? [String: Any] else { return [] }
        return body.compactMap { key, value in
            guard let time = Double(key), let temp = ((value as? [Any])?.first as? NSNumber)?.doubleValue else { return nil }
            return (Date(timeIntervalSince1970: time), temp)
        }
        .sorted { $0.at < $1.at }
    }

    private static func readKeys() -> [String: Any]? {
        guard let data = try? Data(contentsOf: credentials) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// The saved access token while it lasts, else a fresh one. A refused
    /// refresh is tried once more with the file read again, in case the
    /// script had just replaced the refresh token.
    private static func accessToken() async -> String? {
        for attempt in 0..<2 {
            guard var keys = readKeys() else { return nil }
            if let token = keys["access_token"] as? String,
               let expires = (keys["expires_at"] as? NSNumber)?.doubleValue,
               expires > Date().timeIntervalSince1970 + 60 {
                return token
            }
            guard let refresh = keys["refresh_token"] as? String,
                  let id = keys["client_id"] as? String,
                  let secret = keys["client_secret"] as? String else { return nil }
            var request = URLRequest(url: URL(string: api + "/oauth2/token")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            var form = URLComponents()
            form.queryItems = [
                URLQueryItem(name: "grant_type", value: "refresh_token"),
                URLQueryItem(name: "refresh_token", value: refresh),
                URLQueryItem(name: "client_id", value: id),
                URLQueryItem(name: "client_secret", value: secret),
            ]
            request.httpBody = form.percentEncodedQuery?.data(using: .utf8)
            guard let (data, response) = try? await URLSession.shared.data(for: request) else { return nil }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let token = reply["access_token"] as? String else {
                if attempt == 0 { continue }
                return nil
            }
            keys["access_token"] = token
            if let newRefresh = reply["refresh_token"] as? String { keys["refresh_token"] = newRefresh }
            keys["expires_at"] = Date().timeIntervalSince1970 + ((reply["expires_in"] as? NSNumber)?.doubleValue ?? 10800)
            save(keys)
            return token
        }
        return nil
    }

    /// Written whole to a temporary file and moved over, readable only by you.
    private static func save(_ keys: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: keys, options: [.prettyPrinted, .sortedKeys]) else { return }
        let temporary = credentials.appendingPathExtension("tmp")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else { return }
        _ = try? FileManager.default.replaceItemAt(credentials, withItemAt: temporary)
    }
}

/// How fresh a room's air is from its CO₂, in the Netatmo app's colours
/// (its scale runs green from 400 to red at 2,000 ppm), the same on every card.
enum CO2Level {
    static func color(_ ppm: Int) -> Color {
        ppm < 1000 ? .green : ppm < 1400 ? .yellow : ppm < 1700 ? .orange : .red
    }

    /// The Netatmo app's word for it, in English.
    static func name(_ ppm: Int) -> String {
        ppm < 1000 ? "good" : ppm < 1400 ? "fair" : ppm < 1700 ? "poor" : "bad"
    }

    static func advice(_ ppm: Int) -> String {
        "Air quality \(name(ppm)). "
            + (ppm < 1000 ? "No need to air the room."
               : ppm < 1400 ? "Airing soon would help."
               : "Open a window for a few minutes.")
            + " Green below 1,000 ppm, yellow to 1,400, orange to 1,700, red above, as in the Netatmo app."
    }
}
