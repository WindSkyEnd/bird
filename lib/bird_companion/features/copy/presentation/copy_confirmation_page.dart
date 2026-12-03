import 'dart:async';

import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/app_router.dart';
import 'package:aves/bird_companion/app/bird_route_args.dart';
import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/core/errors/user_message_mapper.dart';
import 'package:aves/bird_companion/core/models/device_models.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_models.dart';
import 'package:aves/bird_companion/features/gallery/domain/photo_query.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_job_models.dart';
import 'package:aves/bird_companion/features/copy/presentation/copy_config_cubit.dart';
import 'package:aves/bird_companion/features/copy/presentation/widgets/copy_preview_items_sheet.dart';
import 'package:aves/bird_companion/features/copy/presentation/widgets/copy_scope_card.dart';
import 'package:aves/bird_companion/features/copy/presentation/widgets/storage_device_card.dart';
import 'package:aves/bird_companion/features/smart_follow/presentation/entry/smart_follow_entry_section.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_nature_background.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

/// 复制流程：入口 → 配置 → 确认 → 创建（birdbox-copy-v1）。
///
/// 批次复制（复制照片 / 相册多选）与摄影资料全量备份共用本页面，通过
/// [initialScope] 与 [batchId] 区分。提交成功后展示结果并返回，任务进度页
/// 在后端交付后接入（阶段 D）。
class CopyConfirmationPage extends StatefulWidget {
  const CopyConfirmationPage({
    super.key,
    required this.batchId,
    this.initialScope,
    this.selectionId,
    this.selectionPhotoCount,
    this.selectionDiscardedCount,
    this.filter,
    this.sourceDeviceId,
    this.enableSmartFollow = false,
  });

  /// 摄影资料全量备份为 null；批次复制为批次 id。
  final String? batchId;

  /// rc3 wire 值；null 时使用已识别照片这一稳定快捷范围。
  final String? initialScope;
  final String? selectionId;
  final int? selectionPhotoCount;
  final int? selectionDiscardedCount;
  final Map<String, dynamic>? filter;
  final String? sourceDeviceId;
  final bool enableSmartFollow;

  factory CopyConfirmationPage.fromArgs({required Object? args}) {
    if (args is CopyConfirmationArgs) {
      return CopyConfirmationPage(
        batchId: args.batchId,
        initialScope: args.scope,
        selectionId: args.selectionId,
        selectionPhotoCount: args.selectionPhotoCount,
        selectionDiscardedCount: args.selectionDiscardedCount,
        filter: args.filter,
        sourceDeviceId: args.sourceDeviceId,
        enableSmartFollow: args.enableSmartFollow,
      );
    }
    if (args is String) return CopyConfirmationPage(batchId: args);
    return const CopyConfirmationPage(batchId: null, initialScope: 'media_full_backup');
  }

  @override
  State<CopyConfirmationPage> createState() => _CopyConfirmationPageState();
}

class _CopyConfirmationPageState extends State<CopyConfirmationPage> {
  BirdCompanionDependencies? _dependencies;
  Future<DeviceStatus?>? _statusFuture;
  String? _deviceId;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final dependencies = BirdCompanionScope.of(context);
    if (identical(_dependencies, dependencies)) return;
    _dependencies = dependencies;
    _deviceId ??= widget.sourceDeviceId ?? dependencies.deviceSessionCubit.state.device?.id;
    final preferences = dependencies.settingsStore.read();
    _statusFuture = preferences.lowBatteryReminder ? _readStatus(dependencies) : Future<DeviceStatus?>.value();
  }

  @override
  Widget build(BuildContext context) {
    final dependencies = _dependencies!;
    final preferences = dependencies.settingsStore.read();
    return BlocProvider(
      create: (_) {
        final scope = _initialScope(dependencies);
        return CopyConfigCubit(
          dependencies.copyRepository,
          planRepository: dependencies.copyJobRepository,
          batchId: widget.batchId,
          scope: scope,
          selectionId: widget.selectionId,
          selectionPhotoCount: widget.selectionPhotoCount,
          selectionDiscardedCount: widget.selectionDiscardedCount,
          filter: widget.filter,
          preferredTargetMediaId: widget.batchId == null ? null : preferences.batchTargetPreferences[widget.batchId!.trim()],
          onRememberTarget: widget.batchId == null
              ? null
              : (batchId, mediaId) => dependencies.settingsStore.write(
                  dependencies.settingsStore.read().copyWith(
                    batchTargetPreferences: {
                      ...dependencies.settingsStore.read().batchTargetPreferences,
                      batchId: mediaId,
                    },
                  ),
                ),
          dataChanges: dependencies.dataChangeBus,
          sessionChanges: dependencies.deviceSessionCubit.stream.map((_) {}),
          refreshSignals: dependencies.refreshCoordinator.changes.map((_) {}),
          diagnostic: (event) => dependencies.connectionAttempts.record({...event, 'device_id': _deviceId}),
          canUseDevice: () => _deviceId != null && dependencies.copyJobRecovery.canRead(_deviceId!),
          onJobCreated: (job) async {
            final device = _deviceId;
            if (device == null) throw StateError('Missing copy device identity');
            try {
              await dependencies.activeCopyJobs.remember(device, job.copyJobId, CopyJobState.fromWire(job.state));
            } catch (error) {
              dependencies.copyDiagnostics.record('active_task_store', job.copyJobId, deviceId: device, error: error);
              rethrow;
            }
          },
          // rc3 每次新任务默认关闭审阅导出，不能沿用旧 App 本地偏好。
          initialReviewExportEnabled: false,
          initialEmbedReviewMetadata: true,
        )..initialize();
      },
      child: FutureBuilder<DeviceStatus?>(
        future: _statusFuture,
        builder: (context, snapshot) => CopyConfigFlow(
          batchId: widget.batchId,
          deviceId: _deviceId,
          lowBatteryPercent: _lowBatteryPercent(snapshot.data),
          recognizedModeBuilder: widget.enableSmartFollow && widget.batchId != null && widget.selectionId == null && widget.filter == null
              ? (context, onModeChanged) => SmartFollowEntrySection(batchId: widget.batchId!, onModeChanged: onModeChanged)
              : null,
        ),
      ),
    );
  }

  CopyScope _initialScope(BirdCompanionDependencies dependencies) {
    final wire = widget.initialScope;
    if (wire != null && wire.trim().isNotEmpty) {
      return CopyScope.fromWire(wire);
    }
    if (widget.filter != null) return CopyScope.filteredAssets;
    final preferences = dependencies.settingsStore.read();
    return preferences.copyMode == 'batchAllAssets' ? CopyScope.batchAllAssets : CopyScope.recognizedAssets;
  }

  Future<DeviceStatus?> _readStatus(
    BirdCompanionDependencies dependencies,
  ) async {
    try {
      return await dependencies.deviceRepository.fetchStatus();
    } catch (_) {
      return null;
    }
  }

  int? _lowBatteryPercent(DeviceStatus? status) {
    if (status == null || status.isExternalPower) return null;
    final percent = status.batteryPercent;
    return percent != null && percent <= 15 ? percent : null;
  }
}

