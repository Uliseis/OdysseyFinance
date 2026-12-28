import SwiftUI

extension Color {
    init?(hex: String?) {
        guard var s = hex?.trimmingCharacters(in: .whitespaces) else { return nil }
        if s.hasPrefix("#") { s.removeFirst() }
        guard s.count == 6, let v = UInt64(s, radix: 16) else { return nil }
        var rgb = [v >> 16, v >> 8, v].map { Double($0 & 0xFF) / 255 }
        // Pure screen colours (#00ff00, #00ffff), which some groups carry from the web app, glare
        // next to the rest of the palette: same hue, toned down.
        if let high = rgb.max(), let low = rgb.min(), high >= 0.95, (high - low) / high >= 0.95 {
            rgb = rgb.map { 0.24 + ($0 - low) / (high - low) * 0.52 }
        }
        self.init(.sRGB, red: rgb[0], green: rgb[1], blue: rgb[2])
    }
}
