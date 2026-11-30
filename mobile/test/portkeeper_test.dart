import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:portkeeper_mobile/enrollment.dart';
import 'package:portkeeper_mobile/portkeeper.dart';

void main() {
  test('suggested HTTPS origin follows SSH host and handles IPv6', () {
    expect(
      suggestedAdminOrigin('pk.example.com'),
      'https://pk.example.com:8083',
    );
    expect(
      suggestedAdminOrigin('2001:db8::1'),
      'https://[2001:db8::1]:8083',
    );
  });

  test('direct HTTPS listener port is discovered over SSH metadata', () {
    final requested = Uri.parse('https://pk.example.com:8083');
    expect(
      resolveConfiguredAdminOrigin(requested, 'pk.example.com', {
        'direct_https': true,
        'listen_addr': ':9443',
      }),
      Uri.parse('https://pk.example.com:9443'),
    );
    expect(
      resolveConfiguredAdminOrigin(requested, 'pk.example.com', {
        'direct_https': false,
        'listen_addr': '127.0.0.1:8083',
      }),
      requested,
    );
    expect(
      resolveConfiguredAdminOrigin(
        Uri.parse('https://admin.example.net:443'),
        'pk.example.com',
        {'direct_https': true, 'listen_addr': ':9443'},
      ),
      Uri.parse('https://admin.example.net'),
    );
  });

  test('signed payload has exact line order and the empty SHA-256', () {
    expect(
      signingPayload(
        serverID: 'server',
        bootID: 'boot',
        deviceID: 'device',
        method: 'GET',
        target: '/api/v2/admin/audit?actor=one%3Atwo',
        timestamp: '1760000000',
        nonce: 'nonce',
        body: const [],
      ),
      [
        'PK-SIGN-2',
        'server',
        'boot',
        'device',
        'GET',
        '/api/v2/admin/audit?actor=one%3Atwo',
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
        '1760000000',
        'nonce',
      ].join('\n'),
    );
  });

  test('profiles retain independent identities and favorites', () {
    ServerProfile create(String label, String id) => ServerProfile(
      label: label,
      origin: verifiedOrigin('https://$label.example:8083'),
      alias: randomID(),
      serverID: id,
      deviceID: '$id-device',
      favorites: {id},
    );
    final first = create('first', 'one');
    final second = create('second', 'two');
    final result = (jsonDecode(
      jsonEncode([first.toJson(), second.toJson()]),
    ) as List).cast<Json>().map(ServerProfile.fromJson).toList();
    expect(result.first.serverID, 'one');
    expect(result.last.serverID, 'two');
    expect(result.first.favorites, {'one'});
    expect(result.last.favorites, {'two'});
    expect(first.alias, isNot(second.alias));
  });

  test(
    'rejects plaintext origins, query strings, fragments and credentials',
    () {
      for (final raw in [
        'http://example.test',
        'https://example.test/path',
        'https://example.test?q=1',
        'https://example.test#fragment',
        'https://alice@example.test',
        'not a URL',
      ]) {
        expect(() => verifiedOrigin(raw), throwsFormatException);
      }
      expect(verifiedOrigin('https://[2001:db8::1]:8083/').port, 8083);
    },
  );

  test(
    'manual grant accepts single IP addresses and rejects CIDR or multicast',
    () {
      expect(validTargetIP('192.0.2.10'), isTrue);
      expect(validTargetIP('2001:db8::10'), isTrue);
      for (final raw in [
        '0.0.0.0',
        '::',
        'ff02::1',
        '192.0.2.0/24',
        '255.255.255.255',
        'fe80::1%en0',
        'neighbor.example',
      ]) {
        expect(validTargetIP(raw), isFalse, reason: raw);
      }
    },
  );
}
