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

class ReviewRepositoryImpl implements ReviewRepository, RemoteReviewConflictResolver, AuthoritativeReviewWriter, SyncedReviewReceiptConsumer, AiSpeciesRestorer {
  ReviewRepositoryImpl(
    this._api,
    this._connectivity,
    this._pending,
    this._cache, [
    String Function()? cacheNamespace,
    String? Function()? deviceId,
    this._dataChanges,
  ]) : _cacheNamespace = cacheNamespace ?? (() => 'default'),
       _deviceId = deviceId ?? (() => null);
  final ReviewApi _api;
  final ConnectivityMonitor _connectivity;
  final PendingOperationStore _pending;
  final LocalCache _cache;
  final String Function() _cacheNamespace;
  final String? Function() _deviceId;
  final AppDataChangeBus? _dataChanges;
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
    final namespace = _cacheNamespace();
    final previous = _optimisticDecisions[_optimisticKey(v.fileId)] ?? _cachedDecision(v.fileId);
    final beforeKeepState = speciesOnly ? v.keepState : previous?.keepState ?? _cachedKeepState(v.fileId) ?? KeepState.pending;
    final patch = speciesOnly
        ? UserDecisionPatch(fileId: v.fileId, version: v.version, userSpeciesId: const PatchField.clear(), userSpecies: const PatchField.clear())
        : previous == null
        ? UserDecisionPatch.fromDecision(v)
        : UserDecisionPatch.diff(previous, v);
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
    try {
      // Keep prior unsent fields when another edit/restore is made before the
      // existing draft has synced. A narrow online patch cannot acknowledge it.
      if (_pending.readAll().any((operation) => operation.type == PendingOperationType.updateReview && operation.deviceId == deviceId && operation.projectId == projectId && (operation.fileId ?? operation.payload['file_id']) == v.fileId)) {
        return _queue(v, patch, operationId, deviceId, '修改已合并到本机草稿，等待同步', beforeKeepState, projectId: projectId, namespace: namespace);
      }
      final online = await _connectivity.hasNetwork;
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
      final photo = await _api.saveWithPhoto(
        patch,
        idempotencyKey: operationId,
      );
      _ensureNamespace(namespace);
      final accepted = _decisionWithAuthoritativePhoto(v, photo);
      await _removeQueuedReviewOperationsSafely(
        v.fileId,
        projectId: projectId,
      );
      _ensureNamespace(namespace);
      await _acceptAuthoritativeDecision(accepted);
      _publishDecisionChanged(
        deviceId: deviceId,
        projectId: projectId,
        fileId: accepted.fileId,
        beforeKeepState: beforeKeepState,
        afterKeepState: accepted.keepState,
        authoritativeVersion: accepted.version,
        queued: false,
      );
      return ReviewSaveReceipt(
        authoritativeDecision: accepted,
        authoritativePhoto: _photoWithDecision(photo, accepted),
      );
    } on ApiException catch (error) {
      _ensureNamespace(namespace);
      if (error.statusCode == 409) {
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
    }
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
    final existing = matching.lastOrNull;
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
    final operation = PendingOperation(
      id: operationId,
      type: PendingOperationType.updateReview,
      payload: payload,
      createdAt: DateTime.now(),
      version: baseVersion,
      deviceId: deviceId,
      projectId: projectId,
      fileId: value.fileId,
    );
    await _pending.save(
      operation,
      supersedes: (existing) =>
          existing.type == PendingOperationType.updateReview && existing.deviceId == operation.deviceId && existing.projectId == operation.projectId && (existing.fileId ?? existing.payload['file_id']?.toString()) == value.fileId,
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
  Future<void> acceptSyncedPhoto(PhotoSummary photo) async {
    final previous = _optimisticDecisions[_optimisticKey(photo.id)] ?? _cachedDecision(photo.id);
    final beforeKeepState = previous?.keepState ?? _cachedKeepState(photo.id) ?? KeepStateWireValue.fromWire(photo.keepState);
    final pendingOperation = _pending.readAll().where((operation) {
      return operation.type == PendingOperationType.updateReview && operation.deviceId == _activeDeviceId && (operation.fileId ?? operation.payload['file_id']?.toString()) == photo.id;
    }).lastOrNull;
    final desired =
        previous ??
        UserDecision(
          fileId: photo.id,
          keepState: KeepStateWireValue.fromWire(photo.keepState),
          userTags: photo.userTags,
          version: photo.version,
        );
    final accepted = _decisionWithAuthoritativePhoto(desired, photo);
    await _acceptAuthoritativeDecision(accepted);
    final eventDeviceId = pendingOperation?.deviceId ?? _activeDeviceId;
    if (eventDeviceId != null) {
      _publishDecisionChanged(
        deviceId: eventDeviceId,
        projectId: pendingOperation?.projectId,
        fileId: accepted.fileId,
        beforeKeepState: beforeKeepState,
        afterKeepState: accepted.keepState,
        authoritativeVersion: accepted.version,
        queued: false,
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

  Future<void> _acceptAuthoritativeDecision(UserDecision value) async {
    _optimisticDecisions[_optimisticKey(value.fileId)] = value;
    await _updateCachedDecisionSafely(value);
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

  Future<void> _removeQueuedReviewOperationsSafely(
    String fileId, {
    String? projectId,
  }) async {
    try {
      await _removeQueuedReviewOperations(fileId, projectId: projectId);
    } catch (_) {
      // The box has already accepted the latest decision. A stale local queue
      // entry can be surfaced in diagnostics instead of failing the save.
    }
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
      final hasPending = _pending.readAll().any((operation) => operation.type == PendingOperationType.updateReview && operation.deviceId == _activeDeviceId && (operation.fileId ?? operation.payload['file_id']?.toString()) == photo.id);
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
