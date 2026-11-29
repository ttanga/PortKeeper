import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'portkeeper.dart';

const verifiedInstallCommand = r'''
set -eu
umask 077
test "$(systemctl show portkeeper.service -p LoadState --value)" = not-found
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
cat > trusted.pem <<'PORTKEEPER_KEY'
-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqGA8MqK+eDGYjC6ZO0XA946PYI1x
KB5FIX0E102KdS6AGmUKzIsc4Ek1nXa5QpopQiiIq3woHOjMaZMGnNaj9A==
-----END PUBLIC KEY-----
PORTKEEPER_KEY
download() {
  curl -q --proto '=https' --proto-redir '=https' -fsSL --max-redirs 5 --max-time 60 "$@"
}
effective=$(download --max-filesize 1048576 -o /dev/null -w '%{url_effective}' https://github.com/ttanga/PortKeeper/releases/latest)
tag=${effective##*/}
printf '%s\n' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'
test "$effective" = "https://github.com/ttanga/PortKeeper/releases/tag/$tag"
base="https://github.com/ttanga/PortKeeper/releases/download/$tag"
download --max-filesize 32768 "$base/checksums.txt" -o checksums.txt
download --max-filesize 8192 "$base/checksums.txt.sig" -o checksums.txt.sig
openssl dgst -sha256 -verify trusted.pem -signature checksums.txt.sig checksums.txt
grep -Fxq "# version $tag" checksums.txt
hash=$(awk '$2 == "install.sh" {print $1}' checksums.txt)
printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}$'
download --max-filesize 262144 "$base/install.sh" -o install.sh
printf '%s  install.sh\n' "$hash" | sha256sum -c --strict -
install -d -o root -g root -m 0755 /etc/portkeeper
trust=/etc/portkeeper/release-trust.pem
if test -e "$trust" || test -L "$trust"; then
  test -f "$trust" && test ! -L "$trust" && cmp -s trusted.pem "$trust"
else
  install -o root -g root -m 0644 trusted.pem "$trust"
fi
bash install.sh
''';

