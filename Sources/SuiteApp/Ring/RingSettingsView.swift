import IrodoriTTSV5
import SwiftUI
import UniformTypeIdentifiers

/// Settings: bridge endpoint, on-device voice model, and the voice route.
struct RingSettingsView: View {
    @EnvironmentObject private var state: RingAppState
    @AppStorage(BridgeClient.urlDefaultsKey)
    private var bridgeURL: String = RingConfig.defaultBridgeURLString
    @AppStorage(STTRoute.defaultsKey)
    private var sttRoute: String = STTRoute.auto.rawValue
    @AppStorage(StartGreeting.defaultsKey)
    private var startGreeting = true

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
                    Text("Kanariaは2種類あります：端末内（モデルをダウンロードすると、この端末の中で動く音声認識。駅などの騒音下でもiOS標準より聞き取れます）とサーバー（K70上）。自動では端末内KanariaとiOS標準を並行に走らせ、先に聞き取れた方を使います（静かな場所ではiOS標準が速く、騒音下ではKanariaが拾います）。どちらも聞き取れなかったときは、モデル取得済みなら端末内のHaasで聞き直します。サーバー経路では録音音声がブリッジ経由でK70へ送られます（保存はされません）。端末内Kanaria・Haasのみの経路では、文字起こしのために音声が端末外へ送られることはありません。")
                }

                Section {
                    Toggle("開始時の応答音声（ジャービス声）", isOn: $startGreeting)
                } header: {
                    Text("話しかけ開始")
                } footer: {
                    Text("アクションボタンやショートカット（Siri含む）から開始したときだけ、録音の前にジャービス声の短い応答（「はい、ご用命をどうぞ」など）を再生します。再生が終わってから録音が始まるので、応答が録音に入ることはありません。アプリ内のボタンから開始したときは再生しません。")
                }

                KanariaSettingsSection(kanaria: state.kanaria)

                HaasSettingsSection(haas: state.haas)

                IrodoriSettingsSection(voice: state.voice)

                ReplyNotificationSettingsSection()

                Section {
                    LabeledContent("優先", value: "端末内の声（Irodori、選択中の声）")
                    LabeledContent("次点", value: "ジャービス声（K70経由）")
                    LabeledContent("不通時", value: "iOS標準TTSにフォールバック")
                } header: {
                    Text("返信の声")
                } footer: {
                    Text("モデルをダウンロードすると、返信はこの端末の中で合成して読み上げます。声の選択（ジャービス／ヤチヨ）はブリッジにも送られ、返信の口調・性格も選択に合わせて変わります。合成できない場合は、ブリッジが返した音声（K70のtts-effect、ジャービス声固定）、それも無ければ端末の標準音声で読み上げます。")
                }

                Section {
                    LabeledContent("文字起こし", value: "Kanaria（端末内）/ Kanaria（K70）/ iOS標準 / Haas（端末内）")
                    LabeledContent("入力", value: "iPhoneマイク / 指輪マイク（BLE）")
                } header: {
                    Text("このアプリについて")
                }
            }
            .navigationTitle("設定")
            .onAppear { state.voice.refresh(); state.haas.refresh(); state.kanaria.refresh() }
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
            Toggle("端末内の声を使う", isOn: $enabled)
            Picker("声", selection: Binding(
                get: { voice.persona },
                set: { voice.setPersona($0) }
            )) {
                Text("ジャービス").tag(VoicePersona.jarvis)
                Text("ヤチヨ").tag(VoicePersona.yachiyo)
            }
            if voice.persona == .jarvis {
                Toggle("コーラスエフェクト", isOn: $chorus)
            }
            if voice.installed && voice.persona == .yachiyo {
                if voice.pddDownloading == .pdd4 {
                    ProgressView(value: voice.pddFraction ?? 0) {
                        Text("ヤチヨ声用パックをダウンロード中…")
                    }
                } else if voice.pddInstalled[.pdd4] == true {
                    LabeledContent("ヤチヨ声用パック（PDD4）", value: "取得済み")
                    Button(role: .destructive) {
                        voice.deletePddPack(.pdd4)
                    } label: {
                        Label("ヤチヨ声用パックを削除", systemImage: "trash")
                    }
                } else {
                    Button {
                        voice.downloadPddPack(.pdd4)
                    } label: {
                        Label(
                            "ヤチヨ声用パックを取得（約256MB）",
                            systemImage: "arrow.down.circle")
                    }
                    .disabled(voice.pddDownloading != nil)
                    Text("ヤチヨ声はPDD4パックがあると決まった条件で合成します。無い間は通常モデルで代用します。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if voice.persona == .jarvis {
                Stepper(value: $speed, in: 0.8...1.6, step: 0.05) {
                    LabeledContent(
                        "再生速度",
                        value: String(format: "%.2f倍", speed))
                }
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

            if let report = voice.lastSynthesisReport {
                VStack(alignment: .leading, spacing: 2) {
                    Text("直近の合成内訳（読み上げが遅いときの報告用）")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(report)
                        .font(.footnote)
                        .monospacedDigit()
                }
            }
        } header: {
            Text("端末内の声（Irodori）")
        } footer: {
            Text("モデルはHugging Faceから取得し、この端末内だけに保存します（Wi-Fi推奨、ダウンロード中はアプリを開いたままにしてください）。参照音声（ジャービス／ヤチヨ）は同梱済みです。モデルが無い間はK70経由の声で読み上げます。音声合成: Irodori TTS v5（Corvelis/irodori-tts-coreml、Apache-2.0）。")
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

/// On-device transcription (Kanaria v1.0) model management.
private struct KanariaSettingsSection: View {
    @ObservedObject var kanaria: KanariaTranscriber
    @AppStorage(KanariaTranscriber.enabledDefaultsKey) private var enabled = true
    @State private var confirmingDelete = false

    var body: some View {
        Section {
            Toggle("端末内文字起こし（Kanaria）を使う", isOn: $enabled)

            if kanaria.downloading {
                VStack(alignment: .leading, spacing: 8) {
                    if let fraction = kanaria.downloadFraction {
                        ProgressView(value: fraction) {
                            Text("モデルをダウンロード中…")
                        } currentValueLabel: {
                            Text(kanaria.downloadBytesText ?? "")
                                .monospacedDigit()
                        }
                    } else {
                        ProgressView("ダウンロードを開始中…")
                    }
                    Button("中止") { kanaria.cancelDownload() }
                        .buttonStyle(.borderless)
                }
                .padding(.vertical, 4)
            } else if kanaria.installed {
                LabeledContent(
                    "モデル",
                    value: "ダウンロード済み（\(KanariaTranscriber.formatBytes(KanariaTranscriber.expectedTotalBytes))）")
                Button(role: .destructive) {
                    confirmingDelete = true
                } label: {
                    Label("モデルを削除", systemImage: "trash")
                }
            } else {
                Button {
                    kanaria.downloadModel()
                } label: {
                    Label(
                        "モデルをダウンロード（約287MB）",
                        systemImage: "arrow.down.circle")
                }
                LabeledContent(
                    "端末の空き容量",
                    value: KanariaTranscriber.formatBytes(kanaria.freeBytes))
            }

            if let message = kanaria.message {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("端末内文字起こし（Kanaria）")
        } footer: {
            Text("モデルはGitHub（all-appのkanaria-assetsブランチ）から取得し、ファイルごとにSHA-256で検証してこの端末内だけに保存します。自動経路ではiOS標準と並行に走らせ、先に聞き取れた方を使います。モデルが無い間、自動経路はiOS標準とHaasで動きます。文字起こし: Kanaria v1.0（Parakeet Inc.、Apache-2.0）。推論エンジン: ONNX Runtime 1.24.4（Microsoft、MIT）。")
        }
        .confirmationDialog(
            "モデルを削除しますか？", isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("削除", role: .destructive) { kanaria.deleteModel() }
        } message: {
            Text("約287MBのモデルを端末から削除します。自動経路はiOS標準とHaasに戻り、Kanariaはサーバー経路（K70）のみになります。")
        }
    }
}

/// On-device transcription (Haas-ja-v1.5) model management, mode
/// selection, and speaker-focus enrollment.
private struct HaasSettingsSection: View {
    @ObservedObject var haas: HaasTranscriber
    @AppStorage(HaasTranscriber.enabledDefaultsKey) private var enabled = true
    @AppStorage(HaasTranscriber.modeDefaultsKey)
    private var mode = HaasTranscriber.defaultMode
    @AppStorage(HaasTranscriber.focusDefaultsKey) private var focus = true
    @State private var confirmingDelete = false
    @State private var importingEnrollment = false

    var body: some View {
        Section {
            Toggle("端末内文字起こし（Haas）を使う", isOn: $enabled)

            Picker("書き起こし方", selection: $mode) {
                Text("そのまま").tag("verbatim")
                Text("整えて（言い淀みを除く）").tag("intended")
            }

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
                    value: "ダウンロード済み（\(HaasTranscriber.formatBytes(HaasTranscriber.expectedTotalBytes))）")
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
                        "モデルをダウンロード（約719MB）",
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
            Text("モデルはGitHub（all-appのhaas-assetsブランチ）から取得し、ファイルごとにSHA-256で検証してこの端末内だけに保存します。自動経路では、iOS標準とKanariaのどちらも聞き取れなかったときに端末内で聞き直します（オフライン保険）。文字起こし: Haas-ja-v1.5（Third Intelligence、Apache-2.0）。推論エンジン: 公式HaasCoreML（Core ML）。")
        }
        .confirmationDialog(
            "モデルを削除しますか？", isPresented: $confirmingDelete,
            titleVisibility: .visible
        ) {
            Button("削除", role: .destructive) { haas.deleteModel() }
        } message: {
            Text("約719MBのモデルを端末から削除します。文字起こしはiOS標準とKanariaのみに戻ります。声の登録は残ります。")
        }

        Section {
            Toggle("話者フォーカスを使う", isOn: $focus)
                .disabled(!haas.voiceprintRegistered)
            if haas.voiceprintRegistered {
                LabeledContent("声の登録", value: "登録済み")
                Button(role: .destructive) {
                    haas.deleteEnrollment()
                } label: {
                    Label("声の登録を削除", systemImage: "trash")
                }
            } else if haas.enrolling {
                ProgressView("声を登録中…")
            } else {
                Button {
                    importingEnrollment = true
                } label: {
                    Label("登録音声を取り込む", systemImage: "waveform.badge.plus")
                }
                .disabled(!haas.installed)
            }
        } header: {
            Text("話者フォーカス")
        } footer: {
            Text("自分の声だけの録音（0.5〜60秒）を取り込むと、声紋を作って端末内に保存します（音声そのものは残しません）。他の人の声が重なったときに、登録した声を追って聞き取ります。モデルを取得してから取り込んでください。")
        }
        .fileImporter(
            isPresented: $importingEnrollment,
            allowedContentTypes: [.audio]
        ) { result in
            if case .success(let url) = result {
                haas.importEnrollment(fileURL: url)
            }
        }
    }
}

/// Reply-as-notification toggle. The notification itself is posted by
/// ReplyNotifier only when a turn finishes while the app is not in
/// front, so it lands on the Lock Screen without duplicating the
/// in-app reply text.
private struct ReplyNotificationSettingsSection: View {
    @AppStorage(ReplyNotifier.enabledDefaultsKey) private var enabled = true

    var body: some View {
        Section {
            Toggle("返信を通知で表示", isOn: $enabled)
                .onChange(of: enabled) { _, isOn in
                    if isOn { ReplyNotifier.requestAuthorizationIfNeeded() }
                }
        } header: {
            Text("通知")
        } footer: {
            Text("返信が届いたとき、アプリが背面にある場合にだけ返信文を通知として表示します（ロック画面でも読めます）。アプリを開いている間は通知は出ません。許可がまだの場合は、最初の返信のタイミングで許可を求めます。")
        }
    }
}
