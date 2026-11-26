import 'dart:async';

import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/app_router.dart';
import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/app/theme/app_spacing.dart';
import 'package:aves/bird_companion/core/errors/user_message_mapper.dart';
import 'package:aves/bird_companion/core/widgets/error_notice.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_job_models.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_job_repository.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_timeline.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_job_presentation.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_models.dart';
import 'package:aves/bird_companion/features/copy/presentation/copy_job_detail_cubit.dart';
import 'package:aves/bird_companion/features/copy/presentation/copy_metadata_page.dart';
import 'package:aves/bird_companion/features/copy/presentation/widgets/copy_job_timeline.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_design_components.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_nature_background.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';

class CopyJobDetailPage extends StatefulWidget {
  const CopyJobDetailPage({super.key, required this.copyJobId, this.deviceId, this.createdJob, this.repository, this.deviceReader, this.canRead, this.sessionRecovering, this.sessionWrongDevice, this.onReconnect});

  final String copyJobId;
  final String? deviceId;
  final CopyJobSummary? createdJob;
  final CopyJobRepository? repository;
  final Future<CopyDeviceList> Function()? deviceReader;

  /// 测试/嵌入方可注入；生产从 DeviceSessionCubit 推导。
  final bool Function()? canRead;
  final bool Function()? sessionRecovering;
  final bool Function()? sessionWrongDevice;
  final Future<bool> Function()? onReconnect;

  @override
  State<CopyJobDetailPage> createState() => _CopyJobDetailPageState();
}

class _CopyJobDetailPageState extends State<CopyJobDetailPage> {
  String? _deviceId;

  @override
  void didUpdateWidget(CopyJobDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.copyJobId != widget.copyJobId || oldWidget.deviceId != widget.deviceId) _deviceId = null;
  }

  @override
  Widget build(BuildContext context) {
    // Resolve inherited dependencies before provider.create, never inside it.
    final dependencies = widget.repository == null ? BirdCompanionScope.maybeOf(context) : null;
    final repository = widget.repository ?? dependencies!.copyJobRepository;
    _deviceId ??= widget.deviceId ?? dependencies?.deviceSessionCubit.state.device?.id;
    final deviceId = _deviceId;
    final jobId = widget.copyJobId;
    return BlocProvider<CopyJobDetailCubit>(
      key: ValueKey((jobId, deviceId, repository)),
      create: (_) => CopyJobDetailCubit(
        repository,
        copyJobId: jobId,
        deviceId: deviceId,
        deviceReader: widget.deviceReader ?? dependencies?.copyRepository.devices,
        dataChanges: dependencies?.dataChangeBus,
        activeJobs: dependencies?.activeCopyJobs,
        diagnostics: dependencies?.copyDiagnostics,
        detailReader: dependencies == null ? null : (trigger) => dependencies.copyJobRecovery.readJob(deviceId ?? '', jobId, trigger: trigger),
        canRead: widget.canRead ?? (dependencies == null ? null : () => deviceId != null && dependencies.copyJobRecovery.canRead(deviceId)),
        sessionRefreshes: dependencies?.copyJobRecovery.sessionRefreshes,
        sessionRecovering:
            widget.sessionRecovering ??
            (dependencies == null
                ? null
                : () {
                    final session = dependencies.deviceSessionCubit.state;
                    return session.isVerifying && (deviceId == null || session.device?.id == deviceId);
                  }),
        sessionWrongDevice:
            widget.sessionWrongDevice ??
            (dependencies == null
                ? null
                : () {
                    final session = dependencies.deviceSessionCubit.state;
                    return session.isConnected && deviceId != null && session.device?.id != deviceId;
                  }),
        onReconnect: widget.onReconnect ?? (dependencies == null ? null : () => dependencies.deviceSessionCubit.verifySavedSession(expectedDeviceId: deviceId, restart: true, intent: 'copy_retry')),
      ),
      child: _CopyJobDetailView(createdJob: widget.createdJob),
    );
  }
}

class _CopyJobDetailView extends StatefulWidget {
  const _CopyJobDetailView({this.createdJob});
  final CopyJobSummary? createdJob;

  @override
  State<_CopyJobDetailView> createState() => _CopyJobDetailViewState();
}

