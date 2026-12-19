import PhotosUI
import SwiftUI

struct CameraView: View {
    var switchToHistory: () -> Void

    @StateObject private var camera = CameraManager()
    @State private var editorSeed: EditorSeed?
    @State private var batchSeed: BatchSeed?
    @State private var pickerItems: [PhotosPickerItem] = []

    /// Shooting flow: captured photos wait here instead of being sent
    /// one by one. They are sent together from BatchSendView.
    @State private var staged: [StagedPhoto] = []
    @State private var trayEditSeed: TrayEditSeed?
    @State private var notice: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            CameraPreview(session: camera.session)
                .ignoresSafeArea()

            VStack {
                Spacer()

                if !staged.isEmpty {
                    trayPanel
                }

                HStack(alignment: .center) {
                    PhotosPicker(selection: $pickerItems,
                                 maxSelectionCount: BatchSendView.maxCount,
                                 matching: .images) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 26))
                            .foregroundStyle(.white)
                            .frame(width: 56, height: 56)
                            .background(Color.white.opacity(0.15), in: Circle())
                    }
                    .frame(maxWidth: .infinity)

                    Button {
                        capture()
                    } label: {
                        Circle()
                            .fill(Color.white)
                            .frame(width: 76, height: 76)
                            .overlay(
                                Circle()
                                    .stroke(Color.white.opacity(0.6), lineWidth: 3)
                                    .frame(width: 90, height: 90)
                            )
                    }
                    .frame(maxWidth: .infinity)

                    Color.clear
                        .frame(width: 56, height: 56)
                        .frame(maxWidth: .infinity)
                }
                .padding(.bottom, 28)
            }

            if let message = camera.errorMessage ?? notice {
                VStack {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.white)
                        .padding(12)
                        .background(Color.red.opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                        .padding()
                    Spacer()
                }
            }
        }
        .onAppear { camera.start() }
        .onDisappear { camera.stop() }
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task {
                var images: [UIImage] = []
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        images.append(image.normalizedOrientation())
                    }
                }
                pickerItems = []
                if images.count == 1 {
                    editorSeed = EditorSeed(image: images[0])
                } else if images.count > 1 {
                    batchSeed = BatchSeed(images: images, returnsToTray: false)
                }
            }
        }
        .fullScreenCover(item: $editorSeed) { seed in
            EditorView(image: seed.image, onSent: { switchToHistory() })
        }
        .fullScreenCover(item: $trayEditSeed) { seed in
            EditorView(image: seed.image, onSent: {}, onEdited: { edited in
                if let index = staged.firstIndex(where: { $0.id == seed.id }) {
                    staged[index].image = edited
                }
            })
        }
        .fullScreenCover(item: $batchSeed) { seed in
            BatchSendView(
                initialImages: seed.images,
                onSent: { switchToHistory() },
                onClose: seed.returnsToTray
                    ? { remaining in
                        staged = remaining.map { StagedPhoto(image: $0) }
                    }
                    : nil
            )
        }
    }

    // MARK: - Staging tray

    private var trayPanel: some View {
        VStack(spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(staged) { photo in
                        ZStack(alignment: .topTrailing) {
                            Button {
                                trayEditSeed = TrayEditSeed(id: photo.id, image: photo.image)
                            } label: {
                                Image(uiImage: photo.image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 56, height: 56)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            Button {
                                staged.removeAll { $0.id == photo.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 18))
                                    .foregroundStyle(.white, .black.opacity(0.55))
                            }
                            .offset(x: 6, y: -6)
                        }
                        .padding(.top, 6)
                        .padding(.trailing, 6)
                    }
                }
                .padding(.horizontal, 4)
            }

            HStack(spacing: 12) {
                Button {
                    capture()
                } label: {
                    Label("もう1枚撮る", systemImage: "plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .tint(.white)
                .disabled(staged.count >= BatchSendView.maxCount)

                Button {
                    notice = nil
                    batchSeed = BatchSeed(images: staged.map { $0.image }, returnsToTray: true)
                } label: {
                    Text("送信（\(staged.count)枚）")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(Color.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }

    private func capture() {
        guard staged.count < BatchSendView.maxCount else {
            notice = "最大\(BatchSendView.maxCount)枚までです。先に送信してください。"
            return
        }
        if let image = camera.captureStill() {
            staged.append(StagedPhoto(image: image))
            notice = nil
        }
    }
}

private struct StagedPhoto: Identifiable {
    let id = UUID()
    var image: UIImage
}

private struct TrayEditSeed: Identifiable {
    let id: UUID
    let image: UIImage
}

private struct EditorSeed: Identifiable {
    let id = UUID()
    let image: UIImage
}

private struct BatchSeed: Identifiable {
    let id = UUID()
    let images: [UIImage]
    let returnsToTray: Bool
}
