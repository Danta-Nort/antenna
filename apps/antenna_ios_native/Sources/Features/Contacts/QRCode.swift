// SPDX-License-Identifier: AGPL-3.0-only
// QR codes both ways. Drawing: CoreImage's `CIQRCodeGenerator` over the same text the Flutter app encodes (the invite's
// short code `HTTPS://ANTENNA.CONTACT/#…` or its whole link, a verify code's `antenna://verify#…`), dark modules on
// white paper so any camera reads it in either theme, scaled by whole modules without smoothing; with a picture in
// the middle at level Q (25 % may be lost; the picture hides about 3 %), without one at level M (brand_qr.dart).
// Scanning: VisionKit's `DataScannerViewController` full screen with the prompt on top and Cancel at the bottom; the
// first QR code it reads closes it (as `AntennaPlatform.swift` scanQr). Nothing here logs what was scanned: an invite
// link is a secret until used.

import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import UIKit
import VisionKit

/// A QR code of [text], [side] points wide, on white paper with a quiet zone, and an optional picture in the middle.
struct QRCodeImage: View {
    let text: String
    var side: CGFloat = 260
    var center: AnyView?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous).fill(Color.white)
            if let image = Self.image(text, level: center == nil ? "M" : "Q") {
                Image(uiImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .padding(side * 0.07)
                    .accessibilityHidden(true)
            }
            if let center {
                center
                    .frame(width: side * 0.18, height: side * 0.18)
                    .padding(4)
                    .background(Circle().fill(Color.white))
            }
        }
        .frame(width: side, height: side)
        .shadow(color: .black.opacity(0.12), radius: 18, y: 6)
    }

    /// The code's modules, one pixel each; the view scales them by whole modules.
    static func image(_ text: String, level: String) -> UIImage? {
        let f = CIFilter.qrCodeGenerator()
        f.message = Data(text.utf8)
        f.correctionLevel = level
        guard let out = f.outputImage else { return nil }
        let ctx = CIContext(options: [.useSoftwareRenderer: false])
        guard let cg = ctx.createCGImage(out, from: out.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Scanning

enum QRScan {
    /// The camera can scan here (a real iPhone with a camera; never the simulator).
    @MainActor static var available: Bool {
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }
}

extension View {
    /// The camera's scanner, full screen, while [isPresented]; [onResult] gets the first code's text, or `nil` when
    /// the person closed it.
    func qrScanner(isPresented: Binding<Bool>, prompt: String, onResult: @escaping (String?) -> Void) -> some View {
        fullScreenCover(isPresented: isPresented) {
            QRScannerScreen(prompt: prompt) { text in
                isPresented.wrappedValue = false
                onResult(text)
            }
            .ignoresSafeArea()
        }
    }
}

private struct QRScannerScreen: View {
    let prompt: String
    let done: (String?) -> Void

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if QRScan.available {
                QRScannerView(done: done).ignoresSafeArea()
            } else {
                Text(tr("phoneScanUnavailable"))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding()
            }
            VStack {
                if !prompt.isEmpty {
                    Text(prompt)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .glassEffect(.regular.tint(.black.opacity(0.35)), in: .capsule)
                        .padding(.top, 24)
                        .padding(.horizontal, 24)
                }
                Spacer()
                Button(tr("commonCancel")) { done(nil) }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .padding(.bottom, 24)
                    .accessibilityIdentifier("qr-scan-cancel")
            }
        }
    }
}

/// `DataScannerViewController` for QR codes; the first one read ends the scan.
private struct QRScannerView: UIViewControllerRepresentable {
    let done: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(done: done) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true)
        scanner.delegate = context.coordinator
        try? scanner.startScanning()
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private var done: ((String?) -> Void)?
        init(done: @escaping (String?) -> Void) { self.done = done }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem])
        {
            for item in addedItems {
                if case .barcode(let code) = item, let text = code.payloadStringValue, !text.isEmpty {
                    dataScanner.stopScanning()
                    let d = done
                    done = nil
                    d?(text)
                    return
                }
            }
        }
    }
}