/// 成功提交后的反馈：主按钮「查看任务进度」跳 RC3 任务详情（阶段 D）。
class _CopySubmitResult extends StatelessWidget {
  const _CopySubmitResult({required this.batchId, required this.jobId, required this.fullBackup, this.persistenceNotice, this.preferenceNotice, this.onRetryPreference, this.savingPreferences = false});

  final String? batchId;
  final String jobId;
  final bool fullBackup;
  final String? persistenceNotice;
  final String? preferenceNotice;
  final VoidCallback? onRetryPreference;
  final bool savingPreferences;

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(fullBackup ? '备份任务已创建' : '复制任务已创建'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('任务编号 $jobId'),
        if (persistenceNotice != null) ...[
          const SizedBox(height: 8),
          Text(persistenceNotice!),
        ],
        if (preferenceNotice != null) ...[
          const SizedBox(height: 8),
          Text(preferenceNotice!),
          if (onRetryPreference != null) TextButton(onPressed: savingPreferences ? null : onRetryPreference, child: Text(savingPreferences ? '正在保存格式偏好…' : '重试保存格式偏好')),
        ],
        const SizedBox(height: 10),
        Text(
          fullBackup ? '盒子将在后台完成摄影资料全量备份。可在任务详情页查看实时进度与结果。' : '盒子将按确认的范围复制照片。可在任务详情页查看实时进度与结果。',
          style: const TextStyle(height: 1.5),
        ),
      ],
    ),
    actions: [
      TextButton(
        key: const Key('copy-submit-result-close'),
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('返回'),
      ),
      FilledButton(
        key: const Key('copy-submit-result-open-progress'),
        onPressed: () => Navigator.of(context).pop(true),
        child: const Text('查看任务进度'),
      ),
    ],
  );
}

enum _CopyFlowStep { content, confirmation }

class CopyConfigFlow extends StatefulWidget {
  const CopyConfigFlow({
    super.key,
    required this.batchId,
    this.lowBatteryPercent,
    this.onSubmitted,
    this.deviceId,
    this.recognizedModeBuilder,
  });

  final String? batchId;
  final int? lowBatteryPercent;
  final ValueChanged<String>? onSubmitted;
  final String? deviceId;
  final Widget Function(BuildContext context, ValueChanged<bool> onModeChanged)? recognizedModeBuilder;

  @override
  State<CopyConfigFlow> createState() => _CopyConfigFlowState();
}

