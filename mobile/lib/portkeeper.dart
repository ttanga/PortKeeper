import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';

typedef Json = Map<String, dynamic>;

const native = MethodChannel('portkeeper/native');
const requestTimeout = Duration(seconds: 15);

String randomID([int length = 24]) {
  final random = Random.secure();
  return base64UrlEncode(List.generate(length, (_) => random.nextInt(256)))
      .replaceAll('=', '');
}

Uri verifiedOrigin(String raw) {
  final uri = Uri.tryParse(raw.trim());
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/')) {
    throw const FormatException('Enter an HTTPS origin with an optional port.');
  }
  return uri.replace(path: '');
}

List<int> pemCertificateBytes(String pem) {
  const begin = '-----BEGIN CERTIFICATE-----';
  const end = '-----END CERTIFICATE-----';
  if (!pem.trim().startsWith(begin) || !pem.trim().endsWith(end)) {
    throw const FormatException('Invalid SSH-derived certificate.');
  }
  return base64Decode(
    pem
        .trim()
        .substring(begin.length, pem.trim().length - end.length)
        .replaceAll(RegExp(r'\s+'), ''),
  );
}

class ServerProfile {
  ServerProfile({
    required this.label,
    required this.origin,
    required this.alias,
    required this.serverID,
    required this.deviceID,
    this.certificate,
    this.pendingCertificate,
    this.tlsTransactionID,
    this.sshFingerprint,
    this.sshHost,
    this.sshPort,
    this.releasePublicKey,
    this.verifyRelease = false,
    this.favorites = const {},
  });

  factory ServerProfile.fromJson(Json data) => ServerProfile(
    label: data['label'] as String,
    origin: verifiedOrigin(data['origin'] as String),
    alias: data['alias'] as String,
    serverID: data['server_id'] as String,
    deviceID: data['device_id'] as String,
    certificate: data['certificate'] as String?,
    pendingCertificate: data['pending_certificate'] as String?,
    tlsTransactionID: data['tls_transaction_id'] as String?,
    sshFingerprint: data['ssh_fingerprint'] as String?,
    sshHost: data['ssh_host'] as String?,
    sshPort: data['ssh_port'] as int?,
    releasePublicKey: data['release_public_key'] as String?,
    verifyRelease: data['verify_release'] == true,
    favorites: (data['favorites'] as List).cast<String>().toSet(),
  );

  final String label;
  final Uri origin;
  final String alias;
  final String serverID;
  final String deviceID;
  String? certificate;
  String? pendingCertificate;
  String? tlsTransactionID;
  final String? sshFingerprint;
  final String? sshHost;
  final int? sshPort;
  final String? releasePublicKey;
  final bool verifyRelease;
  Set<String> favorites;

  Json toJson() => {
    'label': label,
    'origin': origin.toString(),
    'alias': alias,
    'server_id': serverID,
    'device_id': deviceID,
    'certificate': certificate,
    'pending_certificate': pendingCertificate,
    'tls_transaction_id': tlsTransactionID,
    'ssh_fingerprint': sshFingerprint,
    'ssh_host': sshHost,
    'ssh_port': sshPort,
    'release_public_key': releasePublicKey,
    'verify_release': verifyRelease,
    'favorites': favorites.toList(),
  };
}

Future<String?> loadSelectedServer() async =>
    native.invokeMethod<String>('loadSelectedServer');

Future<void> saveSelectedServer(String? alias) async {
  final saved = await native.invokeMethod<bool>('saveSelectedServer', {'alias': alias ?? ''});
  if (saved != true) throw StateError('Could not save selected server.');
}

Future<List<ServerProfile>> loadProfiles() async {
  final raw = await native.invokeMethod<String>('load') ?? '[]';
  return (jsonDecode(raw) as List)
      .cast<Json>()
      .map(ServerProfile.fromJson)
      .toList();
}

Future<void> saveProfiles(List<ServerProfile> profiles) async {
  final saved = await native.invokeMethod<bool>('save', {
    'profiles': jsonEncode(profiles.map((p) => p.toJson()).toList()),
  });
  if (saved != true) throw StateError('Could not save server profiles.');
}

