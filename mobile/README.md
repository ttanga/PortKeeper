# PortKeeper for Android and iOS

The app uses a separate platform P-256 key for each enrolled server. Android uses Android Keystore. Physical iOS requires Secure Enclave; the iOS simulator uses a device-only Keychain P-256 key. Removing a profile deletes its local key. Revoking a registration through the device API or local recovery CLI disables server-side access.

Use the existing Flutter SDK and existing Android SDK/JDK or Xcode. From this directory run:

```sh
flutter pub get
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
flutter build apk --debug
flutter build ios --simulator --no-codesign
```

Expected artifact paths are `build/app/outputs/flutter-apk/app-debug.apk` and `build/ios/iphonesimulator/Runner.app`. See the project progress document for actual build results. On Android, select the existing Unity Android SDK/JDK via environment variables for the command if needed. Use the preinstalled simulator runtime. Apple signing is outside this task.

For enrollment, obtain the host's OpenSSH SHA-256 fingerprint via an independent trusted channel. Use the verified fingerprint and a transient SSH password or key from an authorized root account on a supported managed Linux installation. Select platform CA verification for an existing verified HTTPS endpoint. For a self-signed server, select the certificate retrieved over verified SSH. The certificate must match the HTTPS hostname or IP. An expired or rotated certificate requires verified re-enrollment. A new install downloads the stable release from the official GitHub repository over HTTPS and checks SHA-256. Advanced settings optionally enables release signature verification, with a built-in or custom public key; the default is off. The pinned-certificate setup can enable the fresh admin TLS listener at your selected port. Protect reachability with your existing firewall policy.

Use only a disposable isolated server for release acceptance. See the project testing and operations documents.
