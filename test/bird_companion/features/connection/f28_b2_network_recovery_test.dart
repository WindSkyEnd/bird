import 'dart:async';

import 'package:aves/bird_companion/features/connection/data/direct_ap_connection_coordinator.dart';
import 'package:aves/bird_companion/features/connection/data/platform/birdbox_wifi_platform.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_repository.dart';
import 'package:aves/bird_companion/features/connection/presentation/direct_ap_handoff_cubit.dart';
import 'package:aves/bird_companion/features/connection/presentation/pages/direct_ap_handoff_panel.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'direct_ap_handoff_test.dart' show MemoryHandoffStorage, until;
import 'fakes/fake_birdbox_wifi_platform.dart';

const _network = BirdBoxWifiNetwork(handle: 'current-handle', ssid: 'Box');
final _pending = PendingDirectAp(deviceId: 'bbx-82f41c9e7a3d4b68a1501e21e536c649', baseUri: Uri.parse('http://192.0.2.1:8080'), operationId: 'operation', ssid: 'Box', attemptId: 'attempt');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('F28 B2 current association and ownership', () {
    late FakeBirdBoxWifiPlatform wifi;
    late DirectApConnectionCoordinator owner;
    setUp(() {
      wifi = FakeBirdBoxWifiPlatform();
      owner = DirectApConnectionCoordinator(wifi);
    });
    tearDown(() async {
      await owner.dispose();
      await wifi.dispose();
    });
    Future<void> connect(CancelToken token, {bool allowSystemJoin = true}) =>
        owner.connect(deviceId: _pending.deviceId, operationId: 'operation', intentId: 'attempt', ssid: 'Box', passphrase: 'TEST_ONLY_PASSWORD', cancelToken: token, allowSystemJoin: allowSystemJoin);

    test('cold owner reuses an actual association without opening a selector or claiming business readiness', () async {
      wifi.currentNetwork = _network;
      final stages = <PhoneNetworkStage>[];
      final subscription = owner.progress.listen((progress) => stages.add(progress.stage));
      await connect(CancelToken());
      await Future<void>.delayed(Duration.zero);
      expect(wifi.requestedSsids, isEmpty);
      expect(wifi.boundNetwork, _network);
      expect(owner.phase, DirectApConnectionPhase.validating);
      expect(stages, containsAllInOrder([PhoneNetworkStage.checkingCurrentNetwork, PhoneNetworkStage.routeReady]));
      await subscription.cancel();
    });

    test('a different current SSID still needs the exact system request', () async {
      wifi.currentNetwork = const BirdBoxWifiNetwork(handle: 'other', ssid: 'Other');
      wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.joined, network: _network));
      await connect(CancelToken());
      expect(wifi.requestedSsids, ['Box']);
    });

    test('cancelled current-network lookup cannot bind its late result', () async {
      final gate = Completer<void>();
      wifi.currentNetwork = _network;
      wifi.beforeReuse = () => gate.future;
      final token = CancelToken();
      final future = connect(token);
      final failed = expectLater(future, throwsA(isA<DioException>()));
      await until(() => wifi.currentNetworkReads == 1);
      token.cancel('user left');
      await Future<void>.delayed(Duration.zero);
      gate.complete();
      await failed;
      expect(wifi.boundNetwork, isNull);
      expect(wifi.requestedSsids, isEmpty);
    });

    test('association-only attempt cannot open a picker and does not poison an explicit retry', () async {
      await expectLater(connect(CancelToken(), allowSystemJoin: false), throwsA(isA<DirectApRestoreSuspended>()));
      expect(wifi.requestedSsids, isEmpty);
      wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.joined, network: _network));
      await connect(CancelToken());
      expect(wifi.requestedSsids, ['Box']);
    });

    test('native watchdog reason survives the coordinator for accurate failure text', () async {
      wifi.queueJoinResult(const WifiJoinResult(outcome: WifiJoinOutcome.unavailable, errorCode: 'wifi_request_timeout'));
      await expectLater(
        connect(CancelToken()),
        throwsA(isA<ProvisioningException>().having(directApErrorKind, 'kind', 'wifi_request_timeout').having(directApErrorMessage, 'message', contains('系统连接请求已超时'))),
      );
      expect(wifi.boundNetwork, isNull);
    });
  });

  test('native release audit remains attributed to the released request', () async {
    final wifi = FakeBirdBoxWifiPlatform()..currentNetwork = _network;
    final records = <Map<String, dynamic>>[];
    final owner = DirectApConnectionCoordinator(wifi, diagnostic: records.add);
    addTearDown(() async {
      await owner.dispose();
      await wifi.dispose();
    });
    await owner.connect(deviceId: 'old-box', operationId: 'old-op', intentId: 'old', ssid: 'Box', passphrase: 'TEST_ONLY_PASSWORD', cancelToken: CancelToken());
    await owner.release(reason: 'verification_stopped');
    await owner.connect(deviceId: 'new-box', operationId: 'new-op', intentId: 'new', ssid: 'Box', passphrase: 'TEST_ONLY_PASSWORD', cancelToken: CancelToken());
    wifi.observations.add({'event': 'wifi_request_released', 'attempt_id': 'old', 'request_generation': 7});
    await Future<void>.delayed(Duration.zero);
    final released = records.singleWhere((event) => event['event'] == 'wifi_request_released');
    expect(released['device_id'], 'old-box');
    expect(released['operation_id'], 'old-op');
    expect(owner.intentId, 'new');
    expect(owner.phase, DirectApConnectionPhase.validating);
  });

  group('F28 B2 platform observations', () {
    const channel = MethodChannel('bird_companion/f28-b2-test');
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    tearDown(() => messenger.setMockMethodCallHandler(channel, null));
    test('native reuse requires an exact readable target and passes no password', () async {
      final calls = <MethodCall>[];
      var returnedSsid = ' Box ';
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'reuseCurrentNetwork' ? {'handle': '42', 'ssid': returnedSsid} : null;
      });
      final platform = MethodChannelBirdBoxWifiPlatform(channel: channel, networkEvents: const Stream.empty());
      addTearDown(platform.dispose);
      expect((await platform.reuseCurrentNetwork(ssid: ' Box ', attemptId: 'scope'))?.handle, '42');
      expect(calls.single.arguments, {'ssid': ' Box ', 'attemptId': 'scope'});
      returnedSsid = 'Box';
      await expectLater(platform.reuseCurrentNetwork(ssid: ' Box ', attemptId: 'scope'), throwsA(isA<ProvisioningProtocolException>()));
    });

    test('native request telemetry strips credentials and unknown fields', () async {
      final events = StreamController<Object?>.broadcast(sync: true);
      messenger.setMockMethodCallHandler(channel, (_) async => null);
      final platform = MethodChannelBirdBoxWifiPlatform(channel: channel, networkEvents: events.stream);
      addTearDown(() async {
        await platform.dispose();
        await events.close();
      });
      final captured = platform.requestDiagnostics.first;
      events.add({
        'type': 'request',
        'event': 'wifi_candidate_snapshot',
        'attempt_id': 'scope',
        'request_generation': 7,
        'candidate_read_status': 'permission_unavailable',
        'ssid': 'PRIVATE',
        'passphrase': 'SECRET',
        'payload': {'password': 'SECRET'},
      });
      expect(await captured, {'event': 'wifi_candidate_snapshot', 'attempt_id': 'scope', 'request_generation': 7, 'candidate_read_status': 'permission_unavailable'});
    });
  });

  test('handoff progress is scoped to its active request and stops at actual verification', () async {
    final events = StreamController<DirectApNetworkProgress>.broadcast();
    final gate = Completer<void>();
    final cubit = DirectApHandoffCubit(store: MemoryHandoffStorage(), prepareNetwork: (_, _) => gate.future, verify: (_, _) async {}, networkProgress: events.stream);
    addTearDown(() async {
      await cubit.close();
      await events.close();
    });
    await cubit.begin(_pending);
    await until(() => cubit.state.phase == DirectApHandoffPhase.joiningPhoneAp);
    events.add(const DirectApNetworkProgress('old', PhoneNetworkStage.obtainingNetwork));
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.networkStage, isNull);
    events.add(const DirectApNetworkProgress('attempt', PhoneNetworkStage.obtainingNetwork));
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.networkStage, PhoneNetworkStage.obtainingNetwork);
    expect(cubit.state.phase, DirectApHandoffPhase.joiningPhoneAp);
    gate.complete();
    await until(() => cubit.state.phase == DirectApHandoffPhase.directApConnected);
  });

  testWidgets('failed native join closes the countdown and explains system selection', (tester) async {
    final cubit = DirectApHandoffCubit(
      store: MemoryHandoffStorage(),
      prepareNetwork: (_, _) async => throw const ProvisioningException(code: ProvisioningErrorCode.networkSwitchFailed, retryable: false, diagnosticMessage: 'wifi_request_timeout'),
      verify: (_, _) async => fail('HTTP must not start'),
    );
    await tester.runAsync(() async {
      await cubit.begin(_pending);
      await until(() => cubit.state.phase == DirectApHandoffPhase.failure);
    });
    expect(cubit.state.remainingSeconds, 0);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DirectApHandoffPanel(cubit: cubit, onBack: () {}),
        ),
      ),
    );
    expect(find.textContaining('本轮总验证剩余'), findsNothing);
    expect(find.textContaining('系统连接请求已超时'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(cubit.close);
  });
}
