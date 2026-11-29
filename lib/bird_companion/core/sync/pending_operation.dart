import 'package:equatable/equatable.dart';

enum PendingOperationType { updateReview, batchReview, controlJob, createCopyJob }

enum PendingOperationStatus { pending, syncing, failed, conflict }

enum PendingOperationDelivery { unsent, resultUnknown, confirmed, conflict }

class PendingOperation extends Equatable {
  const PendingOperation({
    required this.id,
    required this.type,
    required this.payload,
    required this.createdAt,
    this.version,
    this.retryCount = 0,
    this.source = 'app',
    this.deviceId,
    this.projectId,
    this.fileId,
    this.status = PendingOperationStatus.pending,
    this.failureReason,
    this.schemaVersion = 0,
    this.versionScope,
    this.requestSent = false,
    this.batchReceipt,
    this.reviewReceipt,
    this.projectVersionBefore,
    this.confirmedProjectVersion,
    this.receiptApplied = false,
  });

  final String id;
  final PendingOperationType type;
  final Map<String, dynamic> payload;
  final DateTime createdAt;
  final int? version;
  final int retryCount;
  final String source;
  final String? deviceId;
  final String? projectId;
  final String? fileId;
  final PendingOperationStatus status;
  final String? failureReason;
  final int schemaVersion;
  final String? versionScope;
  final bool requestSent;
  final Map<String, dynamic>? batchReceipt;
  final Map<String, dynamic>? reviewReceipt;
  final int? projectVersionBefore, confirmedProjectVersion;
  final bool receiptApplied;
  PendingOperationDelivery get delivery => status == PendingOperationStatus.conflict
      ? PendingOperationDelivery.conflict
      : batchReceipt != null || reviewReceipt != null
      ? PendingOperationDelivery.confirmed
      : requestSent
      ? PendingOperationDelivery.resultUnknown
      : PendingOperationDelivery.unsent;

  bool get isProjectVersionBatch => type == PendingOperationType.batchReview && schemaVersion == 2 && versionScope == 'project';

  List<String> get remainingFileIds {
    if (type != PendingOperationType.batchReview) {
      final id = fileId ?? payload['file_id']?.toString();
      return [?id];
    }
    final ids = (payload['file_ids'] as List? ?? const []).map((id) => id.toString()).toSet();
    final confirmed = isProjectVersionBatch && batchReceipt?['version'] is int ? (batchReceipt?['succeeded_ids'] as List? ?? const []).map((id) => id.toString()).toSet() : const <String>{};
    return ids.difference(confirmed).toList(growable: false);
  }

  PendingOperation copyWith({
    String? id,
    Map<String, dynamic>? payload,
    int? retryCount,
    PendingOperationStatus? status,
    String? failureReason,
    bool clearFailureReason = false,
    int? version,
    bool? requestSent,
    Map<String, dynamic>? batchReceipt,
    Map<String, dynamic>? reviewReceipt,
    int? projectVersionBefore,
    int? confirmedProjectVersion,
    bool? receiptApplied,
  }) => PendingOperation(
    id: id ?? this.id,
    type: type,
    payload: payload ?? this.payload,
    createdAt: createdAt,
    version: version ?? this.version,
    retryCount: retryCount ?? this.retryCount,
    source: source,
    deviceId: deviceId,
    projectId: projectId,
    fileId: fileId,
    status: status ?? this.status,
    failureReason: clearFailureReason ? null : failureReason ?? this.failureReason,
    schemaVersion: schemaVersion,
    versionScope: versionScope,
    requestSent: requestSent ?? this.requestSent,
    batchReceipt: batchReceipt ?? this.batchReceipt,
    reviewReceipt: reviewReceipt ?? this.reviewReceipt,
    projectVersionBefore: projectVersionBefore ?? this.projectVersionBefore,
    confirmedProjectVersion: confirmedProjectVersion ?? this.confirmedProjectVersion,
    receiptApplied: receiptApplied ?? this.receiptApplied,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'type': type.name,
    'payload': payload,
    'created_at': createdAt.toIso8601String(),
    'version': version,
    'retry_count': retryCount,
    'source': source,
    'device_id': deviceId,
    'project_id': projectId,
    'file_id': fileId,
    'status': status.name,
    'failure_reason': failureReason,
    'schema_version': schemaVersion,
    'version_scope': versionScope,
    'request_sent': requestSent,
    if (batchReceipt != null) 'batch_receipt': batchReceipt,
    if (reviewReceipt != null) 'review_receipt': reviewReceipt,
    if (projectVersionBefore != null) 'project_version_before': projectVersionBefore,
    if (confirmedProjectVersion != null) 'confirmed_project_version': confirmedProjectVersion,
    if (receiptApplied) 'receipt_applied': true,
  };

  factory PendingOperation.fromJson(Map<String, dynamic> json) {
    final type = PendingOperationType.values.firstWhere(
      (type) => type.name == json['type'],
      orElse: () => PendingOperationType.updateReview,
    );
    final payload = json['payload'] is Map ? Map<String, dynamic>.from(json['payload'] as Map) : <String, dynamic>{};
    final projectId = _firstNonEmpty([
      json['project_id'],
      payload['project_id'],
      payload['batch_id'],
    ]);
    if (type == PendingOperationType.batchReview) {
      payload
        ..remove('batch_id')
        ..remove('project_id');
    }

    return PendingOperation(
      id: json['id']?.toString() ?? '',
      type: type,
      payload: payload,
      createdAt: DateTime.tryParse(json['created_at']?.toString() ?? '') ?? DateTime.now(),
      version: (json['version'] as num?)?.toInt(),
      retryCount: (json['retry_count'] as num?)?.toInt() ?? 0,
      source: json['source']?.toString() ?? 'app',
      deviceId: json['device_id']?.toString(),
      projectId: projectId,
      fileId: json['file_id']?.toString() ?? payload['file_id']?.toString(),
      status: PendingOperationStatus.values.firstWhere(
        (value) => value.name == json['status'],
        orElse: () => PendingOperationStatus.pending,
      ),
      failureReason: json['failure_reason']?.toString(),
      schemaVersion: json['schema_version'] is int ? json['schema_version'] as int : 0,
      versionScope: json['version_scope']?.toString(),
      requestSent: json['request_sent'] == true,
      batchReceipt: json['batch_receipt'] is Map ? Map<String, dynamic>.from(json['batch_receipt'] as Map) : null,
      reviewReceipt: json['review_receipt'] is Map ? Map<String, dynamic>.from(json['review_receipt'] as Map) : null,
      projectVersionBefore: json['project_version_before'] is int ? json['project_version_before'] as int : null,
      confirmedProjectVersion: json['confirmed_project_version'] is int ? json['confirmed_project_version'] as int : null,
      receiptApplied: json['receipt_applied'] == true,
    );
  }

  static String? _firstNonEmpty(Iterable<Object?> values) {
    for (final value in values) {
      final text = value?.toString().trim() ?? '';
      if (text.isNotEmpty) return text;
    }
    return null;
  }

  @override
  List<Object?> get props => [
    id,
    type,
    payload,
    createdAt,
    version,
    retryCount,
    source,
    deviceId,
    projectId,
    fileId,
    status,
    failureReason,
    schemaVersion,
    versionScope,
    requestSent,
    batchReceipt,
    reviewReceipt,
    projectVersionBefore,
    confirmedProjectVersion,
    receiptApplied,
  ];
}
