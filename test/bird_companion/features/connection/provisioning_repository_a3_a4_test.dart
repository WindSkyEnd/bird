import 'dart:async';
import 'package:aves/bird_companion/features/connection/data/direct_ap_pending_store.dart';
import 'package:aves/bird_companion/features/connection/data/direct_ap_profile_store.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_repository.dart';
import 'package:aves/bird_companion/features/connection/domain/connection_cancellation.dart';
import 'package:aves/bird_companion/features/connection/presentation/provisioning_cubit.dart';
import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';

import 'package:aves/bird_companion/core/network/api_client.dart';
import 'package:aves/bird_companion/core/storage/diagnostic_storage.dart';
import 'package:aves/bird_companion/core/session/client_identity_store.dart';
import 'package:aves/bird_companion/core/session/secure_session_store.dart';
import 'package:aves/bird_companion/core/session/session_credential.dart';
import 'package:aves/bird_companion/features/connection/data/ble/birdbox_ble_data_source.dart';
import 'package:aves/bird_companion/features/connection/data/ble/ble_protocol_constants.dart';
import 'package:aves/bird_companion/features/connection/data/health_api.dart';
import 'package:aves/bird_companion/features/connection/data/pairing_api.dart';
import 'package:aves/bird_companion/features/connection/data/platform/birdbox_wifi_platform.dart';
import 'package:aves/bird_companion/features/connection/data/provisioning_repository_impl.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:aves/bird_companion/features/connection/domain/request_id_factory.dart';
import 'package:aves/bird_companion/features/connection/presentation/network_provisioning_cubit.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../../tool/mock_box_server/mock_box_server.dart';
import 'fakes/fake_birdbox_ble_data_source.dart';
import 'fakes/fake_birdbox_dpp_platform.dart';
import 'fakes/fake_birdbox_wifi_platform.dart';

const _deviceId = 'bbx-82f41c9e7a3d4b68a1501e21e536c649';
const _clientId = 'a870bcb1-d423-4d66-96f7-f809ce786543';
const _pairingSessionId = 'ps_rc4_repository_test';
const _openRequest = '10000000-0000-4000-8000-000000000001';
const _authorizeRequest = '10000000-0000-4000-8000-000000000002';
const _apRequest = '10000000-0000-4000-8000-000000000003';
const _scanRequest = '10000000-0000-4000-8000-000000000004';
const _staRequest = '10000000-0000-4000-8000-000000000005';

