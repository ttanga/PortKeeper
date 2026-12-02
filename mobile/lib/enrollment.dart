import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';

import 'portkeeper.dart';

String suggestedAdminOrigin(String sshHost, {int port = 8083}) {
  var host = sshHost.trim();
  host = host.replaceFirst(RegExp(r'^https?://', caseSensitive: false), '');
  host = host.replaceAll(RegExp(r'/+$'), '');
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  final ip = InternetAddress.tryParse(host);
  final authority = ip?.type == InternetAddressType.IPv6 ? '[$host]' : host;
  return 'https://$authority:$port';
}

Uri resolveConfiguredAdminOrigin(
  Uri requested,
  String sshHost,
  Json diagnostics,
) {
  if (diagnostics['direct_https'] != true) return requested;
  final listenAddress = diagnostics['listen_addr'];
  if (listenAddress is! String) return requested;
  final separator = listenAddress.lastIndexOf(':');
  if (separator < 0) return requested;
  final configuredPort = int.tryParse(listenAddress.substring(separator + 1));
  if (configuredPort == null || configuredPort < 1 || configuredPort > 65535) {
    return requested;
  }
  var normalizedHost = sshHost.trim().toLowerCase();
  if (normalizedHost.startsWith('[') && normalizedHost.endsWith(']')) {
    normalizedHost = normalizedHost.substring(1, normalizedHost.length - 1);
  }
  if (requested.host.toLowerCase() != normalizedHost || requested.port != 8083) {
    return requested;
  }
  return requested.replace(port: configuredPort);
}

const defaultReleasePublicKey = '''-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEqGA8MqK+eDGYjC6ZO0XA946PYI1x
KB5FIX0E102KdS6AGmUKzIsc4Ek1nXa5QpopQiiIq3woHOjMaZMGnNaj9A==
-----END PUBLIC KEY-----''';

String normalizeReleasePublicKey(String value) {
  final key = value.trim().replaceAll('\r\n', '\n');
  if (key.isEmpty) return defaultReleasePublicKey;
  if (key.length > 16384 ||
      !RegExp(r'^-----BEGIN PUBLIC KEY-----\s+[A-Za-z0-9+/=\s]+-----END PUBLIC KEY-----$').hasMatch(key)) {
    throw const FormatException('Enter a PEM public key (BEGIN PUBLIC KEY).');
  }
  final body = key.replaceAll('-----BEGIN PUBLIC KEY-----', '')
      .replaceAll('-----END PUBLIC KEY-----', '').replaceAll(RegExp(r'\s'), '');
  final bytes = base64Decode(body);
  if (bytes.isEmpty || bytes.first != 0x30) {
    throw const FormatException('Invalid public key encoding.');
  }
  final encoded = base64Encode(bytes);
  final lines = <String>[];
  for (var i = 0; i < encoded.length; i += 64) {
    lines.add(encoded.substring(i, i + 64 > encoded.length ? encoded.length : i + 64));
  }
  return '-----BEGIN PUBLIC KEY-----\n${lines.join('\n')}\n-----END PUBLIC KEY-----';
}

String releaseKeyFingerprint(String value) {
  final key = normalizeReleasePublicKey(value);
  final body = key.replaceAll('-----BEGIN PUBLIC KEY-----', '')
      .replaceAll('-----END PUBLIC KEY-----', '').replaceAll(RegExp(r'\s'), '');
  return sha256.convert(base64Decode(body)).toString();
}

