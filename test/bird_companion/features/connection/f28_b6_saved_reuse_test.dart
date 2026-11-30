import 'package:aves/bird_companion/core/errors/user_message_mapper.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:aves/bird_companion/features/connection/domain/sta_network_reuse.dart';
import 'package:aves/bird_companion/features/connection/presentation/network_provisioning_cubit.dart';
import 'package:aves/bird_companion/features/connection/presentation/pages/network_provisioning_page.dart';
import 'package:aves/bird_companion/features/connection/presentation/widgets/sta_network_form.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_provisioning_repository.dart';

/// F28-B6.1: saved Wi-Fi reuse entry, "box is already on the target" continuation,
/// and a join failure that only blames the password when the box said so.
void main() {
  group('saved reuse option', () {
    test('stays unavailable and explains why until the capability and the command are confirmed', () {
      const saved = InfrastructureStaSnapshot(saved: true, ssid: 'Home-5G');
      expect(StaSavedReuseOption.of(capabilities: null, saved: null), StaSavedReuseOption.noSnapshot);
      expect(StaSavedReuseOption.of(capabilities: _info().capabilities, saved: null).reason, contains('尚未读取'));
      final none = StaSavedReuseOption.of(capabilities: _info().capabilities, saved: const InfrastructureStaSnapshot(saved: false));
      expect(none.available, isFalse);
      expect(none.reason, contains('没有保存'));
      final unnamed = StaSavedReuseOption.of(capabilities: _info().capabilities, saved: const InfrastructureStaSnapshot(saved: true));
      expect(unnamed.available, isFalse);
      expect(unnamed.reason, contains('没有返回网络名称'));
      final noCapability = StaSavedReuseOption.of(capabilities: _info().capabilities, saved: saved);
      expect(noCapability.available, isFalse);
      expect(noCapability.ssid, 'Home-5G');
      expect(noCapability.reason, contains('尚未与板端确认'));
      final declared = StaSavedReuseOption.of(capabilities: _info(reuse: true).capabilities, saved: saved);
      expect(declared.available, isFalse);
      expect(declared.reason, contains('B6.2'));
      final enabled = StaSavedReuseOption.of(capabilities: _info(reuse: true).capabilities, saved: saved, implemented: true);
      expect(enabled.available, isTrue);
      expect(enabled.ssid, 'Home-5G');
      expect(enabled.reason, contains('无需再次输入密码'));
    });

    test('capability field is additive and defaults to unavailable', () {
      final base = _capabilityJson();
      expect(DeviceCapabilities.fromJson(base).staSavedConfigReuse, isFalse);
      final declared = DeviceCapabilities.fromJson({...base, 'sta_saved_config_reuse_v1': true});
      expect(declared.staSavedConfigReuse, isTrue);
      expect(() => DeviceCapabilities.fromJson({...base, 'sta_saved_reuse': true}), throwsA(isA<ProvisioningProtocolException>()));
    });
  });

  group('join failure messages', () {
    test('only an authentication rejection blames the password', () {
      final wrong = UserMessageMapper.fromProvisioningError(const ProvisioningException(code: ProvisioningErrorCode.wifiPasswordInvalid, retryable: true));
      expect(wrong.title, '密码不正确');
      final missing = UserMessageMapper.fromProvisioningError(const ProvisioningException(code: ProvisioningErrorCode.wifiNotFound, retryable: true));
      expect(missing.title, '没有找到这个网络');
      expect(missing.message, isNot(contains('密码')));
      final timeout = UserMessageMapper.fromProvisioningError(const ProvisioningException(code: ProvisioningErrorCode.staConnectTimeout, retryable: true));
      expect(timeout.title, '加入网络超时');
      expect(timeout.message, isNot(contains('密码')));
      final unsupported = UserMessageMapper.fromProvisioningError(const ProvisioningException(code: ProvisioningErrorCode.wifiSecurityUnsupported, retryable: false));
      expect(unsupported.title, '安全类型不受支持');
      for (final message in [wrong, missing, timeout, unsupported]) {
        expect(message.message, isNot(contains('蓝牙')));
      }
    });
  });

  group('current network continuation', () {
    test('a reachable box network is verified without any credential request', () async {
      final repository = FakeProvisioningRepository(networkStatus: _status());
      final cubit = NetworkProvisioningCubit(repository)..openWifiProvisioning(_info());
      addTearDown(() async {
        await cubit.close();
        await repository.dispose();
      });
      await cubit.continueOnCurrentNetwork();
      expect(cubit.state.phase, NetworkProvisioningPhase.success);
      expect(cubit.state.confirmedMode, ProvisioningNetworkMode.infrastructureSta);
      expect(cubit.state.boxNetworkReadAt, isNotNull);
      expect(repository.verifiedStatuses, hasLength(1));
      expect(repository.calls, isNot(contains('setStaConfig')));
      expect(cubit.state.lastWifiTarget, isNull);
    });

    test('a busy or non-terminal box state is reported instead of claimed as success', () async {
      final repository = FakeProvisioningRepository(networkStatus: _status(busy: true));
      final cubit = NetworkProvisioningCubit(repository)..openWifiProvisioning(_info());
      addTearDown(() async {
        await cubit.close();
        await repository.dispose();
      });
      await cubit.continueOnCurrentNetwork();
      expect(cubit.state.phase, NetworkProvisioningPhase.failure);
      expect(cubit.state.error, isA<NetworkStatusConfirmationException>());
      expect(repository.verifiedStatuses, isEmpty);
    });

    test('a failed business verification does not report a usable network', () async {
      final repository = FakeProvisioningRepository(networkStatus: _status())
        ..verifyNetworkStatusError = const ProvisioningException(code: ProvisioningErrorCode.healthCheckFailed, retryable: true);
      final cubit = NetworkProvisioningCubit(repository)..openWifiProvisioning(_info());
      addTearDown(() async {
        await cubit.close();
        await repository.dispose();
      });
      await cubit.continueOnCurrentNetwork();
      expect(cubit.state.phase, NetworkProvisioningPhase.failure);
      expect(cubit.state.confirmedMode, isNull);
    });

    test('the status read that opened the form is kept for the same box and dropped for another', () async {
      final repository = FakeProvisioningRepository(networkStatus: _status());
      final cubit = NetworkProvisioningCubit(repository);
      addTearDown(() async {
        await cubit.close();
        await repository.dispose();
      });
      await cubit.resumeAfterBleReconnect(_info(), handoffDirectAp: false, verifyBusiness: false);
      expect(cubit.state.observedSta?.ssid, 'Box-wifi');
      final readAt = cubit.state.boxNetworkReadAt;
      expect(readAt, isNotNull);
      cubit.openWifiProvisioning(_info());
      expect(cubit.state.observedSta?.ssid, 'Box-wifi');
      expect(cubit.state.boxNetworkReadAt, readAt);
      expect(cubit.canContinueOnCurrentNetwork, isTrue);
      cubit.openWifiProvisioning(_info(deviceId: 'bbx-ffffffffffffffffffffffffffffffff'));
      expect(cubit.state.observedSta, isNull);
      expect(cubit.state.boxNetworkReadAt, isNull);
      expect(cubit.canContinueOnCurrentNetwork, isFalse);
    });
  });

  group('retry after a failed join', () {
    testWidgets('the page keeps the target and asks only for a new password', (tester) async {
      final repository = FakeProvisioningRepository(
        networkStatus: _status(),
        setStaConfigResult: const CommandAccepted(operationId: 'op_sta', desiredMode: ProvisioningNetworkMode.infrastructureSta, provisioningMethod: ProvisioningMethod.bleManual),
        setStaConfigError: const ProvisioningException(code: ProvisioningErrorCode.wifiPasswordInvalid, retryable: true),
      );
      final cubit = await _page(tester, repository);
      cubit.showManualWifi();
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('wifi-ssid')), 'Office-wifi');
      await tester.enterText(find.byKey(const ValueKey('wifi-password')), 'wrong-secret');
      await tester.tap(find.text('连接此 Wi-Fi'));
      await tester.pumpAndSettle();
      expect(find.text('加入 Wi-Fi 失败'), findsOneWidget);
      expect(find.text('密码不正确'), findsOneWidget);
      expect(repository.lastStaObservation?.passwordProvided, isTrue);
      await tester.tap(find.byKey(const ValueKey('wifi-retry-password')));
      await tester.pumpAndSettle();
      expect(_text(tester, const ValueKey('wifi-ssid')), 'Office-wifi');
      expect(_text(tester, const ValueKey('wifi-password')), isEmpty);
      expect(find.text('密码不正确'), findsNothing);
      await tester.enterText(find.byKey(const ValueKey('wifi-password')), 'correct-secret');
      await tester.tap(find.text('连接此 Wi-Fi'));
      await tester.pumpAndSettle();
      expect(repository.calls.where((call) => call == 'setStaConfig'), hasLength(2));
    });

    testWidgets('a scan selection retried after failure still sends its BSSID', (tester) async {
      final repository = FakeProvisioningRepository(
        networkStatus: _status(),
        scanWifiResult: const CommandAccepted(operationId: 'op_scan', desiredMode: ProvisioningNetworkMode.infrastructureSta, provisioningMethod: ProvisioningMethod.bleScanSelection),
        setStaConfigResult: const CommandAccepted(operationId: 'op_sta', desiredMode: ProvisioningNetworkMode.infrastructureSta, provisioningMethod: ProvisioningMethod.bleScanSelection),
        setStaConfigError: const ProvisioningException(code: ProvisioningErrorCode.staConnectTimeout, retryable: true),
      );
      final cubit = await _page(tester, repository);
      await cubit.scanWifi();
      repository.emitEvent(
        ProvisioningEvent(
          type: ProvisioningEventType.wifiScanResults,
          requestId: 'scan-request',
          deviceId: _info().deviceId,
          payload: const WifiScanBatch(
            batchIndex: 0,
            batchCount: 1,
            complete: true,
            networks: [WifiScanNetwork(ssid: 'Scanned', bssid: 'AA:00:00:00:00:01', rssiDbm: -40, frequencyMhz: 2412, security: WifiSecurity.wpa2Personal, unsupported: false)],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('wifi-result-AA:00:00:00:00:01')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const ValueKey('wifi-password')), 'secret');
      await tester.tap(find.text('连接此 Wi-Fi'));
      await tester.pumpAndSettle();
      expect(find.text('加入网络超时'), findsOneWidget);
      expect(find.text('加入 Wi-Fi 失败'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('wifi-retry-password')));
      await tester.pumpAndSettle();
      expect(_text(tester, const ValueKey('wifi-ssid')), 'Scanned');
      expect(find.textContaining('上次确认的目标：AA:00:00:00:00:01'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('wifi-password')), 'secret2');
      await tester.tap(find.text('连接此 Wi-Fi'));
      await tester.pumpAndSettle();
      expect(repository.lastStaObservation?.selectionMethod, WifiSelectionMethod.scanResult);
      expect(repository.lastStaObservation?.hasBssid, isTrue);
    });
  });

  group('form evidence', () {
    testWidgets('box current network shows its source and read time and continues without a password', (tester) async {
      var continued = 0;
      await _form(
        tester,
        boxCurrentSsid: 'Box-wifi',
        boxReadAt: DateTime(2026, 11, 30, 9, 30, 5),
        onContinueOnCurrentNetwork: () => continued++,
      );
      expect(find.textContaining('盒子报告当前已连接：Box-wifi'), findsOneWidget);
      expect(find.textContaining('09:30:05'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('wifi-continue-current')));
      await tester.pumpAndSettle();
      expect(continued, 1);
      expect(find.text('连接此 Wi-Fi'), findsOneWidget);
    });

    testWidgets('the saved-config entry explains the missing confirmation instead of offering a fake reuse', (tester) async {
      await _form(
        tester,
        savedNetwork: const InfrastructureStaSnapshot(saved: true, ssid: 'Home-5G'),
        savedReuse: StaSavedReuseOption.of(capabilities: _info().capabilities, saved: const InfrastructureStaSnapshot(saved: true, ssid: 'Home-5G')),
      );
      expect(find.textContaining('盒子已保存配置：Home-5G'), findsOneWidget);
      expect(find.textContaining('尚未与板端确认'), findsOneWidget);
      expect(find.byKey(const ValueKey('wifi-reuse-saved')), findsNothing);
    });

    testWidgets('a confirmed capability and command expose the reuse action', (tester) async {
      var reused = 0;
      const saved = InfrastructureStaSnapshot(saved: true, ssid: 'Home-5G');
      await _form(
        tester,
        savedNetwork: saved,
        savedReuse: StaSavedReuseOption.of(capabilities: _info(reuse: true).capabilities, saved: saved, implemented: true),
        onReuseSavedNetwork: () => reused++,
      );
      await tester.tap(find.byKey(const ValueKey('wifi-reuse-saved')));
      await tester.pumpAndSettle();
      expect(reused, 1);
    });

    testWidgets('a restored target fills the draft without prefilling a password', (tester) async {
      StaNetworkConfiguration? submitted;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StaNetworkForm(
              initialTarget: const WifiJoinTarget(ssid: 'Restored', security: WifiSecurity.wpa3Personal, networkKind: StaNetworkKind.otherPhoneHotspot, selectionMethod: WifiSelectionMethod.scanResult, bssid: 'AA:00:00:00:00:09'),
              savedNetwork: const InfrastructureStaSnapshot(saved: true, ssid: 'Restored'),
              onSubmit: (value) => submitted = value,
            ),
          ),
        ),
      );
      expect(_text(tester, const ValueKey('wifi-ssid')), 'Restored');
      expect(_text(tester, const ValueKey('wifi-password')), isEmpty);
      expect(find.textContaining('上次确认的目标：AA:00:00:00:00:09'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('wifi-password')), 'secret');
      await tester.tap(find.text('连接此 Wi-Fi'));
      await tester.pumpAndSettle();
      expect(submitted?.ssid, 'Restored');
      expect(submitted?.bssid, 'AA:00:00:00:00:09');
      expect(submitted?.security, WifiSecurity.wpa3Personal);
      expect(submitted?.networkKind, StaNetworkKind.otherPhoneHotspot);
    });
  });
}

