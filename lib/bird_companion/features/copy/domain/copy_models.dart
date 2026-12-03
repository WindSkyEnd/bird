/// Domain models for the frozen copy contract `birdbox-copy-v1`.
///
/// Field names and semantics follow `拍鸟盒子_复制全量备份与多存储设备三端协议
/// _v1.0-rc3_开发对齐稿_2026-09-03.md`. The App never invents parallel enums
/// or mock fields that are not part of the protocol.
library;

import 'package:aves/bird_companion/core/models/protocol_validation.dart';

/// 复制范围（主协议 §5）。
enum CopyScope {
  selectedAssets('selected_assets', '复制我选中的照片'),
  filteredAssets('filtered_assets', '复制当前筛选结果'),
  recognizedAssets('recognized_assets', '复制已识别照片'),
  @Deprecated('rc3 已移除 kept_assets；仅用于读取旧草稿')
  keptAssets('kept_assets', '复制本批次已保留的照片'),
  batchAllAssets('batch_all_assets', '复制本批次全部照片'),
  mediaFullBackup('media_full_backup', '备份源设备全部摄影资料');

  const CopyScope(this.wireValue, this.label);
  final String wireValue;
  final String label;

  static CopyScope fromWire(String? value) => switch (value) {
    'selected_assets' => CopyScope.selectedAssets,
    'filtered_assets' => CopyScope.filteredAssets,
    'recognized_assets' => CopyScope.recognizedAssets,
    'kept_assets' => CopyScope.keptAssets,
    'batch_all_assets' => CopyScope.batchAllAssets,
    'media_full_backup' => CopyScope.mediaFullBackup,
    _ => throw const ProtocolCompatibilityException('scope', '必须是 birdbox-copy-v1 复制范围'),
  };
}

/// RAW+JPEG 配对策略（主协议 §6.2）。
///
/// raw_only 只复制 RAW。没有 RAW 时不承诺成片回退。
enum PairPolicy {
  rawOnly('raw_only', '仅 RAW'),
  jpegOnly('jpeg_only', '优先 JPEG/HEIF'),
  both('both', 'RAW 与 JPEG/HEIF 都复制');

  const PairPolicy(this.wireValue, this.label);
  final String wireValue;
  final String label;

  static PairPolicy fromWire(String? value) => switch (value) {
    'raw_only' => PairPolicy.rawOnly,
    'jpeg_only' => PairPolicy.jpegOnly,
    'both' => PairPolicy.both,
    _ => throw const ProtocolCompatibilityException('pair_policy', '必须是 birdbox-copy-v1 配对策略'),
  };
}

/// 同名冲突策略（主协议 §8）。新建任务时必填，协议禁止默认值。
enum ConflictStrategy {
  skip('skip', '跳过目标盘已有文件'),
  overwrite('overwrite', '覆盖目标盘副本'),
  keepBoth('keep_both', '两份都保留（文件名加 (1)(2)）');

  const ConflictStrategy(this.wireValue, this.label);
  final String wireValue;
  final String label;

  static ConflictStrategy fromWire(String? value) => switch (value) {
    'skip' => ConflictStrategy.skip,
    'overwrite' => ConflictStrategy.overwrite,
    'keep_both' => ConflictStrategy.keepBoth,
    _ => throw const ProtocolCompatibilityException('conflict_strategy', '必须是 birdbox-copy-v1 冲突策略'),
  };
}

/// 审阅信息导出（主协议 §9.1）。
///
/// `enabled=true` 时 v1 要求 `writeXmp` 与 `writeCsv` 同时为 true；
/// `enabled=false` 时其余字段必须为 false。
class ReviewExportConfig {
  const ReviewExportConfig({
    required this.enabled,
    this.writeXmp = true,
    this.writeCsv = true,
    this.embedIntoSupportedCopy = true,
  });