class _CopyConfigFlowState extends State<CopyConfigFlow> with WidgetsBindingObserver {
  var _step = _CopyFlowStep.content;
  bool _following = false;
  CopyConfigCubit? _cubit;
  bool _inspectingPreview = false;
  bool _pendingReviewDialogOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _cubit = context.read<CopyConfigCubit>();
    _syncVisibility();
  }

  /// 只反映“页面是否被其他路由遮挡/是否处于跟随模式”。App 前后台由
  /// [CopyConfigCubit.setAppLifecycleActive] 单独处理，不能在这里把
  /// inactive/paused 当成路由压栈而失效预检（v10 问题 3）。
  ///
  /// 核对弹窗和预检明细一样，是盖在本页上的临时层：弹窗期间预检必须保持
  /// 有效，否则「仍然复制」回来已经没有预检可提交。
  void _syncVisibility() => _cubit?.setPageActive(!_following && (_inspectingPreview || _pendingReviewDialogOpen || (ModalRoute.of(context)?.isCurrent ?? true)));

  void _selectMode(bool follow) {
    if (_following == follow) return;
    setState(() => _following = follow);
    _syncVisibility();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // v10 问题 3：inactive/paused（截图、通知栏、锁屏、短暂切后台）不再销毁
    // 有效预检；回前台后 cubit 静默刷新设备，未变化即恢复原确认页。
    // 只把前后台交给 cubit，_syncVisibility 继续只负责路由遮挡/跟随模式。
    _cubit?.setAppLifecycleActive(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cubit?.setPageActive(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => BlocConsumer<CopyConfigCubit, CopyConfigState>(
    listenWhen: (before, after) =>
        before.submitted != after.submitted ||
        before.createdJob?.copyJobId != after.createdJob?.copyJobId ||
        before.pendingReviewPrompt != after.pendingReviewPrompt,
    listener: (context, state) {
      final prompt = state.pendingReviewPrompt;
      if (prompt != null) {
        unawaited(_showPendingReviewPrompt(prompt));
        return;
      }
      if (!state.submitted || state.createdJob == null) return;
      final submitted = widget.onSubmitted;
      if (submitted != null) {
        submitted(state.createdJob!.copyJobId);
        return;
      }
      // 主按钮 → 任务详情，返回后关闭复制页；否则直接关闭复制页（阶段 D）。
      showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => BlocBuilder<CopyConfigCubit, CopyConfigState>(
          bloc: context.read<CopyConfigCubit>(),
          builder: (_, latest) => _CopySubmitResult(
            batchId: widget.batchId,
            jobId: state.createdJob!.copyJobId,
            fullBackup: state.fullBackup,
            persistenceNotice: state.persistenceNotice,
            preferenceNotice: latest.preferenceSaveNotice,
            savingPreferences: latest.savingPreferences,
            onRetryPreference: latest.preferenceSavePending ? () => context.read<CopyConfigCubit>().retryPreferenceSave() : null,
          ),
        ),
      ).then((openProgress) async {
        if (!mounted) return;
        if (openProgress == true) {
          await Navigator.of(context).pushNamed(
            BirdRoutes.copyJobDetail,
            arguments: CopyJobDetailArgs(state.createdJob!.copyJobId, deviceId: widget.deviceId, createdJob: state.createdJob),
          );
        }
        if (mounted) Navigator.of(context).pop();
      });
    },
    builder: (context, state) => PopScope(
      canPop: _step == _CopyFlowStep.content,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !state.loadingPreview && !state.submitting) {
          setState(() => _step = _CopyFlowStep.content);
        }
      },
      child: _step == _CopyFlowStep.content
          ? CopyContentStep(
              state: state,
              following: _following,
              modeSelector: state.scope == CopyScope.recognizedAssets ? widget.recognizedModeBuilder?.call(context, _selectMode) : null,
              onBack: () => Navigator.maybePop(context),
              onScopeSelected: (scope) {
                _selectMode(false);
                context.read<CopyConfigCubit>().setScope(scope);
              },
              onSourceSelected: context.read<CopyConfigCubit>().selectSource,
              onTargetSelected: context.read<CopyConfigCubit>().selectTarget,
              onPairPolicySelected: context.read<CopyConfigCubit>().setPairPolicy,
              onConflictSelected: context.read<CopyConfigCubit>().setConflictStrategy,
              onReviewExportChanged: context.read<CopyConfigCubit>().setReviewExportEnabled,
              onEmbedChanged: context.read<CopyConfigCubit>().setEmbedReviewMetadata,
              onSaveDefaults: () => _saveDefaults(context, state),
              onNext: () async {
                final ok = await context.read<CopyConfigCubit>().fetchPreview();
                if (ok && mounted) setState(() => _step = _CopyFlowStep.confirmation);
              },
            )
          : CopyFinalConfirmationStep(
              state: state,
              lowBatteryPercent: widget.lowBatteryPercent,
              onBack: state.loadingPreview || state.submitting ? null : () => setState(() => _step = _CopyFlowStep.content),
              onRefreshPreview: state.submitting ? null : () => context.read<CopyConfigCubit>().fetchPreview(),
              onSubmit: context.read<CopyConfigCubit>().submit,
              onInspectChanged: (inspecting) {
                _inspectingPreview = inspecting;
                if (mounted) _syncVisibility();
              },
            ),
    ),
  );

  Future<void> _saveDefaults(
    BuildContext context,
    CopyConfigState state,
  ) async {
    final dependencies = BirdCompanionScope.of(context);
    final current = dependencies.settingsStore.read();
    final scopeValue = switch (state.scope) {
      CopyScope.batchAllAssets => 'batchAllAssets',
      _ => 'recognizedAssets',
    };
    await dependencies.settingsStore.write(
      current.copyWith(
        copyMode: scopeValue,
        reviewExportEnabled: state.reviewExport.enabled,
        embedReviewMetadata: state.reviewExport.embedIntoSupportedCopy,
      ),
    );
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已保存为默认复制策略')),
    );
  }

  /// P1：二次预检发现还有文件没人工确认时，先核对再创建任务。
  ///
  /// 「仍然复制当前范围」= 记下这次数量继续；「先去确认」= 进本批次未标记
  /// 相册，回来后重新预检，不自动开始复制。
  Future<void> _showPendingReviewPrompt(CopyPendingReviewPrompt prompt) async {
    if (_pendingReviewDialogOpen || !mounted) return;
    _pendingReviewDialogOpen = true;
    _syncVisibility();
    // 没有批次号就没有「未标记」相册可去，这时只保留「仍然复制」一条路。
    final canReview = widget.batchId?.trim().isNotEmpty == true;
    final choice = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const Key('copy-pending-review-prompt'),
        title: Text('${prompt.count} 个文件还没定'),
        content: Text(canReview ? '这些文件还没人工确认。现在复制会把它们一起带上，复制后仍可以在相册里补确认。' : '这些文件还没人工确认。现在复制会把它们一起带上。'),
        actions: [
          if (canReview)
            TextButton(
              key: const Key('copy-pending-review-keep-copying'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('仍然复制当前范围'),
            )
          else
            FilledButton(
              key: const Key('copy-pending-review-keep-copying'),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('仍然复制当前范围'),
            ),
          if (canReview)
            FilledButton(
              key: const Key('copy-pending-review-go-review'),
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('先去确认'),
            ),
        ],
      ),
    );
    _pendingReviewDialogOpen = false;
    if (!mounted) return;
    _syncVisibility();
    if (choice == true) {
      context.read<CopyConfigCubit>().keepPendingReviewAndContinue();
      return;
    }
    context.read<CopyConfigCubit>().dismissPendingReviewPrompt();
    if (choice == false) await _openPendingReviewGallery();
  }

  Future<void> _openPendingReviewGallery() async {
    final batchId = widget.batchId?.trim();
    if (batchId == null || batchId.isEmpty) return;
    // 相册盖在本页上时暂停预检刷新，回来再同步页面可见性。
    _inspectingPreview = true;
    _syncVisibility();
    await Navigator.of(context).pushNamed(
      BirdRoutes.gallery,
      arguments: GalleryArgs(
        batchId,
        initialQuery: const PhotoQuery(keepState: 'pending'),
        restoreSavedView: false,
      ),
    );
    _inspectingPreview = false;
    if (!mounted) return;
    _syncVisibility();
    unawaited(context.read<CopyConfigCubit>().fetchPreview());
  }
}