String shellWord(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

Future<String> discoverSSHHostKey(String host, int port, String user) async {
  if (host.isEmpty || port < 1 || port > 65535 ||
      !RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(user)) {
    throw const FormatException('Enter a valid SSH host, port and username.');
  }
  String? fingerprint;
  final ssh = SSHClient(
    await SSHSocket.connect(host, port, timeout: requestTimeout),
    username: user,
    onVerifyHostKey: (_, actual) {
      fingerprint = utf8.decode(actual, allowMalformed: true);
      return false;
    },
    handshakeTimeout: requestTimeout,
    authTimeout: requestTimeout,
  );
  try {
    await ssh.authenticated.timeout(requestTimeout);
  } catch (_) {
    // Host-key rejection is intentional during discovery.
  } finally {
    await ssh.close();
  }
  final observed = fingerprint;
  if (observed == null ||
      !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(observed)) {
    throw const FormatException('Could not discover the SSH host fingerprint.');
  }
  return observed;
}

Future<ServerProfile> enroll({
  required String label,
  required Uri origin,
  required String host,
  required int sshPort,
  required String user,
  required String fingerprint,
  required String password,
  required String privateKey,
  required String passphrase,
  required bool pinCertificate,
  required String release,
  required String installerSHA256,
  required void Function(String) progress,
}) async {
  if (host.isEmpty ||
      sshPort < 1 ||
      sshPort > 65535 ||
      !RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(user) ||
      !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(fingerprint)) {
    throw const FormatException(
      'Enter the SSH host and its verified OpenSSH SHA256 fingerprint.',
    );
  }
  progress('Verifying the SSH host key');
  bool matchedHost = false;
  List<SSHKeyPair>? identities;
  if (privateKey.isNotEmpty) {
    try {
      identities = SSHKeyPair.fromPem(
        privateKey,
        passphrase.isEmpty ? null : passphrase,
      );
    } catch (_) {
      throw const FormatException(
        'The SSH private key or passphrase is invalid or unsupported.',
      );
    }
  }
  final ssh = SSHClient(
    await SSHSocket.connect(host, sshPort, timeout: requestTimeout),
    username: user,
    identities: identities,
    onPasswordRequest: password.isEmpty ? null : () => password,
    onVerifyHostKey: (_, actual) {
      matchedHost = utf8.decode(actual, allowMalformed: true) == fingerprint;
      return matchedHost;
    },
    handshakeTimeout: requestTimeout,
    authTimeout: requestTimeout,
  );
  final alias = randomID();
  String? enrolledDevice;
  String? cli;
  Future<String> command(
    String text,
    String error, {
    Duration timeout = requestTimeout,
  }) async {
    final session = await ssh.execute(text).timeout(requestTimeout);
    final output = BytesBuilder(copy: false);
    try {
      await Future.wait<void>([
        session.stdout.forEach((chunk) {
          if (output.length + chunk.length > 128 << 10) {
            throw FormatException(error);
          }
          output.add(chunk);
        }),
        session.stderr.drain<void>(),
        session.done,
      ], eagerError: true).timeout(timeout);
      if (session.exitCode != 0) throw FormatException(error);
      return utf8.decode(output.takeBytes()).trim();
    } finally {
      session.close();
    }
  }

  try {
    try {
      await ssh.authenticated.timeout(requestTimeout);
    } catch (_) {
      if (!matchedHost) {
        throw const FormatException('SSH host identity could not be verified.');
      }
      throw const FormatException('SSH authentication failed.');
    }
    if (!matchedHost) {
      throw const FormatException('SSH host identity could not be verified.');
    }

    progress('Checking the operating system and PortKeeper installation');
    await command(
      'test "\$(id -u)" = 0 && test "\$(uname -s)" = Linux && '
          'case "\$(uname -m)" in x86_64|aarch64|arm64) ;; *) exit 1;; esac && '
          'command -v systemctl >/dev/null && '
          'systemctl show -p SystemState >/dev/null && '
          'command -v ipset >/dev/null && command -v iptables >/dev/null && command -v ip6tables >/dev/null',
      'Use an authorized root SSH account on supported systemd Linux.',
    );
    if (release.isNotEmpty) {
      progress('Installing the verified release');
      await command(
        verifiedInstallCommand,
        'Signed release verification or installation failed. Check Linux prerequisites and the trusted key.',
        timeout: const Duration(minutes: 5),
      );
    }

    final installation = await command(r'''
if test -x /apps/golang/PortKeeper/portkeeper; then
  printf apps
elif test -x /app/golang/PortKeeper/portkeeper; then
  printf app
else
  exit 1
fi
''', 'PortKeeper was not found in a supported installation path.');
    if (installation != 'app' && installation != 'apps') {
      throw const FormatException('Unexpected PortKeeper installation path.');
    }
    final base = '/$installation/golang/PortKeeper';
    final config = await command(
      'if test -r /var/lib/portkeeper/config/config.yaml; then '
          'printf state; elif test -r $base/config.yaml; then printf app; else exit 1; fi',
      'PortKeeper configuration was not found.',
    );
    cli =
        '$base/portkeeper -config ${config == 'state' ? '/var/lib/portkeeper/config/config.yaml' : '$base/config.yaml'}';
    if (release.isNotEmpty && pinCertificate) {
      progress('Configuring the confirmed admin HTTPS listener');
      await command(
        '$cli -bootstrap-tls-host ${shellWord(origin.host)} -bootstrap-admin-port ${shellWord(origin.port.toString())} && '
            'systemctl enable --now portkeeper.service',
        'The installation needs operator review before its HTTPS listener can start.',
      );
    }
    final diagnostics = jsonDecode(
      await command(
        '$cli -bootstrap-info',
        'This PortKeeper version does not support secure device enrollment.',
      ),
    ) as Json;
    if (diagnostics['admin_enabled'] != true) {
      throw const FormatException(
        'Enable the admin listener and provision HTTPS before enrollment.',
      );
    }
    final certificate = pinCertificate
        ? diagnostics['certificate_pem'] as String?
        : null;
    if (pinCertificate && (certificate == null || certificate.isEmpty)) {
      throw const FormatException(
        'No direct TLS certificate is available to pin over SSH.',
      );
    }

    progress('Registering the device public key');
    final publicKey = await native.invokeMethod<String>('keyCreate', {
      'alias': alias,
    });
    if (publicKey == null ||
        !RegExp(r'^[A-Za-z0-9_-]{1,256}$').hasMatch(publicKey)) {
      throw const FormatException(
        'The platform could not create a device key.',
      );
    }
    final registration = jsonDecode(
      await command(
        '$cli -device add -device-name ${shellWord(label)} -device-key ${shellWord(publicKey)}',
        'Device registration failed.',
      ),
    ) as Json;
    enrolledDevice = (registration['device'] as Json)['id'] as String;
    final profile = ServerProfile(
      label: label,
      origin: origin,
      alias: alias,
      serverID: registration['server_id'] as String,
      deviceID: enrolledDevice,
      certificate: certificate,
      sshFingerprint: fingerprint,
      sshHost: host.toLowerCase(),
      sshPort: sshPort,
    );
    progress('Verifying HTTPS and the signed administration API');
    await PortKeeperApi(profile).call('GET', 'info');
    return profile;
  } catch (_) {
    final id = enrolledDevice;
    if (id != null &&
        cli != null &&
        RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id)) {
      try {
        await command(
          '$cli -device revoke -device-id ${shellWord(id)}',
          'Enrollment cleanup failed.',
        );
      } catch (_) {
        // Recovery can revoke this registration through the local device CLI.
      }
    }
    try {
      await native.invokeMethod<bool>('keyDelete', {'alias': alias});
    } catch (_) {
      // The key has never been exported and remains isolated to the device.
    }
    rethrow;
  } finally {
    await ssh.close();
  }
}