class _CopyJobDetailViewState extends State<_CopyJobDetailView> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    context.read<CopyJobDetailCubit>().startPolling(foreground: lifecycle == null || lifecycle == AppLifecycleState.resumed);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    context.read<CopyJobDetailCubit>().setForeground(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final cubit = context.read<CopyJobDetailCubit>();
    return Scaffold(
      appBar: AppBar(title: const Text('复制任务详情')),
      body: Stack(
        fit: StackFit.expand,
        children: [
          const TaskNatureBackground(),
          BlocConsumer<CopyJobDetailCubit, CopyJobDetailState>(
            listener: (context, state) {
              final notice = state.notice;
              if (notice != null) {
                ScaffoldMessenger.of(context)
                  ..hideCurrentSnackBar()
                  ..showSnackBar(SnackBar(content: Text(notice)));
                cubit.consumeNotice();
              }
            },
            builder: (context, state) {
              final recovering = cubit.recovering;
              if (state.detail == null) {
                if (state.loading && state.error == null) return const Center(child: CircularProgressIndicator());
                final error = state.error;
                final wrongDevice = cubit.wrongDevice;
                return _FirstLoadErrorView(
                  jobId: cubit.copyJobId,
                  recovering: recovering,
                  title: recovering
                      ? '正在恢复连接/同步任务状态'
                      : !cubit.deviceAvailable
                      ? wrongDevice
                            ? '当前连接的是另一个盒子'
                            : '请连接原盒子'
                      : state.jobMissing
                      ? '任务已不存在或已被清理'
                      : error == null
                      ? '正在读取任务'
                      : UserMessageMapper.fromError(error).title,
                  message: recovering
                      ? '复制可能仍在盒子端继续，正在重新连接并同步最新进度。'
                      : !cubit.deviceAvailable
                      ? wrongDevice
                            ? '检测到当前连接的不是创建此任务的盒子，请切回原盒子后重试。'
                            : '连接创建此任务的盒子后，将自动继续读取进度。'
                      : error == null
                      ? '正在读取盒子上的任务状态。'
                      : UserMessageMapper.fromError(error).message,
                  automatic: recovering || (!state.jobMissing && cubit.deviceAvailable),
                  onRetry: cubit.retryConnection,
                  createdJob: widget.createdJob,
                );
              }
              return _DetailView(
                state: state,
                deviceAvailable: cubit.deviceAvailable,
                recovering: recovering,
                onRefresh: cubit.load,
                onRetryConnection: cubit.retryConnection,
                onRetrySupplemental: cubit.retrySupplemental,
                onAction: cubit.act,
                onLoadMoreFailed: cubit.loadMoreFailedItems,
                sourceMissing: state.detail!.errorCode == 'COPY_SOURCE_NOT_PRESENT' || _knownOffline(state.detail!.sourceDevice, state.sourceNameSnapshot, state.devices, state.devicesFresh),
                targetMissing: state.detail!.errorCode == 'COPY_TARGET_NOT_PRESENT' || _knownOffline(state.detail!.targetDevice, state.targetNameSnapshot, state.devices, state.devicesFresh),
              );
            },
          ),
        ],
      ),
    );
  }
}

/// Only explicit offline rows certify removal; a storage provider may filter
/// busy devices from an otherwise fresh list.
bool _knownOffline(CopyJobDeviceSnapshot? snapshot, CopyJobDeviceSnapshot? retained, List<StorageDeviceSummary> devices, bool fresh) {
  final id = retained?.mediaId ?? snapshot?.mediaId;
  if (id == null || !fresh) return false;
  return devices.where((device) => device.mediaId == id).firstOrNull?.online == false;
}

/// v10 问题 4：回前台/会话恢复时先显示恢复中，不闪红条。
class _RecoveringNotice extends StatelessWidget {
  const _RecoveringNotice({this.onRetry});

  final Future<void> Function()? onRetry;

  @override
  Widget build(BuildContext context) => Container(
    key: const Key('copy-job-recovering'),
    width: double.infinity,
    margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: AppColors.amberLight,
      borderRadius: BorderRadius.circular(12),
      border: Border.all(color: AppColors.warning.withValues(alpha: .4)),
    ),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(
          width: 18,
          height: 18,
          child: CircularProgressIndicator(strokeWidth: 2.2, color: AppColors.warning),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                '正在恢复连接/同步任务状态',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13, color: AppColors.ink),
              ),
              const SizedBox(height: 2),
              const Text('复制可能仍在盒子端继续，恢复后会自动同步最新进度。', style: TextStyle(fontSize: 12, color: AppColors.inkMuted)),
              if (onRetry != null)
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton(
                    key: const Key('copy-job-recovering-retry'),
                    onPressed: onRetry,
                    child: const Text('重试连接'),
                  ),
                ),
            ],
          ),
        ),
      ],
    ),
  );
}

/// Scheduling belongs to the Cubit, so loading/error rebuilds cannot reset it.
class _FirstLoadErrorView extends StatelessWidget {
  const _FirstLoadErrorView({required this.jobId, required this.title, required this.message, required this.automatic, required this.onRetry, this.createdJob, this.recovering = false});
  final String jobId, title, message;
  final bool automatic, recovering;
  final Future<void> Function() onRetry;
  final CopyJobSummary? createdJob;

  @override
  Widget build(BuildContext context) => ListView(
    children: [
      if (recovering) _RecoveringNotice(onRetry: onRetry) else ErrorNotice(title: title, message: message, onRetry: onRetry),
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
        child: Text('任务编号 $jobId', style: const TextStyle(color: AppColors.inkMuted, fontSize: 12.5)),
      ),
      if (createdJob != null)
        Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: Text('任务已创建；创建时状态：${CopyJobState.fromWire(createdJob!.state).label}。当前进度正在读取。'),
        ),
      if (automatic)
        const Padding(
          padding: EdgeInsets.all(AppSpacing.md),
          child: Text('盒子上的任务可能仍在继续，将自动重试读取进度；也可手动重试。', style: TextStyle(color: AppColors.inkMuted, fontSize: 12.5)),
        ),
      TextButton(onPressed: () => Navigator.of(context).pushReplacementNamed(BirdRoutes.copyJobs), child: const Text('查看复制任务列表')),
    ],
  );
}