class CopyContentStep extends StatelessWidget {
  const CopyContentStep({
    super.key,
    required this.state,
    required this.onBack,
    required this.onScopeSelected,
    required this.onSourceSelected,
    required this.onTargetSelected,
    required this.onPairPolicySelected,
    required this.onConflictSelected,
    required this.onReviewExportChanged,
    required this.onEmbedChanged,
    required this.onSaveDefaults,
    required this.onNext,
    this.modeSelector,
    this.following = false,
  });

  final CopyConfigState state;
  final VoidCallback onBack;
  final ValueChanged<CopyScope> onScopeSelected;
  final ValueChanged<String> onSourceSelected;
  final ValueChanged<String> onTargetSelected;
  final ValueChanged<PairPolicy> onPairPolicySelected;
  final ValueChanged<ConflictStrategy> onConflictSelected;
  final ValueChanged<bool> onReviewExportChanged;
  final ValueChanged<bool> onEmbedChanged;
  final VoidCallback onSaveDefaults;
  final VoidCallback onNext;
  final Widget? modeSelector;
  final bool following;

  @override
  Widget build(BuildContext context) {
    final fullBackup = state.fullBackup;
    return _CopyFlowFrame(
      key: const Key('copy-content-step'),
      title: fullBackup ? '摄影资料全量备份' : '复制照片',
      subtitle: fullBackup
          ? '备份源设备全部摄影资料'
          : following
          ? '持续跟随本轮识别'
          : '步骤 1 / 2 · 配置复制',
      loading: state.loadingDevices || state.loadingPreview,
      onBack: onBack,
      footer: following
          ? const SizedBox.shrink()
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _StateMessages(state: state),
                if (state.planNotice != null)
                  Text(
                    state.planNotice!,
                    key: const Key('copy-plan-changed'),
                    style: const TextStyle(color: AppColors.warning),
                  ),
                if (state.loadingPreview) TextButton(onPressed: context.read<CopyConfigCubit>().cancelPlanVerification, child: const Text('取消核对')),
                SizedBox(
                  width: double.infinity,
                  height: 54,
                  child: FilledButton(
                    key: const Key('copy-content-next'),
                    onPressed: state.canFetchPreview ? onNext : null,
                    child: const Text('获取预检并继续'),
                  ),
                ),
              ],
            ),
      children: [
        if (state.scope == CopyScope.selectedAssets) _selectedAssetsNotice(context),
        ?modeSelector,
        if (!state.scopeFixed) _scopeSection(context),
        if (!following) ...[
          if (!fullBackup) ...[
            const SizedBox(height: 14),
            _pairPolicySection(context),
          ],
          const SizedBox(height: 14),
          _deviceSections(context),
          const SizedBox(height: 14),
          _conflictSection(context),
          const SizedBox(height: 14),
          _reviewExportSection(context),
          const SizedBox(height: 14),
          _previewHint(context),
        ],
      ],
    );
  }

  /// 相册多选入口：范围固定为「已选择 N 张」，显示弃选数量提醒（§3.2）。
  Widget _selectedAssetsNotice(BuildContext context) => _SectionCard(
    title: '复制范围',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Icon(Icons.photo_library_outlined, color: AppColors.brand),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                '已选择 ${state.selectionPhotoCount ?? 0} 张照片',
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w800,
                  color: AppColors.forestDeep,
                ),
              ),
            ),
          ],
        ),
        if ((state.selectionDiscardedCount ?? 0) > 0) ...[
          const SizedBox(height: 8),
          Text(
            '其中 ${state.selectionDiscardedCount} 张已标记为不用，复制不会改变其审阅状态。',
            style: const TextStyle(color: AppColors.pending, fontSize: 12.5, height: 1.4),
          ),
        ],
      ],
    ),
  );

  Widget _scopeSection(BuildContext context) => _SectionCard(
    title: '复制范围',
    child: Column(
      children: [
        for (final option in state.scopeOptions.where(
          (item) => item.scope != CopyScope.selectedAssets && item.scope != CopyScope.mediaFullBackup,
        ))
          CopyScopeCard(
            scope: option.scope,
            title: option.scope.label,
            subtitle: _scopeSubtitle(option),
            selected: state.scope == option.scope,
            recommended: option.scope == CopyScope.recognizedAssets,
            onTap: state.loadingDevices || !option.available ? null : () => onScopeSelected(option.scope),
          ),
      ],
    ),
  );

  String _scopeSubtitle(CopyScopeOption option) {
    if (!option.available) {
      return switch (option.unavailableReason) {
        'selection_required' => '请先在相册选择照片',
        'filter_required' => '请先设置相册筛选条件',
        'empty_scope' => '当前范围没有可复制照片',
        _ => '当前不可用',
      };
    }
    final count = option.logicalAssets;
    final suffix = count == null ? '预检后显示数量' : '$count 张逻辑照片';
    return '${option.scope.label} · $suffix';
  }

  Widget _pairPolicySection(BuildContext context) => _SectionCard(
    title: 'RAW + JPEG 策略',
    child: Column(
      children: [
        for (final policy in PairPolicy.values)
          _RadioOption<PairPolicy>(
            value: policy,
            selected: state.pairPolicy == policy,
            title: policy.label,
            subtitle: _pairPolicySubtitle(policy),
            onTap: state.loadingDevices ? null : () => onPairPolicySelected(policy),
          ),
      ],
    ),
  );

  Widget _deviceSections(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const _SectionTitle('源设备'),
      if (state.loadingDevices)
        const _LoadingPlaceholder()
      else if (state.sourceMediaId == null)
        _EmptyDeviceHint('没有可用于复制的源设备', occupiedHint: state.occupiedByRunningJob)
      else
        _SectionCard(
          title: '后端自动识别（只读）',
          child: Text(state.sourceDisplayName ?? state.sourceMediaId!),
        ),
      const SizedBox(height: 14),
      const _SectionTitle('目标设备'),
      if (state.loadingDevices)
        const _LoadingPlaceholder()
      else if (_targetCandidates(state).isEmpty)
        _EmptyDeviceHint('没有可用的目标设备，请检查盒子外接存储', occupiedHint: state.occupiedByRunningJob)
      else
        for (final device in _targetCandidates(state))
          StorageDeviceCard(
            device: device,
            role: '目标设备',
            selected: state.targetMediaId == device.mediaId,
            lastUsedForBatch: _isLastUsedForBatch(device.mediaId, context, state.batchId),
            onTap: () => onTargetSelected(device.mediaId),
          ),
      if (state.occupiedByRunningJob) _OccupiedJobHint(task: state.blockingTask),
      if (state.targetMediaId == null && state.preferredTargetMediaId != null) ...[
        const SizedBox(height: 4),
        const Text(
          '上次使用的目标设备当前不可用，请重新选择；不会自动切换到其他设备。',
          style: TextStyle(color: AppColors.danger, fontSize: 12.5),
        ),
      ],
    ],
  );

  /// 目标列表包含在线可选设备与「在场但被禁用」的设备，卡片必须显示不可选
  /// 原因，不得仅灰掉选项（§4.3）。
  static List<StorageDeviceSummary> _targetCandidates(CopyConfigState state) {
    return state.targetCandidates;
  }

  static bool _isLastUsedForBatch(
    String mediaId,
    BuildContext context,
    String? batchId,
  ) {
    final id = batchId?.trim();
    if (id == null || id.isEmpty) return false;
    final dependencies = BirdCompanionScope.maybeOf(context);
    if (dependencies == null) return false;
    return dependencies.settingsStore.read().batchTargetPreferences[id] == mediaId;
  }

  Widget _conflictSection(BuildContext context) => _SectionCard(
    title: '同名文件处理（必选）',
    child: Column(
      children: [
        for (final strategy in ConflictStrategy.values)
          _RadioOption<ConflictStrategy>(
            value: strategy,
            selected: state.conflictStrategy == strategy,
            title: strategy.label,
            subtitle: _conflictSubtitle(strategy),
            onTap: () => onConflictSelected(strategy),
          ),
      ],
    ),
  );

  Widget _reviewExportSection(BuildContext context) => _SectionCard(
    title: '随副本保存审阅信息',
    child: Column(
      children: [
        SwitchListTile(
          key: const Key('copy-review-export-toggle'),
          contentPadding: EdgeInsets.zero,
          secondary: const Icon(Icons.description_outlined, color: AppColors.brand),
          title: const Text('保存 XMP 与审阅 CSV', style: TextStyle(fontWeight: FontWeight.w700)),
          subtitle: Text(state.reviewExportReady ? '在目标盘写入评分、标签、鸟种和保留状态' : '当前盒子尚未开放审阅信息导出，仍可正常复制照片'),
          value: state.reviewExport.enabled,
          onChanged: state.loadingDevices || !state.reviewExportReady ? null : onReviewExportChanged,
        ),
        if (state.reviewExport.enabled)
          const Align(
            alignment: Alignment.centerLeft,
            child: Text('写入策略由盒子固定为 safe_embed_first。'),
          ),
      ],
    ),
  );

  Widget _previewHint(BuildContext context) => _SectionCard(
    title: '获取预检',
    child: Text(
      state.canFetchPreview ? '点击下方按钮获取复制预检：照片数、文件数、预计写入量与目标空间。' : _previewRequirementText(),
      style: const TextStyle(color: AppColors.inkMuted, fontSize: 13, height: 1.5),
    ),
  );

  String _previewRequirementText() {
    if (state.scope == CopyScope.selectedAssets && state.selectionId == null) {
      return '需要先创建选择快照，请返回相册重新发起。';
    }
    // 设备与策略都齐了却仍不可预检时，唯一残项是 scope 可用性；把盒子的
    // 不可用原因透出，而不是停在含糊的「请选择完整配置」（现场排查发现：
    // 全量备份被 scope-options 判 unavailable 时按钮禁用原因无处显示）。
    if (state.conflictStrategy != null && state.sourceMediaId != null && state.targetMediaId != null) {
      final option = state.currentScopeOption;
      if (option != null && !option.available) {
        return option.unavailableReason == 'unsupported'
            ? '当前盒子不支持${state.scope.label}，请返回任务中心改用其他复制方式。'
            : '当前复制范围暂不可用（${option.unavailableReason ?? '盒子未提供原因'}），请稍后重试。';
      }
    }
    if (state.conflictStrategy == null) return '请先选择同名文件处理策略，再获取预检。';
    if (state.sourceMediaId == null || state.targetMediaId == null) {
      return '请先选择源设备与目标设备，再获取预检。';
    }
    return '请选择完整配置后获取预检。';
  }

  static String _pairPolicySubtitle(PairPolicy policy) => switch (policy) {
    PairPolicy.rawOnly => '仅复制 RAW；没有 RAW 的照片不复制（默认）',
    PairPolicy.jpegOnly => '优先复制 JPEG/HEIF，独立成片时按保留规则处理，无成片时该项记为不适用',
    PairPolicy.both => 'RAW 与 JPEG/HEIF 都复制',
  };

  static String _conflictSubtitle(ConflictStrategy strategy) => switch (strategy) {
    ConflictStrategy.skip => '保留目标盘已有文件，该项记为已跳过',
    ConflictStrategy.overwrite => '先写入临时文件并校验，最后原子替换',
    ConflictStrategy.keepBoth => '文件名加 (1)(2) 后缀，两份都保留',
  };
}