  const ReviewExportConfig.disabled() : enabled = false, writeXmp = false, writeCsv = false, embedIntoSupportedCopy = false;

  final bool enabled;
  final bool writeXmp;
  final bool writeCsv;
  final bool embedIntoSupportedCopy;

  factory ReviewExportConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) {
      throw const ProtocolCompatibilityException('review_export', '不能为空');
    }
    final enabled = json['enabled'];
    if (enabled is! bool) {
      throw const ProtocolCompatibilityException('review_export.enabled', '必须是布尔值');
    }
    if (!enabled) {
      return const ReviewExportConfig.disabled();
    }
    return ReviewExportConfig(
      enabled: true,
      writeXmp: json['write_xmp'] as bool? ?? true,
      writeCsv: json['write_csv'] as bool? ?? true,
      embedIntoSupportedCopy: json['embed_into_supported_copy'] as bool? ?? true,
    );
  }

  /// rc3 只有一个总开关；写入方式固定为 safe_embed_first。
  Map<String, dynamic> toJson() => {'enabled': enabled};
}

class CopyCapabilities {
  const CopyCapabilities({
    required this.revision,
    required this.copyReady,
    required this.supportedScopes,
    required this.recognitionPolicyVersion,
    this.missingRequirements = const [],
    this.reviewExportReady = true,
    this.atomicPreferencesOnCreate = false,
  });

  final String revision;
  final bool copyReady;
  final List<CopyScope> supportedScopes;
  final String recognitionPolicyVersion;
  final List<String> missingRequirements;
  final bool reviewExportReady;
  final bool atomicPreferencesOnCreate;

  factory CopyCapabilities.fromJson(Map<String, dynamic> json) => CopyCapabilities(
    revision: ProtocolValidation.requiredId(json, 'revision'),
    copyReady: _requiredBool(json, 'copy_ready'),
    supportedScopes: _stringList(json, 'supported_scopes').map(CopyScope.fromWire).toList(growable: false),
    recognitionPolicyVersion: ProtocolValidation.requiredId(
      json,
      'recognition_policy_version',
    ),
    missingRequirements: _stringList(json, 'missing_requirements'),
    reviewExportReady: json['review_export_ready'] == true,
    atomicPreferencesOnCreate: json['atomic_preferences_on_create'] == true,
  );
}

class SourceBinding {
  const SourceBinding({
    required this.sourceMediaId,
    required this.displayName,
    required this.token,
    required this.expiresAt,
    required this.verifiedReadOnly,
    this.batchId,
  });

  final String sourceMediaId;
  final String displayName;
  final String token;
  final DateTime expiresAt;
  final bool verifiedReadOnly;
  final String? batchId;

  factory SourceBinding.fromJson(Map<String, dynamic> json) => SourceBinding(
    sourceMediaId: ProtocolValidation.requiredId(json, 'source_media_id'),
    displayName: ProtocolValidation.requiredId(json, 'display_name'),
    token: ProtocolValidation.requiredId(json, 'source_binding_token'),
    expiresAt: _requiredDateTime(json, 'expires_at'),
    verifiedReadOnly: _requiredBool(json, 'verified_read_only'),
    batchId: json['batch_id']?.toString(),
  );
}

class CopyPreferences {
  const CopyPreferences({
    required this.pairPolicy,
    required this.version,
    required this.origin,
    this.updatedAt,
  });

  final PairPolicy pairPolicy;
  final int version;
  final String origin;
  final DateTime? updatedAt;

  factory CopyPreferences.fromJson(Map<String, dynamic> json) => CopyPreferences(
    pairPolicy: PairPolicy.fromWire(json['pair_policy']?.toString()),
    version: _requiredNonNegativeInt(json, 'preferences_version'),
    origin: ProtocolValidation.requiredId(json, 'origin'),
    updatedAt: ProtocolValidation.optionalDateTime(json, 'updated_at'),
  );
}

