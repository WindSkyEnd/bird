import 'dart:async';

import 'package:aves/bird_companion/core/storage/local_cache.dart';
import 'package:aves/bird_companion/core/storage/cache_schema_migrator.dart';
import 'package:aves/bird_companion/core/sync/pending_operation.dart';

typedef _ReadPendingValue = Object? Function(String key);
typedef _WritePendingValue =
    Future<void> Function(
      String key,
      Object? value,
    );

class PendingOperationStore {
  PendingOperationStore(LocalCache cache)
    : this._(
        (key) => cache.read<Object?>(key),
        cache.write,
      );

  PendingOperationStore._(this._read, this._write);

  factory PendingOperationStore.memory() {
    final values = <String, Object?>{};
    return PendingOperationStore._(
      (key) => values[key],
      (key, value) async => values[key] = value,
    );
  }

  static const _key = CacheSchemaMigrator.pendingOperationsKey;
  static const _legacyKey = CacheSchemaMigrator.legacyPendingOperationsKey;
  final _ReadPendingValue _read;
  final _WritePendingValue _write;
  Future<void> _mutationTail = Future.value();
  final _projectWrites = <(String, String?), Future<void>>{};
  final StreamController<List<PendingOperation>> _changes = StreamController<List<PendingOperation>>.broadcast();

  Stream<List<PendingOperation>> get changes => _changes.stream;

  List<PendingOperation> readAll() {
    final raw = _read(_key) ?? _read(_legacyKey);
    final values = raw is List ? raw : const [];
    final operations = values
        .whereType<Map>()
        .map(
          (value) => PendingOperation.fromJson(
            Map<String, dynamic>.from(value),
          ),
        )
        .toList();
    // Keep durable insertion order when two intents share a clock tick.
    return (operations.indexed.toList()..sort((a, b) {
          final order = a.$2.createdAt.compareTo(b.$2.createdAt);
          return order == 0 ? a.$1.compareTo(b.$1) : order;
        }))
        .map((entry) => entry.$2)
        .toList();
  }

  Future<T> serializeProject<T>(String deviceId, String? projectId, Future<T> Function() action) async {
    final scope = (deviceId, projectId);
    final result = (_projectWrites[scope] ?? Future<void>.value()).then((_) => action());
    final tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    _projectWrites[scope] = tail;
    try {
      return await result;
    } finally {
      if (identical(_projectWrites[scope], tail)) unawaited(_projectWrites.remove(scope));
    }
  }

  bool hasPredecessor(PendingOperation operation) => readAll()
      .takeWhile((item) => item.id != operation.id)
      .any((item) => item.deviceId == operation.deviceId && item.projectId == operation.projectId && item.reviewReceipt == null && !(item.batchReceipt != null && item.remainingFileIds.isEmpty));

  PendingOperation? read(String id) => readAll().where((operation) => operation.id == id).firstOrNull;

  Future<void> save(
    PendingOperation operation, {
    bool Function(PendingOperation existing)? supersedes,
  }) => _mutate(() async {
    final existing = readAll();
    final all = <PendingOperation>[];
    var replaced = false;
    for (final item in existing) {
      if (item.id == operation.id) {
        all.add(operation);
        replaced = true;
      } else if (!(supersedes?.call(item) ?? false)) {
        all.add(item);
      }
    }
    if (!replaced) all.add(operation);
    await _writeAll(all);
  });

  Future<void> remove(String id) => removeWhere((operation) => operation.id == id);

  Future<void> removeWhere(
    bool Function(PendingOperation operation) test,
  ) => _mutate(
    () => _writeAll(readAll().where((item) => !test(item)).toList()),
  );

  Future<void> _writeAll(List<PendingOperation> operations) async {
    await _write(_key, operations.map((item) => item.toJson()).toList());
    if (!_changes.isClosed) {
      _changes.add(List<PendingOperation>.unmodifiable(operations));
    }
  }

  Future<void> _mutate(Future<void> Function() action) {
    final result = _mutationTail.then((_) => action());
    _mutationTail = result.then<void>(
      (_) {},
      onError: (_, _) {},
    );
    return result;
  }

  Future<void> dispose() => _changes.close();
}
