import 'package:aves/bird_companion/core/data/app_data_change_bus.dart';
import 'package:aves/bird_companion/core/models/photo_models.dart';
import 'package:aves/bird_companion/core/models/protocol_validation.dart';
import 'package:aves/bird_companion/core/models/review_models.dart';
import 'package:aves/bird_companion/features/review/data/review_api.dart';
import 'package:aves/bird_companion/features/review/domain/review_repository.dart';
import 'package:aves/bird_companion/features/review/domain/review_save_receipt.dart';
import 'package:aves/bird_companion/core/network/api_exception.dart';
import 'package:aves/bird_companion/core/network/connectivity_monitor.dart';
import 'package:aves/bird_companion/core/storage/pending_operation_store.dart';
import 'package:aves/bird_companion/core/storage/local_cache.dart';
import 'package:aves/bird_companion/core/sync/pending_operation.dart';
import 'package:aves/bird_companion/core/sync/sync_coordinator.dart';

class ReviewRepositoryImpl implements ReviewRepository, RemoteReviewConflictResolver, AuthoritativeReviewWriter, SyncedReviewReceiptConsumer, AiSpeciesRestorer {
  ReviewRepositoryImpl(
    this._api,
    this._connectivity,
    this._pending,
    this._cache, [
    String Function()? cacheNamespace,
    String? Function()? deviceId,
    this._dataChanges,
    this._isDeviceConnected,
  ]) : _cacheNamespace = cacheNamespace ?? (() => 'default'),
       _deviceId = deviceId ?? (() => null);
  final ReviewApi _api;
  final ConnectivityMonitor _connectivity;
  final PendingOperationStore _pending;
  final LocalCache _cache;
  final String Function() _cacheNamespace;
  final String? Function() _deviceId;
  final AppDataChangeBus? _dataChanges;
  final bool Function()? _isDeviceConnected;
  Future<bool> _businessAvailable() async => _isDeviceConnected?.call() ?? await _connectivity.hasNetwork;
  final Map<String, UserDecision> _optimisticDecisions = {};

  void invalidateBatchVersions(Iterable<String> ids) {
    for (final id in ids) {
      final pending = _pending.readAll().any((op) => op.deviceId == _activeDeviceId && op.type == PendingOperationType.updateReview && op.remainingFileIds.contains(id));
      if (!pending) _optimisticDecisions.remove(_optimisticKey(id));
    }
  }

  @override
  Future<List<BirdGroup>> groups(String id, {String? sceneId}) async {
    final namespace = _cacheNamespace();
    final key = 'album:groups:$namespace:$id:${sceneId ?? ''}';
    try {
      final remote = await _api.groups(
        id,
        sceneId: sceneId,
      );
      _ensureNamespace(namespace);
      final items = remote.map(_withOptimisticGroup).toList(growable: false);
      await _cache.write(key, items.map((item) => item.toJson()).toList());
      return items;
    } on ApiException {
      _ensureNamespace(namespace);
      final raw = _cache.read<List<dynamic>>(key);
      if (raw == null) rethrow;
      return raw.whereType<Map>().map((item) => BirdGroup.fromJson(Map<String, dynamic>.from(item))).map(_withOptimisticGroup).toList();
    }
  }

  @override
  Future<ReviewDetail> detail(String id) async {
    final namespace = _cacheNamespace();
    final key = 'album:detail:$namespace:$id';
    try {
      final remote = await _api.detail(id);
      _ensureNamespace(namespace);
      final detail = _withOptimisticDetail(remote);
      await _cache.write(key, _detailToJson(detail));
      return detail;
    } on ApiException {
      _ensureNamespace(namespace);
      final raw = _cache.read<Map>(key);
      if (raw != null) {
        return _withOptimisticDetail(
          _detailFromJson(Map<String, dynamic>.from(raw)),
        );
      }
      final summary = _photoSummaryFromSnapshots(id);
      if (summary == null) rethrow;
      return _withOptimisticDetail(
        ReviewDetail(
          photo: PhotoDetail(summary: _withDetailPreview(summary)),
        ),
      );
    }
  }

  @override
  Future<ReviewSaveResult> save(
    UserDecision v, {
    String? projectId,
  }) async => (await saveAuthoritative(v, projectId: projectId)).result;

  @override
  Future<ReviewSaveReceipt> saveAuthoritative(
    UserDecision v, {
    String? projectId,
  }) => _saveDecision(v, projectId: projectId);

  @override
  Future<ReviewSaveReceipt> restoreAiSpecies(UserDecision current, {String? projectId}) => _saveDecision(
    UserDecision(fileId: current.fileId, keepState: current.keepState, userScore: current.userScore, userTags: current.userTags, version: current.version, updatedAt: DateTime.now()),
    projectId: projectId,
    speciesOnly: true,
  );

