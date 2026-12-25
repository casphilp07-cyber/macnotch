import Foundation
import SwiftUI
import CoreLocation

/// Weather from Open-Meteo (free, no API key). Location via CoreLocation,
/// or a city typed in by hand when location access is denied.
@MainActor
final class WeatherModel: NSObject, ObservableObject, CLLocationManagerDelegate {
    struct Hour: Identifiable { let id: Date; let temp: Double; let code: Int; let rain: Int; let isDay: Bool }
    struct Day: Identifiable { let id: Date; let min: Double; let max: Double; let code: Int; let rain: Int }

    @Published private(set) var city = UserDefaults.standard.string(forKey: "weatherCity") ?? ""
    @Published private(set) var temp: Double?
    @Published private(set) var feels: Double = 0
    @Published private(set) var code = 0
    @Published private(set) var isDay = true
    @Published private(set) var wind: Double = 0
    @Published private(set) var humidity: Int = 0
    @Published private(set) var hours: [Hour] = []
    @Published private(set) var days: [Day] = []
    @Published private(set) var sunrise: Date?
    @Published private(set) var sunset: Date?
    @Published private(set) var needsCity = false
    @Published private(set) var loading = false
    /// The last city typed in had no match.
    @Published private(set) var cityNotFound = false

    private let manager = CLLocationManager()
    private var coord: CLLocationCoordinate2D?
    private var lastFetch = Date.distantPast
    private var refreshTimer: Timer?
    var manualCity: Bool { UserDefaults.standard.bool(forKey: "weatherManual") }

    var symbol: String { Self.symbol(code, isDay: isDay) }
    var condition: String { Self.text(code) }
    var hasData: Bool { temp != nil }

