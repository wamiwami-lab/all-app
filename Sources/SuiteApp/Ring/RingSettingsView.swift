import IrodoriTTSV5
import SwiftUI

/// Settings: bridge endpoint, on-device voice model, and the voice route.
struct RingSettingsView: View {
    @EnvironmentObject private var state: RingAppState
    @AppStorage(BridgeClient.urlDefaultsKey)
    private var bridgeURL: String = RingConfig.defaultBridgeURLString
    @AppStorage(STTRoute.defaultsKey)
    private var sttRoute: String = STTRoute.auto.rawValue

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("ブリッジURL", text: $bridgeURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button("初期値に戻す") {
                        bridgeURL = RingConfig.defaultBridgeURLString
                    }
                } header: {
                    Text("ブリッジ（K70）")
                } footer: {
                    Text("自宅サーバーK70のブリッジのアドレスです。常にTailscale経由（100.100.226.11）で接続するので、自宅でも外出先でも同じアドレスのままで大丈夫です。iPhoneのTailscaleをONにしておいてください。")
                }

                Section {
                    Picker("文字起こし経路", selection: $sttRoute) {
                        ForEach(STTRoute.allCases, id: \.rawValue) { route in
                            Text(route.label).tag(route.rawValue)
                        }
                    }
                } header: {
                    Text("文字起こし")
                } footer: {
                    Text("KanariaはK70上の音声認識で、駅などの騒音下でもiOS標準より聞き取れます。自動ではiOS標準とKanariaを並行に走らせ、先に聞き取れた方を使います（静かな場所ではiOS標準が速く、騒音下ではKanariaが拾います）。どちらも聞き取れなかったときは、モデル取得済みなら端末内のHaasで聞き直します（K70に届かないときの保険です）。録音音声はブリッジ経由でK70へ送られます（保存はされません）。Haasのみの経路では音声は端末外へ送られません。")
                }

                HaasSettingsSection(haas: state.haas)

                IrodoriSettingsSection(voice: state.voice)

                Section {
                    LabeledContent("優先", value: "端末内ジャービス声（Irodori）")
                    LabeledContent("次点", value: "ジャービス声（K70経由）")
                    LabeledContent("不通時", value: "iOS標準TTSにフォールバック")
                } header: {
                    Text("返信の声")
                } footer: {
                    Text("モデルをダウンロードすると、返信はこの端末の中で合成して読み上げます。合成できない場合は、ブリッジが返した音声（K70のtts-effect）、それも無ければ端末の標準音声で読み上げます。")
                }

                Section {
                    LabeledContent("文字起こし", value: "Kanaria（K70）/ iOS標準 / Haas（端末内）")
                    LabeledContent("入力", value: "iPhoneマイク / 指輪マイク（BLE）")
                } header: {
                    Text("このアプリについて")
                }
            }
            .navigationTitle("設定")
            .onAppear { state.voice.refresh(); state.haas.refresh() }
        }
    }
}

/// On-device voice (Irodori TTS v5) model management and toggles.
private struct IrodoriSettingsSection: View {
    @EnvironmentObject private var state: RingAppState
    @ObservedObject var voice: IrodoriVoice
    @AppStorage(IrodoriVoice.enabledDefaultsKey) private var enabled = true
    @AppStorage(IrodoriVoice.chorusDefaultsKey) private var chorus = true
    @AppStorage(IrodoriVoice.speedDefaultsKey)
    private var speed = IrodoriVoice.defaultSpeed
    @State private var confirmingDelete = false

