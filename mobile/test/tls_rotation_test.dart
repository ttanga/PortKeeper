import 'package:flutter_test/flutter_test.dart';
import 'package:portkeeper_mobile/portkeeper.dart';

const newPin = '-----BEGIN CERTIFICATE-----\nAQID\n-----END CERTIFICATE-----';
const oldPin = '-----BEGIN CERTIFICATE-----\nBAUG\n-----END CERTIFICATE-----';

ServerProfile pendingProfile() => ServerProfile(
  label: 'Test', origin: Uri.parse('https://example.com:8083'),
  alias: 'test', serverID: 'server', deviceID: 'device',
  certificate: oldPin, pendingCertificate: newPin, tlsTransactionID: 'tx',
);

class RotationApi extends PortKeeperApi {
  RotationApi(super.profile, {this.rollback = false});
  final bool rollback;
  final calls = <String>[];

  @override
  Future<Json> call(String method, String endpoint, {
    Json? body, Map<String, String>? query, String? requiredCertificate,
  }) async {
    calls.add(endpoint);
    expect(method, 'POST');
    expect(body?['transaction_id'], 'tx');
    if (endpoint == 'tls/confirm') {
      expect(requiredCertificate, newPin);
      if (rollback) throw const FormatException('New certificate unavailable');
      return {'phase': 'confirmed', 'transaction_id': 'tx'};
    }
    expect(endpoint, 'tls/status');
    expect(requiredCertificate, oldPin);
    return {'phase': 'rolled_back', 'transaction_id': 'tx'};
  }
}

void main() {
  test('pending pins and transaction survive profile serialization', () {
    final profile = ServerProfile.fromJson(pendingProfile().toJson());
    expect(profile.certificate, oldPin);
    expect(profile.pendingCertificate, newPin);
    expect(profile.tlsTransactionID, 'tx');
  });

  test('confirmed rotation promotes new pin and persists once', () async {
    final profile = pendingProfile();
    final api = RotationApi(profile);
    var saves = 0;
    await TLSRotation(api, () async { saves++; }).confirmPending();
    expect(profile.certificate, newPin);
    expect(profile.pendingCertificate, isNull);
    expect(profile.tlsTransactionID, isNull);
    expect(saves, 1);
    expect(api.calls, ['tls/confirm']);
  });

  test('confirmed rollback retains old pin and clears pending state', () async {
    final profile = pendingProfile();
    final api = RotationApi(profile, rollback: true);
    var saves = 0;
    await expectLater(TLSRotation(api, () async { saves++; }).confirmPending(),
      throwsA(isA<FormatException>()));
    expect(profile.certificate, oldPin);
    expect(profile.pendingCertificate, isNull);
    expect(profile.tlsTransactionID, isNull);
    expect(saves, 1);
    expect(api.calls, ['tls/confirm', 'tls/status']);
  });

  test('failed local persistence retains both pins for recovery', () async {
    final profile = pendingProfile();
    await expectLater(TLSRotation(RotationApi(profile), () async {
      throw StateError('Storage unavailable');
    }).confirmPending(), throwsStateError);
    expect(profile.certificate, oldPin);
    expect(profile.pendingCertificate, newPin);
    expect(profile.tlsTransactionID, 'tx');
  });
}
