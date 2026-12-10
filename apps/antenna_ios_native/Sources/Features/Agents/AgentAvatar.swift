// SPDX-License-Identifier: AGPL-3.0-only
// An agent's picture: one of the app's drawn animals (`set1/fox`, the same files the Flutter app ships) when the catalog
// names one, otherwise a soft-gradient monogram, like the system's contact monograms.

import SwiftUI
import UIKit

struct AgentAvatar: View {
    let name: String
    var icon: String?
    var size: CGFloat = 48

    var body: some View {
        Group {
            if let image = Self.image(icon) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.66), Color(white: 0.5)], startPoint: .top, endPoint: .bottom)
                    Text(Self.initials(name))
                        .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    nonisolated(unsafe) private static var cache: [String: UIImage] = [:]

    private static func image(_ icon: String?) -> UIImage? {
        guard let icon, let animal = icon.split(separator: "/").last.map(String.init) else { return nil }
        if let hit = cache[animal] { return hit }
        guard let url = Bundle.main.url(forResource: "\(animal)-512", withExtension: "webp", subdirectory: "set1"),
              let image = UIImage(contentsOfFile: url.path) else { return nil }
        cache[animal] = image
        return image
    }

    static func initials(_ name: String) -> String {
        let words = name.split(separator: " ").prefix(2)
        let s = words.compactMap { $0.first.map(String.init) }.joined().uppercased()
        return s.isEmpty ? "?" : s
    }
}