class _DetailView extends StatelessWidget {
  const _DetailView({
    required this.state,
    required this.deviceAvailable,
    required this.recovering,
    required this.onRefresh,
    required this.onRetryConnection,
    required this.onRetrySupplemental,
    required this.onAction,
    required this.onLoadMoreFailed,
    this.sourceMissing = false,
    this.targetMissing = false,
  });
  final CopyJobDetailState state;
  final bool deviceAvailable, recovering, sourceMissing, targetMissing;
  final Future<void> Function() onRefresh, onRetryConnection, onRetrySupplemental;
  final ValueChanged<CopyAllowedAction> onAction;
  final VoidCallback onLoadMoreFailed;

  @override
  Widget build(BuildContext context) {
    final detail = state.detail!;
    final progress = _progressFor(detail, state.report);
    final retryInCard = detail.state == CopyJobState.failed || (progress.failed ?? 0) > 0
        ? detail.allowedActions.contains(CopyAllowedAction.retryFailed)
        : false;
    return RefreshIndicator(
      onRefresh: onRefresh,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: [
          _WaitingBanner(state: detail.state, errorMessage: detail.errorMessage, copiedCount: progress.copied),
          _FailureCard(
            detail: detail,
            report: state.report,
            acting: state.acting || !deviceAvailable || state.jobMissing,
            onAction: onAction,
          ),
          _StateHeader(detail: detail, state: state),
          if (detail.parentSessionId != null)
            OutlinedButton.icon(
              key: const Key('copy-open-parent-session'),
              onPressed: deviceAvailable ? () => Navigator.of(context).pushNamed(BirdRoutes.smartFollowRun, arguments: detail.parentSessionId) : null,
              icon: const Icon(Icons.account_tree_outlined),
              label: const Text('查看所属智能复制主任务'),
            ),
          if (detail.state.isTerminal && deviceAvailable && BirdCompanionScope.maybeOf(context) != null)
            Builder(
              builder: (context) {
                final deps = BirdCompanionScope.of(context);
                String? contextKey() => deps.deviceSessionCubit.state.isConnected ? '${deps.deviceSessionCubit.state.device?.id}|${deps.apiClient.baseUri}|${deps.smartFollowRepository.deviceGeneration}' : null;
                final key = contextKey();
                if (key == null) return const SizedBox.shrink();
                return CopyMetadataEntry(
                  key: ValueKey(('copy-metadata', detail.copyJobId, key)),
                  createController: () => CopyMetadataController(client: deps.apiClient, storage: deps.cache, copyJobId: detail.copyJobId, deviceKey: key, currentKey: contextKey),
                );
              },
            ),
          if (recovering)
            _RecoveringNotice(onRetry: onRetryConnection)
          else if (state.error != null)
            ErrorNotice(
              title: state.jobMissing
                  ? '任务已不存在或已被清理'
                  : deviceAvailable
                  ? '暂时无法读取最新进度'
                  : '请连接原盒子',
              message: '以上为最后一次读取的状态。连接创建此任务的盒子后可继续读取。',
              onRetry: deviceAvailable ? onRefresh : onRetryConnection,
            ),
          _ProgressCard(detail: detail, report: state.report),
          const SizedBox(height: 12),
          CopyJobTimeline(
            timeline: CopyTimeline.compute(state: detail.state, stats: detail.stats, report: state.report, reviewExportEnabled: detail.reviewExportEnabled, events: state.events),
          ),
          const SizedBox(height: 12),
          _DeviceSnapshotCard(detail: detail, report: state.report, devices: state.devices, devicesFresh: state.devicesFresh, sourceSnapshot: state.sourceNameSnapshot, targetSnapshot: state.targetNameSnapshot),
          const SizedBox(height: 12),
          _ActionsSection(
            detail: detail,
            acting: state.acting || !deviceAvailable || state.jobMissing,
            onAction: onAction,
            sourceMissing: sourceMissing,
            targetMissing: targetMissing,
            // 失败卡里已经有一个「重新复制这 N 张」，这里不再重复给第二个主动作。
            excluded: retryInCard ? {CopyAllowedAction.retryFailed} : const {},
          ),
          if (state.eventsError != null || state.reportError != null || state.failedItemsError != null)
            ErrorNotice(
              title: '有一部分信息暂时读不到',
              message: '任务本身不受影响，稍后会自动重试读取。',
              onRetry: onRetrySupplemental,
            ),
          if (state.failedItems.isNotEmpty || detail.state.isTerminal) ...[
            const SizedBox(height: 12),
            _FailedItemsSection(state: state, onLoadMore: onLoadMoreFailed),
          ],
          if (state.report != null) ...[
            const SizedBox(height: 12),
            _ReportCard(report: state.report!, taskState: detail.state, timing: CopyTaskTiming.forTask(detail, state.report)),
          ],
          const SizedBox(height: 12),
          _EventsSection(state: state),
        ],
      ),
    );
  }
}