test "$effective" = "https://github.com/ttanga/PortKeeper/releases/tag/$tag"
base="https://github.com/ttanga/PortKeeper/releases/download/$tag"
download --max-filesize 32768 "$base/checksums.txt" -o checksums.txt
download --max-filesize 8192 "$base/checksums.txt.sig" -o checksums.txt.sig
openssl dgst -sha256 -verify trusted.pem -signature checksums.txt.sig checksums.txt
grep -Fxq "# version $tag" checksums.txt
hash=$(awk '$2 == "install.sh" {print $1}' checksums.txt)
printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}

String shellWord(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

Future<String> discoverSSHHostKey(String host, int port, String user) async {
  if (host.isEmpty || port < 1 || port > 65535 ||
      !RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(user)) {
    throw const FormatException('Enter a valid SSH host, port and username.');
  }
  String? fingerprint;
  final ssh = SSHClient(
    await SSHSocket.connect(host, port, timeout: requestTimeout),
    username: user,
    onVerifyHostKey: (_, actual) {
      fingerprint = utf8.decode(actual, allowMalformed: true);
      return false;
    },
    handshakeTimeout: requestTimeout,
    authTimeout: requestTimeout,
  );
  try {
    await ssh.authenticated.timeout(requestTimeout);
  } catch (_) {
    // Host-key rejection is intentional during discovery.
  } finally {
    await ssh.close();
  }
  final observed = fingerprint;
  if (observed == null ||
      !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(observed)) {
    throw const FormatException('Could not discover the SSH host fingerprint.');
  }
  return observed;
}

Future<ServerProfile> enroll({
  required String label,
  required Uri origin,
  required String host,
  required int sshPort,
  required String user,
  required String fingerprint,
  required String password,
  required String privateKey,
  required String passphrase,
  required bool pinCertificate,
  required String release,
  required String installerSHA256,
  required void Function(String) progress,
}) async {
  if (host.isEmpty ||
      sshPort < 1 ||
      sshPort > 65535 ||
      !RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(user) ||
      !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(fingerprint)) {
    throw const FormatException(
      'Enter the SSH host and its verified OpenSSH SHA256 fingerprint.',
    );
  }
  progress('Verifying the SSH host key');
  bool matchedHost = false;
  List<SSHKeyPair>? identities;
  if (privateKey.isNotEmpty) {
    try {
      identities = SSHKeyPair.fromPem(
        privateKey,
        passphrase.isEmpty ? null : passphrase,
      );
    } catch (_) {
      throw const FormatException(
        'The SSH private key or passphrase is invalid or unsupported.',
      );
    }
  }
  final ssh = SSHClient(
    await SSHSocket.connect(host, sshPort, timeout: requestTimeout),
    username: user,
    identities: identities,
    onPasswordRequest: password.isEmpty ? null : () => password,
    onVerifyHostKey: (_, actual) {
      matchedHost = utf8.decode(actual, allowMalformed: true) == fingerprint;
      return matchedHost;
    },
    handshakeTimeout: requestTimeout,
    authTimeout: requestTimeout,
  );
  final alias = randomID();
  String? enrolledDevice;
  String? cli;
  Future<String> command(
    String text,
    String error, {
    Duration timeout = requestTimeout,
  }) async {
    final session = await ssh.execute(text).timeout(requestTimeout);
    final output = BytesBuilder(copy: false);
    try {
      await Future.wait<void>([
        session.stdout.forEach((chunk) {
          if (output.length + chunk.length > 128 << 10) {
            throw FormatException(error);
          }
          output.add(chunk);
        }),
        session.stderr.drain<void>(),
        session.done,
      ], eagerError: true).timeout(timeout);
      if (session.exitCode != 0) throw FormatException(error);
      return utf8.decode(output.takeBytes()).trim();
    } finally {
      session.close();
    }
  }

  try {
    try {
      await ssh.authenticated.timeout(requestTimeout);
    } catch (_) {
      if (!matchedHost) {
        throw const FormatException('SSH host identity could not be verified.');
      }
      throw const FormatException('SSH authentication failed.');
    }
    if (!matchedHost) {
      throw const FormatException('SSH host identity could not be verified.');
    }

    progress('Checking the operating system and PortKeeper installation');
    await command(
      'test "\$(id -u)" = 0 && test "\$(uname -s)" = Linux && '
          'case "\$(uname -m)" in x86_64|aarch64|arm64) ;; *) exit 1;; esac && '
          'command -v systemctl >/dev/null && '
          'systemctl show -p SystemState >/dev/null && '
          'command -v ipset >/dev/null && command -v iptables >/dev/null && command -v ip6tables >/dev/null',
      'Use an authorized root SSH account on supported systemd Linux.',
    );
    if (release.isNotEmpty) {
      progress('Installing the verified release');
      await command(
        verifiedInstallCommand,
        'Signed release verification or installation failed. Check Linux prerequisites and the trusted key.',
        timeout: const Duration(minutes: 5),
      );
    }

    final installation = await command(r'''
if test -x /apps/golang/PortKeeper/portkeeper; then
  printf apps
elif test -x /app/golang/PortKeeper/portkeeper; then
  printf app
else
  exit 1
fi
''', 'PortKeeper was not found in a supported installation path.');
    if (installation != 'app' && installation != 'apps') {
      throw const FormatException('Unexpected PortKeeper installation path.');
    }
    final base = '/$installation/golang/PortKeeper';
    final config = await command(
      'if test -r /var/lib/portkeeper/config/config.yaml; then '
          'printf state; elif test -r $base/config.yaml; then printf app; else exit 1; fi',
      'PortKeeper configuration was not found.',
    );
    cli =
        '$base/portkeeper -config ${config == 'state' ? '/var/lib/portkeeper/config/config.yaml' : '$base/config.yaml'}';
    if (release.isNotEmpty && pinCertificate) {
      progress('Configuring the confirmed admin HTTPS listener');
      await command(
        '$cli -bootstrap-tls-host ${shellWord(origin.host)} -bootstrap-admin-port ${shellWord(origin.port.toString())} && '
            'systemctl enable --now portkeeper.service',
        'The installation needs operator review before its HTTPS listener can start.',
      );
    }
    final diagnostics = jsonDecode(
      await command(
        '$cli -bootstrap-info',
        'This PortKeeper version does not support secure device enrollment.',
      ),
    ) as Json;
    if (diagnostics['admin_enabled'] != true) {
      throw const FormatException(
        'Enable the admin listener and provision HTTPS before enrollment.',
      );
    }
    final certificate = pinCertificate
        ? diagnostics['certificate_pem'] as String?
        : null;
    if (pinCertificate && (certificate == null || certificate.isEmpty)) {
      throw const FormatException(
        'No direct TLS certificate is available to pin over SSH.',
      );
    }

    progress('Registering the device public key');
    final publicKey = await native.invokeMethod<String>('keyCreate', {
      'alias': alias,
    });
    if (publicKey == null ||
        !RegExp(r'^[A-Za-z0-9_-]{1,256}$').hasMatch(publicKey)) {
      throw const FormatException(
        'The platform could not create a device key.',
      );
    }
    final registration = jsonDecode(
      await command(
        '$cli -device add -device-name ${shellWord(label)} -device-key ${shellWord(publicKey)}',
        'Device registration failed.',
      ),
    ) as Json;
    enrolledDevice = (registration['device'] as Json)['id'] as String;
    final profile = ServerProfile(
      label: label,
      origin: origin,
      alias: alias,
      serverID: registration['server_id'] as String,
      deviceID: enrolledDevice,
      certificate: certificate,
      sshFingerprint: fingerprint,
      sshHost: host.toLowerCase(),
      sshPort: sshPort,
    );
    progress('Verifying HTTPS and the signed administration API');
    await PortKeeperApi(profile).call('GET', 'info');
    return profile;
  } catch (_) {
    final id = enrolledDevice;
    if (id != null &&
        cli != null &&
        RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id)) {
      try {
        await command(
          '$cli -device revoke -device-id ${shellWord(id)}',
          'Enrollment cleanup failed.',
        );
      } catch (_) {
        // Recovery can revoke this registration through the local device CLI.
      }
    }
    try {
      await native.invokeMethod<bool>('keyDelete', {'alias': alias});
    } catch (_) {
      // The key has never been exported and remains isolated to the device.
    }
    rethrow;
  } finally {
    await ssh.close();
  }
}

