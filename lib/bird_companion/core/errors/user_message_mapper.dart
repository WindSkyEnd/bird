import 'package:aves/bird_companion/core/network/api_exception.dart';
import 'package:aves/bird_companion/core/network/api_client.dart';
import 'package:aves/bird_companion/core/models/protocol_validation.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_models.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/smart_follow/domain/smart_follow_models.dart';
import 'package:aves/bird_companion/features/jobs/data/import_analysis_service.dart';
import 'package:dio/dio.dart';

class UserMessage {
  const UserMessage({
    required this.title,
    required this.message,
    this.actionLabel,
  });

  final String title;
  final String message;
  final String? actionLabel;
}

abstract final class UserMessageMapper {
  static UserMessage fromTaskReadError(Object error) {
    if (error is ProtocolCompatibilityException) return const UserMessage(title: '任务数据无法解析', message: '盒子返回的任务字段不符合协议，请刷新；若仍失败，请导出诊断交给维护人员。', actionLabel: '刷新任务');
    if (error is ApiException && error.statusCode == 404) return const UserMessage(title: '任务不存在', message: '该任务可能已被清理，请刷新任务列表确认。', actionLabel: '刷新任务');
    if (error is ApiException && error.statusCode == 409) return const UserMessage(title: '任务状态已变化', message: '请重新读取当前任务状态后再操作。', actionLabel: '刷新任务');
    return fromError(error);
  }

  /// A missing copy endpoint/resource must not be described as a deleted photo.
  /// Explicit copy business errors retain their more specific explanations.
  static UserMessage fromCopyConfigurationError(Object error) {
    if (error is ApiException && error.statusCode == 404 && !(error.code?.toUpperCase().startsWith('COPY_') ?? false)) {
      return const UserMessage(
        title: '复制资源暂不可用',
        message: '盒子没有返回所需的复制配置或预检资源。请重新检测；若仍然失败，请检查或更新盒子服务。',
        actionLabel: '重新检测设备',
      );
    }
    return fromError(error);
  }

  static UserMessage fromStorageFailure({String? code, String? message}) => fromError(ApiException(message: message ?? '', code: code));

  static UserMessage fromJobFailure({String? code, String? message}) {
    final mapped = fromError(ApiException(message: message ?? '', code: code));
    if (code != null && mapped.title != '操作未完成') return mapped;
    final normalized = message?.trim();
    final containsInternalDetail = normalized == null || normalized.isEmpty || normalized.contains(RegExp(r'[/\\]')) || normalized.contains('Exception') || normalized.contains('http://') || normalized.contains('https://');
    return containsInternalDetail
        ? const UserMessage(
            title: '任务处理失败',
            message: '盒子未能处理部分文件，请查看失败项并选择重试或跳过。',
            actionLabel: '查看失败项',
          )
        : UserMessage(
            title: '任务处理失败',
            message: normalized,
            actionLabel: '查看失败项',
          );
  }

