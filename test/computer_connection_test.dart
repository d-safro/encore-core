import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:encore_core/core/platform.dart';
import 'package:encore_core/data/library.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

// "Download only on Wi-Fi" is on by default. A computer whose connection isn't named Wi-Fi or Ethernet (Linux
// without NetworkManager reports nothing at all; a VPN or a bridge as the main connection) then never started
// a download: the songs showed a spinner without end. A computer only has to not be on mobile data.
void main() {
  const wifi = ConnectivityResult.wifi;
  const ethernet = ConnectivityResult.ethernet;
  const vpn = ConnectivityResult.vpn;
  const other = ConnectivityResult.other;
  const mobile = ConnectivityResult.mobile;
  const none = ConnectivityResult.none;

  test('a computer with a connection nobody named, a VPN or a bridge downloads as on Wi-Fi', () {
    expect(countsAsWifi(null, computer: true), isTrue, reason: 'nothing reported (no NetworkManager)');
    expect(countsAsWifi(const [], computer: true), isTrue);
    expect(countsAsWifi(const [other], computer: true), isTrue, reason: 'a bridge, a tether over USB...');
    expect(countsAsWifi(const [vpn], computer: true), isTrue);
    expect(countsAsWifi(const [wifi], computer: true), isTrue);
    expect(countsAsWifi(const [ethernet, vpn], computer: true), isTrue);
  });

  test("asking for the connection fails (no NetworkManager): that's a connection nobody named, once known", () async {
    final asked = ProviderContainer(overrides: [
      connectivityProvider.overrideWith((ref) => const Stream<List<ConnectivityResult>>.empty()),
    ]);
    addTearDown(asked.dispose);
    asked.listen(onWifiProvider, (_, _) {});
    expect(asked.read(onWifiProvider), isFalse, reason: 'not known yet');

    final failed = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        connectivityProvider.overrideWith((ref) => Stream<List<ConnectivityResult>>.error(StateError('no service'))),
      ],
    );
    addTearDown(failed.dispose);
    failed.listen(onWifiProvider, (_, _) {});
    await failed.read(connectivityProvider.future).then((_) {}, onError: (_) {});
    expect(failed.read(connectivityProvider).hasError, isTrue);
    expect(failed.read(onWifiProvider), isDesktop); // the tests run on a computer
    expect(isDesktop, isTrue);
  });

  test('a computer on mobile data or with no network still waits', () {
    expect(countsAsWifi(const [mobile], computer: true), isFalse);
    expect(countsAsWifi(const [mobile, vpn], computer: true), isFalse);
    expect(countsAsWifi(const [none], computer: true), isFalse);
  });

  test('a phone is on Wi-Fi only when it says so, as before', () {
    expect(countsAsWifi(const [wifi], computer: false), isTrue);
    expect(countsAsWifi(const [ethernet], computer: false), isTrue);
    expect(countsAsWifi(const [wifi, vpn], computer: false), isTrue);
    expect(countsAsWifi(null, computer: false), isFalse);
    expect(countsAsWifi(const [], computer: false), isFalse);
    expect(countsAsWifi(const [vpn], computer: false), isFalse);
    expect(countsAsWifi(const [other], computer: false), isFalse);
    expect(countsAsWifi(const [mobile], computer: false), isFalse);
    expect(countsAsWifi(const [none], computer: false), isFalse);
  });
}
