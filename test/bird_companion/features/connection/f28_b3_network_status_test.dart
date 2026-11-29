import 'dart:async';

import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_repository.dart';
import 'package:aves/bird_companion/features/connection/presentation/network_provisioning_cubit.dart';
import 'package:aves/bird_companion/features/connection/presentation/pages/network_provisioning_page.dart';
import 'package:aves/bird_companion/features/settings/presentation/pages/network_settings_page.dart';
import 'package:aves/bird_companion/features/settings/presentation/widgets/bird_settings_row.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_provisioning_repository.dart';
import 'fakes/reusable_provisioning_repository.dart';

void main() {
  late _Repository repository;
  late NetworkProvisioningCubit cubit;
  setUp(() {
    repository = _Repository();
    cubit = NetworkProvisioningCubit(repository, statusReadTimeout: const Duration(milliseconds: 30), pollInterval: const Duration(milliseconds: 3), reconciliationWindow: const Duration(milliseconds: 80));
  });
  tearDown(() async {
    await cubit.close();
    await repository.dispose();
  });
  Future<void> read() => cubit.resumeAfterBleReconnect(firstBleInfo, handoffDirectAp: false, verifyBusiness: false);

  test('idle is actionable and does not verify or rewrite business networking', () async {
    await read();
    expect(cubit.state.phase, NetworkProvisioningPhase.idle);
    expect(cubit.state.observedMode, ProvisioningNetworkMode.none);
    expect(cubit.networkOperationBusy, false);
    expect(repository.verifications, 0);
    expect(repository.calls, ['getNetworkStatus']);
    cubit.chooseWifiAfterStatus();
    expect(cubit.state.phase, NetworkProvisioningPhase.choosingWifiMethod);
  });

  test('ten simultaneous reads share one pending request with an explicit reading phase', () async {
    final pending = Completer<ProvisioningNetworkStatus>();
    repository.readStatus = () => pending.future;
    final reads = List.generate(10, (_) => read());
    expect(reads.every((future) => identical(future, reads.first)), true);
    expect(repository.reads, 1);
    expect(cubit.state.phase, NetworkProvisioningPhase.readingNetworkStatus);
    expect(cubit.networkOperationBusy, true);
    pending.complete(_status());
    await Future.wait(reads);
    expect(cubit.state.phase, NetworkProvisioningPhase.idle);
  });

  test('read timeout allows retry and discards the old late response', () async {
    final lateStatus = Completer<ProvisioningNetworkStatus>();
    repository.readStatus = () => lateStatus.future;
    await read();
    expect(cubit.state.phase, NetworkProvisioningPhase.failure);
    expect(cubit.canRetryNetworkStatus, true);
    repository.readStatus = () async => _sta();
    await cubit.retryNetworkStatus();
    expect(cubit.state.confirmedMode, ProvisioningNetworkMode.infrastructureSta);
    lateStatus.complete(_status());
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.phase, NetworkProvisioningPhase.success);
    expect(cubit.state.confirmedMode, ProvisioningNetworkMode.infrastructureSta);
  });

  for (final cancel in ['parent', 'page', 'new_method', 'close']) {
    test('$cancel invalidates a pending read without sending a box command', () async {
      final pending = Completer<ProvisioningNetworkStatus>();
      repository.readStatus = () => pending.future;
      final token = CancelToken();
      final reading = cubit.resumeAfterBleReconnect(firstBleInfo, cancelToken: token, handoffDirectAp: false, verifyBusiness: false);
      switch (cancel) {
        case 'parent':
          token.cancel();
        case 'page':
          cubit.cancelNetworkStatusRead();
        case 'new_method':
          cubit.openWifiProvisioning(firstBleInfo);
        case 'close':
          await cubit.close();
      }
      await reading;
      final stable = cubit.state;
      pending.complete(_sta());
      await Future<void>.delayed(Duration.zero);
      expect(cubit.state, same(stable));
      expect(repository.calls, ['getNetworkStatus']);
    });
  }

  test('resumed busy operation polls authoritative status through terminal without an event', () async {
    repository.readStatus = () async => repository.reads == 1 ? _status(busy: true, operation: NetworkOperationState.connectingSta, id: 'op-old') : _sta(id: 'op-new');
    await read();
    expect(cubit.state.phase, NetworkProvisioningPhase.configuringSta);
    expect(cubit.state.activeOperationId, 'op-old');
    await cubit.stream.firstWhere((state) => state.phase == NetworkProvisioningPhase.success).timeout(const Duration(seconds: 1));
    expect(cubit.state.activeOperationId, 'op-new');
    expect(cubit.state.canCancel, false);
    expect(repository.verifications, 0);
    expect(repository.calls.every((call) => call == 'getNetworkStatus'), true);
  });

  test('terminal without operation ID clears the previous busy operation ID', () async {
    repository.readStatus = () async => repository.reads == 1 ? _status(busy: true, operation: NetworkOperationState.scanning, id: 'op-scan') : _sta(id: null);
    await read();
    await cubit.stream.firstWhere((state) => state.phase == NetworkProvisioningPhase.success).timeout(const Duration(seconds: 1));
    expect(cubit.state.activeOperationId, isNull);
    expect(cubit.state.canCancel, false);
  });

  for (final missingId in [true, false]) {
    test('busy ${missingId ? 'without an ID' : 'with an unmapped phase'} reaches a bounded retry state', () async {
      repository.readStatus = () async => _status(busy: true, operation: NetworkOperationState.switching, id: missingId ? null : 'op-switch');
      await read();
      expect(cubit.state.phase, NetworkProvisioningPhase.readingNetworkStatus);
      expect(cubit.state.canCancel, false);
      await cubit.stream.firstWhere((state) => state.phase == NetworkProvisioningPhase.failure).timeout(const Duration(seconds: 1));
      expect(cubit.canRetryNetworkStatus, true);
      repository.readStatus = () async => _status();
      await cubit.retryNetworkStatus();
      expect(cubit.state.phase, NetworkProvisioningPhase.idle);
    });
  }

  for (final malformed in ['missing_uri', 'wrong_mode']) {
    test('$malformed terminal is rechecked once then fails with a retry', () async {
      repository.readStatus = () async => _status(mode: malformed == 'wrong_mode' ? ProvisioningNetworkMode.none : ProvisioningNetworkMode.infrastructureSta, operation: NetworkOperationState.staConnected);
      await read();
      await cubit.stream.firstWhere((state) => state.phase == NetworkProvisioningPhase.failure).timeout(const Duration(seconds: 1));
      expect(repository.reads, 2);
      expect(cubit.state.error, isA<NetworkStatusConfirmationException>());
      expect(cubit.canRetryNetworkStatus, true);
    });
  }

  test('temporary missing terminal address recovers on the bounded recheck', () async {
    repository.readStatus = () async => repository.reads == 1 ? _status(mode: ProvisioningNetworkMode.infrastructureSta, operation: NetworkOperationState.staConnected) : _sta();
    await read();
    await cubit.stream.firstWhere((state) => state.phase == NetworkProvisioningPhase.success).timeout(const Duration(seconds: 1));
    expect(repository.reads, 2);
  });

  test('cancelling a resumed operation continues bounded status confirmation', () async {
    repository.readStatus = () async => repository.reads == 1 ? _status(busy: true, operation: NetworkOperationState.scanning, id: 'op-scan') : _status(operation: NetworkOperationState.cancelled, id: 'op-scan');
    await read();
    await Future.wait(List.generate(10, (_) => cubit.cancelActiveOperation()));
    expect(repository.calls.where((call) => call.startsWith('cancelNetworkOperation:')), hasLength(1));
    expect(cubit.state.phase, NetworkProvisioningPhase.cancelled);
  });

  test('stop reconciliation releases a stalled read for retry and ignores its late result', () async {
    await cubit.close();
    cubit = NetworkProvisioningCubit(repository, reconcileStop: true, statusReadTimeout: const Duration(milliseconds: 20), pollInterval: const Duration(milliseconds: 3), reconciliationWindow: const Duration(milliseconds: 40));
    repository.readStatus = () async => _status(mode: ProvisioningNetworkMode.directAp, operation: NetworkOperationState.apReady, id: 'op-ap', baseUri: Uri.parse('http://192.0.2.1'));
    await read();
    await cubit.stopDirectAp();
    final pending = Completer<ProvisioningNetworkStatus>();
    repository.readStatus = () => pending.future;
    await cubit.stream.firstWhere((state) => state.phase == NetworkProvisioningPhase.failure).timeout(const Duration(seconds: 1));
    repository.readStatus = () async => _status(id: 'op-stop');
    final stopped = cubit.stream.firstWhere((state) => state.phase == NetworkProvisioningPhase.stopped).timeout(const Duration(seconds: 1));
    await cubit.retryStoppedNetwork();
    await stopped;
    pending.complete(_sta());
    await Future<void>.delayed(Duration.zero);
    expect(cubit.state.phase, NetworkProvisioningPhase.stopped);
    expect(cubit.state.observedMode, ProvisioningNetworkMode.none);
    expect(repository.calls.where((call) => call == 'stopDirectAp'), hasLength(1));
    expect(repository.verifications, 0);
  });

  test('diagnostics contain the observed summary and transitions without network credentials', () async {
    final events = <Map<String, dynamic>>[];
    await cubit.close();
    cubit = NetworkProvisioningCubit(repository, diagnostic: events.add);
    await read();
    final summary = events.singleWhere((event) => event['event'] == 'network_status_read_completed');
    expect(summary['active_mode'], 'none');
    expect(summary['busy'], false);
    expect(summary['base_uri_present'], false);
    expect(events.any((event) => event['previous_state'] == 'readingNetworkStatus' && event['next_state'] == 'idle'), true);
    expect(events.toString(), isNot(contains('private-wifi')));
  });

  test('diagnostic sink failure cannot strand the status read', () async {
    await cubit.close();
    cubit = NetworkProvisioningCubit(repository, diagnostic: (_) => throw StateError('sink unavailable'));
    await read();
    expect(cubit.state.phase, NetworkProvisioningPhase.idle);
  });

  test('credential-save failure keeps its own recovery action after resumed verification', () async {
    repository.readStatus = () async => _sta();
    repository.verificationError = const ProvisioningCredentialSaveException();
    await cubit.resumeAfterBleReconnect(firstBleInfo, handoffDirectAp: false);
    expect(cubit.state.error, isA<ProvisioningCredentialSaveException>());
    expect(cubit.canRetryNetworkStatus, false);
  });

  test('a completed status read cannot claim a later completion failure as a read error', () async {
    repository.readStatus = () async => _sta();
    await read();
    cubit.completionFailed(const ProvisioningCredentialSaveException());
    expect(cubit.state.error, isA<ProvisioningCredentialSaveException>());
    expect(cubit.canRetryNetworkStatus, false);
  });

  testWidgets('idle renders actions and can reach the SSID and password form', (tester) async {
    await read();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: BlocProvider.value(
            value: cubit,
            child: NetworkProvisioningPage(onBack: () {}),
          ),
        ),
      ),
    );
    expect(find.text('当前没有进行中的网络操作'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tester.tap(find.text('选择 Wi-Fi 连接方式'));
    await tester.pumpAndSettle();
    cubit.showManualWifi();
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('wifi-ssid')), findsOneWidget);
    expect(find.byKey(const ValueKey('wifi-password')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('settings disables actions during read, then ten taps open one form', (tester) async {
    final pending = Completer<ProvisioningNetworkStatus>();
    repository.readStatus = () => pending.future;
    final observer = _RouteObserver();
    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [observer],
        home: NetworkSettingsPage(repository: repository),
      ),
    );
    await tester.pump();
    BirdSettingsRow manual() => tester.widget<BirdSettingsRow>(find.widgetWithText(BirdSettingsRow, '手动输入 Wi-Fi'));
    expect(manual().onTap, isNull);
    expect(find.text('正在读取盒子网络状态，读取完成后可选择网络。'), findsOneWidget);
    pending.complete(_status());
    await tester.pumpAndSettle();
    final callback = manual().onTap!;
    for (var i = 0; i < 10; i++) {
      callback();
    }
    await tester.pumpAndSettle();
    expect(observer.pushes, 2);
    expect(find.byKey(const ValueKey('wifi-ssid')), findsOneWidget);
    expect(find.byKey(const ValueKey('wifi-password')), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('settings status timeout exposes retry and restores the action after successful retry', (tester) async {
    final lateStatus = Completer<ProvisioningNetworkStatus>();
    repository.readStatus = () => lateStatus.future;
    await tester.pumpWidget(MaterialApp(home: NetworkSettingsPage(repository: repository)));
    await tester.pump();
    await tester.pump(const Duration(seconds: 16));
    await tester.pumpAndSettle();
    final manual = find.widgetWithText(BirdSettingsRow, '手动输入 Wi-Fi');
    expect(tester.widget<BirdSettingsRow>(manual).onTap, isNull);
    expect(find.text('重新读取网络状态'), findsOneWidget);
    repository.readStatus = () async => _status();
    await tester.tap(find.text('重新读取网络状态'));
    await tester.pumpAndSettle();
    expect(tester.widget<BirdSettingsRow>(manual).onTap, isNotNull);
    lateStatus.complete(_sta());
    await tester.pumpAndSettle();
    expect(find.text('重新读取网络状态'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('leaving settings cancels local wait and ignores the late read', (tester) async {
    final pending = Completer<ProvisioningNetworkStatus>();
    repository.readStatus = () => pending.future;
    await tester.pumpWidget(MaterialApp(home: NetworkSettingsPage(repository: repository)));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    pending.complete(_sta());
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(repository.calls, ['getNetworkStatus']);
    expect(repository.verifications, 0);
  });
}

class _Repository extends FakeProvisioningRepository implements ProvisioningNetworkStatusVerifier {
  _Repository()
    : super(
        deviceInfo: firstBleInfo,
        cancelResult: const CommandAccepted(operationId: 'op-scan', desiredMode: ProvisioningNetworkMode.none),
        stopDirectApResult: const CommandAccepted(operationId: 'op-stop', desiredMode: ProvisioningNetworkMode.none),
      );
  int reads = 0, verifications = 0;
  Object? verificationError;
  Future<ProvisioningNetworkStatus> Function()? readStatus;
  @override
  Future<ProvisioningNetworkStatus> getNetworkStatus() {
    calls.add('getNetworkStatus');
    reads++;
    return readStatus?.call() ?? Future.value(_status());
  }

  @override
  Future<void> verifyNetworkStatus(ProvisioningNetworkStatus status) async {
    verifications++;
    if (verificationError != null) throw verificationError!;
  }
}

class _RouteObserver extends NavigatorObserver {
  int pushes = 0;
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushes++;
  }
}

ProvisioningNetworkStatus _sta({String? id = 'op-sta'}) => _status(mode: ProvisioningNetworkMode.infrastructureSta, operation: NetworkOperationState.staConnected, id: id, baseUri: Uri.parse('http://192.0.2.20:8787'));
ProvisioningNetworkStatus _status({bool busy = false, ProvisioningNetworkMode mode = ProvisioningNetworkMode.none, NetworkOperationState operation = NetworkOperationState.idle, String? id, Uri? baseUri}) => ProvisioningNetworkStatus(
  activeMode: mode,
  desiredMode: mode,
  operationState: operation,
  operationId: id,
  busy: busy,
  baseUri: baseUri,
  directAp: const DirectApSnapshot(ssid: 'private-wifi'),
  infrastructureSta: const InfrastructureStaSnapshot(saved: false),
  updatedAt: DateTime.utc(2026, 11, 29),
);
