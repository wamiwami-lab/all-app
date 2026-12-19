import Foundation
import Security
import SwiftUI

/// Shared relay token, entered by the user in Settings and kept in the
/// Keychain. It is never embedded in source (the repo is public).
enum TokenStore {
    private static let service = "com.yachiyo.cameraapp"
    private static let account = "relay-token"

    static var token: String {
        get {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
                  let data = item as? Data,
                  let value = String(data: data, encoding: .utf8) else {
                return ""
            }
            return value
        }
        set {
            let value = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
            guard !value.isEmpty, let data = value.data(using: .utf8) else { return }
            var attrs = query
            attrs[kSecValueData as String] = data
            attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(attrs as CFDictionary, nil)
        }
    }
}

struct CameraSettingsView: View {
    @State private var token = TokenStore.token
    @State private var saved = false
    @State private var pairing = false
    @State private var pairingMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("ペアリング") {
                    Button {
                        pairing = true
                        pairingMessage = nil
                        Task {
                            do {
                                try await APIClient.pair()
                                token = TokenStore.token
                                pairingMessage = "ペアリングしました。トークンを保存しました。"
                            } catch {
                                pairingMessage = "ペアリングできませんでした。窓が開いているか確認してください。（\(error.localizedDescription)）"
                            }
                            pairing = false
                        }
                    } label: {
                        HStack {
                            Text("ペアリング")
                            if pairing {
                                Spacer()
                                ProgressView()
                            }
                        }
                    }
                    .disabled(pairing)
                    if let pairingMessage {
                        Text(pairingMessage)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    Text("運用側でペアリング窓が開いている間（10分・1回限り）だけ使えます。トークンは画面に表示されず、Keychainに直接保存されます。初回とトークン変更時のみ必要です。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section("リレートークン") {
                    SecureField("トークン", text: $token)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Button("保存") {
                        TokenStore.token = token
                        saved = true
                    }
                    if saved {
                        Text("保存しました。")
                            .foregroundStyle(.secondary)
                    }
                    Text("トークンは端末のKeychainに保存されます。未設定だと送信と履歴取得は失敗します。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
        }
    }
}
