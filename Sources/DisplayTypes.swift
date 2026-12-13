import Foundation
import CoreGraphics

// MARK: - DisplayState

struct DisplayState: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let isBuiltin: Bool
    let physicalSizeInches: Double
    let resolution: CGSize
    var frame: CGRect
    var isEnabled: Bool

    var sizeLabel: String {
        physicalSizeInches > 0 ? "\(Int(physicalSizeInches.rounded()))\"" : (isBuiltin ? "Built-in" : "Display")
    }
}

struct DisplayResolutionMode: Identifiable {
    enum Kind {
        case nativeHiDPI
        case virtualHiDPI
        case standard
    }

    let displayID: CGDirectDisplayID
    let vendorID: UInt32
    let productID: UInt32
    let pointWidth: Int
    let pointHeight: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let ioModeID: Int32
    let kind: Kind
    let isCurrent: Bool
    let mode: CGDisplayMode?

    var isHiDPI: Bool { kind != .standard }

    var id: String {
        let kindTag = kind == .virtualHiDPI ? "v" : (kind == .nativeHiDPI ? "h" : "s")
        return "\(displayID)-\(kindTag)-\(ioModeID)-\(pointWidth)x\(pointHeight)-\(pixelWidth)x\(pixelHeight)-\(Int((refreshRate * 1000).rounded()))"
    }

    var title: String {
        let refresh = refreshRate > 0 ? String(format: " · %.2g Hz", refreshRate) : ""
        return "\(pointWidth) × \(pointHeight) pt · \(pixelWidth) × \(pixelHeight) px\(refresh)"
    }
}

struct GroupedDisplayModes {
    let hiDPI: [DisplayResolutionMode]
    let standard: [DisplayResolutionMode]
    let zoomed: [DisplayResolutionMode]

    var isEmpty: Bool { hiDPI.isEmpty && standard.isEmpty && zoomed.isEmpty }
}

struct CurrentDisplayModeInfo {
    let pointWidth: Int
    let pointHeight: Int
    let pixelWidth: Int
    let pixelHeight: Int
    let refreshRate: Double
    let isHiDPI: Bool

    var shortResolution: String { "\(pointWidth)×\(pointHeight)" }
    var pixelResolution: String { "\(pixelWidth) × \(pixelHeight) px" }
    var refreshLabel: String? {
        refreshRate > 0 ? String(format: "%.2g Hz", refreshRate) : nil
    }
}

// MARK: - Virtual HiDPI / mode-cache helpers

final class VirtualHiDPISession {
    let physicalDisplayID: CGDirectDisplayID
    let virtualDisplay: NSObject
    let virtualDisplayID: CGDirectDisplayID
    let pointWidth: Int
    let pointHeight: Int
    let refreshRate: Double

    init(
        physicalDisplayID: CGDirectDisplayID,
        virtualDisplay: NSObject,
        virtualDisplayID: CGDirectDisplayID,
        pointWidth: Int,
        pointHeight: Int,
        refreshRate: Double
    ) {
        self.physicalDisplayID = physicalDisplayID
        self.virtualDisplay = virtualDisplay
        self.virtualDisplayID = virtualDisplayID
        self.pointWidth = pointWidth
        self.pointHeight = pointHeight
        self.refreshRate = refreshRate
    }
}

struct CachedPhysicalDisplayInfo {
    let nativeWidth: Int
    let nativeHeight: Int
    let nativeRefreshRate: Double
    let usableModes: [CGDisplayMode]
}

enum DisplayResolutionError: LocalizedError {
    case builtInDisplay
    case displayOffline
    case modeUnavailable(Int, Int)
    case applyFailed(CGError, String)
    case virtualDisplayTeardownFailed(CGError)
    case virtualDisplayUnavailable
    case managedByBetterDisplay

    var errorDescription: String? {
        switch self {
        case .builtInDisplay:
            return "Resolution selection is available for external displays only."
        case .displayOffline:
            return "The selected display is no longer online."
        case .modeUnavailable(let width, let height):
            return "The resolution \(width) × \(height) is not available for this display."
        case .applyFailed(let error, let operation):
            return "macOS could not \(operation) (error \(error.rawValue))."
        case .virtualDisplayTeardownFailed(let error):
            return "macOS could not switch away from the HiDPI mode (error \(error.rawValue))."
        case .virtualDisplayUnavailable:
            return "macOS could not create a HiDPI virtual display for this monitor."
        case .managedByBetterDisplay:
            return "BetterDisplay is running and controls this display's resolution."
        }
    }
}
