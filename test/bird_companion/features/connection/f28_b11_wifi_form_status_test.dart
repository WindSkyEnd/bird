import 'dart:async';

import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:aves/bird_companion/features/connection/presentation/network_provisioning_cubit.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_provisioning_repository.dart';

/// 11-30 backend feedback item 2 + 4: the connection flow must prepare the same
/// saved/current-network evidence the settings page already has, with one
/// bounded read, and leave a targeted diagnostic either way.
void main() {
  test('opening the Wi-Fi provisioning state alone does not read the box', () async {
    final repository = FakeProvisioningRepository(networkStatus: _status(saved: true, ssid: 'BirdLab-5G'));
    final cubit = NetworkProvisioningCubit(repository);
    addTearDown(() async {
      await cubit.close();
      await repository.dispose();
    });

    cubit.openWifiProvisioning(_deviceInfo());
    await Future<void>.delayed(const Duration(milliseconds: 10));

    expect(repository.calls.where((call) => call == 'getNetworkStatus'), isEmpty);
    expect(cubit.state.observedSta, isNull);
  });

  test('preparing the form reads the box status once and records the saved card decision', () async {
    final repository = FakeProvisioningRepository(networkStatus: _status(saved: true, ssid: 'BirdLab-5G'));
    final events = <Map<String, dynamic>>[];
    final cubit = NetworkProvisioningCubit(repository, diagnostic: events.add);
    addTearDown(() async {
      await cubit.close();
      await repository.dispose();
    });

    cubit.openWifiProvisioning(_deviceInfo());
    cubit.prepareWifiFormEvidence();
    cubit.prepareWifiFormEvidence();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(repository.calls.where((call) => call == 'getNetworkStatus'), hasLength(1));
    expect(cubit.state.observedSta?.ssid, 'BirdLab-5G');
    final completed = events.where((event) => event['event'] == 'wifi_form_status_read_completed').toList();
    expect(completed, hasLength(1));
    expect(completed.single['card_decision'], 'shown_with_name');
    expect(completed.single['saved_config_present'], true);
    expect(completed.single['saved_ssid_present'], true);
    expect(completed.single['read_elapsed_ms'], isA<int>());
  });

  test('an existing same-device read is reused instead of reading again', () async {
    final repository = FakeProvisioningRepository(networkStatus: _status(saved: true, ssid: 'BirdLab-5G'));
    final events = <Map<String, dynamic>>[];
    final cubit = NetworkProvisioningCubit(repository, diagnostic: events.add);
    addTearDown(() async {
      await cubit.close();
      await repository.dispose();
    });

    await cubit.resumeAfterBleReconnect(_deviceInfo(), handoffDirectAp: false, verifyBusiness: false);
    cubit.openWifiProvisioning(_deviceInfo());
    cubit.prepareWifiFormEvidence();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(repository.calls.where((call) => call == 'getNetworkStatus'), hasLength(1));
    expect(events.where((event) => event['event'] == 'wifi_form_saved_config_reused'), hasLength(1));
  });

  test('a saved record without a name is reported as shown without name', () async {
    final repository = FakeProvisioningRepository(networkStatus: _status(saved: true, ssid: null));
    final events = <Map<String, dynamic>>[];
    final cubit = NetworkProvisioningCubit(repository, diagnostic: events.add);
    addTearDown(() async {
      await cubit.close();
      await repository.dispose();
    });

    cubit.openWifiProvisioning(_deviceInfo());
    cubit.prepareWifiFormEvidence();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final completed = events.firstWhere((event) => event['event'] == 'wifi_form_status_read_completed');
    expect(completed['card_decision'], 'shown_without_name');
    expect(completed['saved_ssid_present'], false);
  });

  test('a read that times out keeps the form usable and records the failure', () async {
    final repository = _GatedRepository();
    final events = <Map<String, dynamic>>[];
    final cubit = NetworkProvisioningCubit(repository, statusReadTimeout: const Duration(milliseconds: 20), diagnostic: events.add);
    addTearDown(() async {
      await cubit.close();
      await repository.dispose();
    });

    cubit.openWifiProvisioning(_deviceInfo());
    cubit.prepareWifiFormEvidence();
    await Future<void>.delayed(const Duration(milliseconds: 80));

    expect(cubit.state.observedSta, isNull);
    expect(cubit.state.phase, isNot(NetworkProvisioningPhase.failure));
    expect(cubit.state.trustedDeviceId, _deviceId);
    final failed = events.where((event) => event['event'] == 'wifi_form_status_read_failed').toList();
    expect(failed, hasLength(1));
    expect(failed.single['timeout'], true);
    expect(failed.single['card_decision'], 'hidden_read_failed');
  });

  test('a late read from the previous box is ignored after switching devices', () async {
    final repository = _SequencedRepository();
    final events = <Map<String, dynamic>>[];
    final cubit = NetworkProvisioningCubit(repository, diagnostic: events.add);
    addTearDown(() async {
      await cubit.close();
      await repository.dispose();
    });

    cubit.openWifiProvisioning(_deviceInfo());
    cubit.prepareWifiFormEvidence();
    await Future<void>.delayed(Duration.zero);
    // The user goes back and picks another box before the first read returns.
    cubit.openWifiProvisioning(_deviceInfo(deviceId: 'bbx-fedcba9876543210fedcba9876543210'));
    cubit.prepareWifiFormEvidence();
    await Future<void>.delayed(Duration.zero);
    expect(repository.gates, hasLength(2));

    repository.gates[0].complete(_status(saved: true, ssid: 'BirdLab-5G'));
    repository.gates[1].complete(_status(saved: false));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // The first-box answer must not surface under the second box.
    expect(cubit.state.trustedDeviceId, 'bbx-fedcba9876543210fedcba9876543210');
    expect(cubit.state.observedSta?.saved, false);
    final completed = events.where((event) => event['event'] == 'wifi_form_status_read_completed').toList();
    expect(completed, hasLength(1));
    expect(completed.single['card_decision'], 'hidden_no_saved_config');
  });
}

