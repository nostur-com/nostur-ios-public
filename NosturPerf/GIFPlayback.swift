import Gifu
import ImageIO
import UIKit

// Encode once during fixture setup. Every frame has a different hub color
// so a frozen placeholder cannot pass the on-screen playback check.
enum ReplayGIF {
    static let avatar = wheel(192, 192)
    static let post = wheel(480, 300)

    private static func wheel(_ width: CGFloat, _ height: CGFloat) -> Data {
        let data = NSMutableData()
        let frames = 16
        let destination = CGImageDestinationCreateWithData(data, "com.compuserve.gif" as CFString, frames, nil)!
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary:
            [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        for frame in 0..<frames {
            let phase = CGFloat(frame) / CGFloat(frames)
            let image = renderer.image { canvas in
                let c = canvas.cgContext
                c.setFillColor(red: 0.06, green: 0.13, blue: 0.24, alpha: 1)
                c.fill(CGRect(x: 0, y: 0, width: width, height: height))
                c.translateBy(x: width / 2, y: height / 2)
                c.scaleBy(x: height, y: height)
                c.rotate(by: phase * 2 * .pi)
                for spoke in 0..<10 {
                    c.setFillColor(spoke == 0 ? UIColor.orange.cgColor : UIColor.white.cgColor)
                    c.fill(CGRect(x: -0.015, y: 0, width: 0.03, height: 0.4))
                    c.fillEllipse(in: CGRect(x: -0.05, y: 0.35, width: 0.1, height: 0.1))
                    c.rotate(by: .pi / 5)
                }
                c.setFillColor(UIColor(hue: phase, saturation: 0.9, brightness: 1, alpha: 1).cgColor)
                c.fillEllipse(in: CGRect(x: -0.16, y: -0.16, width: 0.32, height: 0.32))
            }
            CGImageDestinationAddImage(destination, image.cgImage!, [kCGImagePropertyGIFDictionary:
                [kCGImagePropertyGIFDelayTime: 0.06]] as CFDictionary)
        }
        precondition(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

@MainActor
final class GIFPlayback {
    static let shared = GIFPlayback()
    private final class Sample {
        weak var view: GIFImageView?
        let role: String
        var last: CGImage?
        var colors = Set<UInt32>()

        init(_ view: GIFImageView, role: String) {
            self.view = view
            self.role = role
        }
    }

    private var samples = [ObjectIdentifier: Sample]()
    private var lastCheck = 0.0
    private let pixel = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    private(set) var verified = ["avatar": 0, "post": 0]

    func track(_ view: GIFImageView, data: Data) {
        guard ReplayImageProtocol.mixed else { return }
        let role: String
        if data == ReplayGIF.avatar { role = "avatar" }
        else if data == ReplayGIF.post { role = "post" }
        else { return }
        samples[ObjectIdentifier(view)] = Sample(view, role: role)
    }

    func remove(_ view: GIFImageView) {
        samples.removeValue(forKey: ObjectIdentifier(view))
    }

    // Inspect Gifu's displayed backing layer, never the decoder's frame queue.
    // Stop reading each view after three different center pixels.
    func check() {
        let now = CACurrentMediaTime()
        guard now - lastCheck >= 0.03 else { return }
        lastCheck = now
        for sample in samples.values where sample.colors.count < 3 {
            guard let view = sample.view, let window = view.window, view.isAnimatingGIF,
                  !view.isHidden, view.alpha > 0, !view.bounds.isEmpty,
                  window.bounds.contains(view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: window)),
                  let contents = view.layer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { continue }
            let image = contents as! CGImage
            guard image !== sample.last,
                  let point = image.cropping(to: CGRect(x: image.width / 2, y: image.height / 2, width: 1, height: 1)) else { continue }
            sample.last = image
            pixel.draw(point, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            sample.colors.insert(pixel.data!.load(as: UInt32.self))
            if sample.colors.count == 3 {
                verified[sample.role, default: 0] += 1
                sample.last = nil
            }
        }
    }

    var passed: Bool {
        if ReplayImageProtocol.gifStress {
            return verified.values.allSatisfy { $0 >= 10 }
        }
        return verified["avatar"] == 0 && verified["post", default: 0] > 0
    }
}
