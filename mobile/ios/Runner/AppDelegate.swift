import Flutter
import Security
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "PortKeeperNative") else {
      return
    }
    let channel = FlutterMethodChannel(name: "portkeeper/native", binaryMessenger: registrar.messenger())
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      do {
        switch call.method {
        case "deviceName":
          result(UIDevice.current.name)
        case "load":
          result(UserDefaults.standard.string(forKey: "portkeeper.profiles") ?? "[]")
        case "save":
          guard let profiles = args["profiles"] as? String else { throw NativeError.invalid }
          UserDefaults.standard.set(profiles, forKey: "portkeeper.profiles")
          result(true)
        case "open":
          guard let raw = args["url"] as? String, let url = URL(string: raw), url.scheme == "https"
          else { throw NativeError.invalid }
          UIApplication.shared.open(url) { result($0) }
        case "share":
          guard let text = args["text"] as? String, let root = self.visibleController()
          else { throw NativeError.invalid }
          let sheet = UIActivityViewController(activityItems: [text], applicationActivities: nil)
          sheet.popoverPresentationController?.sourceView = root.view
          root.present(sheet, animated: true)
          result(true)
        case "shareCurlFile":
          guard let text = args["text"] as? String, text.utf8.count <= 4096,
                let root = self.visibleController() else { throw NativeError.invalid }
          let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
          try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                  attributes: [.posixPermissions: 0o700])
          let file = directory.appendingPathComponent("portkeeper.curl")
          do {
            try Data(text.utf8).write(to: file, options: [.atomic, .completeFileProtection])
          } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
          }
          let sheet = UIActivityViewController(activityItems: [file], applicationActivities: nil)
          sheet.popoverPresentationController?.sourceView = root.view
          sheet.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: directory)
          }
          root.present(sheet, animated: true)
          result(true)
        case "keyCreate", "keySign", "keyDelete":
          guard let alias = args["alias"] as? String,
                alias.range(of: "^[A-Za-z0-9_-]{24,64}$", options: .regularExpression) != nil
          else { throw NativeError.invalid }
          let tag = Data("portkeeper.\(alias)".utf8)
          switch call.method {
          case "keyCreate": result(try self.createKey(tag))
          case "keySign":
            guard let payload = args["payload"] as? FlutterStandardTypedData
            else { throw NativeError.invalid }
            result(try self.sign(tag, payload.data))
          default:
            let status = SecItemDelete(self.query(tag) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw NativeError.invalid }
            result(true)
          }
        default:
          result(FlutterMethodNotImplemented)
        }
      } catch {
        result(FlutterError(code: "native_operation_failed", message: "PortKeeper could not complete the platform operation.", details: nil))
      }
    }
  }

  private enum NativeError: Error { case invalid }

  private func visibleController() -> UIViewController? {
    let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
      .flatMap { $0.windows }.first(where: { $0.isKeyWindow })
    var controller = window?.rootViewController
    while let presented = controller?.presentedViewController { controller = presented }
    return controller
  }

  private func query(_ tag: Data) -> [String: Any] {
    [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: tag,
     kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
     kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
  }

  private func createKey(_ tag: Data) throws -> String {
    var error: Unmanaged<CFError>?
    guard let control = SecAccessControlCreateWithFlags(
      nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, &error
    ) else { throw NativeError.invalid }
    var attributes: [String: Any] = [
      kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits as String: 256,
      kSecPrivateKeyAttrs as String: [
        kSecAttrIsPermanent as String: true,
        kSecAttrApplicationTag as String: tag,
        kSecAttrAccessControl as String: control,
      ],
    ]
    #if !targetEnvironment(simulator)
      attributes[kSecAttrTokenID as String] = kSecAttrTokenIDSecureEnclave
    #endif
    guard let privateKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error),
          let publicKey = SecKeyCopyPublicKey(privateKey),
          let raw = SecKeyCopyExternalRepresentation(publicKey, &error) as Data?,
          raw.count == 65, raw.first == 4
    else { throw NativeError.invalid }
    // DER SubjectPublicKeyInfo prefix for uncompressed prime256v1 points.
    let prefix: [UInt8] = [0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce,
      0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01,
      0x07, 0x03, 0x42, 0x00]
    return url64(Data(prefix) + raw)
  }

  private func sign(_ tag: Data, _ payload: Data) throws -> String {
    var lookup = query(tag)
    lookup[kSecReturnRef as String] = true
    var item: CFTypeRef?
    guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
          let item, CFGetTypeID(item) == SecKeyGetTypeID() else { throw NativeError.invalid }
    let key = item as! SecKey
    var error: Unmanaged<CFError>?
    guard let der = SecKeyCreateSignature(
      key, .ecdsaSignatureMessageX962SHA256, payload as CFData, &error
    ) as Data? else { throw NativeError.invalid }
    return url64(der)
  }

  private func url64(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }
}
