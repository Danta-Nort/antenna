// SPDX-License-Identifier: AGPL-3.0-only
// A group's photo (group_photo.dart): the system's photo picker, then the same crop as the owner's own picture
// (`PhotoCropView`: drag and pinch under a circle, "Use photo" gives the 512 × 512 square inside it). Only what was
// cropped goes on, to `GroupPhotoFile` and the core, which checks it and rebuilds it before any member sees it.

import PhotosUI
import SwiftUI
import UIKit

extension View {
    /// The photo picker while `isPresented`, then the crop; `onCropped` gets the cropped square.
    func croppedPhotoPicker(isPresented: Binding<Bool>, onCropped: @escaping (UIImage) -> Void) -> some View {
        modifier(CroppedPhotoPicker(isPresented: isPresented, onCropped: onCropped))
    }
}

private struct CroppedPhotoPicker: ViewModifier {
    @Binding var isPresented: Bool
    let onCropped: (UIImage) -> Void

    @State private var item: PhotosPickerItem?
    @State private var cropping: GroupCropImage?

    func body(content: Content) -> some View {
        content
            .photosPicker(isPresented: $isPresented, selection: $item, matching: .images)
            .onChange(of: item) { _, new in
                guard let new else { return }
                Task {
                    if let data = try? await new.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        cropping = GroupCropImage(image: image)
                    }
                    item = nil
                }
            }
            .fullScreenCover(item: $cropping) { c in
                PhotoCropView(image: c.image) { out in
                    cropping = nil
                    onCropped(out)
                } onCancel: { cropping = nil }
            }
    }
}

private struct GroupCropImage: Identifiable {
    let id = UUID()
    let image: UIImage
}
