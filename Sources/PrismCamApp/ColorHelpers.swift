import SwiftUI
import AppKit
import PrismCamCore

public extension Color {
    init(rgba: RGBA) {
        self.init(.sRGB, red: rgba.r, green: rgba.g, blue: rgba.b, opacity: rgba.a)
    }

    var toRGBA: RGBA {
        let nsColor = NSColor(self).usingColorSpace(.sRGB) ?? NSColor.white
        return RGBA(
            r: Double(nsColor.redComponent),
            g: Double(nsColor.greenComponent),
            b: Double(nsColor.blueComponent),
            a: Double(nsColor.alphaComponent)
        )
    }
}

public func rgbaColorBinding(_ binding: Binding<RGBA>) -> Binding<Color> {
    Binding<Color>(
        get: { Color(rgba: binding.wrappedValue) },
        set: { binding.wrappedValue = $0.toRGBA }
    )
}