    var body: some View {
        Section {
            Toggle("端末内ジャービス声を使う", isOn: $enabled)
            Toggle("コーラスエフェクト", isOn: $chorus)
            Picker("合成モデル", selection: Binding(
                get: { voice.sampler },
                set: { voice.setSampler($0) }
            )) {
                Text("MeanFlow（4ステップ）").tag(IrodoriV5Sampler.meanFlow)
                Text("PDD 2ステップ（蒸留）").tag(IrodoriV5Sampler.pdd2)
                    .disabled(voice.pddInstalled[.pdd2] != true)
                Text("PDD 4ステップ（蒸留）").tag(IrodoriV5Sampler.pdd4)
                    .disabled(voice.pddInstalled[.pdd4] != true)
            }
            if voice.installed {
                ForEach([IrodoriV5Sampler.pdd2, .pdd4], id: \.self) { sampler in
                    if voice.pddDownloading == sampler {
                        ProgressView(value: voice.pddFraction ?? 0) {
                            Text("PDDパックをダウンロード中…")
                        }
                    } else if voice.pddInstalled[sampler] == true {
                        Button(role: .destructive) {
                            voice.deletePddPack(sampler)
                        } label: {
                            Label(
                                "\(sampler == .pdd2 ? "PDD 2ステップ" : "PDD 4ステップ")パックを削除",
                                systemImage: "trash")
                        }
                    } else {
                        Button {
                            voice.downloadPddPack(sampler)
                        } label: {
                            Label(
                                "\(sampler == .pdd2 ? "PDD 2ステップ" : "PDD 4ステップ")パックを取得（約256MB）",
                                systemImage: "arrow.down.circle")
                        }
                        .disabled(voice.pddDownloading != nil)
                    }
                }
            }
            Stepper(value: $speed, in: 0.8...1.6, step: 0.05) {
                LabeledContent(
                    "再生速度",
                    value: String(format: "%.2f倍", speed))
            }

            if voice.downloading {
                VStack(alignment: .leading, spacing: 8) {
                    if let fraction = voice.downloadFraction {
                        ProgressView(value: fraction) {
                            Text("モデルをダウンロード中…")
                        } currentValueLabel: {
                            Text(voice.downloadBytesText ?? "")
                                .monospacedDigit()
                        }
                    } else {
                        ProgressView("配布情報を確認中…")
                    }
                    Button("中止") { voice.cancelDownload() }
                        .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
            } else if voice.installed {
                LabeledContent(
                    "モデル",
                    value: "ダウンロード済み（\(IrodoriVoice.formatBytes(voice.installedBytes))）")
                Button("声をテスト") { state.testIrodoriVoice() }
                    .disabled(state.phase != .idle || !enabled)
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("モデルを削除", systemImage: "trash")
                }
            } else {
                Button {
                    voice.downloadModel()
                } label: {
                    Label(
                        voice.partialBytes > 0
                            ? "モデルのダウンロードを再開"
                            : "モデルをダウンロード（約1.46GB）",
                        systemImage: "arrow.down.circle")
                }
                LabeledContent(
                    "端末の空き容量",
                    value: IrodoriVoice.formatBytes(voice.freeBytes))
                if voice.partialBytes > 0 {
                    Button(role: .destructive) {
                        voice.discardPartial()
                    } label: {
                        Label(
                            "一時ファイルを削除（\(IrodoriVoice.formatBytes(voice.partialBytes))）",
                            systemImage: "trash")
                    }
                }
            }

            if let message = voice.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("端末内ジャービス声（Irodori）")
        } footer: {
            Text("モデルはHugging Faceから取得し、この端末内だけに保存します（Wi-Fi推奨、ダウンロード中はアプリを開いたままにしてください）。参照音声は同梱済みです。モデルが無い間はK70経由の声で読み上げます。音声合成: Irodori TTS v5（Corvelis/irodori-tts-coreml、Apache-2.0）。")
        }
        .confirmationDialog(
            "モデルを削除しますか？", isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("削除", role: .destructive) { voice.deleteModel() }
        } message: {
            Text("約1.46GBのモデルを端末から削除します。返信はK70経由の声に戻ります。")
        }
        .onChange(of: enabled) { _, newValue in
            if newValue { voice.preload() }
        }
    }
}

/// On-device transcription (Haas-ja) model management and toggle.
private struct HaasSettingsSection: View {
    @ObservedObject var haas: HaasTranscriber
    @AppStorage(HaasTranscriber.enabledDefaultsKey) private var enabled = true
    @State private var confirmingDelete = false

    var body: some View {
        Section {
            Toggle("端末内文字起こし（Haas）を使う", isOn: $enabled)

            if haas.downloading {
                VStack(alignment: .leading, spacing: 8) {
                    if let fraction = haas.downloadFraction {
                        ProgressView(value: fraction) {
                            Text("モデルをダウンロード中…")
                        } currentValueLabel: {
                            Text(haas.downloadBytesText ?? "")
                                .monospacedDigit()
                        }
                    } else {
                        ProgressView("ダウンロードを開始中…")
                    }
                    Button("中止") { haas.cancelDownload() }
                        .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
            } else if haas.installed {
                LabeledContent(
                    "モデル",
                    value: "ダウンロード済み（\(HaasTranscriber.formatBytes(HaasTranscriber.expectedBytes))）")
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("モデルを削除", systemImage: "trash")
                }
            } else {
                Button {
                    haas.downloadModel()
                } label: {
                    Label(
                        "モデルをダウンロード（約167MB）",
                        systemImage: "arrow.down.circle")
                }
                LabeledContent(
                    "端末の空き容量",
                    value: HaasTranscriber.formatBytes(haas.freeBytes))
            }

            if let message = haas.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("端末内文字起こし（Haas）")
        } footer: {
            Text("モデルはHugging Faceから取得し、SHA-256で検証してこの端末内だけに保存します。自動経路では、iOS標準とKanariaのどちらも聞き取れなかったときに端末内で聞き直します（オフライン保険）。文字起こし: Haas-ja（Third Intelligence原版の三値版、Studio Yebisu、Apache-2.0）。推論エンジン: Haas-Voiceのhaas-core（Apache-2.0）。")
        }
        .confirmationDialog(
            "モデルを削除しますか？", isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("削除", role: .destructive) { haas.deleteModel() }
        } message: {
            Text("約167MBのモデルを端末から削除します。文字起こしはiOS標準とKanariaのみに戻ります。")
        }
    }
}