class _WaitingBanner extends StatelessWidget {
  const _WaitingBanner({required this.state, this.errorMessage, this.copiedCount});

  final CopyJobState state;
  final String? errorMessage;
  final int? copiedCount;

  /// 等待态是资源可恢复状态，不是任务失败。文案按 `07_状态与错误提示规范` §3 改写：
  /// 说清「为什么停」「插回去会怎样」，不再复述盒子内部的等待语。
  ({String title, String line}) get _copy => switch (state.wire) {
    'waiting_for_source' => (title: '相机卡被拔出来了', line: '插回去会自动接着复制。'),
    'waiting_for_target' => (title: '移动硬盘被拔出来了', line: '插回去会自动接着复制。'),
    'waiting_for_storage' => (title: '盒子暂时读不到存储', line: '正在等它回来，插好以后会自动接着复制。'),
    'pause_requested' => (title: '马上暂停', line: '当前这张复制完就停下来。'),
    'cancel_requested' => (title: '正在停止', line: '需要等盒子回话，已经复制好的照片不会删。'),
    _ => (title: '等待设备', line: '插回去会自动接着复制。'),
  };

  @override
  Widget build(BuildContext context) {
    // 只有等待类状态才出这条横幅；失败态由 `_FailureCard` 自己说清楚。
    final known = {
      'waiting_for_source',
      'waiting_for_target',
      'waiting_for_storage',
      'pause_requested',
      'cancel_requested',
    }.contains(state.wire);
    if (!known) return const SizedBox.shrink();
    final copy = _copy;
    final saved = (copiedCount ?? 0) > 0 ? '已经复制的 $copiedCount 张在硬盘里。' : null;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: AppColors.amberLight.withValues(alpha: .96),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: AppColors.warning.withValues(alpha: .4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.usb_off_outlined, color: AppColors.warning, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  copy.title,
                  style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.ink),
                ),
                const SizedBox(height: 4),
                Text(
                  copy.line,
                  style: const TextStyle(fontSize: 14, height: 1.4, color: AppColors.ink),
                ),
                if (saved != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    saved,
                    style: const TextStyle(fontSize: 13, height: 1.4, color: AppColors.inkMuted),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 错误四段式（`07` 规范 §2）：哪里错 → 为什么 → 数据安全吗 → 怎么办。
///
/// 不出现错误码：`任务失败原因（COPY_TASK_UNRECOVERABLE）` 这种写法对用户没有意义（§5-1）。
class _FailureCard extends StatelessWidget {
  const _FailureCard({
    required this.detail,
    this.report,
    required this.acting,
    required this.onAction,
  });

  final CopyJobDetail detail;
  final CopyReport? report;
  final bool acting;
  final ValueChanged<CopyAllowedAction> onAction;

  @override
  Widget build(BuildContext context) {
    final progress = _progressFor(detail, report);
    final failed = progress.failed;
    final copied = progress.copied;
    final retryAction = detail.allowedActions.contains(CopyAllowedAction.retryFailed) ? CopyAllowedAction.retryFailed : null;
    final show = detail.state == CopyJobState.failed || (failed ?? 0) > 0;
    if (!show) return const SizedBox.shrink();
    final title = (failed ?? 0) > 0 ? '有 $failed 张没复制成功' : '这次复制没能全部完成';
    final why = _failureReason(detail, failed);
    final saved = (copied ?? 0) > 0 ? '已经复制好的 $copied 张都在硬盘里，没有丢。' : null;
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(16),
      key: const Key('copy-job-failure-reason'),
      decoration: BoxDecoration(
        color: AppColors.dangerSoft,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: AppColors.danger.withValues(alpha: .38), width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.warning_amber_rounded, color: AppColors.danger, size: 24),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: AppColors.danger, height: 1.35),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(why, style: const TextStyle(fontSize: 15, height: 1.55, color: AppColors.ink)),
          if (saved != null) ...[
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.only(top: 10),
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: AppColors.danger.withValues(alpha: .3))),
              ),
              child: Text(
                saved,
                key: const Key('copy-job-failure-safe'),
                style: const TextStyle(fontSize: 14.5, height: 1.45, fontWeight: FontWeight.w700, color: AppColors.ink),
              ),
            ),
          ],
          if (retryAction != null) ...[
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              height: 52,
              child: FilledButton(
                key: const Key('copy-job-failure-retry'),
                onPressed: acting ? null : () => onAction(retryAction),
                style: FilledButton.styleFrom(backgroundColor: AppColors.forestPrimary),
                child: Text(
                  (failed ?? 0) > 0 ? '重新复制这 $failed 张' : '重新复制没成功的部分',
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 为什么失败：优先按错误码给出人话，盒子给的中文说明次之，最后兜底一句。
String _failureReason(CopyJobDetail detail, int? failed) {
  final raw = detail.errorMessage?.trim();
  final serverText = raw != null && raw.isNotEmpty && RegExp(r'[\u4e00-\u9fff]').hasMatch(raw) ? raw : null;
  final code = (detail.errorCode ?? '').toUpperCase();
  bool has(String needle) => code.contains(needle);
  if (has('INSUFFICIENT_SPACE') || has('DISK_FULL') || has('NO_SPACE') || has('ENOSPC')) {
    return failed == null ? '移动硬盘满了，剩下的放不下。' : '移动硬盘满了，剩下的 $failed 张放不下。';
  }
  if (has('TARGET_NOT_PRESENT') || has('TARGET_MISSING')) return '移动硬盘被拔出来了，剩下的没复制进去。';
  if (has('SOURCE_NOT_PRESENT') || has('SOURCE_MISSING')) return '相机卡被拔出来了，剩下的没读到。';
  if (has('STORAGE_UNAVAILABLE') || has('STORAGE_BLOCKED')) return '盒子暂时读不到存储，剩下的没复制。';
  if (serverText != null) return serverText;
  return '盒子没说明具体原因，可以重新复制没成功的部分。';
}

CopyTaskProgress _progressFor(CopyJobDetail detail, CopyReport? report) {
  if (report != null) {
    final reportHasCounts = [report.actualFileCount, report.copiedFiles, report.failedFiles, report.skippedFiles, report.notApplicableFiles].any((value) => value != null);
    if (detail.state.isTerminal && reportHasCounts) return CopyTaskProgress.fromReport(report, state: detail.state);
  }
  return CopyTaskProgress.fromStats(detail.stats, detail.state);
}

class _StateHeader extends StatelessWidget {
  const _StateHeader({required this.detail, required this.state});

  final CopyJobDetail detail;
  final CopyJobDetailState state;

  @override
  Widget build(BuildContext context) {
    final partial = state.report?.isPartialSuccess ?? false;
    final color = switch (detail.state.wire) {
      'completed' when !partial => AppColors.success,
      'completed' when partial => AppColors.warning,
      'completed_with_errors' => AppColors.warning,
      'failed' => AppColors.danger,
      'cancelled' => AppColors.inkMuted,
      _ => AppColors.forestPrimary,
    };
    return TaskSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  detail.isFullBackup ? '全量备份' : '照片复制',
                  style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800, color: AppColors.forestDeep),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
                decoration: BoxDecoration(
                  color: color.withValues(alpha: .12),
                  borderRadius: BorderRadius.circular(99),
                ),
                child: Text(
                  detail.state == CopyJobState.completed && partial ? '部分完成' : detail.state.label,
                  style: TextStyle(color: color, fontWeight: FontWeight.w700, fontSize: 12.5),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '任务编号 ${detail.copyJobId}',
            style: const TextStyle(fontSize: 12, color: AppColors.inkMuted),
          ),
        ],
      ),
    );
  }
}

