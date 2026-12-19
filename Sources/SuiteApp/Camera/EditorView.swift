import SwiftUI

/// Crop / rotate editor, then the send step.
///
/// Crop state is a normalized rect (0...1) over the rotated image. The
/// overlay lets the user drag the rect to move it and drag its four corner
/// handles to resize it.
struct EditorView: View {
    let image: UIImage
    var onSent: () -> Void
    /// Staging-tray flow only: when set, "決定" hands the edited image
    /// back to the caller instead of moving to this view's own send
    /// step, so the photo stays in the tray until the batch is sent.
    var onEdited: ((UIImage) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    @State private var quarterTurns = 0
    @State private var crop = CGRect(x: 0.04, y: 0.04, width: 0.92, height: 0.92)
    @State private var dragStart: CGRect?
    @State private var finalImage: UIImage?
    @State private var note = ""
    @State private var isSending = false
    @State private var sendError: String?

    private var rotatedImage: UIImage { image.rotated(quarterTurns: quarterTurns) }

    var body: some View {
        NavigationStack {
            Group {
                if let finalImage {
                    sendStep(finalImage)
                } else {
                    editStep
                }
            }
            .navigationTitle(finalImage == nil ? "切り抜き・回転" : "送信の確認")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
            }
        }
    }

    // MARK: - Edit step

    private var editStep: some View {
        VStack(spacing: 16) {
            GeometryReader { geo in
                let display = aspectFit(size: rotatedImage.size, in: geo.size)
                let imageRect = CGRect(
                    x: (geo.size.width - display.width) / 2,
                    y: (geo.size.height - display.height) / 2,
                    width: display.width, height: display.height)
                let cropRect = CGRect(
                    x: imageRect.minX + crop.minX * imageRect.width,
                    y: imageRect.minY + crop.minY * imageRect.height,
                    width: crop.width * imageRect.width,
                    height: crop.height * imageRect.height)

                ZStack {
                    Color.black
                    Image(uiImage: rotatedImage)
                        .resizable()
                        .frame(width: display.width, height: display.height)
                        .position(x: imageRect.midX, y: imageRect.midY)

                    // Dim everything outside the crop rect.
                    Path { path in
                        path.addRect(CGRect(origin: .zero, size: geo.size))
                        path.addRect(cropRect)
                    }
                    .fill(Color.black.opacity(0.55), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)

                    Rectangle()
                        .stroke(Color.teal, lineWidth: 2)
                        .frame(width: cropRect.width, height: cropRect.height)
                        .contentShape(Rectangle())
                        .position(x: cropRect.midX, y: cropRect.midY)
                        .gesture(moveGesture(imageRect: imageRect))

                    ForEach(Corner.allCases, id: \.self) { corner in
                        Circle()
                            .fill(Color.teal)
                            .frame(width: 28, height: 28)
                            .overlay(Circle().stroke(Color.white, lineWidth: 2))
                            .frame(width: 48, height: 48)
                            .contentShape(Rectangle())
                            .position(cornerPoint(corner, in: cropRect))
                            .gesture(resizeGesture(corner: corner, imageRect: imageRect))
                    }
                }
            }

            HStack(spacing: 28) {
                Button {
                    quarterTurns -= 1
                } label: {
                    Label("左回転", systemImage: "rotate.left")
                }
                Button {
                    quarterTurns += 1
                } label: {
                    Label("右回転", systemImage: "rotate.right")
                }
            }
            .font(.callout)

            HStack(spacing: 16) {
                Button("撮り直す") { dismiss() }
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                Button("決定") {
                    let edited = rotatedImage.cropped(normalizedRect: crop) ?? rotatedImage
                    if let onEdited {
                        onEdited(edited)
                        dismiss()
                    } else {
                        finalImage = edited
                    }
                }
                .buttonStyle(.borderedProminent)
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
        .background(Color.black)
    }

    // MARK: - Send step

    private func sendStep(_ final: UIImage) -> some View {
        VStack(spacing: 16) {
            Image(uiImage: final)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 380)
                .clipShape(RoundedRectangle(cornerRadius: 8))

            TextField("聞きたいこと（任意）", text: $note, axis: .vertical)
                .lineLimit(2...4)
                .textFieldStyle(.roundedBorder)

            if let sendError {
                Text(sendError)
                    .font(.callout)
                    .foregroundStyle(.red)
            }

            Button {
                Task { await send(final) }
            } label: {
                if isSending {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                } else {
                    Text("送信する")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(isSending)

            Button("切り抜きに戻る") { finalImage = nil }
                .disabled(isSending)

            Spacer()
        }
        .padding()
    }

    private func send(_ final: UIImage) async {
        isSending = true
        sendError = nil
        do {
            let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = try await APIClient.submitPhoto(final, note: trimmed.isEmpty ? nil : trimmed)
            LocalStore.save(id: id, image: final, note: trimmed.isEmpty ? nil : trimmed)
            isSending = false
            onSent()
            dismiss()
        } catch {
            isSending = false
            sendError = "送信に失敗しました: \(error.localizedDescription)"
        }
    }

    // MARK: - Crop gestures

    private enum Corner: CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight
    }

    private func cornerPoint(_ corner: Corner, in rect: CGRect) -> CGPoint {
        switch corner {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.minY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        }
    }

    private func moveGesture(imageRect: CGRect) -> some Gesture {
        DragGesture()
            .onChanged { value in
                if dragStart == nil { dragStart = crop }
                guard let start = dragStart else { return }
                var next = start
                next.origin.x += value.translation.width / imageRect.width
                next.origin.y += value.translation.height / imageRect.height
                next.origin.x = min(max(next.origin.x, 0), 1 - next.width)
                next.origin.y = min(max(next.origin.y, 0), 1 - next.height)
                crop = next
            }
            .onEnded { _ in dragStart = nil }
    }

    private func resizeGesture(corner: Corner, imageRect: CGRect) -> some Gesture {
        DragGesture()
            .onChanged { value in
                if dragStart == nil { dragStart = crop }
                guard let start = dragStart else { return }
                let dx = value.translation.width / imageRect.width
                let dy = value.translation.height / imageRect.height
                // Clamp each moving edge against the fixed opposite edge of
                // the drag-start rect (the previous clamp snapped maxX/maxY
                // to 1.0, which pinned the right and bottom edges).
                let minSize: CGFloat = 0.08
                var minX = start.minX, minY = start.minY
                var maxX = start.maxX, maxY = start.maxY
                switch corner {
                case .topLeft:
                    minX = min(max(start.minX + dx, 0), start.maxX - minSize)
                    minY = min(max(start.minY + dy, 0), start.maxY - minSize)
                case .topRight:
                    maxX = max(min(start.maxX + dx, 1), start.minX + minSize)
                    minY = min(max(start.minY + dy, 0), start.maxY - minSize)
                case .bottomLeft:
                    minX = min(max(start.minX + dx, 0), start.maxX - minSize)
                    maxY = max(min(start.maxY + dy, 1), start.minY + minSize)
                case .bottomRight:
                    maxX = max(min(start.maxX + dx, 1), start.minX + minSize)
                    maxY = max(min(start.maxY + dy, 1), start.minY + minSize)
                }
                crop = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            }
            .onEnded { _ in dragStart = nil }
    }

    private func aspectFit(size: CGSize, in container: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0 else { return container }
        let scale = min(container.width / size.width, container.height / size.height)
        return CGSize(width: size.width * scale, height: size.height * scale)
    }
}