String sshHostKey(String host, int port) => jsonEncode([host.trim().toLowerCase(), port]);

Future<Map<String, String>> loadKnownSSHHosts() async {
  final raw = await native.invokeMethod<String>('loadKnownSSHHosts') ?? '{}';
  return (jsonDecode(raw) as Map).cast<String, String>();
}

Future<void> saveKnownSSHHosts(Map<String, String> hosts) async {
  final saved = await native.invokeMethod<bool>('saveKnownSSHHosts', {
    'hosts': jsonEncode(hosts),
  });
  if (saved != true) throw StateError('Could not save trusted SSH hosts.');
}

String signingPayload({
  required String serverID,
  required String bootID,
  required String deviceID,
  required String method,
  required String target,
  required String timestamp,
  required String nonce,
  required List<int> body,
}) => [
  'PK-SIGN-2',
  serverID,
  bootID,
  deviceID,
  method,
  target,
  sha256.convert(body).toString(),
  timestamp,
  nonce,
].join('\n');

class PortKeeperError implements Exception {
  const PortKeeperError(this.status, this.code);

  final int status;
  final String code;

  @override
  String toString() {
    const messages = {
      'protected_interface_not_found': 'A protected network interface does not exist on the server.',
      'invalid_protected_interface': 'Invalid protected interface name (loopback is not allowed).',
      'duplicate_protected_interface': 'Protected interface names must be unique.',
      'invalid_trusted_proxies': 'Trusted proxies must be valid CIDRs.',
      'invalid_public_base_url': 'Public API URL must be an absolute HTTP(S) URL without a path, query or fragment.',
      'invalid_default_ttl': 'Default TTL must be a positive duration, for example 24h.',
      'invalid_rate_limit_requests': 'Rate limit requests must be at least 1.',
      'invalid_rate_limit_window': 'Rate limit window must be a positive duration, for example 1m.',
      'invalid_settings_payload': 'The server rejected the settings request format.',
    };
    return '${messages[code] ?? code} (HTTP $status)';
  }
}

String displayError(Object error) {
  if (error is PortKeeperError ||
      (error is FormatException && error.source == null)) {
    return error.toString();
  }
  if (error is HandshakeException) return 'HTTPS identity verification failed.';
  if (error is SocketException) return 'Could not connect to the server.';
  if (error is PlatformException) {
    return 'Device security or storage operation failed.';
  }
  return 'The operation could not be completed. Check the connection and try again.';
}

class PortKeeperApi {
  PortKeeperApi(
    this.profile, {
    Future<String?> Function(Uint8List)? sign,
    HttpClient Function(SecurityContext?)? client,
  }) : _sign =
           sign ??
           ((payload) => native.invokeMethod<String>('keySign', {
             'alias': profile.alias,
             'payload': payload,
           })),
       _client = client ?? ((context) => HttpClient(context: context));

  final ServerProfile profile;
  final Future<String?> Function(Uint8List) _sign;
  final HttpClient Function(SecurityContext?) _client;

