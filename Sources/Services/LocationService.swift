import CoreLocation
import Foundation
import MapKit

struct TimemarkStamp: Sendable {
    let date: Date
    let showDateTime: Bool
    let floor: String?
    let unit: String?
    let address: String?
    let coordinateText: String?

    var locationBadgeText: String? {
        let parts = [floor, unit]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var hasVisibleContent: Bool {
        showDateTime
            || locationBadgeText != nil
            || (address?.isEmpty == false)
            || (coordinateText?.isEmpty == false)
    }
}

struct AddressSuggestion: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let subtitle: String

    var fullText: String {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let s = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return t }
        if t.isEmpty { return s }
        if s.localizedCaseInsensitiveContains(t) { return s }
        return "\(t), \(s)"
    }
}

@MainActor
final class LocationService: NSObject, ObservableObject {
    static let shared = LocationService()

    @Published private(set) var addressText: String = ""
    @Published private(set) var coordinateText: String = ""
    @Published private(set) var authorizationStatus: CLAuthorizationStatus
    @Published private(set) var lastCoordinate: CLLocationCoordinate2D?

    private let manager = CLLocationManager()
    private let geocoder = CLGeocoder()
    private var lastGeocodedLocation: CLLocation?
    private var isGeocoding = false

    private override init() {
        self.authorizationStatus = manager.authorizationStatus
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        manager.distanceFilter = 25
    }

    func prepareForCamera() {
        let status = manager.authorizationStatus
        authorizationStatus = status
        switch status {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        default:
            break
        }
    }

    func stopUpdates() {
        manager.stopUpdatingLocation()
    }

    /// Resolves the effective location text based on user's GPS vs custom site address preference.
    func resolvedAddress(for config: AppConfig) -> String? {
        guard config.timemarkShowLocation else { return nil }
        if config.timemarkUseCustomAddress {
            let custom = config.timemarkCustomAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            if !custom.isEmpty { return custom }
        }
        let gps = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !gps.isEmpty { return gps }
        let coord = coordinateText.trimmingCharacters(in: .whitespacesAndNewlines)
        return coord.isEmpty ? nil : coord
    }

    func currentStamp(for config: AppConfig) -> TimemarkStamp? {
        guard config.timemarkEnabled else { return nil }

        let floorTrimmed = config.timemarkFloor.trimmingCharacters(in: .whitespacesAndNewlines)
        let floorValue: String? = floorTrimmed.isEmpty ? nil : floorTrimmed

        let unitTrimmed = config.timemarkUnit.trimmingCharacters(in: .whitespacesAndNewlines)
        let unitValue: String? = unitTrimmed.isEmpty ? nil : unitTrimmed

        var addrValue: String? = nil
        var coordValue: String? = nil

        if config.timemarkShowLocation {
            if config.timemarkUseCustomAddress {
                let custom = config.timemarkCustomAddress.trimmingCharacters(in: .whitespacesAndNewlines)
                if !custom.isEmpty {
                    addrValue = custom
                } else {
                    let gps = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let coord = coordinateText.trimmingCharacters(in: .whitespacesAndNewlines)
                    addrValue = gps.isEmpty ? nil : gps
                    coordValue = coord.isEmpty ? nil : coord
                }
            } else {
                let gps = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
                let coord = coordinateText.trimmingCharacters(in: .whitespacesAndNewlines)
                addrValue = gps.isEmpty ? nil : gps
                coordValue = coord.isEmpty ? nil : coord
            }
        }

        let stamp = TimemarkStamp(
            date: Date(),
            showDateTime: config.timemarkShowDateTime,
            floor: floorValue,
            unit: unitValue,
            address: addrValue,
            coordinateText: coordValue
        )
        return stamp.hasVisibleContent ? stamp : nil
    }

    private func reverseGeocodeIfNeeded(_ location: CLLocation) {
        if let last = lastGeocodedLocation, location.distance(from: last) < 40, !addressText.isEmpty {
            return
        }
        guard !isGeocoding else { return }
        isGeocoding = true
        lastGeocodedLocation = location

        let locale = Locale(identifier: "vi_VN")
        geocoder.cancelGeocode()
        geocoder.reverseGeocodeLocation(location, preferredLocale: locale) { [weak self] placemarks, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isGeocoding = false
                if let p = placemarks?.first {
                    let formatted = Self.formatAddress(p)
                    if !formatted.isEmpty {
                        self.addressText = formatted
                    }
                }
            }
        }
    }

    private static func formatAddress(_ p: CLPlacemark) -> String {
        var parts: [String] = []
        if let street = p.thoroughfare, !street.isEmpty {
            if let num = p.subThoroughfare, !num.isEmpty {
                parts.append("\(num) \(street)")
            } else {
                parts.append(street)
            }
        } else if let name = p.name, !name.isEmpty {
            parts.append(name)
        }
        for field in [p.subLocality, p.locality, p.administrativeArea] {
            if let value = field, !value.isEmpty, !parts.contains(value) {
                parts.append(value)
            }
        }
        return parts.prefix(3).joined(separator: ", ")
    }

    private static func formatCoordinate(_ coord: CLLocationCoordinate2D) -> String {
        let latDir = coord.latitude >= 0 ? "N" : "S"
        let lonDir = coord.longitude >= 0 ? "E" : "W"
        return String(format: "%.4f°%@ %.4f°%@", abs(coord.latitude), latDir, abs(coord.longitude), lonDir)
    }
}

extension LocationService: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.authorizationStatus = status
            if status == .authorizedWhenInUse || status == .authorizedAlways {
                self.manager.startUpdatingLocation()
            }
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        let coord = latest.coordinate
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.lastCoordinate = coord
            self.coordinateText = Self.formatCoordinate(coord)
            self.reverseGeocodeIfNeeded(latest)
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        // Location is optional for Timemark; date, time, floor, and custom address still work cleanly.
    }
}

/// Native Apple Maps autocomplete for searching specific construction site addresses (zero dependencies).
@MainActor
final class AddressSearchService: NSObject, ObservableObject {
    @Published private(set) var suggestions: [AddressSuggestion] = []

    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    func updateQuery(_ query: String, near coordinate: CLLocationCoordinate2D?) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            suggestions = []
            completer.queryFragment = ""
            return
        }
        if let coordinate {
            completer.region = MKCoordinateRegion(
                center: coordinate,
                latitudinalMeters: 30_000,
                longitudinalMeters: 30_000
            )
        }
        completer.queryFragment = trimmed
    }

    func clear() {
        suggestions = []
        completer.queryFragment = ""
    }
}

extension AddressSearchService: MKLocalSearchCompleterDelegate {
    nonisolated func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        let items: [AddressSuggestion] = completer.results.prefix(6).enumerated().map { idx, res in
            AddressSuggestion(id: "\(idx)|\(res.title)|\(res.subtitle)", title: res.title, subtitle: res.subtitle)
        }
        Task { @MainActor [weak self] in
            self?.suggestions = items
        }
    }

    nonisolated func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        Task { @MainActor [weak self] in
            self?.suggestions = []
        }
    }
}