void main() {
  test('saved Wi-Fi uses authorized wire commands and recovers a lost activation receipt by original request ID', () async {
    final intents = _SavedStaIntents();
    final first = await _Harness.create(savedStaReuse: true, savedStaIntents: intents);
    addTearDown(first.close);
    await first.connect();
    await first.authorize();
    first.ble.queueResponse(BleCommandType.listSavedStaConfigs, _event(ProvisioningEventType.savedStaConfigs, _apRequest, {
      'schema_version': 1,
      'list_revision': 'revision-1',
      'profiles': [
        for (final id in ['profile-a', 'profile-b']) {
          'profile_id': id,
          'profile_revision': 'revision-$id',
          'ssid': 'same-name',
          'security': 'wpa2',
          'is_current': false,
          'is_last_good': id == 'profile-a',
          'reusable': true,
          'unavailable_reason': null,
          'last_success_at': null,
        },
      ],
      'next_cursor': null,
    }));
    final profiles = await first.repository.listSavedStaProfiles();
    expect(profiles.map((profile) => profile.id), ['profile-a', 'profile-b']);
    first.ble.queueError(BleCommandType.activateSavedStaConfig, const ProvisioningException(code: ProvisioningErrorCode.bleCommandResponseTimeout, retryable: true));
    await expectLater(first.repository.activateSavedStaProfile(profiles.last), throwsA(isA<ProvisioningException>()));
    final activation = first.ble.requests.last;
    expect(activation.requestId, _scanRequest);
    expect(activation.payload.keys, unorderedEquals(['authorization', 'profile_id', 'expected_profile_revision']));
    expect(activation.payload['profile_id'], 'profile-b');
    expect(activation.payload['expected_profile_revision'], 'revision-profile-b');
    expect(intents.values.values, [_scanRequest]);

    final reopened = await _Harness.create(savedStaReuse: true, savedStaIntents: intents);
    addTearDown(reopened.close);
    await reopened.connect();
    await reopened.authorize();
    expect(reopened.repository.pendingSavedStaRequestId, _scanRequest);
    Map<String, dynamic> result(String outcome) => {
      'schema_version': 1,
      'operation_id': 'saved-operation',
      'activation_request_id': _scanRequest,
      'profile_id': 'profile-b',
      'activation_method': 'saved_config',
      'terminal': true,
      'outcome': outcome,
      'recovery_outcome': 'not_needed',
      'network_status': _staStatus(reopened.baseUri),
    };
    reopened.ble.queueResponse(BleCommandType.getSavedStaOperation, _event(ProvisioningEventType.savedStaOperation, _apRequest, result('succeeded')));
    final operation = await reopened.repository.readSavedStaOperation(_scanRequest);
    expect(operation.outcome, SavedStaOutcome.succeeded);
    expect(reopened.ble.requests.last.payload['activation_request_id'], _scanRequest);
    expect(reopened.ble.requests.last.payload['authorization'], isA<Map>());
    reopened.ble.queueResponse(BleCommandType.cancelNetworkOperation, _event(ProvisioningEventType.savedStaOperation, _scanRequest, result('succeeded')));
    await reopened.repository.cancelSavedStaOperation(operation.id);
    expect(reopened.ble.requests.where((request) => request.type == BleCommandType.activateSavedStaConfig), isEmpty);
    await reopened.repository.clearSavedStaRequest(_scanRequest);
    expect(intents.values, isEmpty);
  });

  group('F28 B1 saved AP mode reconciliation', () {
    for (final readable in [true, false]) {
      test('F28 B2 explicit manual rescue ${readable ? 'binds the actual association' : 'keeps public verification when SSID is unreadable'} without a selector', () async {
        final h = await _Harness.create();
        addTearDown(h.close);
        await h.connect();
        await h.authorize();
        await h.completeDirectApExchange();
        h.wifi.clearQueuedJoinResults();
        if (readable) h.wifi.currentNetwork = const BirdBoxWifiNetwork(handle: 'manual-route', ssid: 'BirdBox-82F41C9E');
        final requests = h.ble.requests.length;
        expect(
          await h.repository.prepareDirectApNetwork(
            ProvisioningCompletion(deviceId: _deviceId, baseUri: h.baseUri, networkMode: ProvisioningNetworkMode.directAp),
            operationId: 'op_direct_ap_setup',
            attemptId: 'manual',
            cancelToken: CancelToken(),
            manualRescue: true,
          ),
          true,
        );
        expect(h.wifi.requestedSsids, isEmpty);
        expect(h.ble.requests.length, requests);
        expect(h.wifi.boundNetwork?.handle, readable ? 'manual-route' : null);
      });
    }
    for (final explicitRetry in [false, true]) {
      test('F28 B2 manual AP association resumes after ${explicitRetry ? 'cancellation and explicit retry' : 'picker failure'} without new network commands', () async {
        final h = await _Harness.create();
        addTearDown(h.close);
        await h.connect();
        await h.authorize();
        await h.completeDirectApExchange();
        h.wifi.clearQueuedJoinResults();
        h.wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.unavailable));
        h.ble.queueResponse(BleCommandType.getNetworkStatus, _event(ProvisioningEventType.networkStatus, _scanRequest, _staStatus(h.baseUri, mode: 'ap')));
        await expectLater(h.repository.restoreSavedDirectApNetwork(_deviceId, 'failed', CancelToken()), throwsA(isA<ProvisioningException>()));
        if (explicitRetry) await h.repository.releaseDirectApNetwork('failed', reason: 'cancelled');
        h.wifi.currentNetwork = const BirdBoxWifiNetwork(handle: 'system-manual', ssid: 'BirdBox-82F41C9E');
        final requests = h.ble.requests.length;
        expect(await h.repository.restoreSavedDirectApNetwork(_deviceId, 'retry', CancelToken(), userInitiated: explicitRetry), true);
        expect(h.wifi.requestedSsids, hasLength(1));
        expect(h.wifi.boundNetwork?.handle, 'system-manual');
        expect(h.ble.requests.length, requests);
        expect(h.repository.directApConnection.phase.name, 'validating');
      });
    }
    for (final mode in ['sta', 'busy', 'ap']) {
      test('failed old AP reads actual $mode state without changing box networks', () async {
        final addresses = <Uri>[];
        final h = await _Harness.create(
          rememberAddress: (id, uri, mode, {cancelToken}) async {
            cancelToken?.throwIfCancellationRequested();
            expect(id, _deviceId);
            expect(mode, ProvisioningNetworkMode.infrastructureSta);
            addresses.add(uri);
          },
        );
        addTearDown(h.close);
        await h.connect();
        await h.authorize();
        await h.completeDirectApExchange();
        h.wifi.clearQueuedJoinResults();
        h.wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.unavailable));
        h.ble.queueResponse(BleCommandType.getNetworkStatus, _event(ProvisioningEventType.networkStatus, _scanRequest, _staStatus(h.baseUri, mode: mode)));
        final before = h.ble.requests.length;
        if (mode == 'sta') {
          expect(await h.repository.restoreSavedDirectApNetwork(_deviceId, 'stale-ap', CancelToken()), true);
          expect(addresses, [h.baseUri]);
        } else {
          await expectLater(h.repository.restoreSavedDirectApNetwork(_deviceId, 'stale-ap', CancelToken()), throwsA(isA<ProvisioningException>()));
          expect(addresses, isEmpty);
        }
        expect(h.ble.requests.skip(before).map((r) => r.type), [BleCommandType.getNetworkStatus]);
        expect(h.wifi.requestedSsids, hasLength(1));
        expect(h.wifi.boundNetwork, isNull);
      });
    }

    test('blocked automatic join can later discover STA without another system request', () async {
      final addresses = <Uri>[];
      final h = await _Harness.create(rememberAddress: (_, uri, mode, {cancelToken}) async => addresses.add(uri));
      addTearDown(h.close);
      await h.connect();
      await h.authorize();
      await h.completeDirectApExchange();
      h.wifi.clearQueuedJoinResults();
      h.wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.unavailable));
      h.ble.queueResponse(BleCommandType.getNetworkStatus, _event(ProvisioningEventType.networkStatus, _scanRequest, _staStatus(h.baseUri, mode: 'ap')));
      await expectLater(h.repository.restoreSavedDirectApNetwork(_deviceId, 'old-ap', CancelToken()), throwsA(isA<ProvisioningException>()));
      h.ble.queueResponse(BleCommandType.getNetworkStatus, _event(ProvisioningEventType.networkStatus, _staRequest, _staStatus(h.baseUri)));
      expect(await h.repository.restoreSavedDirectApNetwork(_deviceId, 'network-back', CancelToken()), true);
      expect(addresses, [h.baseUri]);
      expect(h.wifi.requestedSsids, hasLength(1));
    });

    for (final cancel in [false, true]) {
      test('${cancel ? 'cancellation' : 'deadline'} rejects a late STA response', () async {
        final addresses = <Uri>[];
        final h = await _Harness.create(
          savedNetworkRefreshTimeout: const Duration(milliseconds: 50),
          rememberAddress: (_, uri, mode, {cancelToken}) async => addresses.add(uri),
        );
        addTearDown(h.close);
        await h.connect();
        await h.authorize();
        await h.completeDirectApExchange();
        h.wifi.clearQueuedJoinResults();
        final gate = Completer<void>(), entered = Completer<void>();
        h.ble.beforeCommand = (request) async {
          if (request.type != BleCommandType.getNetworkStatus) return;
          entered.complete();
          await gate.future;
        };
        h.wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.unavailable));
        h.ble.queueResponse(BleCommandType.getNetworkStatus, _event(ProvisioningEventType.networkStatus, _scanRequest, _staStatus(h.baseUri)));
        final token = CancelToken();
        final future = h.repository.restoreSavedDirectApNetwork(_deviceId, 'old-ap', token);
        final rejected = expectLater(future, throwsA(cancel ? isA<DioException>() : isA<ProvisioningException>()));
        await entered.future;
        if (cancel) token.cancel('user cancelled');
        await rejected.timeout(const Duration(seconds: 1));
        gate.complete();
        await Future<void>.delayed(const Duration(milliseconds: 10));
        expect(addresses, isEmpty);
      });
    }

    test('explicit system denial never runs mode fallback', () async {
      final h = await _Harness.create();
      addTearDown(h.close);
      await h.connect();
      await h.authorize();
      await h.completeDirectApExchange();
      h.wifi.clearQueuedJoinResults();
      h.wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.systemDenied));
      final before = h.ble.requests.length;
      await expectLater(h.repository.restoreSavedDirectApNetwork(_deviceId, 'denied', CancelToken()), throwsA(isA<ProvisioningException>()));
      await expectLater(h.repository.restoreSavedDirectApNetwork(_deviceId, 'auto', CancelToken()), throwsA(isA<DirectApRestoreSuspended>()));
      expect(h.ble.requests.length, before);
      expect(h.wifi.requestedSsids, hasLength(1));
    });
  });
  test('T1 B5 real repository rediscovery observes owner and preserves online AP', () async {
    final harness = await _Harness.create();
    addTearDown(harness.close);
    final owner = harness.repository.claimSession();
    await harness.connect();
    await harness.authorize();
    await harness.completeDirectApExchange();
    await harness.repository.restoreSavedDirectApNetwork(_deviceId, 'b5-business', CancelToken());
    harness.repository.confirmDirectApNetwork('b5-business');
    final releases = harness.wifi.releaseCount;
    for (var i = 0; i < 3; i++) {
      final page = ProvisioningCubit(harness.repository);
      await page.discover();
      await Future<void>.delayed(Duration.zero);
      expect(page.state.deviceInfo?.deviceId, _deviceId);
      expect(page.state.devices, isEmpty);
      await page.onAppBackgrounded();
      await page.onAppResumed();
      await page.close();
      expect(harness.repository.ownsSession(owner), true);
      expect(harness.ble.isConnected, true);
      expect(harness.wifi.boundNetwork, isNotNull);
      expect(harness.wifi.releaseCount, releases);
    }
  });
  group('T1 B3 saved AP and B4 control recovery', () {
    test('wrong BLE public identity cannot release the active business AP', () async {
      final profiles = DirectApProfileStore(MemoryDirectApAuthorizationStore());
      await profiles.save(
        DirectApProfile(
          deviceId: _deviceId,
          operationId: 'op_saved',
          ssid: 'BirdBox-82F41C9E',
          passphrase: 'test-only-password',
          security: WifiSecurity.wpa2Personal,
          baseUri: Uri.parse('http://192.0.2.1'),
          blePlatformId: 'untrusted-opaque-hint',
          bleName: 'BirdBox-82F41C9E',
        ),
      );
      final harness = await _Harness.create(profileStore: profiles, bleDeviceId: 'bbx-11111111111111111111111111111111');
      addTearDown(harness.close);
      harness.wifi.queueJoinResult(
        const WifiJoinResult(
          outcome: WifiJoinOutcome.joined,
          network: BirdBoxWifiNetwork(handle: 'keep-business-ap', ssid: 'BirdBox-82F41C9E'),
        ),
      );
      await harness.repository.restoreSavedDirectApNetwork(_deviceId, 'active-ap', CancelToken());
      harness.repository.confirmDirectApNetwork('active-ap');
      final releases = harness.wifi.releaseCount;
      await expectLater(harness.repository.recoverBleControl(_deviceId, CancelToken()), throwsA(isA<ProvisioningException>()));
      expect(harness.repository.connectedDeviceInfo, isNull);
      expect(harness.wifi.releaseCount, releases);
      expect(harness.wifi.boundNetwork?.handle, 'keep-business-ap');
      expect(harness.server.pairingExchangeCount, 0);
    });

    test('explicit system cancellation persists automatic-restore suspension', () async {
      final profiles = DirectApProfileStore(MemoryDirectApAuthorizationStore());
      await profiles.save(DirectApProfile(deviceId: _deviceId, operationId: 'op_saved', ssid: 'BirdBox-Test', passphrase: 'test-only-password', security: WifiSecurity.wpa2Personal, baseUri: Uri.parse('http://192.0.2.1')));
      final harness = await _Harness.create(profileStore: profiles);
      addTearDown(harness.close);
      harness.wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.userCancelled));
      await expectLater(harness.repository.restoreSavedDirectApNetwork(_deviceId, 'system-cancel', CancelToken()), throwsA(isA<ProvisioningException>()));
      expect((await profiles.load(_deviceId))?.automaticRestore, false);
      await expectLater(harness.repository.restoreSavedDirectApNetwork(_deviceId, 'foreground', CancelToken()), throwsA(isA<DirectApRestoreSuspended>()));
      expect(harness.wifi.requestedSsids, hasLength(1));
    });
    test('explicit retry refreshes changed AP credentials over authorized BLE', () async {
      final profiles = DirectApProfileStore(MemoryDirectApAuthorizationStore());
      final harness = await _Harness.create(profileStore: profiles);
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await harness.completeDirectApExchange();
      await harness.repository.restoreSavedDirectApNetwork(_deviceId, 'original-ap', CancelToken());
      await harness.repository.releaseDirectApNetwork('original-ap', reason: 'cancelled');
      harness.ble.queueResponse(BleCommandType.getNetworkStatus, _event(ProvisioningEventType.networkStatus, _scanRequest, Map<String, dynamic>.from(_fixture('ble-network-status.rc4.json')['payload'] as Map)));
      harness.ble.queueResponse(BleCommandType.startDirectAp, _event(ProvisioningEventType.commandAccepted, _staRequest, {'operation_id': 'op_refreshed_ap', 'desired_mode': 'direct_ap', 'provisioning_method': null}));
      harness.wifi.queueJoinResult(
        const WifiJoinResult(
          outcome: WifiJoinOutcome.joined,
          network: BirdBoxWifiNetwork(handle: 'new-ap-handle', ssid: 'BirdBox-Updated'),
        ),
      );
      final restore = harness.repository.restoreSavedDirectApNetwork(_deviceId, 'explicit-retry', CancelToken(), userInitiated: true);
      for (var i = 0; i < 50 && harness.ble.requests.where((r) => r.type == BleCommandType.startDirectAp).length < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      harness.ble.emitEvent(
        _event(ProvisioningEventType.directApReady, _staRequest, {
          'operation_id': 'op_refreshed_ap',
          'active_mode': 'direct_ap',
          'ssid': 'BirdBox-Updated',
          'security': 'wpa3_personal',
          'passphrase': 'test-only-rotated-password',
          'gateway_ipv4': '192.0.2.40',
          'prefix_length': 24,
          'base_uri': 'http://192.0.2.40:8080',
        }),
      );
      expect(await restore.timeout(const Duration(seconds: 2)), true);
      final profile = await profiles.load(_deviceId);
      expect(profile?.security, WifiSecurity.wpa3Personal);
      expect(profile?.baseUri.host, '192.0.2.40');
      expect(profile?.automaticRestore, true);
      expect(harness.wifi.requestedSsids, ['BirdBox-82F41C9E', 'BirdBox-Updated']);
      expect(harness.server.pairingExchangeCount, 1, reason: 'Existing authorization must not be redeemed again.');
      expect(harness.ble.requests.where((r) => r.type == BleCommandType.openPairing), hasLength(1));
    });
    test('cold repository restores encrypted AP without pairing or HTTP precondition', () async {
      final profiles = DirectApProfileStore(MemoryDirectApAuthorizationStore());
      final first = await _Harness.create(profileStore: profiles);
      await first.connect();
      await first.authorize();
      await first.completeDirectApExchange();
      final profile = await profiles.load(_deviceId);
      expect(profile?.blePlatformId, 'opaque-android-handle');
      await first.close();
      final reopened = await _Harness.create(profileStore: profiles);
      addTearDown(reopened.close);
      reopened.wifi.queueJoinResult(
        const WifiJoinResult(
          outcome: WifiJoinOutcome.joined,
          network: BirdBoxWifiNetwork(handle: 'fresh-native-handle', ssid: 'BirdBox-82F41C9E'),
        ),
      );
      expect(await reopened.repository.restoreSavedDirectApNetwork(_deviceId, 'cold-ap', CancelToken()), true);
      expect(reopened.wifi.boundNetwork?.handle, 'fresh-native-handle');
      expect(reopened.ble.requests, isEmpty);
      expect(reopened.server.pairingExchangeCount, 0);
    });

    test('cancelled AP intent stays suspended after repository restart', () async {
      final profiles = DirectApProfileStore(MemoryDirectApAuthorizationStore());
      final first = await _Harness.create(profileStore: profiles);
      await first.connect();
      await first.authorize();
      await first.startAp();
      final ready = first.repository.events.first;
      first.ble.emitEvent(first.apReady());
      await ready;
      await first.repository.restoreSavedDirectApNetwork(_deviceId, 'cancelled-ap', CancelToken());
      await first.repository.releaseDirectApNetwork('cancelled-ap', reason: 'cancelled');
      await first.close();
      final reopened = await _Harness.create(profileStore: profiles);
      addTearDown(reopened.close);
      await expectLater(reopened.repository.restoreSavedDirectApNetwork(_deviceId, 'automatic', CancelToken()), throwsA(isA<DirectApRestoreSuspended>()));
      expect(reopened.wifi.requestedSsids, isEmpty);
    });

    test('unavailable request is not repeated by automatic foreground recovery', () async {
      final profiles = DirectApProfileStore(MemoryDirectApAuthorizationStore());
      final harness = await _Harness.create(profileStore: profiles);
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await harness.startAp();
      final ready = harness.repository.events.first;
      harness.ble.emitEvent(harness.apReady());
      await ready;
      // Consume the queued successful request then lose its lease.
      await harness.repository.restoreSavedDirectApNetwork(_deviceId, 'first', CancelToken());
      harness.wifi.loseNetwork();
      harness.wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.unavailable));
      await expectLater(harness.repository.restoreSavedDirectApNetwork(_deviceId, 'lost', CancelToken()), throwsA(isA<ProvisioningException>()));
      await expectLater(harness.repository.restoreSavedDirectApNetwork(_deviceId, 'foreground', CancelToken()), throwsA(isA<DirectApRestoreSuspended>()));
      expect(harness.wifi.requestedSsids, hasLength(2));
    });

    test('ten control recoveries coalesce and require no HTTP or pairing', () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await harness.completeDirectApExchange();
      await harness.repository.disconnect();
      harness.ble.queueResponse(BleCommandType.getNetworkStatus, _event(ProvisioningEventType.networkStatus, _scanRequest, Map<String, dynamic>.from(_fixture('ble-network-status.rc4.json')['payload'] as Map)));
      final before = harness.server.pairingExchangeCount;
      final futures = List.generate(10, (_) => harness.repository.recoverBleControl(_deviceId, CancelToken()));
      final infos = await Future.wait(futures);
      expect(infos.every((info) => info.deviceId == _deviceId), true);
      expect(harness.server.pairingExchangeCount, before);
      expect(harness.ble.requests.where((r) => r.type == BleCommandType.openPairing), hasLength(1));
      expect(harness.wifi.requestedSsids, isEmpty);
    });
  });
  group('BLE-21 redemption and event ownership', () {
    test('STA terminal evidence survives BLE teardown while phone routing is released', () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      harness.ble.queueResponse(
        BleCommandType.setStaConfig,
        _event(ProvisioningEventType.commandAccepted, _apRequest, {
          'operation_id': 'op_sta_transport_loss',
          'desired_mode': 'infrastructure_sta',
          'provisioning_method': 'ble_manual',
        }),
      );
      await harness.repository.setStaConfig(
        StaNetworkConfiguration(provisioningMethod: ProvisioningMethod.bleManual, selectionMethod: WifiSelectionMethod.manual, ssid: 'test-network', security: WifiSecurity.open, hidden: false, networkKind: StaNetworkKind.router),
      );
      harness.wifi.beforeRelease = () async {
        harness.wifi.beforeRelease = null;
        await harness.ble.disconnect();
      };
      final ready = harness.repository.events.firstWhere((event) => event.type == ProvisioningEventType.staConnected);
      harness.ble.emitEvent(
        _event(ProvisioningEventType.staConnected, _apRequest, {
          'operation_id': 'op_sta_transport_loss',
          'active_mode': 'infrastructure_sta',
          'ssid': 'test-network',
          'ipv4': '192.0.2.10',
          'prefix_length': 24,
          'gateway_ipv4': '192.0.2.1',
          'base_uri': harness.baseUri.toString(),
          'network_kind': 'router',
          'provisioning_method': 'ble_manual',
        }),
      );
      expect((await ready.timeout(const Duration(seconds: 2))).operationId, 'op_sta_transport_loss');
      expect(harness.repository.connectedDeviceInfo, isNull);
      expect(harness.server.pairingExchangeCount, 0, reason: 'Only the independent HTTP handoff can activate a session.');
    });
    test('HTTP handoff survives BLE disconnect before authorization exchange', () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await harness.startAp();
      final ready = harness.repository.events.firstWhere((event) => event.type == ProvisioningEventType.directApReady);
      harness.ble.emitEvent(harness.apReady());
      await ready;
      await harness.repository.disconnect();
      await harness.repository.prepareDirectApNetwork(
        ProvisioningCompletion(deviceId: _deviceId, baseUri: harness.baseUri, networkMode: ProvisioningNetworkMode.directAp),
        operationId: 'op_direct_ap_setup',
        attemptId: 'after-ble-loss',
        cancelToken: CancelToken(),
      );
      await harness.finishHttp();
      expect(harness.server.pairingExchangeCount, 1);
      expect(await harness.credentials.read(_deviceId), isNotNull);
      expect(harness.wifi.requestedSsids, ['BirdBox-82F41C9E']);
    });
    test('deferred HTTP persistence retry needs no new network command', () async {
      final store = _FailOnceStore();
      final harness = await _Harness.create(credentialStore: store);
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      final cubit = NetworkProvisioningCubit(harness.repository);
      addTearDown(cubit.close);
      harness.ble.queueResponse(
        BleCommandType.startDirectAp,
        _event(ProvisioningEventType.commandAccepted, _apRequest, {
          'operation_id': 'op_direct_ap_setup',
          'desired_mode': 'direct_ap',
          'provisioning_method': null,
        }),
      );
      harness.wifi.queueJoinResult(
        const WifiJoinResult(
          outcome: WifiJoinOutcome.joined,
          network: BirdBoxWifiNetwork(handle: 'test', ssid: 'BirdBox-82F41C9E'),
        ),
      );
      await cubit.startDirectAp(harness.ble.deviceInfo);
      store.failNextWrite = true;
      final ready = harness.repository.events.firstWhere((event) => event.type == ProvisioningEventType.directApReady);
      harness.ble.emitEvent(harness.apReady());
      await ready;
      expect(harness.server.pairingExchangeCount, 0);
      await expectLater(harness.finishHttp(), throwsA(isA<ProvisioningCredentialSaveException>()));
      await harness.finishHttp();
      expect(cubit.state.phase, NetworkProvisioningPhase.success);
      expect(harness.server.pairingExchangeCount, 1);
      expect(harness.ble.requests.where((r) => r.type == BleCommandType.startDirectAp), hasLength(1));
    });
    test('save failure retries persistence without redeeming a consumed session', () async {
      final store = _FailOnceStore();
      final harness = await _Harness.create(credentialStore: store);
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      store.failNextWrite = true;
      await expectLater(harness.completeDirectApExchange(), throwsA(isA<ProvisioningCredentialSaveException>()));
      expect(harness.server.pairingExchangeCount, 1);
      expect(await store.read(_deviceId), isNull);
      await harness.finishHttp();
      expect(await store.read(_deviceId), isNotNull);
      expect(harness.server.pairingExchangeCount, 1);
    });

    test('same operation with stale request and duplicate terminal have no side effects', () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await harness.startAp();
      final events = <ProvisioningEvent>[];
      final subscription = harness.repository.events.listen(events.add);
      addTearDown(subscription.cancel);
      harness.ble.emitEvent(harness.apReady(requestId: _scanRequest));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(harness.wifi.requestedSsids, isEmpty);
      expect(harness.server.pairingExchangeCount, 0);
      final ready = harness.repository.events.first;
      harness.ble.emitEvent(harness.apReady());
      await ready;
      harness.ble.emitEvent(harness.apReady());
      harness.ble.emitEvent(
        _event(ProvisioningEventType.commandAccepted, _apRequest, {
          'operation_id': 'op_direct_ap_setup',
          'desired_mode': 'direct_ap',
          'provisioning_method': null,
        }),
      );
      harness.ble.emitEvent(harness.apReady());
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(events.where((event) => event.terminal), hasLength(1));
      expect(harness.server.pairingExchangeCount, 0);
      await harness.finishHttp();
      expect(harness.server.pairingExchangeCount, 1);
    });

    test('superseded operation cannot redeem or overwrite the current one', () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await harness.startAp();
      harness.ble.queueResponse(
        BleCommandType.startDirectAp,
        _event(ProvisioningEventType.commandAccepted, _scanRequest, {
          'operation_id': 'op_new_ap',
          'desired_mode': 'direct_ap',
          'provisioning_method': null,
        }),
      );
      await harness.repository.startDirectAp();
      harness.ble.emitEvent(harness.apReady());
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(harness.server.pairingExchangeCount, 0);
      final ready = harness.repository.events.first;
      harness.ble.emitEvent(harness.apReady(requestId: _scanRequest, operationId: 'op_new_ap'));
      await ready;
      await harness.finishHttp();
      expect(harness.server.pairingExchangeCount, 1);
    });

    test('HTTP failure requires fresh authorization instead of replaying session', () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      harness.server.failNextPairingExchange = true;
      await expectLater(harness.completeDirectApExchange(), throwsA(isA<Exception>()));
      expect(harness.server.pairingExchangeCount, 1);
      await expectLater(
        harness.finishHttp(),
        throwsA(
          isA<ProvisioningException>().having((e) => e.code, 'code', ProvisioningErrorCode.authorizationRequired),
        ),
      );
      expect(harness.server.pairingExchangeCount, 1);
      harness.ble.queueResponse(
        BleCommandType.openPairing,
        _event(ProvisioningEventType.pairingOpened, _scanRequest, {
          'pairing_code_mode': 'fixed_dev',
          'code_expires_in': 600,
          'attempts_remaining': 3,
        }),
      );
      harness.ble.queueResponse(
        BleCommandType.authorizePairing,
        _event(ProvisioningEventType.pairingAuthorized, _staRequest, {
          'pairing_session_id': _pairingSessionId,
          'expires_in': 600,
        }),
      );
      await harness.repository.openPairing();
      await harness.repository.authorizePairing('246810');
      await harness.finishHttp();
      expect(harness.server.pairingExchangeCount, 2);
      expect(await harness.credentials.read(_deviceId), isNotNull);
    });

    test('HTTP identity mismatch fails before redemption', () async {
      final harness = await _Harness.create(httpDeviceId: 'bbx-11111111111111111111111111111111');
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await expectLater(
        harness.completeDirectApExchange(),
        throwsA(
          isA<ProvisioningException>().having((e) => e.code, 'code', ProvisioningErrorCode.deviceIdMismatch),
        ),
      );
      expect(harness.server.pairingExchangeCount, 0);
    });

    test('saved credential reconnects without a second HTTP redemption', () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await harness.completeDirectApExchange();
      await harness.repository.disconnect();
      await harness.connect();
      expect(harness.repository.networkStatusResumeRequired, isTrue);
      await harness.finishHttp();
      expect(harness.server.pairingExchangeCount, 1);
    });

    test('unsolicited stale status and stale business failure cannot revive an operation', () async {
      final harness = await _Harness.create();
      addTearDown(harness.close);
      await harness.connect();
      await harness.authorize();
      await harness.startAp();
      final errors = <Object>[];
      final subscription = harness.repository.events.listen((_) {}, onError: errors.add);
      addTearDown(subscription.cancel);
      harness.ble.emitError(
        const BleOperationFailure(
          requestId: _scanRequest,
          deviceId: _deviceId,
          error: ProvisioningException(code: ProvisioningErrorCode.apStartFailed, retryable: true),
        ),
      );
      final status = _fixture('ble-network-status.rc4.json');
      (status['payload'] as Map)['busy'] = true;
      (status['payload'] as Map)['operation_id'] = 'op_stale';
      harness.ble.emitEvent(ProvisioningEvent.fromJson(status));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(errors, isEmpty);
      final ready = harness.repository.events.first;
      harness.ble.emitEvent(harness.apReady());
      await ready;
      await harness.finishHttp();
      expect(harness.server.pairingExchangeCount, 1);
    });
  });
  group('A3 pairing ownership', () {
    late _Harness harness;

    setUp(() async {
      harness = await _Harness.create();
      await harness.connect();
    });

    tearDown(() => harness.close());

    test('pairing code stays on BLE and session is cleared on disconnect', () async {
      harness.ble.queueResponse(
        BleCommandType.openPairing,
        _event(
          ProvisioningEventType.pairingOpened,
          _openRequest,
          {
            'pairing_code_mode': 'fixed_dev',
            'code_expires_in': 600,
            'attempts_remaining': 3,
          },
        ),
      );
      harness.ble.queueResponse(
        BleCommandType.authorizePairing,
        _event(
          ProvisioningEventType.pairingAuthorized,
          _authorizeRequest,
          {
            'pairing_session_id': _pairingSessionId,
            'expires_in': 600,
          },
        ),
      );

      await harness.repository.openPairing();
      final authorization = await harness.repository.authorizePairing('246810');

      expect(
        harness.ble.requests.last.payload,
        {'pairing_code': '246810'},
      );
      expect(authorization.toString(), isNot(contains(_pairingSessionId)));

      await harness.repository.disconnect();
      await harness.connect();
      await expectLater(
        harness.repository.startDirectAp(),
        throwsA(
          isA<ProvisioningException>().having(
            (error) => error.code,
            'code',
            ProvisioningErrorCode.authorizationRequired,
          ),
        ),
      );
    });

    test('does not stack a repository retry on the BLE security retry', () async {
      harness.ble.queueError(
        BleCommandType.openPairing,
        const ProvisioningException(
          code: ProvisioningErrorCode.bleEncryptedRetryFailed,
          retryable: true,
          diagnosticMessage: 'simulated exhausted encrypted retry',
        ),
      );
      harness.ble.queueResponse(
        BleCommandType.openPairing,
        _event(
          ProvisioningEventType.pairingOpened,
          _openRequest,
          {
            'pairing_code_mode': 'fixed_dev',
            'code_expires_in': 600,
            'attempts_remaining': 3,
          },
        ),
      );

      await expectLater(
        harness.repository.openPairing(),
        throwsA(
          isA<ProvisioningException>().having(
            (error) => error.code,
            'code',
            ProvisioningErrorCode.bleEncryptedRetryFailed,
          ),
        ),
      );

      expect(
        harness.ble.requests.where(
          (request) => request.type == BleCommandType.openPairing,
        ),
        hasLength(1),
      );
    });
  });

  group('A4 AP/STA platform flow', () {
    late _Harness harness;

    setUp(() async {
      harness = await _Harness.create();
      await harness.connect();
      harness.ble.queueResponse(
        BleCommandType.openPairing,
        _event(
          ProvisioningEventType.pairingOpened,
          _openRequest,
          {
            'pairing_code_mode': 'fixed_dev',
            'code_expires_in': 600,
            'attempts_remaining': 3,
          },
        ),
      );
      harness.ble.queueResponse(
        BleCommandType.authorizePairing,
        _event(
          ProvisioningEventType.pairingAuthorized,
          _authorizeRequest,
          {
            'pairing_session_id': _pairingSessionId,
            'expires_in': 600,
          },
        ),
      );
      await harness.repository.openPairing();
      await harness.repository.authorizePairing('246810');
    });

    tearDown(() => harness.close());

    test('real repository page owner release preserves an online Wi-Fi lease', () async {
      await harness.startAp();
      await harness.repository.directApConnection.connect(deviceId: _deviceId, operationId: 'op_direct_ap_setup', intentId: 'online', ssid: 'BirdBox-82F41C9E', passphrase: 'TEST_ONLY_NOT_A_REAL_SECRET', cancelToken: CancelToken());
      harness.repository.directApConnection.markOnline('online');
      final page = ProvisioningCubit(harness.repository);
      await page.close();
      expect(harness.wifi.releaseCount, 0);
      expect(harness.wifi.boundNetwork, isNotNull);
      await harness.repository.directApConnection.release(reason: 'explicit_exit', intentId: 'online');
      expect(harness.wifi.releaseCount, 1);
    });

    test('cancel during automatic join blocks credentials and a late network callback', () async {
      await harness.startAp();
      final ready = harness.repository.events.firstWhere((event) => event.type == ProvisioningEventType.directApReady);
      harness.ble.emitEvent(harness.apReady());
      await ready;
      final gate = Completer<void>();
      harness.wifi.beforeJoin = () => gate.future;
      final token = CancelToken();
      final joining = harness.repository.prepareDirectApNetwork(
        ProvisioningCompletion(deviceId: _deviceId, baseUri: harness.baseUri, networkMode: ProvisioningNetworkMode.directAp),
        operationId: 'op_direct_ap_setup',
        attemptId: 'cancel',
        cancelToken: token,
      );
      final rejected = expectLater(joining, throwsA(isA<DioException>()));
      await Future<void>.delayed(Duration.zero);
      token.cancel();
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await rejected;
      expect(harness.server.pairingExchangeCount, 0);
      expect(harness.wifi.boundNetwork, isNull);
    });

    test('already reachable exact device is verified and reused without starting another AP', () async {
      final completion = ProvisioningCompletion(deviceId: _deviceId, baseUri: harness.baseUri, networkMode: ProvisioningNetworkMode.directAp);
      expect(await harness.repository.prepareDirectApNetwork(completion, operationId: 'existing-network', attemptId: 'reuse', cancelToken: CancelToken()), isFalse);
      expect(harness.wifi.requestedSsids, isEmpty);
      expect(harness.server.pairingExchangeCount, 0);
      await harness.finishHttp();
      expect(harness.server.pairingExchangeCount, 1);
    });

    test('normal AP joins once before HTTP authorization; repeated intent reuses its request', () async {
      harness.ble.queueResponse(
        BleCommandType.startDirectAp,
        _event(
          ProvisioningEventType.commandAccepted,
          _apRequest,
          {
            'operation_id': 'op_direct_ap_test',
            'desired_mode': 'direct_ap',
            'provisioning_method': null,
          },
        ),
      );
      harness.wifi.queueJoinResult(
        const WifiJoinResult(
          outcome: WifiJoinOutcome.joined,
          network: BirdBoxWifiNetwork(
            handle: 'network-test-handle',
            ssid: 'BirdBox-82F41C9E',
          ),
        ),
      );

      final accepted = await harness.repository.startDirectAp();
      expect(accepted.operationId, 'op_direct_ap_test');

      final readyFuture = harness.repository.events.firstWhere(
        (event) => event.type == ProvisioningEventType.directApReady,
      );
      harness.ble.emitEvent(
        _event(
          ProvisioningEventType.directApReady,
          _apRequest,
          {
            'operation_id': 'op_direct_ap_test',
            'active_mode': 'direct_ap',
            'ssid': 'BirdBox-82F41C9E',
            'security': 'wpa2_personal',
            'passphrase': 'TEST_ONLY_NOT_A_REAL_SECRET',
            'gateway_ipv4': '192.168.82.1',
            'prefix_length': 24,
            'base_uri': harness.baseUri.toString(),
          },
        ),
      );
      await readyFuture.timeout(const Duration(seconds: 3));

      expect(harness.wifi.boundNetwork, isNull);
      final completion = ProvisioningCompletion(deviceId: _deviceId, baseUri: harness.baseUri, networkMode: ProvisioningNetworkMode.directAp);
      final token = CancelToken();
      await harness.repository.prepareDirectApNetwork(completion, operationId: 'op_direct_ap_test', attemptId: 'normal', cancelToken: token);
      await harness.repository.prepareDirectApNetwork(completion, operationId: 'op_direct_ap_test', attemptId: 'normal', cancelToken: token);
      expect(harness.wifi.boundNetwork, isNotNull);
      expect(harness.wifi.requestedSsids, ['BirdBox-82F41C9E']);
      expect(harness.wifi.requestedSecurities, [WifiSecurity.wpa2Personal]);
      expect(harness.server.pairingExchangeCount, 0);
      await harness.finishHttp();
      expect(harness.server.lastRc4PairingClientId, _clientId);
      expect(harness.server.lastRc4PairingIncludedCode, isFalse);
      final credential = await harness.credentials.read(_deviceId);
      expect(credential?.clientId, _clientId);
      expect(credential?.baseUri, harness.baseUri);
    });

    test('scan batches aggregate out of order and STA config reuses token', () async {
      await harness.completeDirectApExchange();

      harness.ble.queueResponse(
        BleCommandType.scanWifi,
        _event(
          ProvisioningEventType.commandAccepted,
          _scanRequest,
          {
            'operation_id': 'op_scan_test',
            'desired_mode': 'infrastructure_sta',
            'provisioning_method': 'ble_scan_selection',
          },
        ),
      );
      await harness.repository.scanWifi();
      final resultsFuture = harness.repository.wifiScanResults.first;
      harness.ble.emitEvent(
        _event(
          ProvisioningEventType.wifiScanResults,
          _scanRequest,
          {
            'batch_index': 1,
            'batch_count': 2,
            'complete': true,
            'networks': [
              {
                'ssid': 'Studio',
                'bssid': 'AA:BB:CC:DD:EE:FF',
                'rssi_dbm': -45,
                'frequency_mhz': 5180,
                'security': 'wpa2_personal',
                'unsupported': false,
              },
            ],
          },
        ),
      );
      harness.ble.emitEvent(
        _event(
          ProvisioningEventType.wifiScanResults,
          _scanRequest,
          {
            'batch_index': 0,
            'batch_count': 2,
            'complete': false,
            'networks': [
              {
                'ssid': 'Studio',
                'bssid': 'aa:bb:cc:dd:ee:ff',
                'rssi_dbm': -70,
                'frequency_mhz': 2412,
                'security': 'wpa2_personal',
                'unsupported': false,
              },
              {
                'ssid': 'Guest',
                'bssid': '11:22:33:44:55:66',
                'rssi_dbm': -60,
                'frequency_mhz': 2412,
                'security': 'open',
                'unsupported': false,
              },
            ],
          },
        ),
      );

      final results = await resultsFuture.timeout(const Duration(seconds: 2));
      expect(results.map((item) => item.ssid), ['Studio', 'Guest']);
      expect(results.first.rssiDbm, -45);

      harness.ble.queueResponse(
        BleCommandType.setStaConfig,
        _event(
          ProvisioningEventType.commandAccepted,
          _staRequest,
          {
            'operation_id': 'op_sta_test',
            'desired_mode': 'infrastructure_sta',
            'provisioning_method': 'ble_manual',
          },
        ),
      );
      await harness.repository.setStaConfig(
        StaNetworkConfiguration(
          provisioningMethod: ProvisioningMethod.bleManual,
          selectionMethod: WifiSelectionMethod.manual,
          ssid: 'Studio',
          security: WifiSecurity.wpa2Personal,
          password: 'TEST_ONLY_NOT_A_REAL_SECRET',
          hidden: false,
          networkKind: StaNetworkKind.router,
        ),
      );

      final request = harness.ble.requests.last;
      final authorization = Map<String, dynamic>.from(
        request.payload['authorization'] as Map,
      );
      expect(authorization['type'], 'bearer_token');
      expect(request.payload['selection_method'], 'manual');
      expect(request.payload['bssid'], isNull);
      expect(request.toString(), isNot(contains('TEST_ONLY_NOT_A_REAL_SECRET')));
    });

    test('native Direct AP loss reaches the repository as a retryable error', () async {
      await harness.completeDirectApExchange();
      // Manual join no longer binds the process. Exercise a separately acquired
      // native local-only network to retain coverage of that optional bridge.
      await harness.wifi.bindProcessToNetwork(const BirdBoxWifiNetwork(handle: 'test-native-network', ssid: 'BirdBox-82F41C9E'));
      final errorExpectation = expectLater(
        harness.repository.events,
        emitsError(
          isA<ProvisioningException>().having((error) => error.code, 'code', ProvisioningErrorCode.networkInternalError).having((error) => error.retryable, 'retryable', isTrue),
        ),
      );

      harness.wifi.loseNetwork();

      await errorExpectation;
      expect(harness.wifi.boundNetwork, isNull);
    });
  });
}