class CopyScopeOption {
  const CopyScopeOption({
    required this.scope,
    required this.available,
    required this.countState,
    required this.navigationAction,
    this.logicalAssets,
    this.unavailableReason,
  });

  final CopyScope scope;
  final bool available;
  final int? logicalAssets;
  final String countState;
  final String? unavailableReason;
  final String navigationAction;

  factory CopyScopeOption.fromJson(Map<String, dynamic> json) => CopyScopeOption(
    scope: CopyScope.fromWire(json['scope']?.toString()),
    available: _requiredBool(json, 'available'),
    logicalAssets: json['logical_assets'] == null ? null : _requiredNonNegativeInt(json, 'logical_assets'),
    countState: ProtocolValidation.requiredId(json, 'count_state'),
    unavailableReason: json['unavailable_reason']?.toString(),
    navigationAction: ProtocolValidation.requiredId(
      json,
      'navigation_action',
    ),
  );
}

/// 存储设备展示模型（主协议 §4.1）。
///
/// 仅包含协议字段；`media_id` 是唯一稳定身份，禁止展示 Linux 路径。
class StorageDeviceSummary {
  const StorageDeviceSummary({
    required this.mediaId,
    required this.displayName,
    required this.kind,
    required this.kindConfidence,
    required this.detail,
    required this.capacityBytes,
    required this.freeBytes,
    required this.filesystem,
    required this.label,
    required this.roleState,
    required this.canBeSource,
    required this.canBeTarget,
    required this.targetBlockReasons,
    required this.identityConfidence,
    this.lastSeenAt,
    this.userAlias,
    this.productRole,
    this.capacityKnown = true,
    this.blockingTasks = const [],
  });

  final String mediaId;
  final String displayName;

  /// `memory_card` / `card_reader` / `usb_flash` / `usb_storage` /
  /// `external_hdd` / `external_ssd` / `removable_storage` / `unknown`。
  final String kind;

  /// `high` / `medium` / `low` / `unknown`。
  final String kindConfidence;

  /// 厂商/型号 · 容量 · 文件系统 等展示信息。
  final String detail;
  final int capacityBytes;
  final int freeBytes;
  final String filesystem;
  final String label;
  final String roleState;
  final bool canBeSource;
  final bool canBeTarget;
  final List<String> targetBlockReasons;

  /// `stable_uuid` / `degraded`（§3.1 无 UUID 降级指纹）。
  final String identityConfidence;
  final DateTime? lastSeenAt;
  final String? userAlias;

  /// Optional extension. Only the confirmed import_source exclusion is used;
  /// absence or other values fall back to capability and binding checks.
  final String? productRole;
  final bool capacityKnown;
  final List<BlockingCopyTask> blockingTasks;

  bool get online => roleState != 'removed' && roleState != 'unavailable' && roleState != 'offline';
  bool get identityStable => identityConfidence == 'stable_uuid';

  /// 展示名优先级：用户别名 > 服务端 display_name（§4.2 第 1 条）。
  String get presentationName {
    final alias = userAlias?.trim();
    if (alias != null && alias.isNotEmpty) return alias;
    final name = displayName.trim();
    return name.isEmpty ? _kindLabel : name;
  }

  String get _kindLabel => switch (kind) {
    'memory_card' => '存储卡',
    'card_reader' => '读卡器',
    'usb_flash' => 'U 盘',
    'usb_storage' => 'USB 存储',
    'external_hdd' => '移动硬盘',
    'external_ssd' => '移动固态硬盘',
    'removable_storage' => '可移动存储',
    _ => 'USB 存储设备（类型未确认）',
  };

