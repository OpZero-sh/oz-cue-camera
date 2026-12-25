import Foundation
import CoreGraphics

func near(_ a: CGFloat, _ b: CGFloat) { precondition(abs(a - b) < 0.001, "\(a) != \(b)") }

for viewport in [CGSize(width: 2007, height: 2853), CGSize(width: 2853, height: 2007),
                 CGSize(width: 1179, height: 2556), CGSize(width: 2556, height: 1179)] {
    for framing in CameraFraming.allCases {
        let frame = framing.previewSize(in: viewport)
        precondition(frame.width <= viewport.width && frame.height <= viewport.height)
        precondition(frame.width > 0 && frame.height > 0)
        switch framing {
        case .screen: precondition(frame == viewport)
        case .standard: near(max(frame.width, frame.height) / min(frame.width, frame.height), 4.0 / 3.0)
        case .widescreen: near(max(frame.width, frame.height) / min(frame.width, frame.height), 16.0 / 9.0)
        case .square: near(frame.width, frame.height)
        }
    }
}
let bounds = CGRect(x: 0, y: 0, width: 4032, height: 3024)
precondition(CameraFraming.cropRect(in: bounds, aspect: 4.0 / 3.0) == bounds)
precondition(CameraFraming.cropRect(in: bounds, aspect: 16.0 / 9.0) == CGRect(x: 0, y: 378, width: 4032, height: 2268))
precondition(CameraFraming.cropRect(in: bounds, aspect: 1) == CGRect(x: 504, y: 0, width: 3024, height: 3024))
precondition(CameraFraming.cropRect(in: bounds, aspect: 0) == nil)
precondition(CameraFraming.cropRect(in: bounds, aspect: .nan) == nil)
precondition(CameraFraming.standard.previewSize(in: .zero) == .zero)
print("Camera framing geometry passed")
