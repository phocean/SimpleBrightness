import CoreGraphics
import Foundation

/// Routes each display to the backend that can drive it: DisplayServices for the
/// built-in panel and Apple displays (with change notifications), DDC/CI for other
/// monitors (no notifications, slower writes). The route is decided by `supports`
/// and kept until the next decision for that display.
final class CompositeBackend: BrightnessBackend, @unchecked Sendable {
    private enum Route { case displayServices, ddc }

    private let displayServices: DisplayServicesBackend?
    private let ddc: DDCBackend?
    private let lock = NSLock()   // `routes` is read from the writer queue too
    private var routes: [CGDirectDisplayID: Route] = [:]

    init?(displayServices: DisplayServicesBackend?, ddc: DDCBackend?) {
        guard displayServices != nil || ddc != nil else { return nil }
        self.displayServices = displayServices
        self.ddc = ddc
    }

    private func route(_ display: CGDirectDisplayID) -> Route? { lock.withLock { routes[display] } }

    func supports(_ display: CGDirectDisplayID) -> Bool {
        let route: Route?
        if displayServices?.supports(display) == true {
            route = .displayServices
        } else if ddc?.supports(display) == true {
            route = .ddc
        } else {
            route = nil
        }
        lock.withLock { routes[display] = route }
        return route != nil
    }

    func brightness(of display: CGDirectDisplayID) -> Double? {
        switch route(display) {
        case .displayServices: displayServices?.brightness(of: display)
        case .ddc: ddc?.brightness(of: display)
        case nil: nil
        }
    }

    @discardableResult
    func setBrightness(_ value: Double, of display: CGDirectDisplayID) -> Bool {
        switch route(display) {
        case .displayServices: displayServices?.setBrightness(value, of: display) ?? false
        case .ddc: ddc?.setBrightness(value, of: display) ?? false
        case nil: false
        }
    }

    func notifiesChanges(_ display: CGDirectDisplayID) -> Bool {
        route(display) == .displayServices
    }

    /// Per-display write pacing for the writer.
    func minWriteInterval(for display: CGDirectDisplayID) -> TimeInterval {
        route(display) == .ddc ? DDCBackend.transactionInterval : 0.025
    }

    @MainActor @discardableResult
    func startObserving(_ display: CGDirectDisplayID) -> Bool {
        // A DDC monitor has nothing to observe: that is not a failure.
        guard route(display) == .displayServices else { return true }
        return displayServices?.startObserving(display) ?? false
    }

    @MainActor
    func stopObserving(_ display: CGDirectDisplayID) {
        displayServices?.stopObserving(display)
    }

    @MainActor var onChange: (@MainActor (CGDirectDisplayID, Double) -> Void)? {
        get { displayServices?.onChange }
        set { displayServices?.onChange = newValue }
    }
}