final class _Harness {
  _Harness._({
    required this.server,
    required this.baseUri,
    required this.client,
    required this.ble,
    required this.wifi,
    required this.credentials,
    required this.repository,
  });

  final MockBoxServer server;
  final Uri baseUri;
  final ApiClient client;
  final FakeBirdBoxBleDataSource ble;
  final FakeBirdBoxWifiPlatform wifi;
  final MemorySecureSessionStore credentials;
  final ProvisioningRepositoryImpl repository;

  static Future<_Harness> create({
    MemorySecureSessionStore? credentialStore,
    String httpDeviceId = _deviceId,
    DirectApProfileStore? profileStore,
    String bleDeviceId = _deviceId,
    Duration savedNetworkRefreshTimeout = const Duration(seconds: 10),
    bool savedStaReuse = false,
    DiagnosticStorage? savedStaIntents,
    Future<void> Function(String, Uri, ProvisioningNetworkMode, {CancelToken? cancelToken})? rememberAddress,
  }) async {
    final server = MockBoxServer(
      logRequests: false,
      deviceId: httpDeviceId,
      pairingSessionId: _pairingSessionId,
    );
    final baseUri = await server.start();
    final client = ApiClient();
    final infoFixture = _fixture('ble-device-info.rc4.json');
    final deviceInfo = ProvisioningDeviceInfo.fromJson({
      ...infoFixture,
      'device_id': bleDeviceId,
      if (savedStaReuse) 'capabilities': {...Map<String, dynamic>.from(infoFixture['capabilities'] as Map), 'sta_saved_config_reuse_v1': true},
    });
    final networkStatus =
        ProvisioningEvent.fromJson(
              _fixture('ble-network-status.rc4.json'),
            ).payload
            as ProvisioningNetworkStatus;
    final advertisement = BirdBoxAdvertisement(
      localName: 'BirdBox-82F41C9E',
      serviceUuids: const [BleProtocolConstants.serviceUuid],
      rssi: -40,
      platformDeviceId: 'opaque-android-handle',
    );
    final ble = FakeBirdBoxBleDataSource(
      deviceInfo: deviceInfo,
      networkStatus: networkStatus,
      advertisements: [advertisement],
    );
    final wifi = FakeBirdBoxWifiPlatform();
    final credentials = credentialStore ?? MemorySecureSessionStore();
    final repository = ProvisioningRepositoryImpl(
      ble: ble,
      wifi: wifi,
      dpp: FakeBirdBoxDppPlatform(),
      clientIdentityStore: MemoryClientIdentityStore(
        initialValue: _clientId,
      ),
      credentialStore: credentials,
      directApProfileStore: profileStore,
      rememberDynamicAddress: rememberAddress,
      savedNetworkRefreshTimeout: savedNetworkRefreshTimeout,
      savedStaIntents: savedStaIntents,
      healthApi: HealthApi(client),
      pairingApi: PairingApi(client),
      requestIds: _SequenceRequestIdFactory(const [
        _openRequest,
        _authorizeRequest,
        _apRequest,
        _scanRequest,
        _staRequest,
      ]),
      clock: () => DateTime.utc(2026, 8, 24, 12),
    );
    return _Harness._(
      server: server,
      baseUri: baseUri,
      client: client,
      ble: ble,
      wifi: wifi,
      credentials: credentials,
      repository: repository,
    );
  }

