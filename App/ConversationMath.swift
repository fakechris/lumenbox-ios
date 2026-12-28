import SwiftMath
import SwiftUI
import UIKit

/// Template images follow the surrounding text colour, including in dark mode.
@MainActor
final class ConversationMath {
    private static let cache: NSCache<NSString, ConversationMath> = {
        let cache = NSCache<NSString, ConversationMath>()
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    let image: UIImage
    let descent: CGFloat

    private init(image: UIImage, descent: CGFloat) {
        self.image = image.withRenderingMode(.alwaysTemplate)
        self.descent = descent
    }

    static func render(_ latex: String, size: CGFloat, display: Bool) -> ConversationMath? {
        guard latex.utf8.count <= 1024 else { return nil }
        let key = [String(display), String(Double(size)), latex].joined(separator: ":") as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let label = MTMathUILabel(frame: .zero)
        label.labelMode = display ? .display : .text
        label.fontSize = size
        label.textColor = .black
        label.backgroundColor = .clear
        label.latex = latex
        guard label.error == nil else { return nil }
        let bounds = label.intrinsicContentSize
        // Bound raster memory even for pathological dimensions in a short expression.
        guard bounds.width > 0, bounds.height > 0, bounds.width <= 4096, bounds.height <= 1024,
              bounds.width * bounds.height <= 256_000 else { return nil }
        label.frame.size = CGSize(width: ceil(bounds.width) + 2, height: ceil(bounds.height) + 2)
        label.layoutIfNeeded()
        guard let list = label.displayList else { return nil }
        let image = UIGraphicsImageRenderer(size: label.bounds.size).image { renderer in
            // SwiftMath lays out glyphs in Core Text's bottom-left coordinate system.
            let context = renderer.cgContext
            context.translateBy(x: 0, y: label.bounds.height)
            context.scaleBy(x: 1, y: -1)
            list.draw(context)
        }
        let result = ConversationMath(image: image, descent: list.descent + 1)
        cache.setObject(result, forKey: key, cost: (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0))
        return result
    }
}