  Future<ReviewSaveReceipt> _saveDecision(UserDecision v, {String? projectId, bool speciesOnly = false}) async {
    final deviceId = _activeDeviceId;
    final namespace = _cacheNamespace();
    if (deviceId == null) throw StateError('没有可用于隔离修改的设备身份');
    return _pending.serializeProject(deviceId, projectId, () {
      _ensureNamespace(namespace);
      if (_activeDeviceId != deviceId) throw const SyncDeferred();
      return _saveDecisionLocked(v, projectId: projectId, speciesOnly: speciesOnly);
    });
  }

  Future<ReviewSaveReceipt> _saveDecisionLocked(UserDecision v, {String? projectId, bool speciesOnly = false}) async {
    final namespace = _cacheNamespace();
    final previous = _optimisticDecisions[_optimisticKey(v.fileId)] ?? _cachedDecision(v.fileId);
    final beforeKeepState = speciesOnly ? v.keepState : previous?.keepState ?? _cachedKeepState(v.fileId) ?? KeepState.pending;
    final sourcePatch = speciesOnly
        ? UserDecisionPatch(fileId: v.fileId, version: v.version, userSpeciesId: const PatchField.clear(), userSpecies: const PatchField.clear())
        : previous == null
        ? UserDecisionPatch.fromDecision(v)
        : UserDecisionPatch.diff(previous, v);
    final patch = UserDecisionPatch(
      fileId: sourcePatch.fileId,
      version: sourcePatch.version,
      keepState: sourcePatch.keepState,
      userScore: sourcePatch.userScore,
      userSpeciesId: sourcePatch.userSpeciesId,
      userSpecies: sourcePatch.userSpecies,
      updatedAt: sourcePatch.updatedAt,
      userTags: sourcePatch.userTags.state == PatchFieldState.value ? PatchField.value(List<String>.unmodifiable(sourcePatch.userTags.value!)) : sourcePatch.userTags,
    );
    if (patch.version == null || patch.version! < 0) {
      throw const ProtocolCompatibilityException('version', '必须是非负整数');
    }
    if (!patch.hasChanges) {
      return ReviewSaveReceipt(authoritativeDecision: previous ?? v);
    }
    final deviceId = _activeDeviceId;
    if (deviceId == null) {
      throw StateError('没有可用于隔离修改的设备身份');
    }
    final operationId = 'review-${v.fileId}-${DateTime.now().microsecondsSinceEpoch}';
    var confirmationPublished = false;
    Future<ReviewSaveReceipt> confirmedFromReceipt(PendingOperation retained) async {
      final photo = PhotoSummary.fromJson(retained.reviewReceipt!);
      final accepted = _decisionWithAuthoritativePhoto(v, photo);
      await _pending.save(retained.copyWith(status: PendingOperationStatus.failed, failureReason: '盒子已确认修改，等待更新本机缓存。'));
      if (!confirmationPublished) {
        _publishDecisionChanged(deviceId: deviceId, projectId: projectId, fileId: accepted.fileId, beforeKeepState: beforeKeepState, afterKeepState: accepted.keepState, authoritativeVersion: accepted.version, queued: false);
      }
      return ReviewSaveReceipt(authoritativeDecision: accepted, authoritativePhoto: _photoWithDecision(photo, accepted));
    }

    try {
      // Keep prior unsent fields when another edit/restore is made before the
      // existing draft has synced. A narrow online patch cannot acknowledge it.
      if (_pending.readAll().any((operation) => operation.type == PendingOperationType.updateReview && operation.deviceId == deviceId && operation.projectId == projectId && (operation.fileId ?? operation.payload['file_id']) == v.fileId)) {
        return _queue(v, patch, operationId, deviceId, '修改已合并到本机草稿，等待同步', beforeKeepState, projectId: projectId, namespace: namespace);
      }
      final online = await _businessAvailable();
      _ensureNamespace(namespace);
      if (!online) {
        return _queue(
          v,
          patch,
          operationId,
          deviceId,
          '设备离线，修改将在重新连接后同步',
          beforeKeepState,
          projectId: projectId,
          namespace: namespace,
        );
      }
      final operation = PendingOperation(
        id: operationId,
        type: PendingOperationType.updateReview,
        payload: patch.toJson(),
        createdAt: DateTime.now(),
        version: patch.version,
        deviceId: deviceId,
        projectId: projectId,
        fileId: v.fileId,
        schemaVersion: 3,
        versionScope: 'photo',
      );
      await _pending.save(operation);
      if (_pending.hasPredecessor(operation)) {
        return _queue(v, patch, operationId, deviceId, '前一项修改尚未确认，本次修改已排队', beforeKeepState, projectId: projectId, namespace: namespace);
      }
      final photo = await _sendReview(operation, namespace, patch: patch);
      _ensureNamespace(namespace);
      final accepted = _decisionWithAuthoritativePhoto(v, photo);
      await _acceptAuthoritativeDecision(accepted, strict: true);
      _publishDecisionChanged(
        deviceId: deviceId,
        projectId: projectId,
        fileId: accepted.fileId,
        beforeKeepState: beforeKeepState,
        afterKeepState: accepted.keepState,
        authoritativeVersion: accepted.version,
        queued: false,
      );
      confirmationPublished = true;
      await _pending.remove(operationId);
      return ReviewSaveReceipt(
        authoritativeDecision: accepted,
        authoritativePhoto: _photoWithDecision(photo, accepted),
      );
    } on ApiException catch (error) {
      _ensureNamespace(namespace);
      final confirmed = _pending.read(operationId);
      if (confirmed?.reviewReceipt != null) return confirmedFromReceipt(confirmed!);
      if (error.statusCode == 409) {
        _optimisticDecisions.remove(_optimisticKey(v.fileId));
        final retained = _pending.read(operationId);
        if (retained != null) await _pending.save(retained.copyWith(status: PendingOperationStatus.conflict, failureReason: '盒子端已有更新，请核对后重新确认本机修改。'));
        return ReviewSaveReceipt(
          result: ReviewSaveResult(
            conflict: true,
            message: error.message,
          ),
        );
      }
      if (error.statusCode == 401 || error.statusCode == 403) rethrow;
      if (error.statusCode != null && !error.retryable) rethrow;
      return _queue(
        v,
        patch,
        operationId,
        deviceId,
        '暂时无法连接盒子，修改已保存在本机',
        beforeKeepState,
        projectId: projectId,
        namespace: namespace,
      );
    } on SyncDeferred {
      return _queue(v, patch, operationId, deviceId, '业务连接尚未确认，修改已保存在本机等待同步', beforeKeepState, projectId: projectId, namespace: namespace);
    } catch (_) {
      _ensureNamespace(namespace);
      final retained = _pending.read(operationId);
      if (retained?.reviewReceipt != null) {
        return confirmedFromReceipt(retained!);
      }
      if (retained?.requestSent == true) {
        return _queue(v, patch, operationId, deviceId, '盒子尚未返回可确认的结果，原请求已保留等待核对', beforeKeepState, projectId: projectId, namespace: namespace);
      }
      rethrow;
    }
  }

