import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:portkeeper_mobile/enrollment.dart';
import 'package:portkeeper_mobile/main.dart';
import 'package:portkeeper_mobile/portkeeper.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('platform keys and pinned HTTPS against independent Go servers', (
    tester,
  ) async {
    final origin = verifiedOrigin(
      const String.fromEnvironment('PK_TEST_FIRST'),
    );
    expect(origin.host, '127.0.0.1');
    const fingerprint = String.fromEnvironment('PK_TEST_SSH_FINGERPRINT');
    Future<ServerProfile> connect(String pin) => enroll(
      label: 'First test server',
      origin: origin,
      host: '127.0.0.1',
      sshPort: const int.fromEnvironment('PK_TEST_SSH_PORT'),
      user: 'root',
      fingerprint: pin,
      password: 'local-ssh-fixture',
      privateKey: '',
      passphrase: '',
      openAdminPort: false,
      release: '',
      installerSHA256: '',
      progress: (_) {},
    );
    final different = fingerprint[7] == 'A' ? 'B' : 'A';
    await expectLater(
      connect('SHA256:$different${fingerprint.substring(8)}'),
      throwsA(
        isA<FormatException>().having(
          (error) => error.message,
          'message',
          'SSH host identity could not be verified.',
        ),
      ),
    );
    final first = await connect(fingerprint);
    addTearDown(
      () => native.invokeMethod<bool>('keyDelete', {'alias': first.alias}),
    );
    final second = await fixtureProfile(
      'Second test server',
      const String.fromEnvironment('PK_TEST_SECOND'),
      const String.fromEnvironment('PK_TEST_SECOND_CERT'),
    );
    final a = PortKeeperApi(first);
    final b = PortKeeperApi(second);
    expect(first.serverID, isNot(second.serverID));
    expect((await a.call('GET', 'info'))['server_id'], first.serverID);
    expect((await b.call('GET', 'info'))['server_id'], second.serverID);

    final grant = await a.call(
      'POST',
      'grants/443',
      body: {'ip': '2001:db8::33', 'ttl_seconds': 3600, 'comment': 'simulator'},
    );
    expect(grant['ip'], '2001:db8::33');
    expect(objects(await b.call('GET', 'grants/443'), 'entries'), isEmpty);
    expect(
      objects(
        await a.call('GET', 'audit', query: {'port': '443'}),
        'events',
      ).single['target_ip'],
      '2001:db8::33',
    );
    await a.call('DELETE', 'grants/443', body: {'ip': '2001:db8::33'});
    expect(objects(await a.call('GET', 'grants/443'), 'entries'), isEmpty);

    await tester.pumpWidget(MaterialApp(home: GrantsPage(a, 443)));
    await tester.pumpAndSettle();
    final open = find.text('Open for another IP');
    final target = find.byWidgetPredicate(
      (widget) =>
          widget is TextField &&
          widget.decoration?.labelText == 'Single IPv4 or IPv6 address',
    );
    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.enterText(target, '192.0.2.0/24');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Enter a single unicast IP'), findsOneWidget);
    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.enterText(target, '192.0.2.33');
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(find.text('192.0.2.33'), findsOneWidget);
    await tester.tap(find.text('Renew'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Revoke'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Confirm'));
    await tester.pumpAndSettle();
    expect(find.text('Temporary access revoked.'), findsOneWidget);
    expect(objects(await a.call('GET', 'grants/443'), 'entries'), isEmpty);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ProfileTile(profile: first, onRemove: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byType(PopupMenuButton<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Diagnostics'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Server ID ${first.serverID}'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());

    ServerProfile modified({String? pin, String? serverID}) => ServerProfile(
      label: first.label,
      origin: first.origin,
      alias: first.alias,
      serverID: serverID ?? first.serverID,
      deviceID: first.deviceID,
      certificate: pin ?? first.certificate,
    );
    await expectLater(
      PortKeeperApi(modified(pin: second.certificate)).call('GET', 'info'),
      throwsA(isA<HandshakeException>()),
    );
    await expectLater(
      PortKeeperApi(modified(serverID: second.serverID)).call('GET', 'info'),
      throwsFormatException,
    );
    await a.call('DELETE', 'devices/${first.deviceID}');
    await expectLater(
      a.call('GET', 'info'),
      throwsA(isA<PortKeeperError>().having((e) => e.status, 'status', 401)),
    );
    expect((await b.call('GET', 'info'))['server_id'], second.serverID);
  });
}

Future<ServerProfile> fixtureProfile(
  String name,
  String origin,
  String encodedCert,
) async {
  final uri = verifiedOrigin(origin);
  expect(uri.host, '127.0.0.1');
  final certificate = utf8.decode(base64Decode(encodedCert));
  final alias = randomID();
  addTearDown(() => native.invokeMethod<bool>('keyDelete', {'alias': alias}));
  final key = await native.invokeMethod<String>('keyCreate', {'alias': alias});
  expect(key, isNotNull);
  final context = SecurityContext(withTrustedRoots: false)
    ..setTrustedCertificatesBytes(utf8.encode(certificate));
  final http = HttpClient(context: context)..findProxy = (_) => 'DIRECT';
  try {
    final request = await http.postUrl(uri.replace(path: '/fixture-enroll'));
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    request.write(jsonEncode({'name': name, 'public_key': key}));
    final response = await request.close();
    expect(response.statusCode, 201);
    final result = jsonDecode(await utf8.decoder.bind(response).join()) as Json;
    return ServerProfile(
      label: name,
      origin: uri,
      alias: alias,
      serverID: result['server_id'] as String,
      deviceID: result['device_id'] as String,
      certificate: certificate,
    );
  } finally {
    http.close(force: true);
  }
}