  factory StorageDeviceSummary.fromJson(Map<String, dynamic> json) {
    final kind = ProtocolValidation.requiredId(json, 'kind');
    if (!const {
      'memory_card',
      'card_reader',
      'usb_flash',
      'usb_storage',
      'external_hdd',
      'external_ssd',
      'removable_storage',
      'unknown',
    }.contains(kind)) {
      throw const ProtocolCompatibilityException('kind', '不是 birdbox-copy-v1 设备类型');
    }
    final roleState = ProtocolValidation.requiredId(json, 'role_state');
    if (roleState.trim().isEmpty) {
      throw const ProtocolCompatibilityException('role_state', '不能为空');
    }
    return StorageDeviceSummary(
      mediaId: ProtocolValidation.requiredId(json, 'media_id'),
      displayName: ProtocolValidation.requiredId(json, 'display_name'),
      kind: kind,
      kindConfidence: ProtocolValidation.requiredId(json, 'kind_confidence'),
      detail: json['detail']?.toString() ?? '',
      capacityBytes: _requiredNonNegativeInt(json, 'capacity_bytes'),
      freeBytes: _requiredNonNegativeInt(json, 'free_bytes'),
      filesystem: json['filesystem']?.toString() ?? '',
      label: json['label']?.toString() ?? '',
      roleState: roleState,
      canBeSource: _requiredBool(json, 'can_be_source'),
      canBeTarget: _requiredBool(json, 'can_be_target'),
      targetBlockReasons: _stringList(json, 'target_block_reasons'),
      identityConfidence: ProtocolValidation.requiredId(json, 'identity_confidence'),
      lastSeenAt: ProtocolValidation.optionalDateTime(json, 'last_seen_at'),
      userAlias: (json['alias'] ?? json['user_alias'])?.toString(),
      productRole: json['product_role'] as String?,
      capacityKnown: json['capacity_known'] != false,
      blockingTasks: json['blocking_tasks'] is List ? (json['blocking_tasks'] as List).whereType<Map>().map((item) => BlockingCopyTask.fromJson(Map<String, dynamic>.from(item))).toList(growable: false) : const [],
    );
  }
}

class BlockingCopyTask {
  const BlockingCopyTask({required this.kind, required this.id});
  final String kind, id;
  factory BlockingCopyTask.fromJson(Map<String, dynamic> json) => BlockingCopyTask(kind: ProtocolValidation.requiredId(json, 'kind'), id: ProtocolValidation.requiredId(json, 'id'));
}

/// 不可变选择快照（主协议 §3 / §13.3）。
class CopySelectionSnapshot {
  const CopySelectionSnapshot({
    required this.selectionId,
    required this.assetCount,
    this.createdAt,
  });

  final String selectionId;
  final int assetCount;
  final DateTime? createdAt;

  factory CopySelectionSnapshot.fromJson(Map<String, dynamic> json) => CopySelectionSnapshot(
    selectionId: ProtocolValidation.requiredId(json, 'selection_id'),
    assetCount: _requiredNonNegativeInt(
      json,
      json.containsKey('count') ? 'count' : 'asset_count',
    ),
    createdAt: ProtocolValidation.optionalDateTime(json, 'created_at'),
  );
}

/// 复制预检结果（主协议 §10.1）。
class CopyPreview {
  const CopyPreview({
    required this.previewToken,
    this.previewId,
    required this.expiresAt,
    required this.source,
    required this.target,
    required this.logicalPhotoCount,
    required int actualFileCount,
    required this.totalBytes,
    required this.rawCount,
    required this.jpegCount,
    required this.videoCount,
    required this.companionCount,
    required this.estimatedDateDirectories,
    required this.conflictCount,
    required this.targetFreeBytes,
    required this.safetyReserveBytes,
    this.unsupportedCount = 0,
    this.missingCount = 0,
    this.permissionErrorCount = 0,
    this.pendingReviewCount,
    this.skippedFileCount,
  }) : plannedFileCount = actualFileCount;

  final String previewToken;

  /// 明细查询标识；旧协议未单独返回时才沿用 token。
  final String? previewId;
  String get itemsId => previewId ?? previewToken;
  final DateTime expiresAt;
  final StorageDeviceSummary source;
  final StorageDeviceSummary target;