    func start() {
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
        let d = UserDefaults.standard
        if d.object(forKey: "weatherLat") != nil {
            coord = .init(latitude: d.double(forKey: "weatherLat"), longitude: d.double(forKey: "weatherLon"))
            fetch()
        }
        if !manualCity { requestLocation() }
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 15 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.manualCity { self.manager.requestLocation() }
                self.fetch()
            }
        }
    }

    /// Re-fetch if the data is older than 10 minutes (called when the page appears).
    func refreshIfStale() {
        if Date().timeIntervalSince(lastFetch) > 600 { fetch() }
    }

    func useCurrentLocation() {
        UserDefaults.standard.set(false, forKey: "weatherManual")
        cityNotFound = false
        requestLocation()
    }

    private func requestLocation() {
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .denied, .restricted: needsCity = coord == nil
        default: manager.requestLocation()
        }
    }

    /// Manual city via Open-Meteo geocoding.
    func setCity(_ name: String) {
        let q = name.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty,
              let url = URL(string: "https://geocoding-api.open-meteo.com/v1/search?count=1&language=de&name="
                            + (q.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? q)) else { return }
        loading = true
        cityNotFound = false
        Task {
            defer { loading = false }
            guard let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let r = (json["results"] as? [[String: Any]])?.first,
                  let lat = r["latitude"] as? Double, let lon = r["longitude"] as? Double else { cityNotFound = true; return }
            UserDefaults.standard.set(true, forKey: "weatherManual")
            setLocation(.init(latitude: lat, longitude: lon), name: r["name"] as? String ?? q)
        }
    }

    private func setLocation(_ c: CLLocationCoordinate2D, name: String?) {
        coord = c
        needsCity = false
        let d = UserDefaults.standard
        d.set(c.latitude, forKey: "weatherLat"); d.set(c.longitude, forKey: "weatherLon")
        if let name { city = name; d.set(name, forKey: "weatherCity") }
        fetch()
    }

    // MARK: CLLocationManagerDelegate

    nonisolated func locationManagerDidChangeAuthorization(_ m: CLLocationManager) {
        Task { @MainActor in
            guard !self.manualCity else { return }
            switch m.authorizationStatus {
            case .authorized, .authorizedAlways: m.requestLocation()
            case .denied, .restricted: self.needsCity = self.coord == nil
            default: break
            }
        }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let loc = locations.last else { return }
        Task { @MainActor in
            guard !self.manualCity else { return }
            if let c = self.coord, CLLocation(latitude: c.latitude, longitude: c.longitude).distance(from: loc) < 2000,
               !self.city.isEmpty {
                return
            }
            let name = try? await CLGeocoder().reverseGeocodeLocation(loc).first?.locality
            self.setLocation(loc.coordinate, name: name ?? self.city)
        }
    }

    nonisolated func locationManager(_ m: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in if self.coord == nil { self.needsCity = true } }
    }

    // MARK: Network

    func fetch() {
        guard let c = coord else { return }
        let url = URL(string: "https://api.open-meteo.com/v1/forecast?latitude=\(c.latitude)&longitude=\(c.longitude)"
            + "&current=temperature_2m,apparent_temperature,weather_code,is_day,wind_speed_10m,relative_humidity_2m"
            + "&hourly=temperature_2m,weather_code,precipitation_probability,is_day"
            + "&daily=weather_code,temperature_2m_max,temperature_2m_min,precipitation_probability_max,sunrise,sunset"
            + "&timezone=auto&forecast_days=7&timeformat=unixtime")!
        lastFetch = Date()
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
            apply(j)
        }
    }

    private func apply(_ j: [String: Any]) {
        if let cur = j["current"] as? [String: Any] {
            temp = cur["temperature_2m"] as? Double
            feels = cur["apparent_temperature"] as? Double ?? 0
            code = cur["weather_code"] as? Int ?? 0
            isDay = (cur["is_day"] as? Int ?? 1) == 1
            wind = cur["wind_speed_10m"] as? Double ?? 0
            humidity = cur["relative_humidity_2m"] as? Int ?? 0
        }
        if let h = j["hourly"] as? [String: Any],
           let t = h["time"] as? [Double], let tp = h["temperature_2m"] as? [Double],
           let wc = h["weather_code"] as? [Int] {
            let rain = h["precipitation_probability"] as? [Int?] ?? []
            let day = h["is_day"] as? [Int] ?? []
            let now = Date().addingTimeInterval(-3600)
            hours = t.indices.compactMap { i in
                let d = Date(timeIntervalSince1970: t[i])
                guard d > now, i < tp.count, i < wc.count else { return nil }
                return Hour(id: d, temp: tp[i], code: wc[i], rain: (i < rain.count ? rain[i] : nil) ?? 0,
                            isDay: i < day.count ? day[i] == 1 : true)
            }.prefix(24).map { $0 }
        }
        if let d = j["daily"] as? [String: Any],
           let t = d["time"] as? [Double], let mx = d["temperature_2m_max"] as? [Double],
           let mn = d["temperature_2m_min"] as? [Double], let wc = d["weather_code"] as? [Int] {
            let rain = d["precipitation_probability_max"] as? [Int?] ?? []
            days = t.indices.compactMap { i in
                guard i < mx.count, i < mn.count, i < wc.count else { return nil }
                return Day(id: Date(timeIntervalSince1970: t[i]), min: mn[i], max: mx[i], code: wc[i],
                           rain: (i < rain.count ? rain[i] : nil) ?? 0)
            }
            if let sr = d["sunrise"] as? [Double], let first = sr.first { sunrise = Date(timeIntervalSince1970: first) }
            if let ss = d["sunset"] as? [Double], let first = ss.first { sunset = Date(timeIntervalSince1970: first) }
        }
    }

    // MARK: WMO codes

    static func symbol(_ c: Int, isDay: Bool = true) -> String {
        switch c {
        case 0: isDay ? "sun.max.fill" : "moon.stars.fill"
        case 1, 2: isDay ? "cloud.sun.fill" : "cloud.moon.fill"
        case 3: "cloud.fill"
        case 45, 48: "cloud.fog.fill"
        case 51, 53, 55, 56, 57: "cloud.drizzle.fill"
        case 61, 63, 80, 81: "cloud.rain.fill"
        case 65, 82: "cloud.heavyrain.fill"
        case 66, 67: "cloud.sleet.fill"
        case 71, 73, 75, 77, 85, 86: "cloud.snow.fill"
        case 95, 96, 99: "cloud.bolt.rain.fill"
        default: "cloud.fill"
        }
    }

    static func text(_ c: Int) -> String {
        switch c {
        case 0: "Klar"
        case 1: "Überwiegend klar"
        case 2: "Teilweise bewölkt"
        case 3: "Bewölkt"
        case 45, 48: "Nebel"
        case 51, 53, 55: "Nieselregen"
        case 56, 57, 66, 67: "Gefrierender Regen"
        case 61, 80: "Leichter Regen"
        case 63, 81: "Regen"
        case 65, 82: "Starker Regen"
        case 71, 85: "Leichter Schneefall"
        case 73, 75, 86: "Schneefall"
        case 77: "Schneegriesel"
        case 95: "Gewitter"
        case 96, 99: "Gewitter mit Hagel"
        default: "–"
        }
    }

    static func deg(_ v: Double) -> String { "\(Int(v.rounded()))°" }
}