/// Outcomes, byte counts and box timing remain distinct from job completion.
class _ProgressCard extends StatelessWidget {
  const _ProgressCard({required this.detail, this.report});
  final CopyJobDetail detail;
  final CopyReport? report;

  @override
  Widget build(BuildContext context) {
    final terminal = detail.state.isTerminal;
    final progress = _progressFor(detail, report);
    final timing = CopyTaskTiming.forTask(detail, terminal ? report : null);
    // 终态且有计数时改用四格结果，不再把「处理完成 93 项（复制 81，跳过 0，失败 12，不适用 0）」
    // 这种审计口吻扔给用户（`07` 规范 §2）。取消态保留「取消时已处理 30%」，那是有信息量的。
    final showOutcomes = terminal && detail.state != CopyJobState.cancelled && (progress.copied != null || progress.failed != null || progress.skipped != null);
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: TaskSurface(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TaskSectionTitle(showOutcomes ? '这次的结果' : '任务处理情况'),
            if (showOutcomes)
              _OutcomeGrid(progress: progress)
            else ...[
              if (progress.percent != null) ...[
                LinearProgressIndicator(key: const Key('copy-job-progress-bar'), value: progress.percent, minHeight: 9, color: AppColors.forestPrimary, backgroundColor: AppColors.forestSoft),
                Text('${detail.state.wire == 'cancelled' ? '取消时已处理 ' : ''}${(progress.percent! * 100).toStringAsFixed(0)}%', key: const Key('copy-job-progress-percent')),
              ] else
                const Text('进度百分比暂不可用', style: TextStyle(fontSize: 12, color: AppColors.inkMuted)),
              const SizedBox(height: 6),
              Text(
                progress.summary(detail.state),
                key: const Key('copy-job-outcomes'),
                style: const TextStyle(fontSize: 12.5, color: AppColors.inkMuted),
              ),
            ],
            if (!showOutcomes && progress.total != null) Text('盒子文件总数：${progress.total}', style: const TextStyle(fontSize: 12, color: AppColors.inkMuted)),
            if (progress.hasUnexpectedRemainder(detail.state))
              Text(
                progress.unprocessed! > 0 ? '统计未守恒：${progress.unprocessed} 项未归类（已处理 ${progress.processed} / 总数 ${progress.total}）' : '统计异常：已处理数超过盒子文件总数',
                key: const Key('copy-job-unclassified'),
                style: const TextStyle(fontSize: 12, color: AppColors.danger),
              ),
            if ((!terminal || report == null) && progress.copiedBytes != null) Text('已复制字节：${formatBytes(progress.copiedBytes!)}'),
            const SizedBox(height: 6),
            Text('${timing.elapsedTitle}：${timing.elapsedLabel}', key: const Key('copy-job-elapsed')),
            Text('${timing.speedTitle}：${timing.speedLabel}', key: const Key('copy-job-speed')),
            Text('统计来源：${timing.source}', style: const TextStyle(fontSize: 11, color: AppColors.inkMuted)),
            if (!detail.state.isTerminal && detail.stats?.currentFile?.trim().isNotEmpty == true) ...[
              const SizedBox(height: 4),
              Text(
                '当前：${detail.stats!.currentFile}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12, color: AppColors.inkMuted),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// 终态四格结果：已复制 / 跳过 / 失败 / 一共。
///
/// 用大字分开摆，替代「处理完成 93 项（复制 81，跳过 0，失败 12，不适用 0）」这种审计口吻。
class _OutcomeGrid extends StatelessWidget {
  const _OutcomeGrid({required this.progress});

  final CopyTaskProgress progress;

  @override
  Widget build(BuildContext context) {
    final scale = MediaQuery.textScalerOf(context).scale(1);
    final columns = scale >= 1.3 || MediaQuery.sizeOf(context).width < 360 ? 2 : 4;
    final cells = <({String label, int? count, Color color, Key key})>[
      (label: '已复制', count: progress.copied, color: AppColors.forestDeep, key: const Key('copy-outcome-copied')),
      (label: '跳过', count: progress.skipped, color: AppColors.inkMuted, key: const Key('copy-outcome-skipped')),
      (label: '失败', count: progress.failed, color: AppColors.danger, key: const Key('copy-outcome-failed')),
      (label: '一共', count: progress.total, color: AppColors.forestDeep, key: const Key('copy-outcome-total')),
    ];
    return Column(
      key: const Key('copy-job-outcomes'),
      children: [
        for (var start = 0; start < cells.length; start += columns)
          Row(
            children: [
              for (var index = start; index < start + columns && index < cells.length; index++)
                Expanded(child: _outcomeCell(cells[index])),
            ],
          ),
      ],
    );
  }

  Widget _outcomeCell(({String label, int? count, Color color, Key key}) cell) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 4),
    child: Column(
      children: [
        Text(
          cell.count == null ? '—' : '${cell.count}',
          key: cell.key,
          style: TextStyle(fontSize: 26, fontWeight: FontWeight.w800, color: cell.color, height: 1.15),
        ),
        const SizedBox(height: 4),
        Text(cell.label, style: const TextStyle(fontSize: 14, color: AppColors.inkMuted)),
      ],
    ),
  );
}

class _DeviceSnapshotCard extends StatelessWidget {
  const _DeviceSnapshotCard({required this.detail, this.report, this.devices = const [], this.devicesFresh = false, this.sourceSnapshot, this.targetSnapshot});

  final CopyJobDetail detail;
  final CopyReport? report;
  final List<StorageDeviceSummary> devices;
  final bool devicesFresh;
  final CopyJobDeviceSnapshot? sourceSnapshot, targetSnapshot;

  @override
  Widget build(BuildContext context) => TaskSurface(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const TaskSectionTitle('存储设备'),
        _deviceRow('源设备', copyTaskDeviceName(source: true, snapshot: sourceSnapshot ?? detail.sourceDevice, reportSnapshot: report?.sourceDevice, devices: devices, devicesFresh: devicesFresh)),
        const Divider(height: 20),
        _deviceRow('目标设备', copyTaskDeviceName(source: false, snapshot: targetSnapshot ?? detail.targetDevice, reportSnapshot: report?.targetDevice, devices: devices, devicesFresh: devicesFresh)),
      ],
    ),
  );

  Widget _deviceRow(String label, String name) => Row(
    children: [
      SizedBox(
        width: 72,
        child: Text(label, style: const TextStyle(color: AppColors.inkMuted, fontSize: 13)),
      ),
      Expanded(
        child: Text(
          name,
          style: const TextStyle(fontWeight: FontWeight.w600),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ],
  );
}

/// 动作区：只渲染后端 `allowed_actions` 返回的按钮（迁移对照 §3.5）。
class _ActionsSection extends StatelessWidget {
  const _ActionsSection({
    required this.detail,
    required this.acting,
    required this.onAction,
    this.sourceMissing = false,
    this.targetMissing = false,
    this.excluded = const {},
  });

  final CopyJobDetail detail;
  final bool acting;
  final bool sourceMissing, targetMissing;
  final Set<CopyAllowedAction> excluded;
  final ValueChanged<CopyAllowedAction> onAction;

  /// P1-7 回执：严格按 allowed_actions 提供动作，不因本地猜测禁用后端允许的
  /// resume；盘未回时 resume 只是立即重试，不会改绑其他盘。
  bool get _actionsEnabled => !acting && detail.stateVersionKnown;

  String? get _missingHint {
    if (sourceMissing) return '等待原相机卡：插回后可点“继续”立即重试，当前任务不会改用其他源设备。';
    if (targetMissing) return '等待原目标盘：插回后可点“继续”立即重试，不会自动更换其他目标盘。';
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final actions = detail.allowedActions.where((action) => !excluded.contains(action)).toList(growable: false);
    if (actions.isEmpty) return const SizedBox.shrink();
    return TaskSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const TaskSectionTitle('任务操作'),
          if (!detail.stateVersionKnown) const Text('任务版本暂不可用，请刷新后再操作。'),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              for (final action in actions)
                _ActionButton(
                  action: action,
                  enabled: _actionsEnabled,
                  onAction: onAction,
                ),
            ],
          ),
          if (acting) ...[
            const SizedBox(height: 10),
            const Text('正在发送指令…', style: TextStyle(fontSize: 12, color: AppColors.inkMuted)),
          ],
          if (_missingHint != null) ...[
            const SizedBox(height: 10),
            Row(
              key: const Key('copy-job-missing-device-hint'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.usb_off_outlined, size: 16, color: AppColors.warning),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    _missingHint!,
                    style: const TextStyle(fontSize: 12.5, color: AppColors.pending, height: 1.35),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.action,
    required this.enabled,
    required this.onAction,
  });

  final CopyAllowedAction action;
  final bool enabled;
  final ValueChanged<CopyAllowedAction> onAction;

  @override
  Widget build(BuildContext context) {
    final destructive = action == CopyAllowedAction.cancel;
    return OutlinedButton.icon(
      key: Key('copy-job-action-${action.wire}'),
      onPressed: enabled ? () => _run(context) : null,
      style: OutlinedButton.styleFrom(
        foregroundColor: destructive ? AppColors.danger : AppColors.forestPrimary,
        side: BorderSide(
          color: (destructive ? AppColors.danger : AppColors.forestPrimary).withValues(alpha: .5),
        ),
      ),
      icon: Icon(
        switch (action.wire) {
          'pause' => Icons.pause_circle_outline,
          'resume' => Icons.play_circle_outline,
          'cancel' => Icons.cancel_outlined,
          'retry_failed' => Icons.replay,
          'safe_remove_source' || 'safe_remove_target' => Icons.usb_outlined,
          _ => Icons.touch_app_outlined,
        },
        size: 18,
      ),
      label: Text(action.label),
    );
  }

  Future<void> _run(BuildContext context) async {
    switch (action.wire) {
      case 'pause':
        unawaited(
          _confirm(
            context,
            title: '暂停任务',
            message: '当前文件完成后暂停。已完成的副本保持不变，可随时继续。',
            onConfirm: () => onAction(action),
          ),
        );
      case 'cancel':
        unawaited(
          _confirm(
            context,
            title: '取消任务',
            message: '已完成的副本不会删除，未完成的文件项将停止复制。确定取消吗？',
            confirmLabel: '取消任务',
            onConfirm: () => onAction(action),
          ),
        );
      case 'safe_remove_source' || 'safe_remove_target':
        unawaited(
          _confirm(
            context,
            title: '安全移除设备',
            message: '盒子会先确认没有任务在写入该设备，确认后即可拔出。',
            onConfirm: () => onAction(action),
          ),
        );
      default:
        onAction(action);
    }
  }

  Future<void> _confirm(
    BuildContext context, {
    required String title,
    required String message,
    required VoidCallback onConfirm,
    String confirmLabel = '确定',
  }) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('再想想'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(confirmLabel),
          ),
        ],
      ),
    );
    if (confirmed == true) onConfirm();
  }
}