  /// 逻辑照片数（RAW+JPEG 视为一个）。
  final int logicalPhotoCount;

  /// 计划复制文件数（planned_files 的领域映射），不包含跳过等明细。
  final int plannedFileCount;

  /// Legacy API/model callers; never use this as detail total.
  int get actualFileCount => plannedFileCount;
  final int totalBytes;

  /// RAW/JPEG/视频/伴随文件分类统计。
  final int rawCount;
  final int jpegCount;
  final int videoCount;
  final int companionCount;
  final int estimatedDateDirectories;
  final int conflictCount;

  /// 目标可用空间与安全余量（至少 5% 或配置下限，§10.1）。
  final int targetFreeBytes;
  final int safetyReserveBytes;
  final int unsupportedCount;
  final int missingCount;
  final int permissionErrorCount;

  final int? skippedFileCount;

  /// 本次计划写入项中需要识别复核的文件数。
  ///
  /// 后端按文件记录计数，RAW+JPEG 还没有聚合为一张照片，所以界面口径是
  /// 「个文件」。字段缺失时保持 null：未知不能当 0，也不能据此拦复制。
  final int? pendingReviewCount;

  bool get hasEnoughSpace => targetFreeBytes - safetyReserveBytes >= totalBytes;

  bool get isExpired => !DateTime.now().isBefore(expiresAt);

  /// RC3 local safety ceiling. Starting the clock before the request is
  /// conservative even when an older deployment signs a 300-second token.
  /// The server must independently enforce its own created_at + 120 seconds.
  CopyPreview boundedForRequest(DateTime requestedAt) {
    final deadline = requestedAt.add(const Duration(seconds: 120));
    if (!expiresAt.isAfter(deadline)) return this;
    return CopyPreview(
      previewToken: previewToken,
      previewId: previewId,
      expiresAt: deadline,
      source: source,
      target: target,
      logicalPhotoCount: logicalPhotoCount,
      actualFileCount: plannedFileCount,
      totalBytes: totalBytes,
      rawCount: rawCount,
      jpegCount: jpegCount,
      videoCount: videoCount,
      companionCount: companionCount,
      estimatedDateDirectories: estimatedDateDirectories,
      conflictCount: conflictCount,
      targetFreeBytes: targetFreeBytes,
      safetyReserveBytes: safetyReserveBytes,
      unsupportedCount: unsupportedCount,
      missingCount: missingCount,
      permissionErrorCount: permissionErrorCount,
      pendingReviewCount: pendingReviewCount,
      skippedFileCount: skippedFileCount,
    );
  }

  factory CopyPreview.fromJson(Map<String, dynamic> json) {
    final rawSource = json['source'];
    final rawTarget = json['target'];
    if (rawSource is! Map || rawTarget is! Map) {
      throw const ProtocolCompatibilityException(
        'source/target',
        '必须包含源与目标设备快照',
      );
    }
    return CopyPreview(
      previewToken: ProtocolValidation.requiredId(json, 'preview_token'),
      previewId: json['preview_id'] == null ? null : ProtocolValidation.requiredId(json, 'preview_id'),
      expiresAt: _requiredDateTime(json, 'expires_at'),
      source: StorageDeviceSummary.fromJson(Map<String, dynamic>.from(rawSource)),
      target: StorageDeviceSummary.fromJson(Map<String, dynamic>.from(rawTarget)),
      logicalPhotoCount: _requiredNonNegativeInt(json, 'logical_photo_count'),
      actualFileCount: _requiredNonNegativeInt(json, 'actual_file_count'),
      totalBytes: _requiredNonNegativeInt(json, 'total_bytes'),
      rawCount: _requiredNonNegativeInt(json, 'raw_count'),
      jpegCount: _requiredNonNegativeInt(json, 'jpeg_count'),
      skippedFileCount: ProtocolValidation.optionalNonNegativeInt(json, 'skipped_files'),
      videoCount: _requiredNonNegativeInt(json, 'video_count'),
      companionCount: _requiredNonNegativeInt(json, 'companion_count'),
      estimatedDateDirectories: _requiredNonNegativeInt(json, 'estimated_date_directories'),
      conflictCount: _requiredNonNegativeInt(json, 'conflict_count'),
      targetFreeBytes: _requiredNonNegativeInt(json, 'target_free_bytes'),
      safetyReserveBytes: _requiredNonNegativeInt(json, 'safety_reserve_bytes'),
      unsupportedCount: ProtocolValidation.nonNegativeInt(json, 'unsupported_count'),
      missingCount: ProtocolValidation.nonNegativeInt(json, 'missing_count'),
      permissionErrorCount: ProtocolValidation.nonNegativeInt(json, 'permission_error_count'),
      pendingReviewCount: json.containsKey('pending_review_count')
          ? ProtocolValidation.nonNegativeInt(json, 'pending_review_count')
          : null,
    );
  }
}

