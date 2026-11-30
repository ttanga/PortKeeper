import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:portkeeper_mobile/main.dart';
import 'package:portkeeper_mobile/portkeeper.dart';

void main() {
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

    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Reset to SSH host + default port (8083)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Reset to SSH host + default port (8083)'));
    await tester.pump();
    expect(
      tester.widget<TextField>(httpsAddress).controller!.text,
      'https://changed.example.com:8083',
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
  });
}