  Future<Json> call(
    String method,
    String endpoint, {
    Json? body,
    Map<String, String>? query,
    String? requiredCertificate,
  }) async {
    if (!RegExp(r'^[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*$').hasMatch(endpoint)) {
      throw const FormatException('Invalid endpoint.');
    }
    final pins = [profile.certificate, profile.pendingCertificate].whereType<String>().toSet();
    final requiredDigest = requiredCertificate == null ? null : sha256.convert(pemCertificateBytes(requiredCertificate));
    Set<Digest>? pinnedDigests = requiredDigest == null ? null : {requiredDigest};
    HttpClient newClient(SecurityContext? context) {
      final client = _client(context)..connectionTimeout = requestTimeout;
      client.findProxy = (_) => 'DIRECT';
      return client;
    }
    var client = newClient(null);
    final challengeURI = profile.origin.replace(path: '/api/v2/admin/challenge');
    try {
      Json challenge;
      try {
        challenge = await _exchange(client, 'GET', challengeURI, pinnedDigests: pinnedDigests);
      } on HandshakeException {
        if (pins.isEmpty) rethrow;
        client.close(force: true);
        pinnedDigests = requiredDigest == null ? pins.map((pin) => sha256.convert(pemCertificateBytes(pin))).toSet() : {requiredDigest};
        final context = SecurityContext(withTrustedRoots: false);
        for (final pin in pins) {
          context.setTrustedCertificatesBytes(utf8.encode(pin));
        }
        client = newClient(context);
        try {
          challenge = await _exchange(
            client, 'GET', challengeURI, pinnedDigests: pinnedDigests,
          );
        } on HandshakeException {
          throw const FormatException(
            'HTTPS certificate is not trusted. Verify the new certificate through SSH before reconnecting.',
          );
        }
      }
      if (challenge['server_id'] != profile.serverID) {
        throw const FormatException('The server identity changed.');
      }
      final destination = profile.origin.replace(
        path: '/api/v2/admin/$endpoint',
        queryParameters: query,
      );
      final target =
          destination.path +
          (destination.hasQuery ? '?${destination.query}' : '');
      final bytes = Uint8List.fromList(
        body == null ? [] : utf8.encode(jsonEncode(body)),
      );
      final stamp =
          (DateTime.parse(challenge['server_time'] as String)
                      .millisecondsSinceEpoch ~/
                  1000)
              .toString();
      final nonce = randomID();
      final boot = challenge['boot_id'] as String;
      final payload = signingPayload(
        serverID: profile.serverID,
        bootID: boot,
        deviceID: profile.deviceID,
        method: method,
        target: target,
        timestamp: stamp,
        nonce: nonce,
        body: bytes,
      );
      final signature = await _sign(Uint8List.fromList(utf8.encode(payload)));
      if (signature == null) {
        throw const FormatException('Device key is unavailable.');
      }
      return await _exchange(
        client,
        method,
        destination,
        pinnedDigests: pinnedDigests,
        bytes: bytes,
        headers: {
          'Server': profile.serverID,
          'Boot': boot,
          'Device': profile.deviceID,
          'Time': stamp,
          'Nonce': nonce,
          'Signature': signature,
        },
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<Json> _exchange(
    HttpClient client,
    String method,
    Uri destination, {
    Set<Digest>? pinnedDigests,
    Uint8List? bytes,
    Map<String, String> headers = const {},
  }) async {
    final request = await client
        .openUrl(method, destination)
        .timeout(requestTimeout);
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    request.headers.set(HttpHeaders.userAgentHeader, 'PortKeeper (${Platform.operatingSystem}; ${Platform.operatingSystemVersion.replaceAll(RegExp(r"[\r\n]"), " ")})');
    headers.forEach(
      (key, value) => request.headers.set('X-PortKeeper-$key', value),
    );
    if (bytes != null && bytes.isNotEmpty) {
      request.headers.contentType = ContentType.json;
      request.contentLength = bytes.length;
      request.add(bytes);
    }
    final response = await request.close().timeout(requestTimeout);
    if (pinnedDigests != null) {
      final certificate = response.certificate;
      if (certificate == null ||
          !pinnedDigests.contains(sha256.convert(certificate.der))) {
        throw const FormatException('The pinned HTTPS certificate changed.');
      }
    }
    final data = BytesBuilder(copy: false);
    await for (final bytes in response.timeout(requestTimeout)) {
      data.add(bytes);
      if (data.length > 2 << 20) {
        throw const FormatException('Server response too large.');
      }
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      var code = 'request_failed';
      try {
        final decoded = jsonDecode(utf8.decode(data.takeBytes())) as Json;
        final candidate = decoded['error'];
        if (candidate is String &&
            RegExp(r'^[a-z0-9_]{1,64}$').hasMatch(candidate)) {
          code = candidate;
        }
      } on FormatException {
        // The server may return an HTML gateway error during a restart.
      } on TypeError {
        // Error bodies are optional and never included in diagnostics.
      }
      throw PortKeeperError(response.statusCode, code);
    }
    return jsonDecode(utf8.decode(data.takeBytes())) as Json;
  }
}

List<Json> objects(Json result, String field) =>
    ((result[field] as List?) ?? const []).cast<Json>();

bool validTargetIP(String value) {
  final ip = InternetAddress.tryParse(value);
  if (ip == null || value.contains('%') || ip.isMulticast) return false;
  return ip.address != '0.0.0.0' &&
      ip.address != '::' &&
      ip.address != '255.255.255.255';
}

class TLSRotation {
  TLSRotation(this.api, this.persist);
  final PortKeeperApi api;
  final Future<void> Function() persist;

  Future<void> apply(String certFile, String keyFile, {void Function(String)? progress}) async {
    final profile = api.profile;
    if (profile.pendingCertificate != null) {
      throw const FormatException('A TLS transaction is already pending.');
    }
    final paths = {'tls_cert_file': certFile, 'tls_key_file': keyFile};
    progress?.call('Validating certificate and private key');
    final validated = await api.call('POST', 'tls/validate', body: paths);
    final certificate = validated['certificate'] as String;
    final fingerprint = sha256.convert(pemCertificateBytes(certificate)).toString();
    if (validated['fingerprint'] != fingerprint) {
      throw const FormatException('TLS fingerprint mismatch.');
    }
    progress?.call('Preparing TLS transaction');
    final prepared = await api.call('POST', 'tls/prepare', body: {
      ...paths, 'fingerprint': fingerprint,
    });
    final id = prepared['transaction_id'] as String;
    if (prepared['fingerprint'] != fingerprint || id.isEmpty) {
      throw const FormatException('Invalid TLS transaction.');
    }
    progress?.call('Saving both trusted certificates');
    profile.pendingCertificate = certificate;
    profile.tlsTransactionID = id;
    try {
      await persist();
    } catch (_) {
      profile.pendingCertificate = null;
      profile.tlsTransactionID = null;
      rethrow;
    }
    // A lost response does not establish whether the worker accepted apply.
    // Keep both pins and attempt confirmation even if the connection drops.
    progress?.call('Requesting server restart');
    try {
      await api.call('POST', 'tls/apply', body: {'transaction_id': id});
    } catch (_) {
      progress?.call('Restart response unavailable; checking actual server state');
    }
    await confirmPending(progress: progress);
  }

  Future<void> confirmPending({void Function(String)? progress}) async {
    final profile = api.profile;
    final certificate = profile.pendingCertificate;
    final id = profile.tlsTransactionID;
    if (certificate == null || id == null) return;
    final fingerprint = sha256.convert(pemCertificateBytes(certificate)).toString();
    progress?.call('Waiting for HTTPS with the new certificate and signed confirmation');
    final clock = Stopwatch()..start();
    while (clock.elapsed < const Duration(seconds: 60)) {
      Json result;
      try {
        result = await api.call('POST', 'tls/confirm',
          requiredCertificate: certificate,
          body: {'transaction_id': id, 'fingerprint': fingerprint});
      } catch (_) {
        Json? status;
        try {
          status = await api.call('POST', 'tls/status',
            requiredCertificate: profile.certificate,
            body: {'transaction_id': id});
        } catch (_) {
          // Connectivity alone cannot establish rollback.
        }
        if (status?['phase'] == 'rolled_back' && status?['transaction_id'] == id) {
          profile.pendingCertificate = null;
          profile.tlsTransactionID = null;
          try {
            await persist();
          } catch (_) {
            profile.pendingCertificate = certificate;
            profile.tlsTransactionID = id;
            rethrow;
          }
          throw const TLSRolledBack();
        }
        await Future<void>.delayed(const Duration(milliseconds: 500));
        continue;
      }
      if (result['phase'] != 'confirmed' || result['transaction_id'] != id) {
        throw const FormatException('Invalid TLS confirmation response.');
      }
      progress?.call('Server confirmation received; saving new trusted certificate');
      final previous = profile.certificate;
      profile.certificate = certificate;
      profile.pendingCertificate = null;
      profile.tlsTransactionID = null;
      try {
        await persist();
      } catch (_) {
        profile.certificate = previous;
        profile.pendingCertificate = certificate;
        profile.tlsTransactionID = id;
        rethrow;
      }
      return;
    }
    throw const FormatException('TLS confirmation unavailable. Both certificates remain trusted; server rollback is not yet verified.');
  }
}

class TLSRolledBack extends FormatException {
  const TLSRolledBack() : super('The server restored the previous TLS settings.');
}