  Future<void> connect() async {
    final device = await repository.discoverDevices().first;
    await repository.connect(device);
  }

  Future<void> authorize() async {
    ble.queueResponse(
      BleCommandType.openPairing,
      _event(ProvisioningEventType.pairingOpened, _openRequest, {
        'pairing_code_mode': 'fixed_dev',
        'code_expires_in': 600,
        'attempts_remaining': 3,
      }),
    );
    ble.queueResponse(
      BleCommandType.authorizePairing,
      _event(ProvisioningEventType.pairingAuthorized, _authorizeRequest, {
        'pairing_session_id': _pairingSessionId,
        'expires_in': 600,
      }),
    );
    await repository.openPairing();
    await repository.authorizePairing('246810');
  }

  Future<void> startAp() async {
    ble.queueResponse(
      BleCommandType.startDirectAp,
      _event(ProvisioningEventType.commandAccepted, _apRequest, {
        'operation_id': 'op_direct_ap_setup',
        'desired_mode': 'direct_ap',
        'provisioning_method': null,
      }),
    );
    wifi.queueJoinResult(
      const WifiJoinResult(
        outcome: WifiJoinOutcome.joined,
        network: BirdBoxWifiNetwork(handle: 'test', ssid: 'BirdBox-82F41C9E'),
      ),
    );
    await repository.startDirectAp();
  }

