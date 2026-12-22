import SwiftUI

/// Soundcore-style EQ screen (2026-12-19, user request): one
/// vertical slider per band — drag to adjust, no numeric entry.
/// Frequencies/Q are the "perfect" preset's 18 bands; only the
/// gains move (±15 dB, EQSettings). Changes apply to the direct
/// route's EQ unit live and persist across launches; on the MA
/// route they are sent to the player with the apply button below.
struct EQView: View {
    @EnvironmentObject var state: MusicAppState

    /// Views in this app observe MusicAppState only (see MusicAppState.init);
    /// EQSettings changes are re-emitted through it, so reading the
    /// store via `state` still refreshes this screen live.
    private var settings: EQSettings { state.eqSettings }

    var body: some View {
        ZStack {
            AppBackground()
            // No vertical ScrollView here on purpose: it would steal
            // the sliders' vertical drags. The content fits one
            // screen: the 18 bands sit in two rows of nine, all
            // visible at once (see `sliders`).
            VStack(spacing: 22) {
                header
                sliders
                actions
                note
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
        }
        .navigationTitle("イコライザー")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarColorScheme(.dark, for: .navigationBar)
    }

    private var header: some View {
        HStack {
            Image(systemName: "slider.vertical.3")
                .foregroundStyle(appAccentOn)
            Text(settings.isCustomized ? "カスタム" : "プリセット『perfect』")
                .font(.headline)
                .foregroundStyle(.white)
            Spacer()
            Text("18バンド")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
        }
    }

    private var sliders: some View {
        // Two rows of nine, all 18 bands on screen at once.
        // This was a horizontal ScrollView until 2026-12-22, but
        // each slider's DragGesture(minimumDistance: 0) won over
        // the ScrollView's pan gesture, so horizontal drags on a
        // slider changed its gain instead of scrolling: in
        // practice only the first ~6 bands were reachable and
        // bands 7-18 could not be seen or adjusted at all.
        VStack(spacing: 18) {
            bandRow(0..<9)
            bandRow(9..<18)
        }
    }

    private func bandRow(_ range: Range<Int>) -> some View {
        HStack(alignment: .bottom, spacing: 4) {
            ForEach(range, id: \.self) { i in
                bandColumn(i)
            }
        }
    }

    private func bandColumn(_ i: Int) -> some View {
        let gain = settings.gainsDb[i]
        let changed = gain != EQPreset.bands[i].2
        return VStack(spacing: 8) {
            Text(String(format: "%+.1f", gain))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(changed ? appAccentOn : .white.opacity(0.7))
            EQVerticalSlider(value: Binding(
                get: { settings.gainsDb[i] },
                set: { settings.setGain(band: i, db: $0) }
            ))
            .frame(width: 34, height: 170)
            .accessibilityLabel("\(Self.freqText(EQPreset.bands[i].1))ヘルツ")
            .accessibilityValue(String(format: "%.1fデシベル", gain))
            Text(Self.freqText(EQPreset.bands[i].1))
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.55))
        }
        .frame(maxWidth: .infinity)
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button("perfectに戻す") { settings.resetToPerfect() }
                .disabled(!settings.isCustomized)
            Button("フラットにする") { settings.flatten() }
            Spacer()
        }
        .buttonStyle(.bordered)
        .tint(appAccentDeep)
    }

    @ViewBuilder
    private var note: some View {
        if state.directMode {
            Text("直接再生では、スライダーを動かすとその場で音に反映され、設定は自動で保存されます。真ん中（0dB）付近ではスライダーが軽く吸着します。")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.55))
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                Button("このEQをMAプレイヤーに適用（出力 -11dB）") {
                    Task { await state.applyEQToPlayer() }
                }
                .buttonStyle(.bordered)
                .tint(appAccentDeep)
                Text("MA経由では、スライダーの内容を上のボタンでプレイヤーへ送ったときに反映されます。設定自体は自動で保存されます。")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    static func freqText(_ hz: Double) -> String {
        if hz < 1000 { return "\(Int(hz))" }
        let k = hz / 1000
        return k == k.rounded() ? "\(Int(k))k" : String(format: "%.1fk", k)
    }
}

/// One vertical EQ slider: a thin track, an amber fill from the
/// center (0 dB) line to the knob, and a round knob. Dragging
/// anywhere on the column moves it; values snap to 0 near the
/// center and step in 0.1 dB.
struct EQVerticalSlider: View {
    @Binding var value: Double

    private var range: ClosedRange<Double> { EQSettings.gainRange }

    var body: some View {
        GeometryReader { geo in
            let h = geo.size.height
            let frac = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
            let knobY = h * (1 - CGFloat(frac))
            let centerY = h / 2
            ZStack {
                Capsule()
                    .fill(.white.opacity(0.16))
                    .frame(width: 4, height: h)
                if abs(knobY - centerY) >= 1 {
                    Capsule()
                        .fill(appAccentOn)
                        .frame(width: 4, height: abs(knobY - centerY))
                        .position(x: geo.size.width / 2, y: (knobY + centerY) / 2)
                }
                Rectangle()
                    .fill(.white.opacity(0.45))
                    .frame(width: 16, height: 1)
                    .position(x: geo.size.width / 2, y: centerY)
                Circle()
                    .fill(.white)
                    .frame(width: 26, height: 26)
                    .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
                    .position(x: geo.size.width / 2, y: knobY)
            }
            .frame(width: geo.size.width, height: h)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in setValue(fromY: drag.location.y, height: h) }
            )
            .accessibilityElement()
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: value = min(value + 1, range.upperBound)
                case .decrement: value = max(value - 1, range.lowerBound)
                @unknown default: break
                }
            }
        }
    }

    private func setValue(fromY y: CGFloat, height h: CGFloat) {
        guard h > 0 else { return }
        let frac = min(max(1 - Double(y / h), 0), 1)
        var db = range.lowerBound + frac * (range.upperBound - range.lowerBound)
        db = (db * 10).rounded() / 10
        if abs(db) < 0.5 { db = 0 } // center detent
        value = db
    }
}
