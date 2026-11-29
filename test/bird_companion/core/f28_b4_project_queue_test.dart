import 'dart:async';

import 'package:aves/bird_companion/core/network/api_client.dart';
import 'package:aves/bird_companion/core/network/api_exception.dart';
import 'package:aves/bird_companion/core/network/connectivity_monitor.dart';
import 'package:aves/bird_companion/core/storage/pending_operation_store.dart';
import 'package:aves/bird_companion/core/sync/bird_sync_service.dart';
import 'package:aves/bird_companion/core/sync/pending_operation.dart';
import 'package:aves/bird_companion/core/sync/sync_coordinator.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('one project conflict blocks its successors while another project still synchronizes', () async {
    final store = PendingOperationStore.memory();
    addTearDown(store.dispose);
    await store.save(_operation('a1', 'a'));
    await store.save(_operation('a2', 'a'));
    await store.save(_operation('b1', 'b'));
    final submitted = <String>[];
    final result = await SyncCoordinator(store).synchronize((operation) async {
      submitted.add(operation.id);
      if (operation.id == 'a1') throw const ApiException(message: 'external CAS', statusCode: 409);
    });
    expect(submitted, ['a1', 'b1']);
    expect(result.syncedCount, 1);
    expect(store.read('a1')!.delivery, PendingOperationDelivery.conflict);
    expect(store.read('a2')!.delivery, PendingOperationDelivery.unsent);
  });

  test('same-timestamp durable intents preserve insertion order through status updates', () async {
    final store = PendingOperationStore.memory();
    addTearDown(store.dispose);
    for (final id in ['z-first', 'a-second', 'm-third']) {
      await store.save(_operation(id, 'a'));
    }
    await store.save(store.read('z-first')!.copyWith(requestSent: true));
    expect(store.readAll().map((item) => item.id), ['z-first', 'a-second', 'm-third']);
    expect(store.hasPredecessor(store.read('a-second')!), true);
  });

  test('single and batch lock owners on the same project wait while other projects can proceed', () async {
    final store = PendingOperationStore.memory();
    addTearDown(store.dispose);
    final release = Completer<void>();
    final started = Completer<void>();
    final order = <String>[];
    final first = store.serializeProject('box-a', 'a', () async {
      order.add('single');
      started.complete();
      await release.future;
    });
    await started.future;
    final second = store.serializeProject('box-a', 'a', () async {
      order.add('batch');
    });
    await store.serializeProject('box-a', 'b', () async {
      order.add('other-project');
    });
    expect(order, ['single', 'other-project']);
    release.complete();
    await Future.wait([first, second]);
    expect(order.last, 'batch');
  });

  test('additive receipt metadata round-trips without resetting legacy sent bodies', () {
    final original = _operation('original', 'a').copyWith(requestSent: true, reviewReceipt: _photo, projectVersionBefore: 7, confirmedProjectVersion: 8);
    final restored = PendingOperation.fromJson(original.toJson());
    expect(restored, original);
    expect(restored.delivery, PendingOperationDelivery.confirmed);
    final legacy = PendingOperation.fromJson(
      {...original.toJson()}
        ..remove('review_receipt')
        ..remove('project_version_before')
        ..remove('confirmed_project_version'),
    );
    expect(legacy.payload, original.payload);
    expect(legacy.id, original.id);
    expect(legacy.requestSent, true);
    expect(legacy.delivery, PendingOperationDelivery.resultUnknown);
  });

  test('a new verified generation repairs an old receipt without republishing into the expired generation', () async {
    final store = PendingOperationStore.memory();
    final client = _Client();
    client.afterPost = client.resetNetworkConnections;
    var accepted = 0;
    final service = BirdSyncService(
      _Network(),
      SyncCoordinator(store),
      client,
      null,
      () => 'box-a',
      null,
      (_) async {
        accepted++;
      },
      null,
      null,
      () => true,
    );
    addTearDown(() async {
      await service.dispose();
      await store.dispose();
      await client.dispose();
    });
    await store.save(_operation('a1', 'a'));
    expect((await service.synchronize()).syncedCount, 0);
    expect(accepted, 0);
    expect(store.read('a1')!.delivery, PendingOperationDelivery.confirmed);
    expect((await service.synchronize()).syncedCount, 1);
    expect(accepted, 1);
    expect(client.keys, ['a1']);
  });

  test('coalesced reconnect hints cannot cause an unbounded unknown-result POST loop', () async {
    final store = PendingOperationStore.memory();
    final client = _Client()..fail = true;
    final service = BirdSyncService(_Network(), SyncCoordinator(store), client, null, () => 'box-a', null, null, null, null, () => true);
    addTearDown(() async {
      await service.dispose();
      await store.dispose();
      await client.dispose();
    });
    await store.save(_operation('a1', 'a'));
    await Future.wait(List.generate(50, (_) => service.synchronize()));
    expect(client.keys.length, inInclusiveRange(1, 2));
    expect(client.keys.toSet(), {'a1'});
    expect(store.read('a1')!.payload, _operation('a1', 'a').payload);
    expect(store.read('a1')!.delivery, PendingOperationDelivery.resultUnknown);
  });

  test('new durable intent notification drains only while business is verified', () async {
    final store = PendingOperationStore.memory();
    final client = _Client();
    var connected = false;
    final service = BirdSyncService(_Network(), SyncCoordinator(store), client, null, () => 'box-a', null, null, null, null, () => connected)..start();
    addTearDown(() async {
      await service.dispose();
      await store.dispose();
      await client.dispose();
    });
    await store.save(_operation('a1', 'a'));
    await Future<void>.delayed(Duration.zero);
    expect(client.keys, isEmpty);
    connected = true;
    await service.synchronize();
    await store.save(_operation('a2', 'a'));
    for (var i = 0; i < 20 && store.read('a2') != null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    expect(client.keys, ['a1', 'a2']);
    expect(store.readAll(), isEmpty);
  });
}

PendingOperation _operation(String id, String project) =>
    PendingOperation(id: id, type: PendingOperationType.updateReview, payload: const {'version': 2, 'keep_state': 'keep'}, createdAt: DateTime.utc(2026, 11, 29), version: 2, deviceId: 'box-a', projectId: project, fileId: 'photo');
const _photo = <String, dynamic>{'file_id': 'photo', 'filename': 'photo.jpg', 'format': 'jpg', 'analysis_state': 'completed', 'version': 3, 'keep_state': 'keep'};

class _Client extends ApiClient {
  _Client() {
    configure(Uri.parse('http://127.0.0.1:8787'));
  }
  final keys = <String?>[];
  void Function()? afterPost;
  bool fail = false;
  @override
  Future<Map<String, dynamic>> post(String path, {Object? data, String? idempotencyKey, Map<String, String>? headers}) async {
    keys.add(idempotencyKey);
    final callback = afterPost;
    afterPost = null;
    callback?.call();
    if (fail) throw const ApiException(message: 'unknown outcome', code: 'NETWORK_UNREACHABLE', retryable: true);
    return Map.from(_photo);
  }
}

class _Network extends ConnectivityMonitor {
  @override
  Stream<bool> get onNetworkChanged => const Stream.empty();
  @override
  Future<bool> get hasNetwork async => true;
}
