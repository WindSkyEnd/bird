import 'dart:async';

import 'package:aves/bird_companion/core/network/api_client.dart';
import 'package:aves/bird_companion/core/network/connectivity_monitor.dart';
import 'package:aves/bird_companion/core/network/api_endpoints.dart';
import 'package:aves/bird_companion/core/models/protocol_validation.dart';
import 'package:aves/bird_companion/core/models/photo_models.dart';
import 'package:aves/bird_companion/core/sync/pending_operation.dart';
import 'package:aves/bird_companion/core/sync/sync_coordinator.dart';
import 'package:aves/bird_companion/core/data/app_data_change_bus.dart';

/// Replays locally retained writes when the phone regains a network connection.
/// Each request reuses the operation id as its idempotency key, so a reconnect
/// cannot create a duplicate review or batch action on the box.
class BirdSyncService {
  BirdSyncService(
    this._connectivity,
    this._coordinator,
    this._client, [
    this._dataChanges,
    String? Function()? deviceId,
    this._acceptRemoteReview,
    this._acceptSyncedReview,
    this._replayBatchReview,
    this._acceptRemoteBatch,
    this._isDeviceConnected,
    this._replayReview,
  ]) : _deviceId = deviceId ?? (() => null);
  final ConnectivityMonitor _connectivity;
  final SyncCoordinator _coordinator;
  final ApiClient _client;
  final AppDataChangeBus? _dataChanges;
  final String? Function() _deviceId;
  final Future<void> Function(String fileId)? _acceptRemoteReview;
  final Future<void> Function(PhotoSummary photo)? _acceptSyncedReview;
  final Future<void> Function(PendingOperation operation)? _replayBatchReview;
  final Future<void> Function(PendingOperation operation)? _acceptRemoteBatch;
  final bool Function()? _isDeviceConnected;
  final Future<void> Function(PendingOperation operation)? _replayReview;
  StreamSubscription<bool>? _subscription;
  StreamSubscription<List<PendingOperation>>? _pendingSubscription;
  bool _disposed = false;
  Future<SyncResult>? _synchronizing;
  bool _synchronizeAgain = false;

  void start() {
    _subscription ??= _connectivity.onNetworkChanged.where((online) => online).listen((_) => _requestSynchronization());
    var known = _coordinator.operations.map((operation) => operation.id).toSet();
    _pendingSubscription ??= _coordinator.changes.listen((operations) {
      final ids = operations.map((operation) => operation.id).toSet();
      final added = ids.difference(known).isNotEmpty;
      known = ids;
      if (added) _requestSynchronization();
    });
  }

  void _requestSynchronization() {
    // A journal write can fail before SyncCoordinator can retain a failure.
    // Background notifications must leave the original durable intent for a
    // later retry rather than surface an uncaught asynchronous error.
    unawaited(synchronize().then<void>((_) {}, onError: (Object _, StackTrace _) {}));
  }

  Future<SyncResult> synchronize() {
    if (_disposed) return Future.value(const SyncResult(syncedCount: 0, failedOperations: []));
    final inFlight = _synchronizing;
    if (inFlight != null) {
      _synchronizeAgain = true;
      return inFlight;
    }
    late final Future<SyncResult> request;
    request = _drainSynchronizationRequests().whenComplete(() {
      if (identical(_synchronizing, request)) _synchronizing = null;
    });
    _synchronizing = request;
    return request;
  }

  Future<SyncResult> _drainSynchronizationRequests() async {
    var syncedCount = 0;
    final failedById = <String, PendingOperation>{};
    var remaining = const <PendingOperation>[];
    var passes = 0;
    do {
      _synchronizeAgain = false;
      final result = await _synchronizeOnce();
      syncedCount += result.syncedCount;
      for (final operation in result.failedOperations) {
        failedById[operation.id] = operation;
      }
      remaining = result.remainingOperations;
      failedById.removeWhere((id, _) => _coordinator.operation(id) == null);
    } while (_synchronizeAgain && ++passes < 2 && !_disposed);
    return SyncResult(
      syncedCount: syncedCount,
      failedOperations: failedById.values.toList(growable: false),
      remainingOperations: remaining,
    );
  }