download --max-filesize 262144 "$base/install.sh" -o install.sh
printf '%s  install.sh\n' "$hash" | sha256sum -c --strict -
install -d -o root -g root -m 0755 /etc/portkeeper
trust=/etc/portkeeper/release-trust.pem
if test -e "$trust" || test -L "$trust"; then
  test -f "$trust" && test ! -L "$trust" && cmp -s trusted.pem "$trust"
else
  install -o root -g root -m 0644 trusted.pem "$trust"
fi
bash install.sh
''';

String shellWord(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

Future<String> discoverSSHHostKey(String host, int port, String user) async {
  if (host.isEmpty || port < 1 || port > 65535 ||
      !RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(user)) {
    throw const FormatException('Enter a valid SSH host, port and username.');
  }
  String? fingerprint;
  final ssh = SSHClient(
    await SSHSocket.connect(host, port, timeout: requestTimeout),
    username: user,
    onVerifyHostKey: (_, actual) {
      fingerprint = utf8.decode(actual, allowMalformed: true);
      return false;
    },
    handshakeTimeout: requestTimeout,
    authTimeout: requestTimeout,
  );
  try {
    await ssh.authenticated.timeout(requestTimeout);
  } catch (_) {
    // Host-key rejection is intentional during discovery.
  } finally {
    await ssh.close();
  }
  final observed = fingerprint;
  if (observed == null ||
      !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(observed)) {
    throw const FormatException('Could not discover the SSH host fingerprint.');
  }
  return observed;
}

Future<ServerProfile> enroll({
  required String label,
  required Uri origin,
  required String host,
  required int sshPort,
  required String user,
  required String fingerprint,
  required String password,
  required String privateKey,
  required String passphrase,
  required bool pinCertificate,
  required String release,
  required String installerSHA256,
  required void Function(String) progress,
}) async {
  if (host.isEmpty ||
      sshPort < 1 ||
      sshPort > 65535 ||
      !RegExp(r'^[A-Za-z0-9_.-]{1,64}$').hasMatch(user) ||
      !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}$').hasMatch(fingerprint)) {
    throw const FormatException(
      'Enter the SSH host and its verified OpenSSH SHA256 fingerprint.',
    );
  }
  progress('Verifying the SSH host key');
  bool matchedHost = false;
  List<SSHKeyPair>? identities;
  if (privateKey.isNotEmpty) {
    try {
      identities = SSHKeyPair.fromPem(
        privateKey,
        passphrase.isEmpty ? null : passphrase,
      );
    } catch (_) {
      throw const FormatException(
        'The SSH private key or passphrase is invalid or unsupported.',
      );
    }
  }
  final ssh = SSHClient(
    await SSHSocket.connect(host, sshPort, timeout: requestTimeout),
    username: user,
    identities: identities,
    onPasswordRequest: password.isEmpty ? null : () => password,
    onVerifyHostKey: (_, actual) {
      matchedHost = utf8.decode(actual, allowMalformed: true) == fingerprint;
      return matchedHost;
    },
    handshakeTimeout: requestTimeout,
    authTimeout: requestTimeout,
  );
  final alias = randomID();
  String? enrolledDevice;
  String? cli;
  Future<String> command(
    String text,
    String error, {
    Duration timeout = requestTimeout,
  }) async {
    final session = await ssh.execute(text).timeout(requestTimeout);
    final output = BytesBuilder(copy: false);
    try {
      await Future.wait<void>([
        session.stdout.forEach((chunk) {
          if (output.length + chunk.length > 128 << 10) {
            throw FormatException(error);
          }
          output.add(chunk);
        }),
        session.stderr.drain<void>(),
        session.done,
      ], eagerError: true).timeout(timeout);
      if (session.exitCode != 0) throw FormatException(error);
      return utf8.decode(output.takeBytes()).trim();
    } finally {
      session.close();
    }
  }

  try {
    try {
      await ssh.authenticated.timeout(requestTimeout);
    } catch (_) {
      if (!matchedHost) {
        throw const FormatException('SSH host identity could not be verified.');
      }
      throw const FormatException('SSH authentication failed.');
    }
    if (!matchedHost) {
      throw const FormatException('SSH host identity could not be verified.');
    }

    progress('Checking the operating system and PortKeeper installation');
    await command(
      'test "\$(id -u)" = 0 && test "\$(uname -s)" = Linux && '
          'case "\$(uname -m)" in x86_64|aarch64|arm64) ;; *) exit 1;; esac && '
          'command -v systemctl >/dev/null && '
          'systemctl show -p SystemState >/dev/null && '
          'command -v ipset >/dev/null && command -v iptables >/dev/null && command -v ip6tables >/dev/null',
      'Use an authorized root SSH account on supported systemd Linux.',
    );
    if (release.isNotEmpty) {
      progress('Installing the verified release');
      await command(
        verifiedInstallCommand,
        'Signed release verification or installation failed. Check Linux prerequisites and the trusted key.',
        timeout: const Duration(minutes: 5),
      );
    }

    final installation = await command(r'''