  Future<PhotoSummary> _sendReview(PendingOperation operation, String namespace, {UserDecisionPatch? patch}) async {
    final generation = _api.sessionGeneration;
    Future<void> check() async {
      _ensureNamespace(namespace);
      if (_activeDeviceId != operation.deviceId || _api.sessionGeneration != generation || !await _businessAvailable()) throw const SyncDeferred();
      _ensureNamespace(namespace);
      if (_api.sessionGeneration != generation || _activeDeviceId != operation.deviceId) throw const SyncDeferred();
    }

    await check();
    final fileId = operation.fileId ?? operation.payload['file_id']?.toString();
    if (fileId == null || fileId.isEmpty) throw const PendingOperationConflict('离线审阅缺少照片身份');
    PhotoSummary photo;
    if (operation.reviewReceipt != null) {
      photo = PhotoSummary.fromJson(operation.reviewReceipt!);
    } else {
      if (!operation.requestSent && operation.projectId != null && _api.hasConfiguredSession) {
        final projectVersion = await _api.projectVersion(operation.projectId!);
        await check();
        operation = operation.copyWith(projectVersionBefore: projectVersion);
      }
      operation = operation.copyWith(requestSent: true);
      await _pending.save(operation);
      await check();
      photo = patch == null
          ? await _api.savePayloadWithPhoto(fileId, {
              for (final entry in operation.payload.entries)
                if (_decisionWireFields.contains(entry.key) || entry.key == 'version') entry.key: entry.value,
            }, idempotencyKey: operation.id)
          : await _api.saveWithPhoto(patch, idempotencyKey: operation.id);
      operation = operation.copyWith(reviewReceipt: photo.toJson());
      await _pending.save(operation);
    }
    if (photo.id != fileId || photo.version == null || photo.version! < (operation.version ?? 0)) throw const ProtocolCompatibilityException('decision_receipt', '回执与原照片或版本不一致');
    if (operation.projectId != null && operation.projectVersionBefore != null) {
      await check();
      if (operation.confirmedProjectVersion == null) {
        final current = await _api.projectVersion(operation.projectId!);
        await check();
        if (current == operation.projectVersionBefore! + 1 && photo.version == (operation.version ?? -1) + 1) {
          operation = operation.copyWith(confirmedProjectVersion: current);
          await _pending.save(operation);
        }
      }
      if (operation.confirmedProjectVersion == operation.projectVersionBefore! + 1) {
        for (final pending in _pending.readAll()) {
          if (pending.isProjectVersionBatch &&
              pending.deviceId == operation.deviceId &&
              pending.projectId == operation.projectId &&
              !pending.requestSent &&
              pending.batchReceipt == null &&
              pending.status != PendingOperationStatus.conflict &&
              pending.version == operation.projectVersionBefore &&
              !pending.createdAt.isBefore(operation.createdAt)) {
            await _pending.save(pending.copyWith(version: operation.confirmedProjectVersion, payload: {...pending.payload, 'version': operation.confirmedProjectVersion}));
          }
        }
      }
    }
    // Acknowledged photo CAS can advance only our later unsent edits of that
    // same photo; a photo version is never used as a project version.
    for (final pending in _pending.readAll()) {
      if (pending.id != operation.id &&
          pending.type == PendingOperationType.updateReview &&
          pending.deviceId == operation.deviceId &&
          pending.projectId == operation.projectId &&
          pending.fileId == fileId &&
          !pending.requestSent &&
          pending.reviewReceipt == null &&
          pending.status != PendingOperationStatus.conflict &&
          pending.version == operation.version &&
          !pending.createdAt.isBefore(operation.createdAt)) {
        await _pending.save(pending.copyWith(version: photo.version, payload: {...pending.payload, 'version': photo.version}));
      }
    }
    await check();
    return photo;
  }