// MARK: - Page

struct WeatherPage: View {
    @ObservedObject var weather: WeatherModel
    @State private var cityInput = ""

    var body: some View {
        Group {
            if weather.hasData {
                HStack(spacing: 14) {
                    current.frame(width: 190)
                    VStack(spacing: 8) {
                        hourly
                        daily
                    }
                }
            } else if weather.needsCity {
                cityPrompt
            } else {
                VStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Standort wird bestimmt …").font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    Button("Stadt eingeben") { showCityPrompt = true }
                        .buttonStyle(ChipStyle(active: false))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .sheetlessCityPrompt(isPresented: $showCityPrompt, weather: weather)
        .onAppear { weather.refreshIfStale() }
    }

    @State private var showCityPrompt = false

    private var current: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Image(systemName: "location.fill").font(.system(size: 10))
                Text(weather.city.isEmpty ? "Hier" : weather.city).lineLimit(1)
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white.opacity(Style.dim))
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: weather.symbol).symbolRenderingMode(.multicolor)
                    .font(.system(size: 34))
                Text(WeatherModel.deg(weather.temp ?? 0))
                    .font(.system(size: 50, weight: .thin).monospacedDigit())
                    .contentTransition(.numericText())
            }
            Text(weather.condition).font(.system(size: 12, weight: .semibold))
            if let today = weather.days.first {
                Text("H: \(WeatherModel.deg(today.max))  T: \(WeatherModel.deg(today.min))")
                    .font(.system(size: 11).monospacedDigit()).foregroundStyle(.white.opacity(Style.dim))
            }
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                stat("thermometer.medium", "Gefühlt \(WeatherModel.deg(weather.feels))")
                stat("wind", "\(Int(weather.wind.rounded())) km/h")
            }
            HStack(spacing: 10) {
                stat("humidity.fill", "\(weather.humidity) %")
                if let s = weather.sunset, s > Date() {
                    stat("sunset.fill", s.formatted(date: .omitted, time: .shortened))
                } else if let r = weather.sunrise {
                    stat("sunrise.fill", r.formatted(date: .omitted, time: .shortened))
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .contextMenu {
            Button("Stadt ändern …") { showCityPrompt = true }
            Button("Aktuellen Standort verwenden") { weather.useCurrentLocation() }
        }
    }

    private var hourly: some View {
        HStack(spacing: 0) {
            ForEach(Array(weather.hours.prefix(8).enumerated()), id: \.element.id) { i, h in
                VStack(spacing: 5) {
                    Text(i == 0 ? "Jetzt" : h.id.formatted(.dateTime.hour(.twoDigits(amPM: .omitted))))
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.white.opacity(Style.dim))
                    Image(systemName: WeatherModel.symbol(h.code, isDay: h.isDay)).symbolRenderingMode(.multicolor)
                        .font(.system(size: 15)).frame(height: 18)
                    Text(WeatherModel.deg(h.temp)).font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
                .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 8)
        .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous).strokeBorder(.white.opacity(Style.fill)))
    }

    private var daily: some View {
        let lo = weather.days.map(\.min).min() ?? 0, hi = weather.days.map(\.max).max() ?? 1
        return VStack(spacing: 3) {
            ForEach(Array(weather.days.prefix(5).enumerated()), id: \.element.id) { i, d in
                HStack(spacing: 8) {
                    Text(i == 0 ? "Heute" : d.id.formatted(.dateTime.weekday(.abbreviated)))
                        .font(.system(size: 11, weight: .semibold)).frame(width: 40, alignment: .leading)
                    Image(systemName: WeatherModel.symbol(d.code)).symbolRenderingMode(.multicolor)
                        .font(.system(size: 12)).frame(width: 20)
                    Text(d.rain >= 20 ? "\(d.rain)%" : "").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.cyan).frame(width: 26, alignment: .leading)
                    Text(WeatherModel.deg(d.min)).font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.white.opacity(Style.dim)).frame(width: 28, alignment: .trailing)
                    TempRange(lo: lo, hi: hi, min: d.min, max: d.max)
                    Text(WeatherModel.deg(d.max)).font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .frame(width: 28, alignment: .leading)
                }
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(.black.opacity(0.18), in: RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous).strokeBorder(.white.opacity(Style.fill)))
    }

    private var cityPrompt: some View {
        VStack(spacing: 10) {
            Image(systemName: "location.slash").font(.system(size: 20)).foregroundStyle(.white.opacity(Style.dim))
            Text("Kein Standortzugriff – gib deine Stadt ein").font(.system(size: 12, weight: .semibold))
            CityField(weather: weather)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stat(_ s: String, _ t: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: s).font(.system(size: 10)).foregroundStyle(.white.opacity(Style.dim))
            Text(t).font(.system(size: 10, weight: .medium).monospacedDigit()).foregroundStyle(.white.opacity(Style.strong))
        }
    }
}

