// SPDX-License-Identifier: AGPL-3.0-only
// A contact's or the owner's picture: one of the app's drawn animals (the same files the Flutter app ships,
// apps/antenna_desktop/assets/avatars/set1), or initials on a soft gradient like the system's contact monograms.

import SwiftUI
import UIKit

struct Avatar: View {
    let picture: Picture
    var size: CGFloat = 52

    var body: some View {
        Group {
            if let name = picture.drawn, let image = Self.image(name) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    LinearGradient(colors: [Color(white: 0.66), Color(white: 0.52)], startPoint: .top,
                                   endPoint: .bottom)
                    Text(picture.initials)
                        .font(.system(size: size * 0.38, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private static var cache: [String: UIImage] = [:]

    static func image(_ animal: String) -> UIImage? {
        if let hit = cache[animal] { return hit }
        guard let url = Bundle.main.url(forResource: "\(animal)-512", withExtension: "webp", subdirectory: "set1"),
              let image = UIImage(contentsOfFile: url.path)
        else { return nil }
        cache[animal] = image
        return image
    }
}