const verifiedInstallCommand = r'''
set -eu
umask 077
progress() { printf 'PK_PROGRESS:%s\n' "$1"; }
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cd "$work"
cat > trusted.pem <<'PORTKEEPER_KEY'
__RELEASE_PUBLIC_KEY__
PORTKEEPER_KEY
openssl pkey -pubin -in trusted.pem -noout
download() {
  url=$1
  shift
  attempt=1
  while :; do
    request_url=$url
    case "$url" in
      */releases/download/*) request_url="$url?pk_nonce=$(openssl rand -hex 12)" ;;
    esac
    if curl -q --proto '=https' --proto-redir '=https' -fsSL --max-redirs 5 --max-time 60 -H 'Cache-Control: no-cache' "$request_url" "$@"; then
      return 0
    else
      code=$?
    fi
    case "$code" in
      5|6|7|18|22|28|52|55|56) ;;
      *) break ;;
    esac
    test "$attempt" -lt 3 || break
    sleep "$attempt"
    attempt=$((attempt + 1))
  done
  printf 'GitHub download failed after %s attempt(s) (curl exit %s): %s\n' "$attempt" "$code" "$url" >&2
  return "$code"
}
effective=$(download https://github.com/ttanga/PortKeeper/releases/latest --max-filesize 1048576 -o /dev/null -w '%{url_effective}')
tag=${effective##*/}
printf '%s\n' "$tag" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'
test "$effective" = "https://github.com/ttanga/PortKeeper/releases/tag/$tag"
base="https://github.com/ttanga/PortKeeper/releases/download/$tag"
progress "Downloading checksums.txt"
download "$base/checksums.txt" --max-filesize 32768 -o checksums.txt
progress "Downloading checksums.txt.sig"
download "$base/checksums.txt.sig" --max-filesize 8192 -o checksums.txt.sig
openssl dgst -sha256 -verify trusted.pem -signature checksums.txt.sig checksums.txt
grep -Fxq "# version $tag" checksums.txt
state=$(systemctl show portkeeper.service -p LoadState --value)
if test "$state" = loaded && systemctl is-active --quiet portkeeper; then
  installed=$(curl -q --unix-socket /run/portkeeper/health.sock --max-time 5 --noproxy '*' -fsS http://localhost/health)
  printf '%s\n' "$installed" | grep -Eq '^v[0-9]+\.[0-9]+\.[0-9]+$'
  if test "$(printf '%s\n' "$installed" "$tag" | sort -V | tail -1)" = "$installed" && test "$installed" != "$tag"; then
    echo "Installed PortKeeper $installed is newer than the latest published release $tag; refusing to downgrade." >&2
    exit 1
  fi
elif test "$state" != not-found && test "$state" != loaded; then
  exit 1
fi
hash=$(awk '$2 == "install.sh" {print $1}' checksums.txt)
printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}$'
progress "Downloading install.sh"
download "$base/install.sh" --max-filesize 262144 -o install.sh
printf '%s  install.sh\n' "$hash" | sha256sum -c --strict -
install -d -o root -g root -m 0755 /etc/portkeeper
trust=/etc/portkeeper/release-trust.pem
if test -e "$trust" || test -L "$trust"; then
  test -f "$trust" && test ! -L "$trust" && cmp -s trusted.pem "$trust" || {
    echo "Existing VPS release trust differs. Migrate the trusted key explicitly before installation." >&2
    exit 1
  }
else
  install -o root -g root -m 0644 trusted.pem "$trust"
fi
PORTKEEPER_PREFETCHED=1 bash install.sh --admin-host __ADMIN_HOST__ --admin-port __ADMIN_PORT____OPEN_ADMIN_PORT__
app=$(cat /etc/portkeeper/install-root)
test -x "$app/portkeeper"
test -r /var/lib/portkeeper/config/config.yaml
progress "PortKeeper binary and configuration are ready"
''';

String shellWord(String value) => "'${value.replaceAll("'", "'\"'\"'")}'";
String verifiedInstallCommandFor(Uri origin, {required bool openAdminPort, String releasePublicKey = ''}) =>
    verifiedInstallCommand
        .replaceAll('__RELEASE_PUBLIC_KEY__', normalizeReleasePublicKey(releasePublicKey))
        .replaceAll('__ADMIN_HOST__', shellWord(origin.host))
        .replaceAll('__ADMIN_PORT__', shellWord(origin.port.toString()))
        .replaceAll('__OPEN_ADMIN_PORT__', openAdminPort ? ' --open-admin-port' : '');

Future<List<SSHKeyPair>> _unlockSSHKey(String pem, String passphrase) =>
    Isolate.run(() => SSHKeyPair.fromPem(pem, passphrase.isEmpty ? null : passphrase));