if test -x /apps/golang/PortKeeper/portkeeper; then
  printf apps
elif test -x /app/golang/PortKeeper/portkeeper; then
  printf app
else
  exit 1
fi
''', 'PortKeeper was not found in a supported installation path.');
    if (installation != 'app' && installation != 'apps') {
      throw const FormatException('Unexpected PortKeeper installation path.');
    }
    final base = '/$installation/golang/PortKeeper';
    final config = await command(
      'if test -r /var/lib/portkeeper/config/config.yaml; then '
          'printf state; elif test -r $base/config.yaml; then printf app; else exit 1; fi',
      'PortKeeper configuration was not found.',
    );
    cli =
        '$base/portkeeper -config ${config == 'state' ? '/var/lib/portkeeper/config/config.yaml' : '$base/config.yaml'}';
    if (release.isNotEmpty && pinCertificate) {
      progress('Configuring the confirmed admin HTTPS listener');
      await command(
        '$cli -bootstrap-tls-host ${shellWord(origin.host)} -bootstrap-admin-port ${shellWord(origin.port.toString())} && '
            'systemctl enable --now portkeeper.service',
        'The installation needs operator review before its HTTPS listener can start.',
      );
    }
    final diagnostics = jsonDecode(
      await command(
        '$cli -bootstrap-info',
        'This PortKeeper version does not support secure device enrollment.',
      ),
    ) as Json;
    if (diagnostics['admin_enabled'] != true) {
      throw const FormatException(
        'Enable the admin listener and provision HTTPS before enrollment.',
      );
    }
    final certificate = pinCertificate
        ? diagnostics['certificate_pem'] as String?
        : null;
    if (pinCertificate && (certificate == null || certificate.isEmpty)) {
      throw const FormatException(
        'No direct TLS certificate is available to pin over SSH.',
      );
    }

    progress('Registering the device public key');
    final publicKey = await native.invokeMethod<String>('keyCreate', {
      'alias': alias,
    });
    if (publicKey == null ||
        !RegExp(r'^[A-Za-z0-9_-]{1,256}$').hasMatch(publicKey)) {
      throw const FormatException(
        'The platform could not create a device key.',
      );
    }
    final registration = jsonDecode(
      await command(
        '$cli -device add -device-name ${shellWord(label)} -device-key ${shellWord(publicKey)}',
        'Device registration failed.',
      ),
    ) as Json;
    enrolledDevice = (registration['device'] as Json)['id'] as String;
    final profile = ServerProfile(
      label: label,
      origin: origin,
      alias: alias,
      serverID: registration['server_id'] as String,
      deviceID: enrolledDevice,
      certificate: certificate,
      sshFingerprint: fingerprint,
      sshHost: host.toLowerCase(),
      sshPort: sshPort,
    );
    progress('Verifying HTTPS and the signed administration API');
    await PortKeeperApi(profile).call('GET', 'info');
    return profile;
  } catch (_) {
    final id = enrolledDevice;
    if (id != null &&
        cli != null &&
        RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id)) {
      try {
        await command(
          '$cli -device revoke -device-id ${shellWord(id)}',
          'Enrollment cleanup failed.',
        );
      } catch (_) {
        // Recovery can revoke this registration through the local device CLI.
      }
    }
    try {
      await native.invokeMethod<bool>('keyDelete', {'alias': alias});
    } catch (_) {
      // The key has never been exported and remains isolated to the device.
    }
    rethrow;
  } finally {
    await ssh.close();
  }
}
