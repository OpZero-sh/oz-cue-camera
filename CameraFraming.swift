import Foundation
import CoreGraphics

// Preview and capture must use the same ratio. Ratios rotate with the display;
// screen mode preserves the original full-bleed behavior.
enum CameraFraming: String, CaseIterable, Identifiable, Hashable {
    case screen = "Full screen"
    case standard = "4:3"
    case widescreen = "16:9"
    case square = "1:1"

    var id: String { rawValue }

    func previewSize(in canvas: CGSize) -> CGSize {
        guard canvas.width.isFinite, canvas.height.isFinite,
              canvas.width > 0, canvas.height > 0 else { return .zero }
        let longRatio: CGFloat
        switch self {
        case .screen: return canvas
        case .standard: longRatio = 4.0 / 3.0
        case .widescreen: longRatio = 16.0 / 9.0
        case .square: longRatio = 1
        }
        let ratio = canvas.width >= canvas.height ? longRatio : 1 / longRatio
        return CGSize(width: min(canvas.width, canvas.height * ratio),
                      height: min(canvas.height, canvas.width / ratio))
    }

    static func cropRect(in bounds: CGRect, aspect: CGFloat) -> CGRect? {
        guard aspect.isFinite, aspect > 0, bounds.width.isFinite, bounds.height.isFinite,
              bounds.width > 0, bounds.height > 0 else { return nil }
        if abs(bounds.width / bounds.height - aspect) < 0.000001 { return bounds }
        let width = floor(min(bounds.width, bounds.height * aspect))
        let height = floor(min(bounds.height, bounds.width / aspect))
        guard width > 0, height > 0 else { return nil }
        return CGRect(x: floor(bounds.midX - width / 2), y: floor(bounds.midY - height / 2),
                      width: width, height: height)
    }
}