  Future<SyncResult> _synchronizeOnce() async {
    final activeDeviceId = _deviceId()?.trim();
    final activeBaseUri = _client.baseUri;
    final generation = _client.sessionGeneration;
    bool current() => !_disposed && (_isDeviceConnected?.call() ?? true) && _deviceId()?.trim() == activeDeviceId && _client.baseUri == activeBaseUri && _client.sessionGeneration == generation;
    if (activeDeviceId == null || activeDeviceId.isEmpty || activeBaseUri == null || !current()) {
      return const SyncResult(
        syncedCount: 0,
        failedOperations: [],
      );
    }
    final result = await _coordinator.synchronize(
      (operation) async {
        switch (operation.type) {
          case PendingOperationType.updateReview:
            if (_replayReview != null) {
              await _replayReview(operation);
              return;
            }
            await _coordinator.serializeProject(operation, () async {
              final retained = _coordinator.operation(operation.id);
              if (retained == null) return;
              if (!current() || _coordinator.hasPredecessor(retained)) throw const SyncDeferred();
              final id = operation.fileId ?? operation.payload['file_id']?.toString() ?? '';
              if (id.trim().isEmpty) {
                throw StateError('Offline review is missing file_id.');
              }
              await _coordinator.save(retained.copyWith(requestSent: true));
              if (!current()) throw const SyncDeferred();
              final response =
                  retained.reviewReceipt ??
                  await _client.post(
                    ApiEndpoints.photoDecision.replaceFirst('{fileId}', id),
                    data: _decisionPayload(operation.payload),
                    idempotencyKey: operation.id,
                  );
              await _coordinator.save((_coordinator.operation(operation.id) ?? retained).copyWith(reviewReceipt: response));
              if (!current() && _acceptSyncedReview != null) throw const SyncDeferred();
              final acceptSyncedReview = _acceptSyncedReview;
              if (acceptSyncedReview != null) {
                final authoritativeResponse = response['file'] is Map || response['file_id'] != null
                    ? response
                    : await _client.get(
                        ApiEndpoints.photoDetail.replaceFirst(
                          '{fileId}',
                          id,
                        ),
                      );
                final photo = PhotoSummary.fromJson(
                  authoritativeResponse['file'] is Map
                      ? Map<String, dynamic>.from(
                          authoritativeResponse['file'] as Map,
                        )
                      : authoritativeResponse,
                );
                if (photo.id != id || photo.version == null) {
                  throw const ProtocolCompatibilityException(
                    'decision_response',
                    '离线审阅回放必须返回同一照片的权威版本',
                  );
                }
                await acceptSyncedReview(photo);
              }
            });
            return;
          case PendingOperationType.batchReview:
            if (!operation.isProjectVersionBatch) throw const PendingOperationConflict('旧版批量记录未注明项目版本作用域，已保留修改，请核对后重新确认');
            final replay = _replayBatchReview;
            if (replay == null) throw const PendingOperationConflict('无法核实批量版本协议，修改已保留，尚未重放');
            await replay(operation);
            return;
          case PendingOperationType.controlJob:
          case PendingOperationType.createCopyJob:
            // These operations are intentionally not queued by the current UI.
            // Never acknowledge an unexpected record, otherwise SyncCoordinator
            // would remove it even though the box did not receive the operation.
            throw StateError('任务控制与复制创建不支持离线重放。');
        }
      },
      canSynchronize: (operation) => operation.deviceId == activeDeviceId,
      canContinue: current,
    );
    if (result.syncedCount > 0 || result.failedOperations.isNotEmpty) {
      _dataChanges?.publish(
        {AppDataResource.photos, AppDataResource.batches, AppDataResource.sync},
        reason: 'offline_changes_synced',
      );
    }
    return result;
  }

  int _requireVersion(Map<String, dynamic> payload) {
    final version = ProtocolValidation.optionalNonNegativeInt(
      payload,
      'version',
    );
    if (version == null) {
      throw const ProtocolCompatibilityException('version', '不能为空');
    }
    return version;
  }

  Map<String, dynamic> _decisionPayload(Map<String, dynamic> source) {
    final payload = <String, dynamic>{
      for (final key in _decisionWireFields)
        if (source.containsKey(key)) key: source[key],
      'version': _requireVersion(source),
    };
    if (!payload.keys.any((key) => key != 'version')) {
      throw const ProtocolCompatibilityException(
        'decision',
        '至少包含一个待修改字段',
      );
    }
    return payload;
  }

  Future<bool> acceptRemote(String operationId) async {
    final activeDeviceId = _deviceId()?.trim();
    final operation = _coordinator.operation(operationId);
    if (operation == null || operation.status != PendingOperationStatus.conflict || activeDeviceId == null || activeDeviceId.isEmpty || operation.deviceId != activeDeviceId) {
      return false;
    }
    final fileId = operation.fileId?.trim() ?? operation.payload['file_id']?.toString().trim();
    if (operation.type == PendingOperationType.updateReview && fileId != null && fileId.isNotEmpty && _acceptRemoteReview != null) {
      try {
        await _acceptRemoteReview(fileId);
      } catch (_) {
        return false;
      }
    }
    if (operation.type == PendingOperationType.batchReview) {
      final accept = _acceptRemoteBatch;
      if (accept == null) return false;
      try {
        await accept(operation);
      } catch (_) {
        return false;
      }
    }
    await _coordinator.remove(operationId);
    _dataChanges?.publish(
      {AppDataResource.photos, AppDataResource.batches, AppDataResource.sync},
      reason: 'offline_conflict_remote_accepted',
    );
    return true;
  }

  Future<void> dispose() async {
    _disposed = true;
    await _subscription?.cancel();
    await _pendingSubscription?.cancel();
  }
}

const _decisionWireFields = <String>{
  'keep_state',
  'user_score',
  'user_species_id',
  'user_species',
  'user_tags',
};