  Future<void> replayReview(PendingOperation snapshot) async {
    final deviceId = snapshot.deviceId;
    if (deviceId == null) throw const PendingOperationConflict('离线审阅缺少盒子身份');
    final namespace = _cacheNamespace();
    await _pending.serializeProject(deviceId, snapshot.projectId, () async {
      final generation = _api.sessionGeneration;
      final operation = _pending.read(snapshot.id);
      if (operation == null) return;
      if (_pending.hasPredecessor(operation)) throw const SyncDeferred();
      if (operation.status == PendingOperationStatus.conflict) throw PendingOperationConflict(operation.failureReason ?? '请核对本机修改');
      final photo = await _sendReview(operation, namespace);
      final detail = operation.reviewReceipt == null ? null : await _api.detail(photo.id);
      final current = detail?.photo.summary ?? photo;
      _ensureNamespace(namespace);
      if (_activeDeviceId != deviceId || _api.sessionGeneration != generation || !await _businessAvailable()) throw const SyncDeferred();
      await acceptSyncedPhoto(current, operation: operation, authoritativeDecision: detail?.decision, strict: true);
      await _pending.remove(operation.id);
    });
  }

  Future<ReviewSaveReceipt> _queue(
    UserDecision value,
    UserDecisionPatch patch,
    String operationId,
    String deviceId,
    String message,
    KeepState beforeKeepState, {
    String? projectId,
    required String namespace,
  }) async {
    _ensureNamespace(namespace);
    final matching = _pending
        .readAll()
        .where((operation) {
          return operation.type == PendingOperationType.updateReview && operation.deviceId == deviceId && operation.projectId == projectId && (operation.fileId ?? operation.payload['file_id']?.toString()) == value.fileId;
        })
        .toList(growable: false);
    if (matching.any(
      (operation) => operation.status == PendingOperationStatus.conflict,
    )) {
      throw StateError('该照片存在待处理的同步冲突');
    }
    final retained = _pending.read(operationId);
    final existing = matching.where((item) => !item.requestSent && item.reviewReceipt == null).lastOrNull;
    final payload = <String, dynamic>{
      if (existing != null)
        for (final entry in existing.payload.entries)
          if (_decisionWireFields.contains(entry.key)) entry.key: entry.value,
      ...patch.toJson(),
    };
    final baseVersion = existing == null
        ? patch.version!
        : ProtocolValidation.optionalNonNegativeInt(
                existing.payload,
                'version',
              ) ??
              patch.version!;
    payload['version'] = baseVersion;
    final operation = retained?.requestSent == true || retained?.reviewReceipt != null
        ? retained!
        : PendingOperation(
            id: existing?.id ?? operationId,
            type: PendingOperationType.updateReview,
            payload: payload,
            createdAt: existing?.createdAt ?? DateTime.now(),
            version: baseVersion,
            deviceId: deviceId,
            projectId: projectId,
            fileId: value.fileId,
            schemaVersion: 3,
            versionScope: 'photo',
          );
    await _pending.save(
      operation,
      supersedes: (existing) =>
          !existing.requestSent &&
          existing.reviewReceipt == null &&
          existing.type == PendingOperationType.updateReview &&
          existing.deviceId == operation.deviceId &&
          existing.projectId == operation.projectId &&
          (existing.fileId ?? existing.payload['file_id']?.toString()) == value.fileId,
    );
    _ensureNamespace(namespace);
    _optimisticDecisions[_optimisticKey(value.fileId)] = value;
    await _updateCachedDecisionSafely(value);
    _publishDecisionChanged(
      deviceId: deviceId,
      projectId: projectId,
      fileId: value.fileId,
      beforeKeepState: beforeKeepState,
      afterKeepState: value.keepState,
      authoritativeVersion: null,
      queued: true,
    );
    return ReviewSaveReceipt(
      result: ReviewSaveResult(queued: true, message: message),
      authoritativeDecision: value,
    );
  }