String _text(WidgetTester tester, Key key) => tester.widget<TextField>(find.byKey(key)).controller!.text;

Future<void> _form(
  WidgetTester tester, {
  String? boxCurrentSsid,
  DateTime? boxReadAt,
  VoidCallback? onContinueOnCurrentNetwork,
  InfrastructureStaSnapshot? savedNetwork,
  StaSavedReuseOption? savedReuse,
  VoidCallback? onReuseSavedNetwork,
}) async {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: StaNetworkForm(
          boxCurrentSsid: boxCurrentSsid,
          boxReadAt: boxReadAt,
          onContinueOnCurrentNetwork: onContinueOnCurrentNetwork,
          savedNetwork: savedNetwork,
          savedReuse: savedReuse,
          onReuseSavedNetwork: onReuseSavedNetwork,
          onRefreshPhoneWifi: () {},
          onSubmit: (_) {},
        ),
      ),
    ),
  );
}

Future<NetworkProvisioningCubit> _page(WidgetTester tester, FakeProvisioningRepository repository) async {
  tester.view.physicalSize = const Size(800, 1600);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final cubit = NetworkProvisioningCubit(repository)..openWifiProvisioning(_info());
  addTearDown(() async {
    await cubit.close();
    await repository.dispose();
  });
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: BlocProvider.value(
          value: cubit,
          child: NetworkProvisioningPage(onBack: cubit.backToMethodSelection),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return cubit;
}

ProvisioningDeviceInfo _info({bool reuse = false, String deviceId = 'bbx-0123456789abcdef0123456789abcdef'}) => ProvisioningDeviceInfo(
  protocolVersion: '1.0-rc4',
  minAppProtocolVersion: '1.0-rc4',
  deviceId: deviceId,
  deviceName: 'BirdBox-1A2B3C4D',
  firmwareVersion: '1.0.0',
  apiVersion: '1.0',
  pairingCodeMode: PairingCodeMode.sessionRandom,
  pairingCodeLength: 6,
  pairingCodeTtl: const Duration(minutes: 2),
  displayAvailable: true,
  capabilities: DeviceCapabilities(
    directAp: true,
    infrastructureSta: true,
    wifiScan: true,
    wifiManual: true,
    dppEnrolleeSupported: false,
    dppSupportedAkm: const {},
    modeSwitch: true,
    networkRecovery: true,
    bleFragmentationV1: true,
    wifiApStaConcurrency: false,
    apBand24Ghz: true,
    apBand5Ghz: false,
    staSavedConfigReuse: reuse,
  ),
);

Map<String, dynamic> _capabilityJson() => {
  'direct_ap': true,
  'infrastructure_sta': true,
  'wifi_scan': true,
  'wifi_manual': true,
  'dpp_enrollee_supported': false,
  'dpp_supported_akm': <String>[],
  'mode_switch': true,
  'network_recovery': true,
  'ble_fragmentation_v1': true,
  'wifi_ap_sta_concurrency': false,
  'ap_band_2_4_ghz': true,
  'ap_band_5_ghz': false,
};

ProvisioningNetworkStatus _status({
  ProvisioningNetworkMode mode = ProvisioningNetworkMode.infrastructureSta,
  NetworkOperationState operationState = NetworkOperationState.staConnected,
  bool busy = false,
  String? ssid = 'Box-wifi',
}) => ProvisioningNetworkStatus(
  activeMode: mode,
  desiredMode: mode,
  operationState: operationState,
  operationId: 'op_current',
  busy: busy,
  baseUri: Uri.parse('http://192.168.1.20:8080'),
  directAp: const DirectApSnapshot(ssid: 'BirdBox-AP', gatewayIpv4: '192.168.4.1'),
  infrastructureSta: InfrastructureStaSnapshot(
    ssid: ssid,
    bssid: 'AA:BB:CC:DD:EE:FF',
    ipv4: '192.168.1.20',
    prefixLength: 24,
    gatewayIpv4: '192.168.1.1',
    networkKind: StaNetworkKind.router,
    provisioningMethod: ProvisioningMethod.bleScanSelection,
    saved: true,
  ),
  updatedAt: DateTime.utc(2026, 11, 30),
);