class CopyFinalConfirmationStep extends StatelessWidget {
  const CopyFinalConfirmationStep({
    super.key,
    required this.state,
    required this.onBack,
    required this.onRefreshPreview,
    required this.onSubmit,
    this.lowBatteryPercent,
    this.onInspectChanged,
  });

  final CopyConfigState state;
  final VoidCallback? onBack;
  final VoidCallback? onRefreshPreview;
  final VoidCallback onSubmit;
  final int? lowBatteryPercent;
  final ValueChanged<bool>? onInspectChanged;

  @override
  Widget build(BuildContext context) {
    final preview = state.preview;
    final blockReason = state.submissionBlockReason;
    final canSubmit = blockReason == null && !state.loadingPreview && !state.submitting;
    return _CopyFlowFrame(
      key: const Key('copy-final-confirmation-step'),
      title: '确认复制',
      subtitle: '步骤 2 / 2 · 最后确认',
      loading: state.loadingPreview || state.submitting,
      onBack: onBack,
      footer: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _StateMessages(state: state),
          if (state.planNotice != null)
            Text(
              state.planNotice!,
              key: const Key('copy-plan-changed'),
              style: const TextStyle(color: AppColors.warning),
            ),
          if (state.loadingPreview || state.checkingPlan) TextButton(onPressed: context.read<CopyConfigCubit>().cancelPlanVerification, child: const Text('取消核对')),
          SizedBox(
            width: double.infinity,
            height: 54,
            child: FilledButton(
              key: const Key('copy-final-submit'),
              onPressed: canSubmit ? onSubmit : null,
              child: Text(
                state.checkingPlan
                    ? '正在核对预检…'
                    : state.submitting
                    ? '正在创建任务…'
                    : '开始复制',
              ),
            ),
          ),
          if (blockReason != null) ...[
            const SizedBox(height: 8),
            Text(blockReason, style: const TextStyle(color: AppColors.danger, fontSize: 12.5)),
          ],
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: OutlinedButton(
              key: const Key('copy-return-to-edit'),
              onPressed: state.loadingPreview || state.submitting ? null : onBack,
              child: const Text('返回修改'),
            ),
          ),
        ],
      ),
      children: [
        if (preview == null) ...[
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  if (state.loadingPreview) const LinearProgressIndicator(),
                  Text(state.preflightNotice ?? '请重新获取预检后开始复制。'),
                  TextButton(key: const Key('copy-recheck-preview'), onPressed: state.loadingPreview || state.submitting || !state.sessionAvailable ? null : onRefreshPreview, child: const Text('重新预检')),
                ],
              ),
            ),
          ),
        ] else ...[
          Card(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
              child: Column(
                children: [
                  _SummaryRow(icon: Icons.photo_library_outlined, label: '复制范围', value: _scopeLabel(state)),
                  _SummaryRow(icon: Icons.sd_card_outlined, label: '源设备', value: preview.source.presentationName),
                  _SummaryRow(icon: Icons.save_alt_rounded, label: '目标设备', value: preview.target.presentationName),
                  _SummaryRow(icon: Icons.photo_outlined, label: '候选与预计写入', value: '${_formatCount(preview.logicalPhotoCount)} 个候选项 · ${_formatCount(preview.plannedFileCount)} 个文件将写入'),
                  if (preview.skippedFileCount != null)
                    _SummaryRow(icon: Icons.skip_next_outlined, label: '预计同名跳过', value: '${_formatCount(preview.skippedFileCount!)} 个文件'),
                  if (!state.fullBackup)
                    _SummaryRow(icon: Icons.rate_review_outlined, label: '待确认', value: _pendingReviewLabel(preview.pendingReviewCount)),
                  _SummaryRow(icon: Icons.list_alt, label: '计划核对', value: state.planIntegrity?.verified == true ? state.planIntegrity!.summary : state.planIntegrity?.message ?? '正在核对预检…'),
                  if (state.loadingPreview) const LinearProgressIndicator(),
                  if (state.fullBackup) ...[
                    _SummaryRow(icon: Icons.videocam_outlined, label: '视频 / 伴随文件', value: '${_formatCount(preview.videoCount)} / ${_formatCount(preview.companionCount)}'),
                  ] else ...[
                    _SummaryRow(icon: Icons.camera_outlined, label: '计划写入 RAW / 渲染照片', value: '${_formatCount(preview.rawCount)} / ${_formatCount(preview.jpegCount)}'),
                    // §3.4 必显项：RAW+JPEG 策略（全量备份不生效，§6.2）。
                    _SummaryRow(icon: Icons.tune_rounded, label: 'RAW+JPEG 策略', value: state.pairPolicy.label),
                  ],
                  _SummaryRow(icon: Icons.shield_outlined, label: '同名文件处理', value: state.conflictStrategy?.label ?? '未选择'),
                  _SummaryRow(icon: Icons.description_outlined, label: '审阅信息', value: _reviewExportLabel(state)),
                  _SummaryRow(icon: Icons.data_usage_rounded, label: '预计写入量', value: _formatBytes(preview.totalBytes)),
                  _SummaryRow(
                    icon: Icons.space_bar_rounded,
                    label: '目标剩余空间 / 安全余量',
                    value: '${_formatBytes(preview.targetFreeBytes)} / ${_formatBytes(preview.safetyReserveBytes)}',
                    divider: false,
                  ),
                ],
              ),
            ),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('copy-preview-items-open'),
              onPressed: () async {
                final repository = BirdCompanionScope.maybeOf(context)?.copyJobRepository;
                if (repository == null) return;
                onInspectChanged?.call(true);
                try {
                  await showCopyPreviewItemsSheet(
                    context,
                    repository: repository,
                    previewToken: preview.previewToken,
                    summaryFileCount: preview.plannedFileCount,
                    verifiedPlan: state.planIntegrity,
                  );
                } finally {
                  onInspectChanged?.call(false);
                }
              },
              icon: const Icon(Icons.list_alt_rounded, size: 18),
              label: Text('查看预检明细（${state.planIntegrity?.verified == true ? '${state.planIntegrity!.items.length} 条' : '尚未核对完成'}）'),
            ),
          ),
          if (!state.loadingPreview && !state.submitting && state.submissionBlockReason != null) TextButton(key: const Key('copy-recheck-preview'), onPressed: state.sessionAvailable ? onRefreshPreview : null, child: const Text('重新预检')),
          const SizedBox(height: 12),
          Container(
            key: const Key('copy-production-safety-notice'),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: AppColors.brandLight.withValues(alpha: .48),
              borderRadius: BorderRadius.circular(14),
            ),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.verified_user_outlined, color: AppColors.brand),
                SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '不会修改或删除相机存储卡中的原始照片。\n复制期间请勿拔出目标存储设备。',
                    style: TextStyle(height: 1.45),
                  ),
                ),
              ],
            ),
          ),
          if (lowBatteryPercent != null) ...[
            const SizedBox(height: 12),
            Container(
              key: const Key('copy-low-battery-warning'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: AppColors.amberLight,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Row(
                children: [
                  const Icon(Icons.battery_alert_rounded, color: AppColors.pending),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text('盒子电量仅剩 $lowBatteryPercent%，建议连接电源后再复制。'),
                  ),
                ],
              ),
            ),
          ],
          if (preview.isExpired) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                const Icon(Icons.timer_off_outlined, color: AppColors.danger, size: 18),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    '预检已过期，请重新获取后再创建任务。',
                    style: TextStyle(color: AppColors.danger, fontSize: 13),
                  ),
                ),
                TextButton(onPressed: onRefreshPreview, child: const Text('重新获取')),
              ],
            ),
          ],
        ],
      ],
    );
  }

  static String _scopeLabel(CopyConfigState state) => switch (state.scope) {
    CopyScope.selectedAssets => '已选择 ${state.selectionPhotoCount ?? 0} 张',
    CopyScope.keptAssets => '旧版已保留范围（rc3 不再使用）',
    CopyScope.filteredAssets => '复制筛选结果',
    CopyScope.recognizedAssets => '复制已识别',
    CopyScope.batchAllAssets => '复制本批次全部照片',
    CopyScope.mediaFullBackup => '摄影资料全量备份',
  };

  static String _reviewExportLabel(CopyConfigState state) {
    final config = state.reviewExport;
    if (!config.enabled) return '不向目标盘导出审阅信息';
    return config.embedIntoSupportedCopy ? 'XMP + CSV，支持格式嵌入副本' : 'XMP + CSV（不嵌入副本）';
  }
}

