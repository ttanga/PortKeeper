import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:portkeeper_mobile/main.dart';
import 'package:portkeeper_mobile/portkeeper.dart';

void main() {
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
    expect(find.text('Enroll existing server'), findsOneWidget);
    expect(find.text('Install on a new server'), findsOneWidget);
    await tester.tap(find.text('Enroll existing server'));
    await tester.pumpAndSettle();
    expect(find.text('Enroll an existing server'), findsOneWidget);
    expect(find.text('Admin HTTPS origin'), findsOneWidget);
  });
}
