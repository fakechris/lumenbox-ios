import CoreGraphics
import Foundation
import ImageIO

public enum ImageThumbnail {
    public static func make(from data: Data) -> CGImage? {
        guard data.count <= AgentWork.inlineImageAtMostBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_200,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