  @override
  Future<void> acceptSyncedPhoto(PhotoSummary photo, {PendingOperation? operation, UserDecision? authoritativeDecision, bool strict = false}) async {
    final previous = _optimisticDecisions[_optimisticKey(photo.id)] ?? _cachedDecision(photo.id);
    final beforeKeepState = previous?.keepState ?? _cachedKeepState(photo.id) ?? KeepStateWireValue.fromWire(photo.keepState);
    final pendingOperation = _pending.readAll().where((operation) {
      return operation.type == PendingOperationType.updateReview && operation.deviceId == _activeDeviceId && (operation.fileId ?? operation.payload['file_id']?.toString()) == photo.id;
    }).lastOrNull;
    final desired = operation != null
        ? UserDecision.fromJson({...?previous?.toJson(), ...operation.payload, 'file_id': photo.id})
        : previous ??
              UserDecision(
                fileId: photo.id,
                keepState: KeepStateWireValue.fromWire(photo.keepState),
                userTags: photo.userTags,
                version: photo.version,
              );
    final accepted = _decisionWithAuthoritativePhoto(authoritativeDecision ?? desired, photo);
    await _acceptAuthoritativeDecision(accepted, strict: strict);
    final next = operation == null
        ? null
        : _pending
              .readAll()
              .where(
                (item) =>
                    item.id != operation.id &&
                    item.type == PendingOperationType.updateReview &&
                    item.deviceId == operation.deviceId &&
                    item.projectId == operation.projectId &&
                    item.fileId == photo.id &&
                    item.status != PendingOperationStatus.conflict,
              )
              .lastOrNull;
    final projected = next == null ? accepted : UserDecision.fromJson({...accepted.toJson(), ...next.payload, 'file_id': photo.id});
    if (next != null) {
      _optimisticDecisions[_optimisticKey(photo.id)] = projected;
      if (strict) {
        await _updateCachedDecision(projected);
      } else {
        await _updateCachedDecisionSafely(projected);
      }
    }
    final eventDeviceId = operation?.deviceId ?? pendingOperation?.deviceId ?? _activeDeviceId;
    if (eventDeviceId != null) {
      _publishDecisionChanged(
        deviceId: eventDeviceId,
        projectId: operation?.projectId ?? pendingOperation?.projectId,
        fileId: accepted.fileId,
        beforeKeepState: beforeKeepState,
        afterKeepState: projected.keepState,
        authoritativeVersion: next == null ? accepted.version : null,
        queued: next != null,
      );
    }
  }

  void _publishDecisionChanged({
    required String deviceId,
    required String? projectId,
    required String fileId,
    required KeepState beforeKeepState,
    required KeepState afterKeepState,
    required int? authoritativeVersion,
    required bool queued,
  }) {
    _dataChanges?.publishChange(
      ReviewDecisionChanged(
        deviceId: deviceId,
        projectId: projectId,
        fileId: fileId,
        beforeKeepState: beforeKeepState,
        afterKeepState: afterKeepState,
        authoritativeVersion: authoritativeVersion,
        queued: queued,
      ),
    );
  }

  Future<void> _acceptAuthoritativeDecision(UserDecision value, {bool strict = false}) async {
    _optimisticDecisions[_optimisticKey(value.fileId)] = value;
    if (strict) {
      await _updateCachedDecision(value);
    } else {
      await _updateCachedDecisionSafely(value);
    }
  }

  UserDecision _decisionWithAuthoritativePhoto(
    UserDecision desired,
    PhotoSummary photo,
  ) {
    final version = photo.version;
    if (version == null) {
      throw const ProtocolCompatibilityException(
        'version',
        '保存响应必须包含权威版本',
      );
    }
    if (photo.id != desired.fileId) {
      throw const ProtocolCompatibilityException(
        'file_id',
        '保存响应与本机草稿不一致',
      );
    }
    return UserDecision(
      fileId: desired.fileId,
      keepState: photo.keepState == null ? desired.keepState : KeepStateWireValue.fromWire(photo.keepState),
      userScore: desired.userScore,
      userSpeciesId: desired.userSpeciesId,
      userSpecies: desired.userSpecies,
      userTags: photo.userTags,
      updatedAt: desired.updatedAt,
      version: version,
    );
  }

  PhotoSummary _photoWithDecision(
    PhotoSummary photo,
    UserDecision decision,
  ) => PhotoSummary.fromJson(
    mergeReviewDecisionIntoPhotoJson(photo.toJson(), decision),
  );

  UserDecision? _cachedDecision(String fileId) {
    final raw = _cache.read<Map>(
      'album:detail:${_cacheNamespace()}:$fileId',
    );
    final decision = raw?['decision'];
    if (decision is! Map) return null;
    return UserDecision.fromJson(
      Map<String, dynamic>.from(decision),
    );
  }