class _RadioOption<T> extends StatelessWidget {
  const _RadioOption({
    required this.value,
    required this.selected,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final T value;
  final bool selected;
  final String title;
  final String subtitle;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 6),
    child: InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Row(
          children: [
            Icon(
              selected ? Icons.radio_button_checked : Icons.radio_button_off,
              color: selected ? AppColors.brand : AppColors.inkMuted,
              size: 23,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: selected ? AppColors.forestDeep : AppColors.inkMuted,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: const TextStyle(color: AppColors.inkMuted, fontSize: 12),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _CopyFlowFrame extends StatelessWidget {
  const _CopyFlowFrame({
    super.key,
    required this.title,
    required this.subtitle,
    required this.children,
    required this.footer,
    required this.loading,
    this.onBack,
  });

  final String title;
  final String subtitle;
  final List<Widget> children;
  final Widget footer;
  final bool loading;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) => Scaffold(
    backgroundColor: AppColors.paper,
    body: Stack(
      children: [
        const Positioned.fill(child: TaskNatureBackground()),
        SafeArea(
          child: Column(
            children: [
              _CopyFlowHeader(title: title, subtitle: subtitle, onBack: onBack),
              if (loading) const LinearProgressIndicator(minHeight: 2),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
                  children: children,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
                child: footer,
              ),
            ],
          ),
        ),
      ],
    ),
  );
}

class _CopyFlowHeader extends StatelessWidget {
  const _CopyFlowHeader({required this.title, required this.subtitle, this.onBack});

  final String title;
  final String subtitle;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(1);
    final height = (100 + 72 * (textScale - 1)).clamp(100, 160).toDouble();
    return Semantics(
      key: const Key('copy-flow-titlebar'),
      container: true,
      header: true,
      label: '$title，$subtitle',
      child: SizedBox(
        height: height,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
          child: NavigationToolbar(
            leading: SizedBox(
              width: 48,
              child: IconButton(
                key: const Key('copy-flow-back'),
                tooltip: '返回',
                onPressed: onBack,
                icon: const Icon(Icons.arrow_back_ios_new_rounded, color: AppColors.forestDeep),
              ),
            ),
            middle: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    key: const Key('copy-flow-title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: AppColors.forestDeep,
                      fontSize: 24,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    subtitle,
                    key: const Key('copy-flow-subtitle'),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: AppColors.mutedInk, fontSize: 14),
                  ),
                ],
              ),
            ),
            trailing: const SizedBox(width: 48),
            centerMiddle: true,
            middleSpacing: 0,
          ),
        ),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.title, required this.child});

  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 16, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              title,
              style: const TextStyle(
                color: AppColors.forestDeep,
                fontSize: 19,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
          const SizedBox(height: 10),
          child,
        ],
      ),
    ),
  );
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(left: 4, bottom: 8),
    child: Text(
      text,
      style: const TextStyle(
        color: AppColors.forestDeep,
        fontSize: 19,
        fontWeight: FontWeight.w800,
      ),
    ),
  );
}