/// 复制任务创建请求草稿（主协议 §13.4 预检请求体）。
///
/// `conflictStrategy` 无默认值；未选择时禁止创建任务（§8）。
class CopyRequestDraft {
  const CopyRequestDraft({
    required this.scope,
    required this.sourceMediaId,
    required this.targetMediaId,
    required this.reviewExport,
    this.sourceBindingToken,
    this.expectedPreferencesVersion,
    this.filter,
    this.batchId,
    this.selectionId,
    this.pairPolicy = PairPolicy.rawOnly,
    this.conflictStrategy,
    this.savePreferencesOnCreate = false,
  });

  final String? batchId;
  final CopyScope scope;
  final String? selectionId;
  final String sourceMediaId;
  final String? sourceBindingToken;
  final String targetMediaId;
  final int? expectedPreferencesVersion;
  final Map<String, dynamic>? filter;
  final PairPolicy pairPolicy;
  final ConflictStrategy? conflictStrategy;
  final ReviewExportConfig reviewExport;
  final bool savePreferencesOnCreate;

  CopyRequestDraft copyWith({
    String? batchId,
    CopyScope? scope,
    String? selectionId,
    String? sourceMediaId,
    String? sourceBindingToken,
    String? targetMediaId,
    int? expectedPreferencesVersion,
    Map<String, dynamic>? filter,
    PairPolicy? pairPolicy,
    ConflictStrategy? conflictStrategy,
    ReviewExportConfig? reviewExport,
    bool clearSelectionId = false,
    bool? savePreferencesOnCreate,
  }) => CopyRequestDraft(
    batchId: batchId ?? this.batchId,
    scope: scope ?? this.scope,
    selectionId: clearSelectionId ? null : selectionId ?? this.selectionId,
    sourceMediaId: sourceMediaId ?? this.sourceMediaId,
    sourceBindingToken: sourceBindingToken ?? this.sourceBindingToken,
    targetMediaId: targetMediaId ?? this.targetMediaId,
    expectedPreferencesVersion: expectedPreferencesVersion ?? this.expectedPreferencesVersion,
    filter: filter ?? this.filter,
    pairPolicy: pairPolicy ?? this.pairPolicy,
    conflictStrategy: conflictStrategy ?? this.conflictStrategy,
    reviewExport: reviewExport ?? this.reviewExport,
    savePreferencesOnCreate: savePreferencesOnCreate ?? this.savePreferencesOnCreate,
  );

