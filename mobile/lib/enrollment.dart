import 'dart:convert';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'portkeeper.dart';

String shellWord(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";

// Discover the host key without supplying any authentication credentials.
// Reject the discovery handshake; enrollment reconnects with the exact pin.
Future<String> discoverSSHHostKey(String host, int port, String user) async {
  if (host.isEmpty || port < 1 || port > 65535 ||
      !RegExp(r'^[A-Za-z0-9_.-]{1,64}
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
  if (release.isNotEmpty &&
      (!RegExp(r'^v[0-9]+\.[0-9]+\.[0-9]+$').hasMatch(release) ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(installerSHA256))) {
    throw const FormatException(
      'Enter a stable release and the verified installer SHA256 hash.',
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
      final url =
          'https://github.com/ttanga/PortKeeper/releases/download/$release/install.sh';
      await command(
        'set -eu; test -r /etc/portkeeper/release-trust.pem; '
            'test "\$(systemctl show portkeeper.service -p LoadState --value)" = not-found; '
            'work=\$(mktemp -d); trap \'rm -rf -- "\$work"\' EXIT; '
            'cd "\$work"; curl -q --proto =https --proto-redir =https -fsSL '
            '--max-redirs 5 --max-time 60 --max-filesize 262144 ${shellWord(url)} -o install.sh; '
            'printf "%s  install.sh\\n" ${shellWord(installerSHA256)} | sha256sum -c -; '
            'bash install.sh',
        'Installation failed. Check the provisioned release trust key and Linux prerequisites.',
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
).hasMatch(user)) {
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
    // Host-key rejection is intentional in this discovery connection.
  } finally {
    await ssh.close();
  }
  final observed = fingerprint;
  if (observed == null ||
      !RegExp(r'^SHA256:[A-Za-z0-9+/]{43}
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
  if (release.isNotEmpty &&
      (!RegExp(r'^v[0-9]+\.[0-9]+\.[0-9]+$').hasMatch(release) ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(installerSHA256))) {
    throw const FormatException(
      'Enter a stable release and the verified installer SHA256 hash.',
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
      final url =
          'https://github.com/ttanga/PortKeeper/releases/download/$release/install.sh';
      await command(
        'set -eu; test -r /etc/portkeeper/release-trust.pem; '
            'test "\$(systemctl show portkeeper.service -p LoadState --value)" = not-found; '
            'work=\$(mktemp -d); trap \'rm -rf -- "\$work"\' EXIT; '
            'cd "\$work"; curl -q --proto =https --proto-redir =https -fsSL '
            '--max-redirs 5 --max-time 60 --max-filesize 262144 ${shellWord(url)} -o install.sh; '
            'printf "%s  install.sh\\n" ${shellWord(installerSHA256)} | sha256sum -c -; '
            'bash install.sh',
        'Installation failed. Check the provisioned release trust key and Linux prerequisites.',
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
).hasMatch(observed)) {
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
  if (release.isNotEmpty &&
      (!RegExp(r'^v[0-9]+\.[0-9]+\.[0-9]+$').hasMatch(release) ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(installerSHA256))) {
    throw const FormatException(
      'Enter a stable release and the verified installer SHA256 hash.',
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
      final url =
          'https://github.com/ttanga/PortKeeper/releases/download/$release/install.sh';
      await command(
        'set -eu; test -r /etc/portkeeper/release-trust.pem; '
            'test "\$(systemctl show portkeeper.service -p LoadState --value)" = not-found; '
            'work=\$(mktemp -d); trap \'rm -rf -- "\$work"\' EXIT; '
            'cd "\$work"; curl -q --proto =https --proto-redir =https -fsSL '
            '--max-redirs 5 --max-time 60 --max-filesize 262144 ${shellWord(url)} -o install.sh; '
            'printf "%s  install.sh\\n" ${shellWord(installerSHA256)} | sha256sum -c -; '
            'bash install.sh',
        'Installation failed. Check the provisioned release trust key and Linux prerequisites.',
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