  static UserMessage fromError(Object error) {
    if (error is ImportAnalysisPending) return UserMessage(title: error.cancel ? '取消待确认' : '开始结果待确认', message: error.toString(), actionLabel: '查询原任务');
    if (error is BleControlRecoveryException) {
      return error.reason == BleControlRecoveryFailure.notFound
          ? const UserMessage(title: '未找到当前盒子蓝牙', message: '请确认盒子已开机、正在广播并靠近手机，然后重新查找。当前业务连接保持原状。', actionLabel: '重新查找')
          : const UserMessage(title: '蓝牙恢复超时', message: '未在时限内恢复当前盒子的蓝牙控制，请检查盒子和手机蓝牙后重试。当前业务连接保持原状。', actionLabel: '重试恢复');
    }
    if (error is CopyCreationPending) return UserMessage(title: '上次复制创建结果待确认', message: error.toString(), actionLabel: '查看复制任务');
    if (error is SmartFollowOutcomeUnknown) {
      return const UserMessage(
        title: '还没确认跟随是否已开始',
        message: '创建请求超时，盒子可能已经开始跟随。请不要新建任务；点“重试”会用同一次请求去查询原结果。',
        actionLabel: '重试',
      );
    }
    if (error is ProvisioningCredentialSaveException) {
      return const UserMessage(title: '连接凭据未保存', message: '设备授权已完成，但手机未能保存连接凭据。请重试保存。', actionLabel: '重试保存连接');
    }
    if (error is ProvisioningException) return fromProvisioningError(error);
    if (error is SignedAssetDownloadException) {
      return error.isExpired
          ? const UserMessage(
              title: '日志下载授权已过期',
              message: '正在使用当前设备会话重新申请下载地址；如果仍然失败，请重新配对设备。',
              actionLabel: '重新授权',
            )
          : const UserMessage(
              title: '日志下载失败',
              message: '盒子没有返回可用的诊断文件，请检查连接后重新导出。',
              actionLabel: '重新导出',
            );
    }
    if (error is ProtocolCompatibilityException) {
      return const UserMessage(
        title: '盒子版本不兼容',
        message: '盒子返回的数据不符合当前协议，请升级盒子服务或联系维护人员。',
        actionLabel: '重新连接',
      );
    }
    if (error is ApiException) {
      final cause = error.cause;
      if (cause is DioException) {
        switch (cause.type) {
          case DioExceptionType.connectionTimeout:
          case DioExceptionType.sendTimeout:
          case DioExceptionType.receiveTimeout:
          case DioExceptionType.transformTimeout:
            return const UserMessage(
              title: '连接超时',
              message: '盒子未及时响应。请确认盒子服务已启动、手机与盒子网络可达后重试。',
              actionLabel: '重新连接',
            );
          case DioExceptionType.connectionError:
          case DioExceptionType.unknown:
            return const UserMessage(
              title: '无法连接盒子',
              message: '请检查盒子地址、网络连接和盒子服务状态后重试。',
              actionLabel: '重新连接',
            );
          case DioExceptionType.badCertificate:
            return const UserMessage(
              title: '无法验证盒子身份',
              message: '盒子的安全证书无效，请确认设备可信后重试。',
            );
          case DioExceptionType.cancel:
            return const UserMessage(
              title: '连接已取消',
              message: '本次连接没有完成，您可以重新连接。',
              actionLabel: '重新连接',
            );
          case DioExceptionType.badResponse:
            break;
        }
      }
      return switch (error.code) {
        'import_analysis_owned' => const UserMessage(title: '盒子已接管原流程', message: '请接回原识别任务，不要重复开始。', actionLabel: '刷新任务'),
        'import_analysis_conflict' => const UserMessage(title: '开始请求发生冲突', message: '请查询原批次和原请求结果，不要换参数或换键重复提交。', actionLabel: '查询原任务'),
        'source_card_changed' => const UserMessage(title: '源卡已变化', message: '请核对原相机卡后再操作，不会自动换卡或新建批次。', actionLabel: '核对源卡'),
        'smart_follow_unavailable' || 'smart_follow_metadata_not_supported' => const UserMessage(title: '盒子不支持所选复制配置', message: '请核对能力和原复制选择；不会丢弃复制配置后降级开始。', actionLabel: '检查配置'),
        'import_analysis_not_prepared' => const UserMessage(title: '导入识别尚未准备完成', message: '请先查看导入或盒子重启错误，再决定是否重新开始批次。', actionLabel: '查看原任务'),
        'import_analysis_active' => const UserMessage(title: '活动流程不能删除', message: '该任务仍与自动导入识别流程关联，请先核对原流程。', actionLabel: '查看原任务'),
        'source_import_failed' || 'source_import_cancelled' => const UserMessage(title: '识别未启动', message: '来源导入失败或已取消，请查看导入任务原因。', actionLabel: '查看导入'),
        'backend_restarted' => const UserMessage(title: '盒子服务重启，任务已中断', message: '这不是手机离线造成的等待；请核对原任务，不会自动重建流程。', actionLabel: '查看原任务'),
        'action_not_available' || 'ACTION_NOT_AVAILABLE' => const UserMessage(title: '当前任务不支持此操作', message: '图片准备由盒子自动执行；其他任务请刷新后按当前可用操作处理。', actionLabel: '刷新任务'),
        // birdbox-copy-v1 协议错误码（主协议 §15）。后端 message 必须是普通
        // 语言（如「目标 U 盘空间不足，还需要 12.4 GB」），直接作为正文展示。
        'COPY_CONFLICT_STRATEGY_REQUIRED' => _copyMessage(
          '未选择同名文件处理策略',
          error,
          '请返回选择跳过、覆盖或两份都保留后再创建任务。',
        ),
        'COPY_SOURCE_TARGET_SAME' => _copyMessage(
          '源与目标不能是同一设备',
          error,
          '请为复制任务选择不同的源设备和目标设备。',
        ),
        'COPY_SOURCE_NOT_PRESENT' => const UserMessage(title: '等待相机存储卡', message: '相机卡已断开，请重新插入后重新预检。', actionLabel: '重新检测'),
        'COPY_TARGET_NOT_PRESENT' => const UserMessage(title: '等待目标存储设备', message: '目标 U 盘已断开，请重新插入或选择其他目标设备。', actionLabel: '重新检测'),
        'COPY_MEDIA_ID_CHANGED' => _copyMessage(
          '存储设备身份已变化',
          error,
          '当前设备与任务记录的设备不一致，请重新确认设备后再试。',
        ),
        'COPY_TARGET_BUSY' => _copyMessage(
          '目标设备正被占用',
          error,
          '已有复制/备份任务正在使用目标设备，请稍后再试。',
          actionLabel: '重试',
        ),
        'COPY_TARGET_READ_ONLY' => _copyMessage(
          '目标设备不可写入',
          error,
          '目标设备硬件或文件系统为只读，请更换可写的目标设备。',
        ),
        'COPY_UNSUPPORTED_FILESYSTEM' => _copyMessage(
          '文件系统不受支持',
          error,
          '目标设备的文件系统不受支持，请更换存储设备。',
        ),
        'COPY_INSUFFICIENT_SPACE' => _copyMessage(
          '目标设备空间不足',
          error,
          error.message.trim().isEmpty ? '目标设备剩余空间不够，请更换目标盘或减少复制范围。' : error.message,
          actionLabel: '重试',
        ),
        'COPY_SOURCE_CHANGED' => _copyMessage(
          '源文件已变化',
          error,
          '源设备内容在任务期间发生变化，请重新获取预检后再试。',
          actionLabel: '重试',
        ),
        'COPY_SOURCE_PATH_UNSAFE' => _copyMessage(
          '源路径不安全',
          error,
          '源设备存在越界或非普通文件的路径，已停止复制。',
        ),
        'COPY_HASH_MISMATCH' => _copyMessage(
          '副本校验失败',
          error,
          '复制后的文件校验不一致，该项已记为失败，可重试失败项。',
          actionLabel: '重试',
        ),
        'COPY_DEVICE_REMOVED' => _copyMessage(
          '存储设备已拔出',
          error,
          '复制期间设备被拔出。已完成的副本保持不变，请重新插入原设备后重试。',
          actionLabel: '重试',
        ),
        'COPY_LEASE_EXPIRED' => _copyMessage(
          '目标设备写入授权过期',
          error,
          '目标设备的写租约已过期，任务将重新排队，请稍后查看进度。',
          actionLabel: '重试',
        ),
        'COPY_METADATA_WRITE_FAILED' => _copyMessage(
          '审阅信息写入失败',
          error,
          'XMP/CSV 或副本元数据写入失败，原片副本不受影响，可重试失败项。',
          actionLabel: '重试',
        ),
        'COPY_STATE_VERSION_CONFLICT' => _copyMessage(
          '任务状态已更新',
          error,
          '盒子中的任务状态已经变化，请重新加载后再操作。',
          actionLabel: '重新加载',
        ),
        'COPY_PREVIEW_EXPIRED' => _copyMessage(
          '预检已过期',
          error,
          '复制预检已过期，请重新获取预检后再创建任务。',
          actionLabel: '重新获取',
        ),
        'COPY_SELECTION_IMMUTABLE' => _copyMessage(
          '选择快照不可修改',
          error,
          '复制选择快照创建后不可修改，请返回相册重新选择。',
        ),
        'COPY_SAFE_REMOVE_BUSY' => _copyMessage(
          '设备仍有活动任务',
          error,
          '该设备正在被任务使用，请等待任务完成或取消后再安全移除。',
          actionLabel: '重试',
        ),
        // RC3 能力门控两码（联调 01 文档 §二）：能力声明负向值 + 预检范围拒绝。
        'COPY_SCOPE_UNSUPPORTED' => _copyMessage(
          '当前盒子不支持全量备份',
          error,
          '本盒子固件暂未开放全量备份，请使用“复制照片”按批次或按选择复制。',
        ),
        // 返修 P1-10（2026-10-22 现场）：纯 RAW 选「仅复制 JPEG/HEIF」时板端
        // 用此码阻止空任务；此前落 422 兜底误导成连接问题。
        'COPY_STORAGE_UNAVAILABLE' => const UserMessage(
          title: '存储状态暂时未知',
          message: '无法读取盒子的存储设备。已选设备会保留，请重新检测后再预检。',
          actionLabel: '重新检测',
        ),
        'COPY_SCOPE_EMPTY' => UserMessage(
          title: '所选照片没有可复制的文件',
          message: switch (error.details['reason']) {
            'format_policy_excluded' => '当前 RAW/JPEG 策略排除了候选照片，请修改复制格式后重新预检。',
            'scope_empty' => '当前范围没有候选照片，请调整筛选条件或重新选择照片。',
            _ => '所选照片中没有符合当前 RAW/JPEG 策略的可复制文件，请改为复制 RAW 或重新选择照片。',
          },
        ),
        'METADATA_EXPORT_UNAVAILABLE' => _copyMessage(
          '审阅信息导出暂不可用',
          error,
          '盒子暂时无法导出审阅信息，照片副本本身不受影响。',
        ),
        // SmartFollow 边识别边复制（联合开发任务书 §8 最低集合，14 条）。
        // 后端 message 已是普通语言时优先展示；否则用 App 侧说明，绝不把
        // "连接超时"当通用兜底（App 修改任务书 §8）。
        'SMART_FOLLOW_UNAVAILABLE' => _copyMessage(
          '当前盒子不支持边识别边复制',
          error,
          '盒子固件没有开放这个能力，请升级盒子后再使用；现在仍可复制已识别的照片。',
        ),
        'SMART_FOLLOW_ALREADY_ACTIVE' => _copyMessage(
          '这个识别任务已经在跟随复制',
          error,
          '已为你打开原来的跟随任务，不会创建第二个。',
          actionLabel: '查看进度',
        ),
        'SMART_FOLLOW_JOB_NOT_RUNNING' => _copyMessage(
          '识别任务当前没有运行',
          error,
          '只有正在识别的任务才能开启边识别边复制；可以先开始识别再试。',
        ),
        'SMART_FOLLOW_JOB_ALREADY_TERMINAL' => _copyMessage(
          '识别已经结束',
          error,
          '这一轮识别已经完成，请直接使用“复制已识别照片”。',
        ),
        'SMART_FOLLOW_TARGET_UNAVAILABLE' => _copyMessage(
          '等待目标存储设备',
          error,
          '目标盘当前不在线或不可写入。插回原来的目标盘后会继续，不会自动换到其他盘。',
          actionLabel: '重试',
        ),
        'SMART_FOLLOW_SOURCE_UNAVAILABLE' => _copyMessage(
          '等待原相机卡',
          error,
          '复制还需要原相机卡，请插回同一张卡后继续。',
          actionLabel: '重试',
        ),
        'SMART_FOLLOW_TARGET_IDENTITY_CHANGED' => _copyMessage(
          '插入了不同的目标盘',
          error,
          '当前插入的存储设备与任务记录的不一致，已暂停写入；请插回原来的目标盘。',
        ),
        'SMART_FOLLOW_INSUFFICIENT_SPACE' => _copyMessage(
          '目标盘空间不足',
          error,
          '目标盘剩余空间不够继续复制，请更换目标盘或减少复制范围。',
          actionLabel: '重试',
        ),
        'SMART_FOLLOW_STATE_VERSION_CONFLICT' => _copyMessage(
          '跟随任务状态已更新',
          error,
          '盒子上的状态刚刚变化，已经为你刷新；请确认最新状态后再操作。',
          actionLabel: '重新加载',
        ),
        'SMART_FOLLOW_ACTION_NOT_ALLOWED' => _copyMessage(
          '当前操作不可用',
          error,
          '这个状态不允许该操作，请按页面上的可用按钮操作。',
          actionLabel: '重新加载',
        ),
        'SMART_FOLLOW_IDEMPOTENCY_CONFLICT' => _copyMessage(
          '请求与之前的记录不一致',
          error,
          '同一次创建请求被用于不同内容，已停止以免重复建任务；请返回后重新确认。',
        ),
        'SMART_FOLLOW_RECONCILIATION_REQUIRED' => _copyMessage(
          '识别结果需要核对',
          error,
          '盒子发现识别结果与最终记录不一致，已停止自动复制；已复制的照片保留，请查看诊断信息。',
          actionLabel: '查看详情',
        ),
        'SMART_FOLLOW_METADATA_NOT_AVAILABLE' => _copyMessage(
          '当前没有可更新的信息',
          error,
          '没有检测到比副本更新的识别或审阅信息，照片副本不受影响。',
        ),
        'SMART_FOLLOW_METADATA_PARTIAL_CONFIRMATION_REQUIRED' => _copyMessage(
          '部分照片的信息无法更新',
          error,
          '有些副本已被外部修改或不在可信范围内。请查看预览，确认后只更新可安全处理的部分。',
          actionLabel: '查看预览',
        ),
        'card_not_inserted' => const UserMessage(
          title: '未插入存储卡',
          message: '请插入存储卡后重试，或查看过去拍摄的照片。',
        ),
        'card_read_failed' => const UserMessage(
          title: '存储卡读取失败',
          message: '请重新插卡或检查存储卡格式。',
          actionLabel: '重试',
        ),
        'storage_insufficient' => const UserMessage(
          title: '目标空间不足',
          message: '请更换目标盘或减少复制范围。',
        ),
        'device_overheated' => const UserMessage(
          title: '盒子温度较高',
          message: '请等待降温，必要时暂停当前任务。',
        ),
        'battery_low' => const UserMessage(
          title: '电量不足',
          message: '请连接电源后再继续执行高负载任务。',
        ),
        'job_version_conflict' => const UserMessage(
          title: '任务状态已更新',
          message: '盒子中的任务状态已经变化，请重新加载后再操作。',
          actionLabel: '重新加载',
        ),
        'job_action_unavailable' => const UserMessage(
          title: '当前操作不可用',
          message: '任务状态或设备条件已经变化，请查看盒子返回的最新可用操作。',
          actionLabel: '重新加载',
        ),
        'decision_version_conflict' => const UserMessage(
          title: '照片审阅结果已更新',
          message: '盒子中保存的是更新版本，请重新读取并人工选择要保留的结果。',
          actionLabel: '重新读取',
        ),
        'decision_version_required' => const UserMessage(
          title: '无法安全保存审阅结果',
          message: '照片缺少版本信息，请重新读取照片详情后再保存。',
          actionLabel: '重新读取',
        ),
        _ when error.statusCode == 404 => const UserMessage(
          title: '照片详情不可用',
          message: '盒子没有提供这张照片的详情。照片可能已被删除，或当前盒子服务版本不支持详情接口。',
          actionLabel: '重试',
        ),
        _ when error.statusCode == 409 => const UserMessage(
          title: '任务或照片状态已更新',
          message: '请重新加载盒子中的最新结果，再决定是否重新应用本次操作。',
          actionLabel: '重新加载',
        ),
        _ when error.statusCode == 422 => const UserMessage(
          title: '当前操作不可用',
          message: '任务状态或设备条件不允许执行本次操作，请刷新后查看可用操作。',
          actionLabel: '重新加载',
        ),
        _ when error.statusCode != null && error.statusCode! >= 500 => const UserMessage(
          title: '盒子服务暂不可用',
          message: '盒子暂时无法完成本次操作，请稍后重试。',
          actionLabel: '重试',
        ),
        _ => UserMessage(
          title: error.statusCode == 401 || error.statusCode == 403 ? '盒子拒绝连接' : '操作未完成',
          message: error.statusCode == 401 || error.statusCode == 403 ? '当前设备尚未完成配对或授权，请重新配对后连接。' : '盒子没有完成本次请求，请检查连接后重试。',
          actionLabel: '重试',
        ),
      };
    }
    return const UserMessage(
      title: '操作未完成',
      message: '请检查与盒子的连接后重试。',
      actionLabel: '重试',
    );
  }