  KeepState? _cachedKeepState(String fileId) {
    final namespace = _cacheNamespace();
    final detail = _cache.read<Map>('album:detail:$namespace:$fileId');
    final detailFile = detail?['file'];
    final detailState = _keepStateFromMap(
      detailFile is Map ? detailFile : detail,
    );
    if (detailState != null) return detailState;

    for (final key in _cache.keysWithPrefix('album:photos:$namespace:')) {
      final raw = _cache.read<Map>(key);
      for (final item in raw?['items'] as List? ?? const []) {
        if (item is! Map || item['file_id']?.toString() != fileId) continue;
        final state = _keepStateFromMap(item);
        if (state != null) return state;
      }
    }

    for (final key in _cache.keysWithPrefix('album:groups:$namespace:')) {
      final groups = _cache.read<Object?>(key);
      if (groups is! List) continue;
      for (final group in groups.whereType<Map>()) {
        for (final item in group['members'] as List? ?? const []) {
          if (item is! Map || item['file_id']?.toString() != fileId) continue;
          final state = _keepStateFromMap(item);
          if (state != null) return state;
        }
      }
    }
    return null;
  }

  KeepState? _keepStateFromMap(Map<dynamic, dynamic>? value) {
    if (value == null || !value.containsKey('keep_state')) return null;
    return KeepStateWireValue.fromWire(value['keep_state']?.toString());
  }

  Future<void> _updateCachedDecisionSafely(UserDecision value) async {
    try {
      await _updateCachedDecision(value);
    } catch (_) {
      // The save/queue has already succeeded. Cache repair is best-effort and
      // must not turn a valid review action into a visible failure.
    }
  }

  Future<void> _updateCachedDecision(UserDecision value) async {
    final namespace = _cacheNamespace();
    final detailKey = 'album:detail:$namespace:${value.fileId}';
    final cachedDetail = _cache.read<Map>(detailKey);
    if (cachedDetail != null) {
      final detail = Map<String, dynamic>.from(cachedDetail);
      final rawFile = detail['file'] is Map ? Map<String, dynamic>.from(detail['file'] as Map) : Map<String, dynamic>.from(detail);
      final oldDecision = detail['decision'];
      if (detail['_app_review_projection_version'] != 2 && oldDecision is Map && (oldDecision['user_species'] != null || oldDecision['user_species_id'] != null) && rawFile['recognition'] is Map) {
        rawFile['recognition'] = {...Map<String, dynamic>.from(rawFile['recognition'] as Map), '_app_original_verified': false};
      }
      detail['file'] = mergeReviewDecisionIntoPhotoJson(rawFile, value);
      detail['_app_review_projection_version'] = 2;
      detail['decision'] = value.toJson();
      await _cache.write(detailKey, detail);
    }

    final photoPrefix = 'album:photos:$namespace:';
    for (final key in _cache.keysWithPrefix(photoPrefix)) {
      final raw = _cache.read<Map>(key);
      if (raw == null) continue;
      var changed = false;
      final items = (raw['items'] as List? ?? const [])
          .map((item) {
            if (item is! Map || item['file_id']?.toString() != value.fileId) {
              return item;
            }
            changed = true;
            return mergeReviewDecisionIntoPhotoJson(item, value);
          })
          .toList(growable: false);
      if (changed) {
        await _cache.write(key, {
          ...Map<String, dynamic>.from(raw),
          'items': items,
          'cached_at': DateTime.now().toUtc().toIso8601String(),
        });
      }
    }

    final groupPrefix = 'album:groups:$namespace:';
    for (final key in _cache.keysWithPrefix(groupPrefix)) {
      final raw = _cache.read<Object?>(key);
      if (raw is! List) continue;
      var changed = false;
      final groups = raw
          .map((groupValue) {
            if (groupValue is! Map) return groupValue;
            final group = Map<String, dynamic>.from(groupValue);
            final members = (group['members'] as List? ?? const [])
                .map((item) {
                  if (item is! Map || item['file_id']?.toString() != value.fileId) {
                    return item;
                  }
                  changed = true;
                  return mergeReviewDecisionIntoPhotoJson(item, value);
                })
                .toList(growable: false);
            return {...group, 'members': members};
          })
          .toList(growable: false);
      if (changed) await _cache.write(key, groups);
    }
  }

  @override
  Future<void> acceptRemoteDecision(
    String fileId, {
    String? projectId,
  }) async {
    final remote = await _api.detail(fileId);
    _optimisticDecisions.remove(_optimisticKey(fileId));
    await _removeQueuedReviewOperations(fileId, projectId: projectId);
    await _cache.write(
      'album:detail:${_cacheNamespace()}:$fileId',
      _detailToJson(remote),
    );
    await _replaceCachedPhotoWithRemote(remote);
  }