class _SummaryRow extends StatelessWidget {
  const _SummaryRow({
    required this.icon,
    required this.label,
    required this.value,
    this.divider = true,
  });

  final IconData icon;
  final String label;
  final String value;
  final bool divider;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 58),
        child: Row(
          children: [
            Icon(icon, color: AppColors.brand),
            const SizedBox(width: 12),
            Expanded(
              child: Text(label, style: const TextStyle(fontWeight: FontWeight.w700)),
            ),
            const SizedBox(width: 12),
            Flexible(
              child: Text(
                value,
                textAlign: TextAlign.end,
                style: const TextStyle(
                  color: AppColors.forestDeep,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
          ],
        ),
      ),
      if (divider) const Divider(height: 1),
    ],
  );
}

class _StateMessages extends StatelessWidget {
  const _StateMessages({required this.state});

  final CopyConfigState state;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      // RC3 能力门控：预检 COPY_SCOPE_UNSUPPORTED（01 文档 §二 P0-2），
      // 不得进入创建流程；琥珀提示而非错误红字。
      if (state.loadingPreview) const Text('正在核对预检…', key: Key('copy-plan-checking')),
      if (state.planIntegrity?.message != null)
        Text(
          state.planIntegrity!.message!,
          key: const Key('copy-plan-integrity-notice'),
          style: const TextStyle(color: AppColors.danger, fontSize: 12.5),
        ),
      if (state.scopeUnavailable) ...[
        const SizedBox(height: 8),
        Container(
          key: const Key('copy-scope-unavailable-notice'),
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: AppColors.amberLight,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: AppColors.warning.withValues(alpha: .4)),
          ),
          child: const Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.warning_amber_rounded, color: AppColors.warning, size: 22),
              SizedBox(width: 8),
              Expanded(
                child: Text(
                  '当前盒子不支持全量备份，本次不会创建任务。'
                  '可以使用「复制照片」按批次或按选择复制。',
                  style: TextStyle(fontSize: 13, height: 1.35),
                ),
              ),
            ],
          ),
        ),
      ],
      if (state.devicesError != null) ...[
        const SizedBox(height: 8),
        Text(
          _errorText(state.devicesError!),
          style: const TextStyle(color: AppColors.danger, fontSize: 12.5),
        ),
      ],
      if (state.preflightNotice != null) ...[
        const SizedBox(height: 8),
        Text(
          state.preflightNotice!,
          key: const Key('copy-preflight-notice'),
          style: const TextStyle(color: AppColors.inkMuted, fontSize: 12.5),
        ),
      ],
      if (!state.submitted)
        TextButton.icon(
          key: const Key('copy-refresh-devices'),
          onPressed: state.refreshingDevices || state.loadingDevices || state.submitting ? null : () => context.read<CopyConfigCubit>().refreshDevices(),
          icon: const Icon(Icons.refresh_rounded),
          label: Text(state.refreshingDevices ? '正在检测设备…' : '重新检测设备'),
        ),
      if (state.error != null && !state.scopeUnavailable) ...[
        const SizedBox(height: 8),
        Text(
          _errorText(state.error!),
          style: const TextStyle(color: AppColors.danger, fontSize: 12.5),
        ),
      ],
    ],
  );

  static String _errorText(Object error) {
    final message = UserMessageMapper.fromCopyConfigurationError(error);
    return '${message.title}：${message.message}';
  }
}

