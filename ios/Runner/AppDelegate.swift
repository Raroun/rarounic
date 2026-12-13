// SPDX-License-Identifier: AGPL-3.0-or-later
import Flutter
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let keystoreChannelName = "space.opensocial.rarounic/keystore"
  private let keychainService = "space.opensocial.rarounic"
  private let keychainAccount = "vault_master_key_v1"

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "RarounicKeystore") {
      let channel = FlutterMethodChannel(
        name: keystoreChannelName,
        binaryMessenger: registrar.messenger()
      )
      channel.setMethodCallHandler { [weak self] call, result in
        guard let self = self else { return }
        if call.method == "getOrCreateMasterKey" {
          if let keyB64 = self.getOrCreateMasterKeyBase64() {
            result(keyB64)
          } else {
            result(
              FlutterError(
                code: "KEYCHAIN_ERROR",
                message: "Failed to access iOS Keychain",
                details: nil
              )
            )
          }
        } else {
          result(FlutterMethodNotImplemented)
        }
      }
    }
  }

  private func getOrCreateMasterKeyBase64() -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: keychainAccount,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &item)
    if status == errSecSuccess, let data = item as? Data, data.count == 32 {
      return data.base64EncodedString()
    }

    var randomBytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, randomBytes.count, &randomBytes) == errSecSuccess else {
      return nil
    }
    let keyData = Data(randomBytes)

    // Remove any corrupted legacy item before inserting
    let deleteQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: keychainAccount,
    ]
    SecItemDelete(deleteQuery as CFDictionary)

    let addQuery: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: keychainService,
      kSecAttrAccount as String: keychainAccount,
      kSecValueData as String: keyData,
      kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]
    guard SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess else {
      return nil
    }
    return keyData.base64EncodedString()
  }
}