  Future<void> _replaceCachedPhotoWithRemote(ReviewDetail detail) async {
    final namespace = _cacheNamespace();
    final summary = detail.decision == null
        ? detail.photo.summary.toJson()
        : mergeReviewDecisionIntoPhotoJson(
            detail.photo.summary.toJson(),
            detail.decision!,
          );
    final fileId = detail.photo.summary.id;

    for (final key in _cache.keysWithPrefix('album:photos:$namespace:')) {
      final raw = _cache.read<Map>(key);
      if (raw == null) continue;
      var changed = false;
      final items = (raw['items'] as List? ?? const [])
          .map((item) {
            if (item is! Map || item['file_id']?.toString() != fileId) {
              return item;
            }
            changed = true;
            return summary;
          })
          .toList(growable: false);
      if (changed) {
        await _cache.write(key, {
          ...Map<String, dynamic>.from(raw),
          'items': items,
          'cached_at': DateTime.now().toUtc().toIso8601String(),
        });
      }
    }

    for (final key in _cache.keysWithPrefix(
      'album:groups:$namespace:',
    )) {
      final raw = _cache.read<Object?>(key);
      if (raw is! List) continue;
      var changed = false;
      final groups = raw
          .map((groupValue) {
            if (groupValue is! Map) return groupValue;
            final group = Map<String, dynamic>.from(groupValue);
            final members = (group['members'] as List? ?? const [])
                .map((item) {
                  if (item is! Map || item['file_id']?.toString() != fileId) {
                    return item;
                  }
                  changed = true;
                  return summary;
                })
                .toList(growable: false);
            return {...group, 'members': members};
          })
          .toList(growable: false);
      if (changed) await _cache.write(key, groups);
    }
  }

  String? get _activeDeviceId {
    final value = _deviceId()?.trim();
    return value == null || value.isEmpty ? null : value;
  }

  Future<void> _removeQueuedReviewOperations(
    String fileId, {
    String? projectId,
  }) {
    final deviceId = _activeDeviceId;
    return _pending.removeWhere(
      (operation) =>
          operation.type == PendingOperationType.updateReview && operation.deviceId == deviceId && (projectId == null || operation.projectId == projectId) && (operation.fileId ?? operation.payload['file_id']?.toString()) == fileId,
    );
  }

  String _optimisticKey(String fileId) => '${_cacheNamespace()}:$fileId';

  void _ensureNamespace(String namespace) {
    if (_cacheNamespace() != namespace) throw StateError('设备已切换，请在当前设备重新读取后操作');
  }

  UserDecision? _optimisticDecisionFor(PhotoSummary photo) {
    final key = _optimisticKey(photo.id);
    final decision = _optimisticDecisions[key] ?? _cachedDecision(photo.id);
    if (decision == null) return null;
    final remoteVersion = photo.version;
    final localVersion = decision.version;
    if (remoteVersion != null && localVersion != null && remoteVersion >= localVersion) {
      // A later batch edit (or another client) supersedes an acknowledged save.
      // Keep unsynced local drafts so their conflict can still be resolved.
      final hasPending = _pending.readAll().any(
        (operation) =>
            operation.type == PendingOperationType.updateReview && operation.status != PendingOperationStatus.conflict && operation.deviceId == _activeDeviceId && (operation.fileId ?? operation.payload['file_id']?.toString()) == photo.id,
      );
      if (!hasPending) {
        _optimisticDecisions.remove(key);
        return null;
      }
    }
    return decision;
  }

  BirdGroup _withOptimisticGroup(BirdGroup group) => group.copyWith(
    members: group.members
        .map((photo) {
          final decision = _optimisticDecisionFor(photo);
          if (decision != null) return PhotoSummary.fromJson(mergeReviewDecisionIntoPhotoJson(photo.toJson(), decision));
          final acknowledged = _cachedDecision(photo.id);
          if (acknowledged == null || acknowledged.version != photo.version) return photo;
          // Same-version server tags/keep state stay authoritative; only the
          // separately cached species projection is missing from group rows.
          final human = (acknowledged.userSpecies?.trim().isNotEmpty ?? false) || (acknowledged.userSpeciesId?.trim().isNotEmpty ?? false);
          return PhotoSummary.fromJson({
            ...photo.toJson(),
            'user_species_id': acknowledged.userSpeciesId,
            'user_species': acknowledged.userSpecies,
            if (human) 'species_source': 'human',
          });
        })
        .toList(growable: false),
  );

  ReviewDetail _withOptimisticDetail(ReviewDetail detail) {
    final decision = _optimisticDecisionFor(detail.photo.summary);
    if (decision == null) return detail;
    final photo = detail.photo;
    return ReviewDetail(
      photo: PhotoDetail(
        summary: PhotoSummary.fromJson(
          mergeReviewDecisionIntoPhotoJson(
            photo.summary.toJson(),
            decision,
          ),
        ),
        subjects: photo.subjects,
        tags: photo.tags,
        exif: photo.exif,
      ),
      decision: decision,
      history: detail.history,
    );
  }