Future<String> discoverSSHHostKey(String host, int port, String user) =>
    Isolate.run(() => _discoverSSHHostKey(host, port, user));

Future<String> _discoverSSHHostKey(String host, int port, String user) async {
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

Future<String?> selectEnrollmentCertificate(Uri origin, String? pem) async {
  Future<void> probe(String? pin) async {
    final context = pin == null ? null : (SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificatesBytes(utf8.encode(pin)));
    final client = HttpClient(context: context)..connectionTimeout = requestTimeout;
    client.findProxy = (_) => 'DIRECT';
    try {
      final request = await client.getUrl(
        origin.replace(path: '/api/v2/admin/challenge'),
      ).timeout(requestTimeout);
      request.followRedirects = false;
      final response = await request.close().timeout(requestTimeout);
      if (pin != null && (response.certificate == null ||
          sha256.convert(response.certificate!.der) != sha256.convert(pemCertificateBytes(pin)))) {
        throw const FormatException('The HTTPS certificate differs from the SSH certificate.');
      }
      if (response.statusCode == 404) {
        final body = await utf8.decoder.bind(response).join().timeout(requestTimeout);
        final decoded = jsonDecode(body);
        if (decoded is Map && decoded['error'] == 'enrollment_required') {
          // A fresh server has no device registry until SSH registration.
          // TLS identity has already been verified above.
          return;
        }
        throw FormatException('The HTTPS enrollment endpoint is unavailable (HTTP 404): ${origin.replace(path: '/api/v2/admin/challenge')}.');
      }
      if (response.statusCode != 200) {
        throw FormatException('The HTTPS enrollment endpoint is unavailable (HTTP ${response.statusCode}): ${origin.replace(path: '/api/v2/admin/challenge')}.');
      }
      await response.drain<void>().timeout(requestTimeout);
    } finally {
      client.close(force: true);
    }
  }
  try {
    await probe(null);
    return null;
  } on HandshakeException {
    if (pem == null || pem.isEmpty) {
      throw const FormatException('HTTPS verification failed and no SSH-derived certificate is available.');
    }
    await probe(pem);
    return pem;
  }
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
  required bool openAdminPort,
  required String release,
  required String installerSHA256,
  String releasePublicKey = '',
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
  bool matchedHost = false;
  List<SSHKeyPair>? identities;
  if (privateKey.isNotEmpty) {
    try {
      progress('Unlocking SSH private key');
      identities = await _unlockSSHKey(privateKey, passphrase);
    } catch (_) {
      throw const FormatException(
        'The SSH private key or passphrase is invalid or unsupported.',
      );
    }
  }
  progress('Verifying the SSH host key');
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
    void Function(String)? onProgress,
  }) async {
    final session = await ssh.execute(text).timeout(requestTimeout);
    final output = BytesBuilder(copy: false);
    final errors = BytesBuilder(copy: false);
    final pendingStdout = StringBuffer();
    void consumeStdout(List<int> chunk) {
      pendingStdout.write(utf8.decode(chunk, allowMalformed: true));
      final lines = pendingStdout.toString().split('\n');
      final pending = lines.removeLast();
      pendingStdout..clear()..write(pending);
      for (final rawLine in lines) {
        final line = rawLine.endsWith('\r') ? rawLine.substring(0, rawLine.length - 1) : rawLine;
        if (line.startsWith('PK_PROGRESS:')) {
          onProgress?.call(line.substring('PK_PROGRESS:'.length));
        } else {
          final bytes = utf8.encode('$line\n');
          if (output.length + bytes.length > 256 << 10) {
            throw const FormatException('SSH command stdout exceeded 256 KiB.');
          }
          output.add(bytes);
        }
      }
    }
    try {
      await Future.wait<void>([
        session.stdout.forEach(consumeStdout),
        session.stderr.forEach((chunk) {
          if (errors.length + chunk.length > 128 << 10) {
            throw const FormatException('SSH command stderr exceeded 128 KiB.');
          }
          errors.add(chunk);
        }),
        session.done,
      ], eagerError: true).timeout(timeout);
      if (pendingStdout.isNotEmpty) consumeStdout(const [10]);
      final stdoutText = utf8.decode(output.takeBytes(), allowMalformed: true).trim();
      final stderrText = utf8.decode(errors.takeBytes(), allowMalformed: true).trim();
      if (session.exitCode != 0) {
        final detail = stderrText.isNotEmpty ? stderrText : stdoutText;
        throw FormatException(
          'Remote command failed (exit ${session.exitCode}): ${detail.isNotEmpty ? detail : error}',
        );
      }
      return stdoutText;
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

    progress('Verifying the SSH identity and server prerequisites');
    final uid = await command('id -u', 'Could not determine SSH account UID.');
    if (uid != '0') {
      throw const FormatException('SSH login must use root or an account with UID 0.');
    }
    final os = await command('uname -s', 'Could not determine remote operating system.');
    if (os != 'Linux') {
      throw FormatException('Unsupported operating system: $os. PortKeeper requires Linux.');
    }
    final architecture = await command('uname -m', 'Could not determine CPU architecture.');
    if (!['x86_64', 'aarch64', 'arm64'].contains(architecture)) {
      throw FormatException('Unsupported CPU architecture: $architecture.');
    }
    await command('command -v systemctl', 'systemd is required, but systemctl was not found.');
    await command('systemctl show -p SystemState', 'systemd is installed but not responding correctly.');
    Json diagnostics;
    Uri effectiveOrigin;
    if (release.isNotEmpty) {
      progress('Installing or updating PortKeeper and configuring HTTPS');
      final installOutput = await command(
        verifiedInstallCommandFor(origin, openAdminPort: openAdminPort, releasePublicKey: releasePublicKey),
        'Signed installation or HTTPS setup failed.',
        timeout: const Duration(minutes: 15),
        onProgress: progress,
      );
      final outputLines = installOutput.split('\n');
      final metadataLine = outputLines.where((line) => line.startsWith('PK_RESULT:')).lastOrNull;
      final cliLine = outputLines.where((line) => line.startsWith('PK_CLI:')).lastOrNull;
      if (metadataLine == null || cliLine == null) {
        throw const FormatException('Installer did not return the server HTTPS certificate metadata.');
      }
      cli = cliLine.substring('PK_CLI:'.length);
      diagnostics = jsonDecode(metadataLine.substring('PK_RESULT:'.length)) as Json;
      effectiveOrigin = origin;
    } else {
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
      diagnostics = jsonDecode(
        await command(
          '$cli -bootstrap-info',
          'This PortKeeper version does not support secure device enrollment.',
        ),
      ) as Json;
      effectiveOrigin = resolveConfiguredAdminOrigin(origin, host, diagnostics);
    }
    if (diagnostics['admin_enabled'] != true || diagnostics['direct_https'] != true) {
      throw const FormatException('The HTTPS administration listener is not enabled.');
    }
    progress('Verifying HTTPS server identity');
    final certificate = await selectEnrollmentCertificate(
      effectiveOrigin, diagnostics['certificate_pem'] as String?,
    );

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
    final detectedName = (await native.invokeMethod<String>('deviceName'))?.trim() ?? '';
    final deviceName = detectedName.isEmpty ? (Platform.isIOS ? 'iPhone / iPad' : 'Android device') : String.fromCharCodes(detectedName.runes.take(80));
    final registration = jsonDecode(
      await command(
        '$cli -device add -device-name ${shellWord(deviceName)} -device-key ${shellWord(publicKey)}',
        'Device registration failed.',
      ),
    ) as Json;
    enrolledDevice = (registration['device'] as Json)['id'] as String;
    final profile = ServerProfile(
      label: label,
      origin: effectiveOrigin,
      alias: alias,
      serverID: registration['server_id'] as String,
      deviceID: enrolledDevice,
      certificate: certificate,
      sshFingerprint: fingerprint,
      sshHost: host.toLowerCase(),
      sshPort: sshPort,
      releasePublicKey: releasePublicKey.trim().isEmpty ? null : normalizeReleasePublicKey(releasePublicKey),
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