  ProvisioningEvent apReady({String requestId = _apRequest, String operationId = 'op_direct_ap_setup'}) => _event(ProvisioningEventType.directApReady, requestId, {
    'operation_id': operationId,
    'active_mode': 'direct_ap',
    'ssid': 'BirdBox-82F41C9E',
    'security': 'wpa2_personal',
    'passphrase': 'TEST_ONLY_NOT_A_REAL_SECRET',
    'gateway_ipv4': '192.168.82.1',
    'prefix_length': 24,
    'base_uri': baseUri.toString(),
  });

  ProvisioningNetworkStatus terminalStatus() {
    final json = _fixture('ble-network-status.rc4.json');
    (json['payload'] as Map)['base_uri'] = baseUri.toString();
    (json['payload'] as Map)['operation_id'] = 'op_direct_ap_setup';
    return ProvisioningEvent.fromJson(json).payload as ProvisioningNetworkStatus;
  }

  Future<void> completeDirectApExchange() async {
    ble.queueResponse(
      BleCommandType.startDirectAp,
      _event(
        ProvisioningEventType.commandAccepted,
        _apRequest,
        {
          'operation_id': 'op_direct_ap_setup',
          'desired_mode': 'direct_ap',
          'provisioning_method': null,
        },
      ),
    );
    wifi.queueJoinResult(
      const WifiJoinResult(
        outcome: WifiJoinOutcome.joined,
        network: BirdBoxWifiNetwork(
          handle: 'network-test-handle',
          ssid: 'BirdBox-82F41C9E',
        ),
      ),
    );
    await repository.startDirectAp();
    final readyFuture = repository.events.firstWhere(
      (event) => event.type == ProvisioningEventType.directApReady,
    );
    ble.emitEvent(
      _event(
        ProvisioningEventType.directApReady,
        _apRequest,
        {
          'operation_id': 'op_direct_ap_setup',
          'active_mode': 'direct_ap',
          'ssid': 'BirdBox-82F41C9E',
          'security': 'wpa2_personal',
          'passphrase': 'TEST_ONLY_NOT_A_REAL_SECRET',
          'gateway_ipv4': '192.168.82.1',
          'prefix_length': 24,
          'base_uri': baseUri.toString(),
        },
      ),
    );
    await readyFuture.timeout(const Duration(seconds: 3));
    await finishHttp();
  }