  Map<String, dynamic> _detailToJson(ReviewDetail detail) => {
    ...detail.photo.toJson(),
    '_app_review_projection_version': 2,
    if (detail.decision != null) 'decision': detail.decision!.toJson(),
    'history': detail.history.map((item) => item.toJson()).toList(),
  };

  ReviewDetail _detailFromJson(Map<String, dynamic> json) {
    final file = json['file'] is Map ? Map<String, dynamic>.from(json['file'] as Map) : json;
    final oldDecision = json['decision'];
    if (json['_app_review_projection_version'] != 2 && oldDecision is Map && (oldDecision['user_species'] != null || oldDecision['user_species_id'] != null) && file['recognition'] is Map) {
      // Earlier caches may have replaced the original AI candidates. They
      // cannot be reconstructed offline, so do not present them as verified AI.
      file['recognition'] = {...Map<String, dynamic>.from(file['recognition'] as Map), '_app_original_verified': false};
    }
    return ReviewDetail(
      photo: PhotoDetail(
        summary: PhotoSummary.fromJson(file),
        subjects: (json['subjects'] as List? ?? const []).whereType<Map>().map((item) => SubjectBox.fromJson(Map<String, dynamic>.from(item))).toList(),
        tags: (json['tags'] as List? ?? const []).whereType<Map>().map((item) => BirdTag.fromJson(Map<String, dynamic>.from(item))).toList(),
        exif: json['exif'] is Map ? Map<String, dynamic>.from(json['exif'] as Map) : const {},
      ),
      decision: json['decision'] is Map ? UserDecision.fromJson(Map<String, dynamic>.from(json['decision'] as Map)) : null,
      history: (json['history'] as List? ?? const []).whereType<Map>().map((item) => VersionHistory.fromJson(Map<String, dynamic>.from(item))).toList(),
    );
  }

  PhotoSummary? _photoSummaryFromSnapshots(String fileId) {
    final prefix = 'album:photos:${_cacheNamespace()}:';
    for (final key in _cache.keysWithPrefix(prefix)) {
      final raw = _cache.read<Map>(key);
      if (raw == null) continue;
      for (final item in raw['items'] as List? ?? const []) {
        if (item is! Map || item['file_id']?.toString() != fileId) continue;
        return PhotoSummary.fromJson(Map<String, dynamic>.from(item));
      }
    }
    return null;
  }

  PhotoSummary _withDetailPreview(PhotoSummary summary) {
    final preview = summary.preview;
    if (preview.previewUri != null || preview.thumbnailUri == null) return summary;
    return PhotoSummary(
      id: summary.id,
      filename: summary.filename,
      format: summary.format,
      preview: PreviewRef(
        thumbnailUri: preview.thumbnailUri,
        previewUri: preview.thumbnailUri,
        width: preview.width,
        height: preview.height,
        thumbnailStatus: preview.thumbnailStatus,
        previewStatus: preview.thumbnailStatus,
      ),
      analysisState: summary.analysisState,
      recognition: summary.recognition,
      rating: summary.rating,
      groupId: summary.groupId,
      sceneId: summary.sceneId,
      keepState: summary.keepState,
      clarityState: summary.clarityState,
      isRecommended: summary.isRecommended,
      userTags: summary.userTags,
      capturedAt: summary.capturedAt,
      version: summary.version,
      userSpeciesId: summary.userSpeciesId,
      userSpecies: summary.userSpecies,
      speciesSource: summary.speciesSource,
    );
  }
}

const _decisionWireFields = <String>{
  'version',
  'keep_state',
  'user_score',
  'user_species_id',
  'user_species',
  'user_tags',
};

Map<String, dynamic> mergeReviewDecisionIntoPhotoJson(
  Map<dynamic, dynamic> source,
  UserDecision decision,
) {
  final photo = Map<String, dynamic>.from(source);
  photo['keep_state'] = decision.keepState.wireValue;
  photo['user_tags'] = decision.userTags;
  if (decision.version != null) photo['version'] = decision.version;

  if (decision.userScore != null) {
    final rating = photo['rating'] is Map ? Map<String, dynamic>.from(photo['rating'] as Map) : <String, dynamic>{};
    rating['total_score'] = decision.userScore;
    photo['rating'] = rating;
  }

  // Manual fields are a separate projection. Never synthesize AI candidates,
  // probabilities, verdicts, or confidence flags from a human decision.
  photo['user_species_id'] = decision.userSpeciesId;
  photo['user_species'] = decision.userSpecies?.trim();
  // 后端 P6：来源跟着人工字段一起走。否则缓存里的照片决定后仍显示「AI 建议」。
  final hasManualSpecies = (decision.userSpecies?.trim().isNotEmpty ?? false) || (decision.userSpeciesId?.trim().isNotEmpty ?? false);
  photo['species_source'] = hasManualSpecies ? 'human' : (photo['recognition'] is Map ? 'ai' : 'none');

  return photo;
}