/// 失败项列表（cursor 分页加载更多，不前端去重）。
class _FailedItemsSection extends StatelessWidget {
  const _FailedItemsSection({required this.state, required this.onLoadMore});

  final CopyJobDetailState state;
  final VoidCallback onLoadMore;

  @override
  Widget build(BuildContext context) => TaskSurface(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TaskSectionTitle(state.failedItems.isEmpty ? '失败项' : '哪 ${state.failedItems.length} 张没成功'),
        if (state.failedItems.isEmpty)
          Text(state.failedItemsError == null ? '没有失败项。' : '失败项尚未读取，请重试。', style: const TextStyle(fontSize: 13, color: AppColors.inkMuted))
        else
          for (final (index, item) in state.failedItems.indexed)
            Padding(
              padding: EdgeInsets.only(bottom: index == state.failedItems.length - 1 ? 0 : 10),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.error_outline, size: 18, color: AppColors.danger),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          item.sourceRelativePath ?? item.copyItemId,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                        ),
                        Text(
                          item.failureText,
                          style: const TextStyle(fontSize: 12, color: AppColors.inkMuted),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        if (state.failedHasMore)
          TextButton(
            key: const Key('copy-job-failed-load-more'),
            onPressed: onLoadMore,
            child: const Text('加载更多失败项'),
          ),
      ],
    ),
  );
}