class _LoadingPlaceholder extends StatelessWidget {
  const _LoadingPlaceholder();

  @override
  Widget build(BuildContext context) => const Card(
    child: SizedBox(height: 96, child: Center(child: CircularProgressIndicator())),
  );
}

/// v10 返修问题 6：占用态提供"查看当前任务"入口，不再诱导反复检测设备。
class _OccupiedJobHint extends StatelessWidget {
  const _OccupiedJobHint({this.task});
  final BlockingCopyTask? task;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 8),
    child: Row(
      children: [
        const Icon(Icons.schedule_rounded, size: 16, color: AppColors.pending),
        const SizedBox(width: 6),
        const Expanded(
          child: Text('设备正被进行中的复制任务占用，任务结束后自动恢复。', style: TextStyle(color: AppColors.pending, fontSize: 12.5)),
        ),
        _ViewCurrentJobButton(task: task),
      ],
    ),
  );
}

class _EmptyDeviceHint extends StatelessWidget {
  const _EmptyDeviceHint(this.text, {this.occupiedHint = false});

  final String text;

  /// v10 问题 6：占用不是断线，图标与语义与"设备拔出"区分。
  final bool occupiedHint;

  @override
  Widget build(BuildContext context) => Card(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Row(
        children: [
          Icon(occupiedHint ? Icons.schedule_rounded : Icons.usb_off_rounded, color: occupiedHint ? AppColors.pending : AppColors.inkMuted),
          const SizedBox(width: 10),
          Expanded(
            child: Text(occupiedHint ? '设备正被进行中的复制任务占用，任务结束后自动恢复。' : text, style: const TextStyle(color: AppColors.inkMuted, fontSize: 13)),
          ),
          if (occupiedHint) const _ViewCurrentJobButton(),
        ],
      ),
    ),
  );
}

/// v10 返修问题 6：占用态提供"查看当前任务"入口，不再诱导反复检测设备。
class _ViewCurrentJobButton extends StatelessWidget {
  const _ViewCurrentJobButton({this.task});
  final BlockingCopyTask? task;

  @override
  Widget build(BuildContext context) => TextButton(
    key: const Key('copy-view-current-job'),
    onPressed: () {
      final blocking = task;
      if (blocking?.kind == 'copy') {
        Navigator.of(context).pushNamed(BirdRoutes.copyJobDetail, arguments: CopyJobDetailArgs(blocking!.id));
      } else if (blocking?.kind == 'smart_follow') {
        Navigator.of(context).pushNamed(BirdRoutes.smartFollowRun, arguments: SmartFollowRunArgs(blocking!.id));
      } else {
        Navigator.of(context).pushNamed(BirdRoutes.copyJobs);
      }
    },
    child: const Text('查看当前任务'),
  );
}

String _formatBytes(int bytes) => bytes >= 1024 * 1024 * 1024 ? '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(1)} GB' : '${(bytes / 1024 / 1024).toStringAsFixed(0)} MB';

String _formatCount(int value) => value.toString().replaceAllMapped(
  RegExp(r'(\d)(?=(\d{3})+$)'),
  (match) => '${match[1]},',
);

/// 待确认数量的口径是「个文件」（后端 P1），不是张数。
///
/// 字段缺失时只能说「暂不可用」，不能显示成 0——那会让人以为没有待确认。
String _pendingReviewLabel(int? count) {
  if (count == null) return '待确认数量暂不可用';
  if (count == 0) return '没有待确认';
  return '${_formatCount(count)} 个文件还没定';
}
