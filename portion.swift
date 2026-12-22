// Which portion of the screen a selection took. screencapture's crosshair is Apple's own and tells nobody where the person
// dragged it, but the picture it writes carries the place, as macOS's own screenshots do: the extended attribute
// kMDItemScreenCaptureGlobalRect, a property list of four numbers (x, y, width, height) in points, on the desktop of all
// displays with its origin at the top left of the main one. That is what screencapture -R and CGDisplayBounds speak too.

import Foundation

enum Portion {
    static let attribute = "com.apple.metadata:kMDItemScreenCaptureGlobalRect"

    /// The portion a picture was taken from; nil when macOS did not write it down.
    static func of(_ file: URL) -> CGRect? {
        let size = getxattr(file.path, attribute, nil, 0, 0, 0)
        guard size > 0, size < 4096 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard getxattr(file.path, attribute, &bytes, size, 0, 0) == size else { return nil }
        return decode(Data(bytes))
    }

    static func decode(_ data: Data) -> CGRect? {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [Any] else { return nil }
        let n = list.compactMap { ($0 as? NSNumber)?.doubleValue }
        guard n.count == 4, list.count == 4, n.allSatisfy({ $0.isFinite && abs($0) < 1_000_000 }), n[2] >= 1, n[3] >= 1 else { return nil }
        return CGRect(x: n[0], y: n[1], width: n[2], height: n[3])
    }
}
