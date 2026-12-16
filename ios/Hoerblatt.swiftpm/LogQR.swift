import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

// The Fehlersuche report as QR codes: the teacher scans them one after the other with a phone and pastes the text
// into the chat with the developer (sharing a text file from the iPad was hard). Nothing leaves the iPad by itself.

struct LogQRView: View {
    let parts: [String]
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text(headline())
                    .font(.hb(.title2))
                qrPicture()
                Text("Mit der Handy-Kamera scannen, den Text kopieren und dem Entwickler schicken. Dann weiter.")
                    .font(.hb(.footnote))
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                stepButtons()
            }
            .padding()
            .navigationTitle("Fehlersuche als QR-Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
        }
    }

    private func headline() -> String {
        return "Code " + String(index + 1) + " von " + String(parts.count)
    }

    private func qrPicture() -> AnyView {
        guard index < parts.count, let image = logQRImage(parts[index]) else {
            return AnyView(Text("Der QR-Code ließ sich nicht erzeugen."))
        }
        let picture = Image(uiImage: image)
            .interpolation(.none)
            .resizable()
            .scaledToFit()
            .frame(maxWidth: 520, maxHeight: 520)
            .padding(16)
            .background(Color.white)
        return AnyView(picture)
    }

    private func stepButtons() -> some View {
        HStack(spacing: 24) {
            Button(action: { if index > 0 { index -= 1 } }) {
                Label("Zurück", systemImage: "chevron.left")
            }
            .disabled(index == 0)
            Button(action: { if index + 1 < parts.count { index += 1 } }) {
                Label("Weiter", systemImage: "chevron.right")
            }
            .disabled(index + 1 >= parts.count)
        }
        .font(.hb(.title3))
        .buttonStyle(.bordered)
    }
}

/// A QR code of the text, sharp (each module whole pixels, no smoothing).
func logQRImage(_ text: String) -> UIImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
    let context = CIContext()
    guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    return UIImage(cgImage: cg)
}
