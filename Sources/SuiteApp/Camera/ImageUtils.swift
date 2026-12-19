import UIKit

extension UIImage {
    /// Bake any EXIF orientation into the pixels (library photos may carry
    /// orientation metadata; the crop math works in raw pixel space).
    func normalizedOrientation() -> UIImage {
        if imageOrientation == .up { return self }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { _ in
            draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// Rotate by quarter turns (0...3, clockwise) at scale 1 (no resampling
    /// beyond the rotation itself).
    func rotated(quarterTurns: Int) -> UIImage {
        let turns = ((quarterTurns % 4) + 4) % 4
        if turns == 0 { return self }
        let newSize = turns % 2 == 1
            ? CGSize(width: size.height, height: size.width)
            : size
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { ctx in
            let c = ctx.cgContext
            c.translateBy(x: newSize.width / 2, y: newSize.height / 2)
            c.rotate(by: CGFloat(turns) * .pi / 2)
            draw(in: CGRect(x: -size.width / 2, y: -size.height / 2,
                            width: size.width, height: size.height))
        }
    }

    /// Crop by a normalized rect (0...1, top-left origin) in this image's
    /// own pixel space.
    func cropped(normalizedRect rect: CGRect) -> UIImage? {
        guard let cg = cgImage else { return nil }
        let pixelRect = CGRect(x: rect.minX * CGFloat(cg.width),
                               y: rect.minY * CGFloat(cg.height),
                               width: rect.width * CGFloat(cg.width),
                               height: rect.height * CGFloat(cg.height))
            .integral
            .intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !pixelRect.isNull, pixelRect.width > 1, pixelRect.height > 1,
              let cut = cg.cropping(to: pixelRect) else { return nil }
        return UIImage(cgImage: cut)
    }
}
