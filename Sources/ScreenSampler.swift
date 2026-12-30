import Foundation
import CoreGraphics
import ScreenCaptureKit

private final class ResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }
    func finish(_ result: Result<T, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}

/// Returns when the operation finishes or the time is up, whichever is first.
/// ScreenCaptureKit calls may never return if the display sleeps during one, so
/// this deliberately does not wait for a stuck operation the way a task group would.
func withTimeout<T>(seconds: Double, _ operation: @escaping () async throws -> T) async throws -> T {
    return try await withCheckedThrowingContinuation { continuation in
        let once = ResumeOnce(continuation)
        let work = Task {
            do { once.finish(.success(try await operation())) }
            catch { once.finish(.failure(error)) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            work.cancel()
            once.finish(.failure(GlowError.captureTimeout))
        }
    }
}

struct ScreenSampler {
    let displayID: CGDirectDisplayID
    let filter: SCContentFilter
    let configuration: SCStreamConfiguration

    static func mainDisplay() async throws -> ScreenSampler {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { throw GlowError.noDisplay }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let configuration = SCStreamConfiguration()
        configuration.width = 320
        configuration.height = max(90, Int(320 * Double(display.height) / Double(max(1, display.width))))
        configuration.showsCursor = false
        return ScreenSampler(displayID: display.displayID, filter: filter, configuration: configuration)
    }

    static func isPermissionError(_ error: Error) -> Bool {
        let error = error as NSError
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.userDeclined.rawValue
    }

    func colors(layout: LEDLayout) async throws -> [RGB] {
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        return try Self.sample(image: image, layout: layout)
    }

    static func sample(image: CGImage, layout: LEDLayout) throws -> [RGB] {
        guard layout.valid else { throw GlowError.setup }
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ok = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { throw GlowError.noDisplay }
        func zone(_ x: Int, _ y: Int, _ width: Int, _ height: Int) -> RGB {
            var r = 0, g = 0, b = 0, n = 0
            for yy in max(0, y)..<min(h, y + max(1, height)) {
                for xx in max(0, x)..<min(w, x + max(1, width)) {
                    let i = (yy * w + xx) * 4
                    r += Int(pixels[i]); g += Int(pixels[i + 1]); b += Int(pixels[i + 2]); n += 1
                }
            }
            guard n > 0 else { return .black }
            return RGB(r: UInt8(r / n), g: UInt8(g / n), b: UInt8(b / n))
        }
        let dx = max(1, w / 12), dy = max(1, h / 12)
        func side(_ n: Int, x: Int) -> [RGB] {
            (0..<n).map { i in
                let y = i * h / n
                return zone(x, y, dx, max(1, (i + 1) * h / n - y))
            }
        }
        let left = side(layout.left, x: 0)
        let right = side(layout.right, x: w - dx)
        let top = (0..<layout.top).map { i -> RGB in
            let x = i * w / layout.top
            return zone(x, 0, max(1, (i + 1) * w / layout.top - x), dy)
        }
        if layout.startsRight {
            return Array(right.reversed()) + Array(top.reversed()) + left
        }
        return Array(left.reversed()) + top + right
    }
}
