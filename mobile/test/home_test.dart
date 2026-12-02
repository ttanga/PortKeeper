import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:portkeeper_mobile/main.dart';
import 'package:portkeeper_mobile/portkeeper.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('selected server persists independently of profiles', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    String? stored;
    messenger.setMockMethodCallHandler(native, (call) async {
      if (call.method == 'loadSelectedServer') return stored;
      if (call.method == 'saveSelectedServer') {
        stored = (call.arguments as Map)['alias'] as String;
        return true;
      }
      fail('Unexpected native call ${call.method}');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));
    expect(await loadSelectedServer(), isNull);
    await saveSelectedServer('server-two');
    expect(await loadSelectedServer(), 'server-two');
    await saveSelectedServer(null);
    expect(await loadSelectedServer(), '');
  });

  test('trusted SSH hosts persist separately from profiles', () async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    var stored = '{}';
    messenger.setMockMethodCallHandler(native, (call) async {
      if (call.method == 'loadKnownSSHHosts') return stored;
      if (call.method == 'saveKnownSSHHosts') {
        stored = (call.arguments as Map)['hosts'] as String;
        return true;
      }
      fail('Unexpected native call ${call.method}');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));
    final key = sshHostKey('SERVER.example.com', 22);
    await saveKnownSSHHosts({key: 'SHA256:fixture'});
    expect((await loadKnownSSHHosts())[sshHostKey('server.example.com', 22)],
        'SHA256:fixture');
    expect((await loadKnownSSHHosts())[sshHostKey('server.example.com', 2222)],
        isNull);
  });

  testWidgets('SSH host prefills an editable HTTPS address', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: EnrollmentDialog()),
    );
    final sshHost = find.byWidgetPredicate(
      (widget) =>
          widget is TextField && widget.decoration?.labelText == 'SSH host',
    );
    final httpsAddress = find.byWidgetPredicate(
      (widget) =>
          widget is TextField &&
          widget.decoration?.labelText == 'PortKeeper HTTPS address',
    );

    await tester.enterText(sshHost, 'server.example.com');
    expect(
      tester.widget<TextField>(httpsAddress).controller!.text,
      'https://server.example.com:8083',
    );

    await tester.enterText(httpsAddress, 'https://admin.example.net:9443');
    await tester.enterText(sshHost, 'changed.example.com');
    expect(
      tester.widget<TextField>(httpsAddress).controller!.text,
      'https://admin.example.net:9443',
    );

  });

  testWidgets('shows real enrollment actions when there are no saved servers', (
    tester,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(native, (MethodCall call) async {
      if (call.method == 'load') return '[]';
      fail('Unexpected native call ${call.method}');
    });
    addTearDown(() => messenger.setMockMethodCallHandler(native, null));
    await tester.pumpWidget(const PortKeeperApp());
    await tester.pumpAndSettle();
    expect(find.text('Add a server to begin.'), findsOneWidget);
    expect(find.byTooltip('Add server'), findsOneWidget);
    await tester.tap(find.byTooltip('Add server'));
    await tester.pumpAndSettle();
    expect(find.text('SSH host'), findsOneWidget);
    expect(find.text('PortKeeper HTTPS address'), findsOneWidget);
    expect(find.text('Open HTTPS port in UFW'), findsOneWidget);
  });
}