  Future<void> finishHttp() => repository.prepareDirectApHttp(ProvisioningCompletion(deviceId: _deviceId, baseUri: baseUri, networkMode: ProvisioningNetworkMode.directAp), CancelToken());

  Future<void> close() async {
    await repository.dispose();
    await client.dispose();
    await server.close();
  }
}

Map<String, dynamic> _staStatus(Uri uri, {String mode = 'sta'}) {
  final payload = Map<String, dynamic>.from(_fixture('ble-network-status.rc4.json')['payload'] as Map);
  if (mode != 'ap') {
    payload.addAll({'active_mode': 'infrastructure_sta', 'desired_mode': 'infrastructure_sta', 'operation_state': 'sta_connected', 'base_uri': uri.toString(), 'busy': mode == 'busy'});
  }
  return payload;
}

ProvisioningEvent _event(
  ProvisioningEventType type,
  String requestId,
  Map<String, dynamic> payload,
) => ProvisioningEvent.fromJson({
  'protocol_version': BleProtocolConstants.protocolVersion,
  'type': type.wireValue,
  'request_id': requestId,
  'device_id': _deviceId,
  'ok': true,
  'payload': payload,
});

Map<String, dynamic> _fixture(String name) => Map<String, dynamic>.from(
  jsonDecode(
        File('test/contracts/fixtures/$name').readAsStringSync(),
      )
      as Map,
);

final class _SavedStaIntents implements DiagnosticStorage {
  final values = <String, Object?>{};

  @override
  T? read<T>(String key) => values[key] as T?;

  @override
  Future<void> write(String key, Object? value) async {
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    values.remove(key);
  }
}

final class _SequenceRequestIdFactory implements RequestIdFactory {
  _SequenceRequestIdFactory(this._values);

  final List<String> _values;
  var _index = 0;

  @override
  String create() => _values[_index++];
}

final class _FailOnceStore extends MemorySecureSessionStore {
  bool failNextWrite = false;
  @override
  Future<void> write(SessionCredential credential) async {
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('simulated secure storage failure');
    }
    await super.write(credential);
  }
}
