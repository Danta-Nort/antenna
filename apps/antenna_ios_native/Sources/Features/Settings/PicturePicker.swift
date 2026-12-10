// SPDX-License-Identifier: AGPL-3.0-only
// Choosing a picture: one of the drawn animals (the app's own set), the photo library through the system's
// PhotosPicker, then a native crop (drag and pinch inside a circle) before anything is handed on. `PicturePicker` is
// reusable: it only reports what was chosen (`PictureChoice`); the caller sends it to the core.

import PhotosUI
import SwiftUI
import UIKit

enum PictureChoice {
    case drawn(String)
    case photo(UIImage)
    case remove
}

struct PicturePicker: View {
    /// The animal drawn now, if any (checked in the grid).
    var current: String?
    var hasPicture: Bool
    var onChoose: (PictureChoice) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var item: PhotosPickerItem?
    @State private var cropping: UIImage?
    @State private var loadFailed = false

    private static let animals: [String] = {
        guard let dir = Bundle.main.url(forResource: "set1", withExtension: nil),
              let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        return files.compactMap { $0.hasSuffix("-512.webp") ? String($0.dropLast("-512.webp".count)) : nil }.sorted()
    }()

    private let columns = [GridItem(.adaptive(minimum: 76), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PhotosPicker(selection: $item, matching: .images) {
                        Label(tr("pictureUsePhoto"), systemImage: "photo.on.rectangle")
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("picture-photo")

                    if loadFailed { Text(tr("pictureErrOpen")).font(.footnote).foregroundStyle(.red) }

                    Text(tr("pictureDrawnTitle")).font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(Self.animals, id: \.self) { animal in
                            Button {
                                onChoose(.drawn(animal))
                                dismiss()
                            } label: {
                                Avatar(picture: Picture(drawn: animal, initials: ""), size: 72)
                                    .overlay(alignment: .bottomTrailing) {
                                        if animal == current {
                                            Image(systemName: "checkmark.circle.fill")
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, .tint)
                                                .font(.title3)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(tr("pictureAnimal", ["animal": animal]))
                            .accessibilityAddTraits(animal == current ? .isSelected : [])
                            .accessibilityIdentifier("picture-\(animal)")
                        }
                    }

                    Text(tr("pictureAboutMine")).font(.footnote).foregroundStyle(.secondary)

                    if hasPicture {
                        Button(role: .destructive) {
                            onChoose(.remove)
                            dismiss()
                        } label: { Text(tr("pictureRemove")).frame(maxWidth: .infinity, minHeight: 44) }
                            .buttonStyle(.glass)
                            .accessibilityIdentifier("picture-remove")
                    }
                }
                .padding(16)
            }
            .navigationTitle(tr("profilePicture"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { dismiss() } }
            }
            .onChange(of: item) { _, new in
                guard let new else { return }
                Task {
                    if let data = try? await new.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                        loadFailed = false
                        cropping = image
                    } else {
                        loadFailed = true
                    }
                    item = nil
                }
            }
            .fullScreenCover(item: Binding(get: { cropping.map(CropItem.init) }, set: { if $0 == nil { cropping = nil } })) { c in
                PhotoCropView(image: c.image) { cropped in
                    onChoose(.photo(cropped))
                    cropping = nil
                    dismiss()
                } onCancel: { cropping = nil }
            }
        }
        .presentationDragIndicator(.visible)
    }
}

private struct CropItem: Identifiable {
    let id = UUID()
    let image: UIImage
}

/// Drag and pinch a photo under a circle; "Use photo" returns the square inside it at 512 x 512.
struct PhotoCropView: View {
    let image: UIImage
    var onDone: (UIImage) -> Void
    var onCancel: () -> Void

    @State private var zoom: CGFloat = 1
    @State private var offset: CGSize = .zero
    @GestureState private var dragDelta: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1

    private func geometry(side: CGFloat, zoom z: CGFloat, offset o: CGSize) -> (disp: CGSize, off: CGSize) {
        let base = side / min(image.size.width, image.size.height)
        let disp = CGSize(width: image.size.width * base * z, height: image.size.height * base * z)
        let maxX = max(0, (disp.width - side) / 2), maxY = max(0, (disp.height - side) / 2)
        return (disp, CGSize(width: min(max(o.width, -maxX), maxX), height: min(max(o.height, -maxY), maxY)))
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                let side = min(geo.size.width - 32, geo.size.height - 80, 420)
                let z = min(max(zoom * pinch, 1), 6)
                let g = geometry(side: side, zoom: z,
                                 offset: CGSize(width: offset.width + dragDelta.width, height: offset.height + dragDelta.height))
                ZStack {
                    Color.black
                    Image(uiImage: image).resizable()
                        .frame(width: g.disp.width, height: g.disp.height)
                        .offset(g.off)
                        .frame(width: side, height: side)
                        .clipShape(Circle())
                        .overlay(Circle().strokeBorder(.white.opacity(0.8), lineWidth: 2))
                        .contentShape(Circle())
                        .gesture(
                            DragGesture().updating($dragDelta) { v, s, _ in s = v.translation }
                                .onEnded { v in
                                    offset = geometry(side: side, zoom: zoom,
                                                      offset: CGSize(width: offset.width + v.translation.width,
                                                                     height: offset.height + v.translation.height)).off
                                }
                        )
                        .simultaneousGesture(
                            MagnifyGesture().updating($pinch) { v, s, _ in s = v.magnification }
                                .onEnded { v in
                                    zoom = min(max(zoom * v.magnification, 1), 6)
                                    offset = geometry(side: side, zoom: zoom, offset: offset).off
                                }
                        )
                        .accessibilityLabel(tr("pictureCropTitle"))
                    VStack {
                        Spacer()
                        Text(tr("pictureCropHintPhone")).font(.footnote).foregroundStyle(.white.opacity(0.8))
                            .multilineTextAlignment(.center).padding(.horizontal, 24).padding(.bottom, 12)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(role: .cancel) { onCancel() } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(role: .confirm) { onDone(render(side: side, zoom: zoom, offset: offset)) }
                            .accessibilityLabel(tr("pictureUseThisPhoto"))
                            .accessibilityIdentifier("picture-crop-use")
                    }
                }
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle(tr("pictureCropTitle"))
            .navigationBarTitleDisplayMode(.inline)
            // Black from edge to edge, the bar's buttons drawn over it: no light bar over the photo
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
    }

    private func render(side: CGFloat, zoom z: CGFloat, offset o: CGSize) -> UIImage {
        let g = geometry(side: side, zoom: min(max(z, 1), 6), offset: o)
        let out: CGFloat = 512, k = out / side
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: out, height: out), format: format).image { _ in
            let origin = CGPoint(x: (side - g.disp.width) / 2 + g.off.width, y: (side - g.disp.height) / 2 + g.off.height)
            image.draw(in: CGRect(x: origin.x * k, y: origin.y * k, width: g.disp.width * k, height: g.disp.height * k))
        }
    }
}