final class _GatedRepository extends FakeProvisioningRepository {
  _GatedRepository() : super(networkStatus: _status(saved: true, ssid: 'BirdLab-5G'));

  final gate = Completer<ProvisioningNetworkStatus>();

  @override
  Future<ProvisioningNetworkStatus> getNetworkStatus() => gate.future;
}

final class _SequencedRepository extends FakeProvisioningRepository {
  _SequencedRepository() : super(networkStatus: _status(saved: true, ssid: 'BirdLab-5G'));

  final gates = <Completer<ProvisioningNetworkStatus>>[];

  @override
  Future<ProvisioningNetworkStatus> getNetworkStatus() {
    final gate = Completer<ProvisioningNetworkStatus>();
    gates.add(gate);
    return gate.future;
  }
}

const _deviceId = 'bbx-0123456789abcdef0123456789abcdef';

ProvisioningDeviceInfo _deviceInfo({String deviceId = _deviceId}) => ProvisioningDeviceInfo(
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
  capabilities: const DeviceCapabilities(
    directAp: true,
    infrastructureSta: true,
    wifiScan: true,
    wifiManual: true,
    dppEnrolleeSupported: true,
    dppSupportedAkm: {'psk'},
    modeSwitch: true,
    networkRecovery: true,
    bleFragmentationV1: true,
    wifiApStaConcurrency: false,
    apBand24Ghz: true,
    apBand5Ghz: false,
  ),
);

ProvisioningNetworkStatus _status({required bool saved, String? ssid}) => ProvisioningNetworkStatus(
  activeMode: ProvisioningNetworkMode.directAp,
  desiredMode: ProvisioningNetworkMode.directAp,
  operationState: NetworkOperationState.apReady,
  operationId: 'op_wifi_form',
  busy: false,
  directAp: const DirectApSnapshot(ssid: 'BirdBox-1A2B3C4D'),
  infrastructureSta: InfrastructureStaSnapshot(ssid: ssid, saved: saved),
  updatedAt: DateTime.utc(2026, 11, 30),
);