struct CityField: View {
    @ObservedObject var weather: WeatherModel
    var onDone: () -> Void = {}
    @State private var text = ""

    var body: some View {
        HStack(spacing: 6) {
            TextField("z. B. Wien", text: $text)
                .textFieldStyle(.plain).font(.system(size: 12))
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(.white.opacity(Style.raised), in: Capsule())
                .frame(width: 180)
                .onSubmit(submit)
            Button("OK", action: submit).buttonStyle(ChipStyle(primary: true))
        }
    }

    private func submit() { weather.setCity(text); onDone() }
}

private extension View {
    /// Inline city editor shown on top of the page (sheets don't work in a non-activating panel).
    func sheetlessCityPrompt(isPresented: Binding<Bool>, weather: WeatherModel) -> some View {
        overlay {
            if isPresented.wrappedValue {
                ZStack {
                    Color.black.opacity(0.85)
                    VStack(spacing: 10) {
                        Text("Stadt für das Wetter").font(.system(size: 12, weight: .semibold))
                        CityField(weather: weather) { isPresented.wrappedValue = false }
                        Button("Abbrechen") { isPresented.wrappedValue = false }
                            .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(.white.opacity(Style.dim))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: Style.radiusL, style: .continuous))
                .transition(.opacity)
            }
        }
    }
}

/// Apple-Weather-style bar showing a day's range within the week's range.
struct TempRange: View {
    let lo, hi, min, max: Double

    var body: some View {
        GeometryReader { g in
            let span = Swift.max(hi - lo, 1)
            let x0 = (min - lo) / span * g.size.width, x1 = (max - lo) / span * g.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(Style.raised))
                Capsule()
                    .fill(LinearGradient(colors: [Self.color(min), Self.color(max)], startPoint: .leading, endPoint: .trailing))
                    .frame(width: Swift.max(x1 - x0, 4)).offset(x: x0)
            }
        }
        .frame(height: 4)
    }

    static func color(_ t: Double) -> Color {
        switch t {
        case ..<0: .cyan
        case ..<10: .teal
        case ..<18: .green
        case ..<25: .yellow
        default: .orange
        }
    }
}


// MARK: - Live background (like Apple Weather)

/// Sky gradient for the current condition and time of day, with drifting clouds,
/// rain, snow, stars or lightning drawn in a Canvas. Static under "Reduce Motion".
struct WeatherBackground: View {
    @ObservedObject var weather: WeatherModel

    enum Kind { case clear, partly, cloudy, fog, rain, snow, storm }

    private var kind: Kind {
        switch weather.code {
        case 0: .clear
        case 1, 2: .partly
        case 3: .cloudy
        case 45, 48: .fog
        case 71, 73, 75, 77, 85, 86: .snow
        case 95, 96, 99: .storm
        case 51...67, 80...82: .rain
        default: .cloudy
        }
    }

    private var colors: [Color] {
        let day = weather.isDay
        func c(_ r: Double, _ g: Double, _ b: Double) -> Color { Color(red: r, green: g, blue: b) }
        switch (kind, day) {
        case (.clear, true): return [c(0.16, 0.42, 0.78), c(0.40, 0.64, 0.90)]
        case (.clear, false), (.partly, false): return [c(0.03, 0.05, 0.14), c(0.10, 0.15, 0.30)]
        case (.partly, true): return [c(0.24, 0.46, 0.74), c(0.50, 0.66, 0.84)]
        case (.cloudy, true): return [c(0.36, 0.42, 0.50), c(0.54, 0.59, 0.66)]
        case (.cloudy, false), (.fog, false): return [c(0.11, 0.13, 0.18), c(0.21, 0.23, 0.29)]
        case (.fog, true): return [c(0.48, 0.51, 0.56), c(0.64, 0.66, 0.70)]
        case (.rain, true): return [c(0.25, 0.30, 0.38), c(0.38, 0.43, 0.51)]
        case (.rain, false): return [c(0.08, 0.10, 0.15), c(0.17, 0.20, 0.27)]
        case (.snow, true): return [c(0.50, 0.58, 0.69), c(0.72, 0.77, 0.84)]
        case (.snow, false): return [c(0.14, 0.17, 0.25), c(0.27, 0.31, 0.40)]
        case (.storm, _): return [c(0.10, 0.11, 0.17), c(0.24, 0.24, 0.31)]
        }
    }