/// 终态报告卡：部分成功不得显示成成功（迁移对照 §3.6）。
/// 审阅导出结果（XMP/CSV/嵌入）有数据时必须展示，CSV 失败计为部分完成。
class _ReportCard extends StatelessWidget {
  const _ReportCard({required this.report, required this.taskState, required this.timing});

  final CopyReport report;
  final CopyJobState taskState;
  final CopyTaskTiming timing;

  @override
  Widget build(BuildContext context) {
    final partial = report.isPartialSuccess || taskState == CopyJobState.completedWithErrors;
    final unsuccessful = taskState == CopyJobState.failed || taskState == CopyJobState.cancelled;
    final accent = unsuccessful
        ? AppColors.danger
        : partial
        ? AppColors.warning
        : AppColors.success;
    final title = taskState == CopyJobState.failed
        ? '任务失败报告'
        : taskState == CopyJobState.cancelled
        ? '任务取消报告'
        : partial
        ? '部分完成（有失败或降级）'
        : '复制完成';
    return TaskSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(child: TaskSectionTitle(title)),
              Icon(
                unsuccessful
                    ? Icons.cancel_outlined
                    : partial
                    ? Icons.report
                    : Icons.verified_outlined,
                color: accent,
              ),
            ],
          ),
          Text(CopyTaskProgress.fromReport(report, state: taskState).summary(taskState), key: const Key('copy-report-outcomes')),
          _metric('实际文件数', '${report.actualFileCount ?? '—'}'),
          _metric('已复制', '${report.copiedFiles ?? '—'}'),
          _metric('失败', '${report.failedFiles ?? '—'}', danger: (report.failedFiles ?? 0) > 0),
          _metric('同名跳过', '${report.skippedFiles ?? '—'}'),
          _metric('不适用', '${report.notApplicableFiles ?? '—'}'),
          if (report.totalBytes != null) _metric('计划总字节', _bytes(report.totalBytes!)),
          if (report.copiedBytes != null || taskState.wire == 'cancelled')
            _metric('实际已复制字节', report.copiedBytes == null ? '暂不可用' : formatBytes(report.copiedBytes!)),
          _metric(timing.elapsedTitle, timing.elapsedLabel),
          _metric(timing.speedTitle, timing.speedLabel),
          Text('统计来源：${timing.source}', style: const TextStyle(fontSize: 11, color: AppColors.inkMuted)),
          if (_hasReviewExportMetrics) ...[
            const Divider(height: 20),
            _metric('审阅 XMP', '${report.xmpCount ?? '—'}'),
            _metric(
              '审阅 CSV',
              switch (report.csvStatus) {
                'success' => '已导出',
                'failed' => '导出失败',
                'pending' => '等待导出',
                'not_requested' => '未开启',
                _ => '状态未确认',
              },
              danger: report.csvStatus == 'failed',
            ),
            if ((report.exportFailedCount ?? 0) > 0) _metric('审阅导出失败', '${report.exportFailedCount}', danger: true),
            if (report.embedSuccessCount != null || report.embedDegradedCount != null)
              _metric(
                '嵌入副本',
                '${report.embedSuccessCount ?? '—'} 成功${(report.embedDegradedCount ?? 0) > 0 ? ' · ${report.embedDegradedCount} 降级外置' : ''}',
                danger: (report.embedDegradedCount ?? 0) > 0,
              ),
          ],
        ],
      ),
    );
  }

  /// 后端返回了任一审阅导出字段才渲染导出区（字段缺失不占位）。
  bool get _hasReviewExportMetrics => report.xmpCount != null || report.csvStatus != null || report.embedSuccessCount != null || report.embedDegradedCount != null;

  Widget _metric(String label, String value, {bool danger = false}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 3),
    child: Row(
      children: [
        Expanded(
          child: Text(label, style: const TextStyle(fontSize: 13, color: AppColors.inkMuted)),
        ),
        Text(
          value,
          style: TextStyle(
            fontWeight: FontWeight.w700,
            color: danger ? AppColors.danger : AppColors.forestDeep,
          ),
        ),
      ],
    ),
  );

  String _bytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }
}