  /// 预检请求体（§13.4）。`batchId` 在全量备份时可省略；
  /// 全量备份时省略 `pair_policy`（§6.2：白名单内全部原始摄影文件
  /// 都必须包含，配对策略不生效）。
  Map<String, dynamic> toJson() => {
    'batch_id': scope == CopyScope.mediaFullBackup ? null : batchId?.trim(),
    'source_binding_token': sourceBindingToken ?? sourceMediaId,
    'target_media_id': targetMediaId,
    'scope': scope.wireValue,
    'selection_id': scope == CopyScope.selectedAssets ? selectionId?.trim() : null,
    'filter': scope == CopyScope.filteredAssets ? filter : null,
    'pair_policy': scope == CopyScope.mediaFullBackup ? null : pairPolicy.wireValue,
    'expected_preferences_version': scope == CopyScope.mediaFullBackup ? null : expectedPreferencesVersion,
    'conflict_strategy': conflictStrategy?.wireValue,
    'review_export': reviewExport.toJson(),
  };
}

/// 复制任务摘要（§13.5 创建响应）。完整状态机与事件流在联调阶段接入。
class CopyJobSummary {
  const CopyJobSummary({
    required this.copyJobId,
    required this.state,
    required this.eventSeq,
    this.createdAt,
    this.savedPreferences,
  });

  final String copyJobId;
  final String state;
  final int eventSeq;
  final DateTime? createdAt;
  final CopyPreferences? savedPreferences;

  factory CopyJobSummary.fromJson(Map<String, dynamic> json) => CopyJobSummary(
    copyJobId: ProtocolValidation.requiredId(json, 'copy_job_id'),
    state: ProtocolValidation.requiredId(json, 'state'),
    eventSeq: ProtocolValidation.nonNegativeInt(json, 'event_seq'),
    createdAt: ProtocolValidation.optionalDateTime(json, 'created_at'),
    savedPreferences: json['saved_preferences'] is Map ? CopyPreferences.fromJson(Map<String, dynamic>.from(json['saved_preferences'] as Map)) : null,
  );
}

class CopyCreationPending implements Exception {
  const CopyCreationPending();
  @override
  String toString() => '上次复制创建结果尚未确认，请在原盒子查看任务，或保持原配置重试查询。不要另建任务。';
}

/// 同批次上次成功目标设备（§4.4）。仅作为可修改的预选，不是全局默认盘。
class BatchTargetPreference {
  const BatchTargetPreference({
    required this.batchId,
    required this.lastSuccessfulTargetMediaId,
    this.updatedAt,
  });

  final String batchId;
  final String lastSuccessfulTargetMediaId;
  final DateTime? updatedAt;

  factory BatchTargetPreference.fromJson(Map<String, dynamic> json) => BatchTargetPreference(
    batchId: ProtocolValidation.requiredId(json, 'batch_id'),
    lastSuccessfulTargetMediaId: ProtocolValidation.requiredId(
      json,
      'last_successful_target_media_id',
    ),
    updatedAt: ProtocolValidation.optionalDateTime(json, 'updated_at'),
  );
}

int _requiredNonNegativeInt(Map<String, dynamic> json, String key) {
  if (!json.containsKey(key)) {
    throw ProtocolCompatibilityException(key, '不能为空');
  }
  return ProtocolValidation.nonNegativeInt(json, key);
}

bool _requiredBool(Map<String, dynamic> json, String key) {
  final raw = json[key];
  if (raw is! bool) {
    throw ProtocolCompatibilityException(key, '必须是布尔值');
  }
  return raw;
}

DateTime _requiredDateTime(Map<String, dynamic> json, String key) {
  final raw = json[key];
  final parsed = raw == null ? null : DateTime.tryParse(raw.toString());
  if (parsed == null) {
    throw ProtocolCompatibilityException(key, '必须是 ISO-8601 时间');
  }
  return parsed;
}

List<String> _stringList(Map<String, dynamic> json, String key) {
  final raw = json[key];
  if (raw is! List) {
    throw ProtocolCompatibilityException(key, '必须是字符串列表');
  }
  return List.unmodifiable(
    raw.map((value) => value.toString()).where((value) => value.isNotEmpty),
  );
}