    var body: some View {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        ZStack {
            LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom)
            TimelineView(.animation(minimumInterval: 1 / 30, paused: reduce)) { ctx in
                let t = reduce ? 0 : ctx.date.timeIntervalSinceReferenceDate
                Canvas { g, size in draw(g, size, t) }
            }
            // Keeps text legible on bright skies.
            LinearGradient(colors: [.black.opacity(0.0), .black.opacity(0.25)], startPoint: .top, endPoint: .bottom)
        }
        .animation(.easeOut(duration: 0.6), value: weather.code)
    }

    private func rand(_ i: Int, _ salt: Double) -> Double {
        let v = sin(Double(i) * 12.9898 + salt * 78.233) * 43758.5453
        return v - floor(v)
    }

    private func draw(_ g: GraphicsContext, _ size: CGSize, _ t: Double) {
        let w = size.width, h = size.height
        let k = kind

        if k == .clear && weather.isDay {
            // Sun glow from the top right.
            g.fill(Path(ellipseIn: CGRect(x: w - 260, y: -220, width: 420, height: 420)),
                   with: .radialGradient(Gradient(colors: [.white.opacity(0.35), .yellow.opacity(0.08), .clear]),
                                         center: CGPoint(x: w - 50, y: -10), startRadius: 0, endRadius: 210))
        }
        if !weather.isDay && (k == .clear || k == .partly) {
            for i in 0..<45 {
                let x = rand(i, 1) * w, y = rand(i, 2) * h * 0.8
                let tw = 0.35 + 0.65 * (sin(t * (0.8 + rand(i, 3) * 1.5) + Double(i)) + 1) / 2
                let r = 0.6 + rand(i, 4) * 0.9
                g.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r * 2, height: r * 2)), with: .color(.white.opacity(0.7 * tw)))
            }
        }
        if k != .clear {
            // Drifting clouds: big soft blobs in two layers.
            let count = k == .partly ? 4 : 8
            let alpha = k == .partly ? 0.16 : (weather.isDay ? 0.18 : 0.10)
            g.drawLayer { l in
                l.addFilter(.blur(radius: 22))
                for i in 0..<count {
                    let speed = 6 + rand(i, 5) * 10
                    let cw = 180 + rand(i, 6) * 220, ch = 50 + rand(i, 7) * 60
                    let span = w + cw * 2
                    let x = (rand(i, 8) * span + t * speed).truncatingRemainder(dividingBy: span) - cw
                    let y = rand(i, 9) * h * (k == .fog ? 1.0 : 0.6) - ch * 0.3
                    l.fill(Path(ellipseIn: CGRect(x: x, y: y, width: cw, height: ch)),
                           with: .color(.white.opacity(alpha * (0.6 + rand(i, 10) * 0.8))))
                }
            }
        }
        if k == .rain || k == .storm {
            let drops = k == .storm ? 110 : 80
            for i in 0..<drops {
                let speed = 380 + rand(i, 11) * 260
                let len = 10 + rand(i, 12) * 12
                let x0 = rand(i, 13) * (w + 60)
                let y = (rand(i, 14) * (h + 40) + t * speed).truncatingRemainder(dividingBy: h + 40) - 20
                let x = x0 - (y / h) * 30
                var p = Path()
                p.move(to: CGPoint(x: x, y: y)); p.addLine(to: CGPoint(x: x - len * 0.25, y: y + len))
                g.stroke(p, with: .color(.white.opacity(0.18 + rand(i, 15) * 0.2)), lineWidth: 1)
            }
        }
        if k == .snow {
            for i in 0..<70 {
                let speed = 18 + rand(i, 16) * 26
                let r = 1 + rand(i, 17) * 2.2
                let y = (rand(i, 18) * (h + 20) + t * speed).truncatingRemainder(dividingBy: h + 20) - 10
                let x = rand(i, 19) * w + sin(t * 0.8 + Double(i)) * 10
                g.fill(Path(ellipseIn: CGRect(x: x, y: y, width: r * 2, height: r * 2)), with: .color(.white.opacity(0.75)))
            }
        }
        if k == .storm {
            // Occasional lightning flash.
            let phase = t.truncatingRemainder(dividingBy: 9)
            if phase < 0.09 || (phase > 0.18 && phase < 0.24) {
                g.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white.opacity(0.22)))
            }
        }
    }
}