  /// copy-v1 错误的统一组装：后端 message 必须是普通语言（§15），非空且不含
  /// 内部细节时优先展示；否则退回 App 侧的固定说明文案。
  static UserMessage _copyMessage(
    String title,
    ApiException error,
    String fallbackMessage, {
    String? actionLabel,
  }) {
    final normalized = error.message.trim();
    final usable = normalized.isNotEmpty && !normalized.contains(RegExp(r'[/\\]|\b[A-Z][A-Z0-9]*_[A-Z0-9_]+\b')) && !normalized.contains('Exception') && !normalized.contains('http://') && !normalized.contains('https://');
    return UserMessage(
      title: title,
      message: usable ? normalized : fallbackMessage,
      actionLabel: actionLabel,
    );
  }

  /// Maps the rc4 protocol error code only. Raw box diagnostics can contain
  /// pairing credentials, passwords or tokens and must never reach the UI.
  static UserMessage fromProvisioningError(ProvisioningException error) {
    switch (error.code) {
      case ProvisioningErrorCode.bleGattOwnerMismatch:
        return const UserMessage(title: '蓝牙连接已变化', message: '本次配对准备已停止，请返回后重新选择盒子。', actionLabel: '返回查找盒子');
      case ProvisioningErrorCode.bleBondStateNotNone:
        return const UserMessage(title: '系统绑定状态已变化', message: '请等待当前系统绑定完成后重新准备连接。');
      case ProvisioningErrorCode.bleGattReleaseUnconfirmed:
        return const UserMessage(title: '蓝牙断开尚未确认', message: '暂时无法开始新的连接。若持续无法确认，请关闭手机蓝牙后重试断开，完成后再开启蓝牙。', actionLabel: '重试断开');
      case ProvisioningErrorCode.blePairingPreflightUnavailable:
        return const UserMessage(title: '配对准备接口未就绪', message: '当前手机端缺少配对准备支持，请更新应用后重新连接。');
      case ProvisioningErrorCode.pairingPreflightCommandUnsupported:
        return const UserMessage(title: '盒子需要更新', message: '当前盒子不支持配对前检查。请升级盒子服务；旧版本可在手机和盒子两端忘记目标设备后重新配对。');
      case ProvisioningErrorCode.pairingPreflightInvalidPeer:
      case ProvisioningErrorCode.pairingPreflightConfirmationRejected:
        return const UserMessage(title: '配对准备未完成', message: '盒子未确认本次配对准备，请重新连接后重试。', actionLabel: '重新连接');
      case ProvisioningErrorCode.pairingPreflightBusy:
      case ProvisioningErrorCode.pairingPreflightExpired:
        return const UserMessage(title: '配对准备暂未完成', message: '本次配对准备未能完成，请保持盒子在附近后重新连接。', actionLabel: '重新连接');
      case ProvisioningErrorCode.userCancelledDppDialog:
      case ProvisioningErrorCode.userCancelledWifiDialog:
        return const UserMessage(
          title: '已取消连接',
          message: '本次系统连接操作已取消，盒子未更改网络设置。',
          actionLabel: '继续配网',
        );
      case ProvisioningErrorCode.bluetoothPermissionDenied:
        return const UserMessage(
          title: '需要蓝牙权限',
          message: '请在系统设置中允许蓝牙和附近设备权限，然后返回继续。',
          actionLabel: '前往设置',
        );
      case ProvisioningErrorCode.bluetoothUnavailable:
        return const UserMessage(
          title: '手机蓝牙未开启或不可用',
          message: '请在手机系统设置中开启蓝牙，然后返回重新搜索。若蓝牙已开启，请关闭再打开后重试。',
          actionLabel: '重新搜索',
        );
      case ProvisioningErrorCode.locationServicesDisabled:
        return const UserMessage(
          title: '需要开启定位服务',
          message: '用于兼容附近蓝牙设备扫描，App 不读取或上传您的位置。请开启系统位置服务后返回重新搜索。',
          actionLabel: '去开启位置信息',
        );
      case ProvisioningErrorCode.bleBondStartFailed:
        return const UserMessage(title: '系统配对未启动', message: '手机未能发起系统蓝牙配对，请检查蓝牙状态后重试。', actionLabel: '重试');
      case ProvisioningErrorCode.bleBondLost:
        return const UserMessage(title: '系统绑定已丢失', message: '手机与盒子的蓝牙绑定已丢失，请重新连接并完成系统配对。', actionLabel: '重新配对');
      case ProvisioningErrorCode.bleBondStateUnknown:
        return const UserMessage(title: '无法确认系统绑定', message: '手机未能确认蓝牙绑定状态，请检查蓝牙及附近设备权限后重试。', actionLabel: '重试');
      case ProvisioningErrorCode.bleOperationBusy:
        return const UserMessage(title: '蓝牙操作正在进行', message: '请等待当前蓝牙连接或配对完成后再试。', actionLabel: '重试');
      case ProvisioningErrorCode.bleSessionEnded:
        return const UserMessage(title: '蓝牙会话已结束', message: '应用运行环境已关闭，请重新连接盒子并开始配对。', actionLabel: '重新连接');
      case ProvisioningErrorCode.bleHostUnavailable:
        return const UserMessage(title: '请返回配网页面', message: '应用页面正在恢复，请返回后重试蓝牙权限或系统设置操作。', actionLabel: '重试');
      case ProvisioningErrorCode.bleCommandResponseTimeout:
        return const UserMessage(title: '盒子蓝牙响应超时', message: '请求已发送，但盒子未及时返回蓝牙确认，请重新连接后重试。', actionLabel: '重新连接');
      case ProvisioningErrorCode.locationSettingsUnavailable:
        return const UserMessage(title: '无法打开位置设置', message: '请手动打开手机系统设置中的位置服务，再返回重新搜索。', actionLabel: '重新搜索');
      case ProvisioningErrorCode.bleGattNotReady:
        return const UserMessage(
          title: '盒子连接尚未准备好',
          message: '盒子连接尚未准备完成，请重试。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.bleLePairingNotStarted:
        return const UserMessage(
          title: '安全连接未启动',
          message: '手机未能启动安全连接，请关闭再打开蓝牙后重试。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.blePairingTimeout:
        return const UserMessage(
          title: '安全配对超时',
          message: '系统蓝牙绑定未在规定时间内完成，请确认系统配对提示后重试。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.blePairingRejected:
        return const UserMessage(
          title: '安全连接未完成',
          message: '安全连接未完成，请重新配对。',
          actionLabel: '重新配对',
        );
      case ProvisioningErrorCode.bleGattOperationFailed:
        return const UserMessage(
          title: '蓝牙通信失败',
          message: '手机与盒子的蓝牙通信中断，请重新连接后重试。',
          actionLabel: '重新连接',
        );
      case ProvisioningErrorCode.bleGattRecoveryFailed:
        return const UserMessage(
          title: '盒子重新连接失败',
          message: '蓝牙连接未能恢复，请重新连接后重试。',
          actionLabel: '重新连接',
        );
      case ProvisioningErrorCode.bleSecurityRecoveryFailed:
        return const UserMessage(
          title: '安全连接恢复失败',
          message: '手机已尝试恢复安全连接，但流程未能完成。',
          actionLabel: '重新连接',
        );
      case ProvisioningErrorCode.bleEncryptedRetryFailed:
        return const UserMessage(
          title: '盒子未接受配对请求',
          message: '系统绑定已完成，但加密写入重试失败，请重新连接后重试。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.pairingOpenTimeout:
        return const UserMessage(
          title: '盒子未确认配对',
          message: '盒子未返回配对确认。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.localNetworkPermissionMisconfigured:
        return const UserMessage(title: '请更新 App', message: '当前安装包缺少自动连接热点所需的系统权限。');
      case ProvisioningErrorCode.localNetworkPermissionDenied:
        return const UserMessage(
          title: '需要本地网络权限',
          message: '请在系统设置中允许本地网络访问，然后返回继续。',
          actionLabel: '前往设置',
        );
      case ProvisioningErrorCode.systemWifiJoinDenied:
        return const UserMessage(
          title: '系统未允许加入网络',
          message: '请在系统提示中允许连接，或检查 Wi-Fi 设置后重试。',
          actionLabel: '重新检查',
        );
      case ProvisioningErrorCode.phoneDppNotSupported:
      case ProvisioningErrorCode.systemDppActivityUnavailable:
      case ProvisioningErrorCode.systemDppInvalidUri:
        return const UserMessage(
          title: '手机暂不支持此连接方式',
          message: '请返回后选择其他连接方式。',
          actionLabel: '返回上一步',
        );
      case ProvisioningErrorCode.savedStaListChanged:
      case ProvisioningErrorCode.savedStaConfigNotFound:
      case ProvisioningErrorCode.savedStaConfigChanged:
        return const UserMessage(title: '已保存的 Wi-Fi 有变化', message: '请刷新盒子的保存配置并重新选择。');
      case ProvisioningErrorCode.savedStaConfigUnusable:
        return const UserMessage(title: '此 Wi-Fi 无法免密连接', message: '盒子无法复用这份配置，可重新输入密码或选另一份配置。');
      case ProvisioningErrorCode.savedStaOperationNotFound:
      case ProvisioningErrorCode.savedStaOperationInterrupted:
        return const UserMessage(title: '免密连接结果待确认', message: '请核对盒子当前连接的网络，再选择下一步。');
      case ProvisioningErrorCode.wifiScanFailed:
        return const UserMessage(
          title: '未能搜索 Wi-Fi',
          message: '盒子暂时没有完成 Wi-Fi 搜索，请稍后重试。',
          actionLabel: '重试',
        );
      // Only an authentication rejection may blame the password. A missing or
      // unreachable network, a weak signal and an unsupported security type are
      // different results and stay distinguishable here.
      case ProvisioningErrorCode.wifiPasswordInvalid:
        return const UserMessage(
          title: '密码不正确',
          message: '盒子用这个密码加入失败。目标网络名称已保留，请重新输入密码后重试。',
          actionLabel: '重新输入密码',
        );
      case ProvisioningErrorCode.wifiNotFound:
        return const UserMessage(
          title: '没有找到这个网络',
          message: '盒子扫描不到该名称的网络。隐藏网络请勾选“隐藏网络”，信号弱时可靠近路由器后重试。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.wifiSecurityUnsupported:
        return const UserMessage(
          title: '安全类型不受支持',
          message: '盒子固件不支持这个网络的安全类型，请选择其他网络或升级盒子。',
          actionLabel: '选择其他网络',
        );
      case ProvisioningErrorCode.staConnectTimeout:
        return const UserMessage(
          title: '加入网络超时',
          message: '盒子没有在限定时间内加入该网络。请确认目标在覆盖范围内后重试。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.staDhcpFailed:
        return const UserMessage(
          title: '没有获取到网络地址',
          message: '盒子已连上网络，但没有拿到地址。请检查路由器的地址分配后重试。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.networkOperationBusy:
        return const UserMessage(
          title: '盒子正在处理其他网络操作',
          message: '请等待当前网络操作结束后再试。',
          actionLabel: '重试',
        );
      case ProvisioningErrorCode.networkRecoveryFailed:
        return const UserMessage(
          title: '网络恢复失败',
          message: '盒子未能恢复之前的 Wi-Fi，也未能重新开启直连热点。蓝牙连接会保留，请重新为盒子配网。',
          actionLabel: '重新配网',
        );
      case ProvisioningErrorCode.pairingCodeInvalid:
        return const UserMessage(
          title: '配对码不正确',
          message: '请确认盒子屏幕上的配对码后重新输入。',
          actionLabel: '重新输入',
        );
      case ProvisioningErrorCode.pairingCodeExpired:
      case ProvisioningErrorCode.pairingSessionExpired:
        return const UserMessage(
          title: '配对已过期',
          message: '请重新获取盒子屏幕上显示的配对码。',
          actionLabel: '重新获取',
        );
      case ProvisioningErrorCode.pairingRateLimited:
        return const UserMessage(
          title: '尝试次数过多',
          message: '请稍候再输入配对码。',
          actionLabel: '稍后重试',
        );
      default:
        final action = error.retryable ? '重试' : '返回上一步';
        final title = error.code.origin == ProvisioningErrorOrigin.app ? '手机连接未完成' : '盒子连接未完成';
        final message = error.retryable ? '请检查蓝牙和设备状态后重试。' : '当前操作无法继续，请返回上一步后重新选择。';
        return UserMessage(title: title, message: message, actionLabel: action);
    }
  }
}
