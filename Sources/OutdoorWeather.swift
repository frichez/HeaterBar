import Foundation

/// The outdoor temperature and humidity: the heaters only know their room.
/// They come from the Netatmo station's outdoor module while it reports (it is
/// at the house, sheltered from sun, wind and rain), else from Open-Meteo
/// (free, no account or key), which also gives the weather's symbol.
struct OutdoorWeather: Equatable {
    enum Source: Equatable { case netatmo(measuredAt: Date), openMeteo }

    static let place = "the house"
    private static let latitude = 0.0
    private static let longitude = 0.0

    var temperature: Double
    var humidity: Double?
    var symbol: String
    var source: Source = .openMeteo

    /// The station's reading while it is under 30 minutes old (the module
    /// sends one about every 10), else Open-Meteo's.
    static func fetch(station outdoor: NetatmoStation.Outdoor?) async -> OutdoorWeather? {
        let weather = await fetchOpenMeteo()
        guard let outdoor, Date().timeIntervalSince(outdoor.measuredAt) < NetatmoStation.maxAge else { return weather }
        return OutdoorWeather(temperature: outdoor.temperature, humidity: outdoor.humidity,
                              symbol: weather?.symbol ?? "thermometer.medium",
                              source: .netatmo(measuredAt: outdoor.measuredAt))
    }

    /// Where the reading comes from, for the help text.
    var sourceDescription: String {
        switch source {
        case .netatmo(let at): "the Netatmo outdoor module (\(at.formatted(date: .omitted, time: .shortened)))"
        case .openMeteo: "Open-Meteo's weather model for \(Self.place) (the Netatmo station is not answering)"
        }
    }

    private static func fetchOpenMeteo() async -> OutdoorWeather? {
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(latitude)),
            URLQueryItem(name: "longitude", value: String(longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,relative_humidity_2m,weather_code,is_day"),
        ]
        guard let url = components.url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let current = object["current"] as? [String: Any],
              let temperature = (current["temperature_2m"] as? NSNumber)?.doubleValue else { return nil }
        let code = (current["weather_code"] as? NSNumber)?.intValue ?? 0
        let isDay = (current["is_day"] as? NSNumber)?.intValue != 0
        return OutdoorWeather(temperature: temperature,
                              humidity: (current["relative_humidity_2m"] as? NSNumber)?.doubleValue,
                              symbol: symbol(forCode: code, isDay: isDay))
    }

    /// WMO weather codes, grouped into the SF Symbols that fit them.
    private static func symbol(forCode code: Int, isDay: Bool) -> String {
        switch code {
        case 0, 1: return isDay ? "sun.max" : "moon.stars"
        case 2: return isDay ? "cloud.sun" : "cloud.moon"
        case 3: return "cloud"
        case 45, 48: return "cloud.fog"
        case 51...57: return "cloud.drizzle"
        case 61...67, 80...82: return "cloud.rain"
        case 71...77, 85, 86: return "cloud.snow"
        case 95...99: return "cloud.bolt.rain"
        default: return "thermometer.medium"
        }
    }
}