/// 事件流（倒序，上限 50 条）。
class _EventsSection extends StatelessWidget {
  const _EventsSection({required this.state});

  final CopyJobDetailState state;

  @override
  Widget build(BuildContext context) {
    final events = state.events.reversed.take(50).toList(growable: false);
    return TaskSurface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const TaskSectionTitle('任务动态'),
          if (events.isEmpty)
            const Text('暂无事件。', style: TextStyle(fontSize: 13, color: AppColors.inkMuted))
          else
            for (final (index, event) in events.indexed)
              Padding(
                padding: EdgeInsets.only(bottom: index == events.length - 1 ? 0 : 10),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _time(event.createdAt),
                      style: const TextStyle(fontSize: 12, color: AppColors.inkMuted),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(event.message ?? event.type ?? '—', style: const TextStyle(fontSize: 13)),
                    ),
                  ],
                ),
              ),
        ],
      ),
    );
  }

  String _time(DateTime? time) {
    if (time == null) return '—';
    // 后端时间为 ISO-8601 UTC（返修 P1-4）：展示层统一转手机本地时区。
    final local = time.toLocal();
    return '${local.hour.toString().padLeft(2, '0')}:${local.minute.toString().padLeft(2, '0')}:${local.second.toString().padLeft(2, '0')}';
  }
}
