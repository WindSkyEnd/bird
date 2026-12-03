import 'dart:async';

import 'package:aves/bird_companion/app/bird_route_args.dart';
import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/features/gallery/domain/photo_query.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_experience.dart';
import 'package:aves/bird_companion/features/tasks/presentation/task_experience_controller.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_design_components.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_nature_background.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_ui_tokens.dart';
import 'package:flutter/material.dart';

/// 任务首页（大字版，四段结构）。
///
/// 自上而下回答四个问题：
/// 1. 正在运行 —— 盒子此刻在干什么
/// 2. 需要你处理 —— 有什么非我不可
/// 3. 开始新的 —— 我想主动做什么
/// 4. 以前的任务 —— 过去做过什么
///
/// 设计说明见 `doc/任务/1125_任务界面UI设计/02_适老化与只动视觉_说明`。
class TaskHomePage extends StatelessWidget {
  const TaskHomePage({
    super.key,
    required this.controller,
    this.onOpenCurrentTask,
    this.onOpenSdCard,
    this.onOpenTask,
    this.onStartTask,
    this.onOpenCopyJobs,
    this.onOpenGallery,
    this.onReconnect,
    this.onControl,
    this.copyRecoveryBanner,
  });

  final TaskExperienceController controller;
  final VoidCallback? onOpenCurrentTask;
  final VoidCallback? onOpenSdCard;
  final ValueChanged<String>? onOpenTask;
  final ValueChanged<TaskType>? onStartTask;
  final VoidCallback? onOpenCopyJobs;
  final ValueChanged<GalleryArgs>? onOpenGallery;
  final VoidCallback? onReconnect;
  final Future<void> Function(String taskId, TaskAction action)? onControl;
  final Widget? copyRecoveryBanner;

  static const _sectionGap = SizedBox(height: TaskUi.sectionGap);

  @override
  Widget build(BuildContext context) => Scaffold(
    key: const Key('task-home-page'),
    backgroundColor: AppColors.paper,
    body: Stack(
      children: [
        const Positioned.fill(child: TaskNatureBackground()),
        SafeArea(
          bottom: false,
          child: ListenableBuilder(
            listenable: controller,
            builder: (context, _) {
              final running = _runningTasks(controller.tasks);
              final needs = _needs();
              return CustomScrollView(
                physics: const BouncingScrollPhysics(),
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsets.fromLTRB(TaskUi.gutter, 18, TaskUi.gutter, 32),
                    sliver: SliverList.list(
                      children: [
                        _header(),
                        ?copyRecoveryBanner,
                        if (controller.hasDisconnectedTask) ...[
                          const SizedBox(height: 12),
                          TaskDisconnectedNotice(onReconnect: onReconnect),
                        ],
                        _sectionGap,
                        _runningSection(running),
                        if (needs.isNotEmpty) ...[_sectionGap, _needsSection(needs)],
                        _sectionGap,
                        _startSection(context),
                        _sectionGap,
                        _TaskHistorySection(
                          controller: controller,
                          onOpenTask: onOpenTask,
                          onOpenCurrentTask: onOpenCurrentTask,
                          onOpenCopyJobs: onOpenCopyJobs,
                        ),
                      ],
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
    ),
  );

  // ---------------------------------------------------------------- header

  Widget _header() {
    final connected = controller.connectionState == TaskConnectionState.connected;
    final reconnecting = controller.connectionState == TaskConnectionState.reconnecting;
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        const Text(
          '任务',
          style: TextStyle(fontSize: TaskUi.pageTitle, fontWeight: FontWeight.w800, color: AppColors.brandDark),
        ),
        Container(
          padding: const EdgeInsets.fromLTRB(10, 6, 13, 6),
          decoration: BoxDecoration(
            color: connected ? AppColors.surface : AppColors.amberLight,
            borderRadius: BorderRadius.circular(999),
            border: Border.all(
              color: connected ? const Color(0xF2CFD6C4) : const Color(0x80C57A18),
              width: 1.5,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: connected ? AppColors.brandMid : AppColors.warning,
                ),
              ),
              const SizedBox(width: 7),
              Text(
                connected ? '已连接' : reconnecting ? '重连中' : '已断开',
                key: const Key('task-connection-chip'),
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w700,
                  color: connected ? TaskUi.secondaryInk : const Color(0xFF7E4E0C),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  // ---------------------------------------------------------------- running

  Widget _runningSection(List<TaskSummary> running) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SectionHeader(label: '正在运行', count: running.length),
        const SizedBox(height: 12),
        if (running.isEmpty)
          _EmptyCard(
            key: const Key('task-empty-current'),
            icon: Icons.hourglass_empty_rounded,
            text: _emptyRunningMessage(),
          )
        else
          for (final task in running) ...[
            _RunningCard(task: task, onOpen: () => _openTask(task), onControl: onControl, controller: controller),
            if (task != running.last) const SizedBox(height: TaskUi.cardGap),
          ],
      ],
    );
  }

  String _emptyRunningMessage() => switch (controller.connectionState) {
    TaskConnectionState.disconnected => '连接已断开，盒子上的任务可能仍在运行。',
    TaskConnectionState.reconnecting => '正在重新连接盒子，连上后会刷新进度。',
    TaskConnectionState.connected when controller.loading => '正在读取盒子上的任务。',
    TaskConnectionState.connected when controller.error != null => '读取任务失败，可以重新连接后再看。',
    TaskConnectionState.connected => '现在没有在运行的任务。',
  };

  void _openTask(TaskSummary task) {
    final open = onOpenTask;
    if (open != null) {
      open(task.id);
      return;
    }
    if (task.id == controller.currentTaskOrNull?.id) onOpenCurrentTask?.call();
  }

  /// 「N 张还没定」直接进那批照片，并按「未标记」过滤；没有入口参数时退回任务详情。
  void _openPendingPhotos(TaskSummary task) {
    final openGallery = onOpenGallery;
    final batchId = task.sourceBatchId?.trim();
    if (openGallery == null || batchId == null || batchId.isEmpty) {
      _openTask(task);
      return;
    }
    openGallery(
      GalleryArgs(
        batchId,
        pendingCount: task.pendingReviewCount,
        initialQuery: const PhotoQuery(keepState: 'pending'),
        restoreSavedView: false,
      ),
    );
  }

  // ---------------------------------------------------------------- needs

  Widget _needsSection(List<_NeedItem> needs) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _SectionHeader(label: '需要你处理', count: needs.length, hot: true),
        const SizedBox(height: 12),
        Container(
          decoration: TaskUi.cardDecoration,
          clipBehavior: Clip.antiAlias,
          child: Column(
            children: [
              for (var index = 0; index < needs.length; index++) ...[
                _NeedRow(item: needs[index]),
                if (index != needs.length - 1)
                  const Divider(height: 1.5, thickness: 1.5, color: Color(0xE6E1DBCC)),
              ],
            ],
          ),
        ),
      ],
    );
  }

  List<_NeedItem> _needs() {
    final items = <_NeedItem>[];
    final tasks = controller.tasks;

    for (final task in tasks.where((task) => task.state == TaskRunState.failed)) {
      final failed = task.failedCount ?? 0;
      final done = task.processed - failed;
      final reason = task.failureReason ?? '点开看看原因';
      items.add(
        _NeedItem(
          taskId: task.id,
          icon: Icons.error_outline_rounded,
          hot: true,
          title: failed > 0 ? '$failed 张没成功' : '${_actionLabel(task.type)}失败',
          // 先说为什么，再补一句"已经做完的没丢"——老人最担心这个（07 规范 §2 第 3 段）。
          subtitle: done > 0 ? '$reason，已经做完的 $done 张没丢' : reason,
          actionLabel: '查看原因',
          onTap: () => _openTask(task),
        ),
      );
    }

    final pendingReview = tasks.fold<int>(0, (sum, task) => sum + (task.pendingReviewCount ?? 0));
    if (pendingReview > 0) {
      final target = tasks.firstWhere(
        (task) => (task.pendingReviewCount ?? 0) > 0,
        orElse: () => tasks.first,
      );
      items.add(
        _NeedItem(
          taskId: target.id,
          icon: Icons.photo_library_outlined,
          hot: true,
          title: '$pendingReview 张还没定',
          subtitle: '定了才会复制',
          actionLabel: '查看这 $pendingReview 张',
          // 直接落到这批照片，并用「未标记」筛子，省掉用户在相册里自己找。
          onTap: () => _openPendingPhotos(target),
        ),
      );
    }

    for (final task in tasks.where((task) => task.state == TaskRunState.paused)) {
      items.add(
        _NeedItem(
          taskId: task.id,
          icon: Icons.pause_circle_outline_rounded,
          hot: false,
          title: '${_actionLabel(task.type)}暂停了',
          // 有原因就写原因（例如盘被拔了），没有才写"继续后会接着做"。
          subtitle: task.failureReason ?? '继续后会接着做',
          actionLabel: '继续',
          onTap: () {
            final control = onControl;
            if (control != null) {
              unawaited(control(task.id, TaskAction.resume));
            } else {
              controller.performAction(task.id, TaskAction.resume);
            }
          },
        ),
      );
    }

    // 不截断：被截掉的暂停任务在「以前的任务」里也看不到，等于凭空消失。
    return items;
  }

  // ---------------------------------------------------------------- start

  Widget _startSection(BuildContext context) {
    final capabilities = controller.taskHomeCapabilities;
    final tiles = capabilities.where((item) => item.type != TaskType.sync).toList(growable: false);
    final sync = capabilities.where((item) => item.type == TaskType.sync).firstOrNull;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _SectionHeader(label: '开始新的'),
        const SizedBox(height: 12),
        LayoutBuilder(
          builder: (context, constraints) {
            final scale = MediaQuery.textScalerOf(context).scale(1);
            final singleColumn = constraints.maxWidth < 320 || scale >= 1.4;
            // 字号放大时格子必须跟着长高，否则文字会被裁掉。
            final tileExtent = scale >= 1.4 ? 176.0 : (scale >= 1.2 ? 140.0 : 116.0);
            return GridView.builder(
              key: const Key('task-action-grid'),
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: singleColumn ? 1 : 2,
                mainAxisExtent: tileExtent,
                crossAxisSpacing: TaskUi.cardGap,
                mainAxisSpacing: TaskUi.cardGap,
              ),
              itemCount: tiles.length,
              itemBuilder: (context, index) => _StartTile(
                capability: tiles[index],
                onTap: () => _activateType(tiles[index].type),
              ),
            );
          },
        ),
        if (sync != null) ...[
          const SizedBox(height: TaskUi.cardGap),
          _SyncRow(capability: sync, onTap: () => _activateType(TaskType.sync)),
        ],
      ],
    );
  }

  void _activateType(TaskType type) {
    final capability = controller.taskHomeCapabilities.where((item) => item.type == type).firstOrNull;
    if (capability?.enabled != true) return;
    if (type == TaskType.importIndex && onOpenSdCard != null) {
      onOpenSdCard!();
      return;
    }
    onStartTask?.call(type);
  }
}

// ================================================================== widgets

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.label, this.count, this.hot = false});

  final String label;
  final int? count;
  final bool hot;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Text(label, style: TaskUi.sectionLabel),
      if (count != null) ...[
        const SizedBox(width: 9),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: hot ? AppColors.amberLight : const Color(0x8CD8DDCF),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Text(
            '$count',
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w800,
              color: hot ? const Color(0xFF7E4E0C) : TaskUi.secondaryInk,
            ),
          ),
        ),
      ],
    ],
  );
}

class _EmptyCard extends StatelessWidget {
  const _EmptyCard({super.key, required this.text, this.icon});

  final String text;
  final IconData? icon;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(TaskUi.cardPadding),
    decoration: TaskUi.cardDecoration,
    child: Row(
      children: [
        if (icon != null) ...[
          Icon(icon, color: AppColors.forestPrimary),
          const SizedBox(width: 12),
        ],
        Expanded(child: Text(text, style: TaskUi.bodyTextSmall)),
      ],
    ),
  );
}

class _RunningCard extends StatelessWidget {
  const _RunningCard({
    required this.task,
    required this.onOpen,
    required this.controller,
    this.onControl,
  });

  final TaskSummary task;
  final VoidCallback onOpen;
  final TaskExperienceController controller;
  final Future<void> Function(String taskId, TaskAction action)? onControl;

  @override
  Widget build(BuildContext context) {
    final waiting = task.waitingForImport;
    final finishing = task.isFinishing;
    return GestureDetector(
      key: const Key('task-current-card'),
      onTap: onOpen,
      child: Container(
        padding: const EdgeInsets.all(TaskUi.cardPadding),
        decoration: TaskUi.cardDecoration,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(_typeIcon(task.type), color: AppColors.forestPrimary, size: 26),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _actionLabel(task.type),
                    key: const Key('task-current-title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TaskUi.headline,
                  ),
                ),
                const SizedBox(width: 8),
                _StatusChip(task: task),
              ],
            ),
            const SizedBox(height: 7),
            Text(
              task.sourceBatch ?? _fallbackMeta(task.type),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TaskUi.captionText,
            ),
            const SizedBox(height: 12),
            if (waiting || finishing || task.pendingCancellation)
              Text(
                waiting
                    ? '盒子正在导入照片，完成后自动开始识别。'
                    : task.pendingCancellation
                    ? (task.roundStopping ? '盒子正在安全停止本轮处理。' : '停止结果待确认，请核对原任务。')
                    : '已经处理完，等盒子核对结果。',
                style: TaskUi.bodyText,
              )
            else ...[
              Row(
                crossAxisAlignment: CrossAxisAlignment.baseline,
                textBaseline: TextBaseline.alphabetic,
                children: [
                  Expanded(
                    child: Text.rich(
                      TextSpan(
                        children: [
                          const TextSpan(text: '已完成 '),
                          TextSpan(
                            text: _count(task.processed),
                            style: const TextStyle(
                              fontSize: TaskUi.numberLarge,
                              fontWeight: FontWeight.w800,
                              color: AppColors.forestPrimary,
                            ),
                          ),
                          const TextSpan(text: ' 张'),
                        ],
                      ),
                      style: TaskUi.bodyText,
                    ),
                  ),
                  Text(
                    '还剩 ${_count((task.total - task.processed).clamp(0, task.total))} 张',
                    style: const TextStyle(fontSize: TaskUi.bodySmall, fontWeight: FontWeight.w600, color: TaskUi.secondaryInk),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(5),
                child: LinearProgressIndicator(
                  value: (task.progressPercent / 100).clamp(0, 1),
                  minHeight: 9,
                  color: AppColors.forestPrimary,
                  backgroundColor: AppColors.divider,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: Text(
                    task.etaLabel,
                    key: const Key('task-current-eta'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TaskUi.captionText,
                  ),
                ),
                if (task.availableActions.contains(TaskAction.pause) && !finishing && !task.pendingCancellation)
                  _GhostButton(
                    key: const Key('task-current-pause'),
                    label: '暂停',
                    onPressed: () {
                      final control = onControl;
                      if (control != null) {
                        unawaited(control(task.id, TaskAction.pause));
                      } else {
                        controller.performAction(task.id, TaskAction.pause);
                      }
                    },
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  String _fallbackMeta(TaskType type) => switch (type) {
    TaskType.importIndex => '相机卡',
    TaskType.aiAnalysis => '当前批次',
    TaskType.copy => '复制到目标盘',
    TaskType.fullBackup => '整张卡',
    TaskType.sync => '本地与盒子',
  };
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.task});

  final TaskSummary task;

  @override
  Widget build(BuildContext context) {
    final (String label, Color background, Color foreground) = switch (task) {
      _ when task.waitingForImport => ('等待导入完成', const Color(0x8CD8DDCF), TaskUi.secondaryInk),
      _ when task.pendingCancellation => (task.roundStopping ? '正在停止' : '待确认', const Color(0x8CD8DDCF), TaskUi.secondaryInk),
      _ when task.isFinishing => ('收尾中', AppColors.forestSoft, AppColors.forestPrimary),
      _ when task.state == TaskRunState.failed => (
        (task.failedCount ?? 0) > 0 ? '有 ${task.failedCount} 张没成功' : '失败',
        AppColors.dangerSoft,
        AppColors.danger,
      ),
      _ when task.state == TaskRunState.paused => ('已暂停', const Color(0x8CD8DDCF), TaskUi.secondaryInk),
      _ when task.state == TaskRunState.completed => ('已完成', const Color(0x8CD8DDCF), TaskUi.secondaryInk),
      _ when task.state == TaskRunState.cancelled => ('已取消', const Color(0x8CD8DDCF), TaskUi.secondaryInk),
      _ => ('进行中', AppColors.forestSoft, AppColors.forestPrimary),
    };
    return Container(
      key: const Key('task-current-status'),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(color: background, borderRadius: BorderRadius.circular(9)),
      child: Text(label, maxLines: 1, overflow: TextOverflow.clip, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w800, color: foreground)),
    );
  }
}

class _NeedRow extends StatelessWidget {
  const _NeedRow({required this.item});

  final _NeedItem item;

  @override
  Widget build(BuildContext context) => InkWell(
    key: Key('task-need-${item.taskId}'),
    onTap: item.onTap,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(14, 13, 14, 13),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: item.hot ? AppColors.amberLight : const Color(0xE6DDE8D4),
              borderRadius: BorderRadius.circular(11),
            ),
            child: Icon(item.icon, size: 19, color: item.hot ? const Color(0xFF7E4E0C) : AppColors.forestPrimary),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: TaskUi.headline),
                const SizedBox(height: 2),
                Text(item.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: TaskUi.captionText),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 190),
              child: _GhostButton(label: item.actionLabel, onPressed: item.onTap),
            ),
          ),
        ],
      ),
    ),
  );
}

class _StartTile extends StatelessWidget {
  const _StartTile({required this.capability, required this.onTap});

  final TaskHomeActionCapability capability;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final enabled = capability.enabled;
    return InkWell(
      key: Key('task-action-${capability.type.name}'),
      borderRadius: BorderRadius.circular(TaskUi.tileRadius),
      onTap: enabled ? onTap : null,
      child: Container(
        padding: const EdgeInsets.fromLTRB(14, 13, 14, 12),
        decoration: BoxDecoration(
          color: enabled ? AppColors.surface : const Color(0xB8FFFEFB),
          borderRadius: BorderRadius.circular(TaskUi.tileRadius),
          border: Border.all(color: const Color(0xF2CFD6C4), width: 1.5),
          boxShadow: enabled
              ? const [BoxShadow(color: Color(0x0D0E351D), blurRadius: 12, offset: Offset(0, 4))]
              : null,
        ),
        child: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(
                  _typeIcon(capability.type),
                  size: 24,
                  color: enabled ? AppColors.forestPrimary : TaskUi.tertiaryInk,
                ),
                const SizedBox(height: 9),
                Text(
                  _actionLabel(capability.type),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w800,
                    color: enabled ? AppColors.forestDeep : TaskUi.secondaryInk,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  _tileHint(capability.type),
                  key: Key('task-action-reason-${capability.type.name}'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TaskUi.captionText,
                ),
              ],
            ),
            if (!enabled)
              Positioned(
                top: 0,
                right: 0,
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xB3D8DDCF),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: Text(
                    _shortReason(capability.disabledReason) ?? '暂不可用',
                    style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800, color: TaskUi.secondaryInk),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  static String _tileHint(TaskType type) => switch (type) {
    TaskType.importIndex => '从相机卡新建',
    TaskType.aiAnalysis => '识别并挑出好片',
    TaskType.copy => '把这一批送到硬盘',
    TaskType.fullBackup => '整张卡全部备份',
    TaskType.sync => '把本地修改同步',
  };

  /// 卡片上只放 4–5 个字的短理由；完整解释在详情页或点击之后。
  static String? _shortReason(String? reason) {
    if (reason == null || reason.trim().isEmpty) return null;
    final value = reason.trim();
    if (value.contains('连接')) return '未连接';
    if (value.contains('存储卡') || value.contains('相机')) return '没插卡';
    if (value.contains('批次')) return '无批次';
    if (value.contains('正在') || value.contains('执行')) return '处理中';
    if (value.contains('占用') || value.contains('使用')) return '占用中';
    if (value.contains('不支持')) return '不支持';
    if (value.contains('同步')) return '无待同步';
    return '暂不可用';
  }
}

class _SyncRow extends StatelessWidget {
  const _SyncRow({required this.capability, required this.onTap});

  final TaskHomeActionCapability capability;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => InkWell(
    key: const Key('task-action-sync'),
    borderRadius: BorderRadius.circular(15),
    onTap: capability.enabled ? onTap : null,
    child: Container(
      padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: const Color(0xF2B9C4AE), width: 1.5),
        color: const Color(0xBFFFFEFB),
      ),
      child: Row(
        children: [
          const Icon(Icons.sync_rounded, size: 18, color: AppColors.forestPrimary),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              capability.enabled ? '有修改还没同步' : '没有待同步的修改',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TaskUi.captionText,
            ),
          ),
          Flexible(
            child: Text(
              capability.enabled ? '立即同步 ›' : '暂不可用',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w800,
                color: capability.enabled ? AppColors.forestPrimary : TaskUi.tertiaryInk,
              ),
            ),
          ),
        ],
      ),
    ),
  );
}

class _GhostButton extends StatelessWidget {
  const _GhostButton({super.key, required this.label, required this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: TaskUi.secondaryButtonHeight,
    child: OutlinedButton(
      onPressed: onPressed,
      style: OutlinedButton.styleFrom(
        foregroundColor: AppColors.forestPrimary,
        side: const BorderSide(color: Color(0x73194E2A), width: 1.5),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(TaskUi.buttonRadius)),
        textStyle: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
      ),
      child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
    ),
  );
}

// ================================================================== history

class _TaskHistorySection extends StatefulWidget {
  const _TaskHistorySection({
    required this.controller,
    this.onOpenTask,
    this.onOpenCurrentTask,
    this.onOpenCopyJobs,
  });

  final TaskExperienceController controller;
  final ValueChanged<String>? onOpenTask;
  final VoidCallback? onOpenCurrentTask;
  final VoidCallback? onOpenCopyJobs;

  @override
  State<_TaskHistorySection> createState() => _TaskHistorySectionState();
}

class _TaskHistorySectionState extends State<_TaskHistorySection> {
  bool _onlyProblems = false;

  @override
  Widget build(BuildContext context) {
    final controller = widget.controller;
    final finished = controller.tasks
        .where((task) => task.state == TaskRunState.completed || task.state == TaskRunState.cancelled)
        .toList(growable: false);
    final visible = _onlyProblems
        ? finished.where((task) => (task.failedCount ?? 0) > 0 || task.failureReason != null).toList(growable: false)
        : finished;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const Expanded(child: _SectionHeader(label: '以前的任务')),
            if (widget.onOpenCopyJobs != null)
              TextButton(
                key: const Key('task-home-open-copy-jobs'),
                onPressed: widget.onOpenCopyJobs,
                child: const Text('复制任务记录', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700)),
              ),
          ],
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Expanded(
              child: _FilterButton(
                key: const Key('task-history-all'),
                label: '全部',
                selected: !_onlyProblems,
                onTap: () => setState(() => _onlyProblems = false),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _FilterButton(
                key: const Key('task-history-problems'),
                label: '只看有问题的',
                selected: _onlyProblems,
                onTap: () => setState(() => _onlyProblems = true),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        if (visible.isEmpty)
          _EmptyCard(
            key: const Key('task-list-empty'),
            text: _onlyProblems ? '没有出过问题的任务。' : '还没有完成过任务。',
          )
        else
          Container(
            decoration: TaskUi.cardDecoration,
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (var index = 0; index < visible.length; index++) ...[
                  _HistoryRow(
                    task: visible[index],
                    onTap: () {
                      final open = widget.onOpenTask;
                      if (open != null) {
                        open(visible[index].id);
                        return;
                      }
                      widget.onOpenCurrentTask?.call();
                    },
                  ),
                  if (index != visible.length - 1)
                    const Divider(height: 1.5, thickness: 1.5, color: Color(0xE6E1DBCC)),
                ],
              ],
            ),
          ),
        if (controller.hasMoreTasks) ...[
          const SizedBox(height: 10),
          Center(
            child: controller.loadingMoreTasks
                ? const Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator())
                : TextButton.icon(
                    onPressed: controller.loadMoreTasks,
                    icon: const Icon(Icons.expand_more_rounded),
                    label: const Text('加载更多任务'),
                  ),
          ),
        ],
      ],
    );
  }
}

class _FilterButton extends StatelessWidget {
  const _FilterButton({super.key, required this.label, required this.selected, required this.onTap});

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 52,
    child: Material(
      color: selected ? AppColors.forestPrimary : AppColors.surface,
      borderRadius: BorderRadius.circular(TaskUi.buttonRadius),
      child: InkWell(
        borderRadius: BorderRadius.circular(TaskUi.buttonRadius),
        onTap: onTap,
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  fontSize: 16.5,
                  fontWeight: FontWeight.w800,
                  color: selected ? Colors.white : TaskUi.secondaryInk,
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({required this.task, required this.onTap});

  final TaskSummary task;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final failed = task.failedCount ?? 0;
    final hasProblem = failed > 0 || task.failureReason != null;
    return InkWell(
      key: Key('task-record-${task.id}'),
      onTap: onTap,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: TaskUi.rowMinHeight),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 12, 12),
          child: Row(
            children: [
              Icon(_typeIcon(task.type), color: TaskUi.secondaryInk, size: 20),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      _actionLabel(task.type),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.forestDeep),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      _taskSubtitle(task),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TaskUi.captionText,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 10),
              Text(
                hasProblem ? '有 $failed 张没成功' : (task.state == TaskRunState.cancelled ? '已取消' : '完成'),
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: hasProblem ? FontWeight.w800 : FontWeight.w600,
                  color: hasProblem ? const Color(0xFF7E4E0C) : TaskUi.secondaryInk,
                ),
              ),
              const Icon(Icons.chevron_right_rounded, color: Color(0xFFB6BCAA)),
            ],
          ),
        ),
      ),
    );
  }
}

// ================================================================== helpers

List<TaskSummary> _runningTasks(List<TaskSummary> tasks) => tasks
    .where((task) => task.state == TaskRunState.running || task.state == TaskRunState.queued)
    .toList(growable: false);

String _actionLabel(TaskType type) => switch (type) {
  TaskType.importIndex => '导入照片',
  TaskType.aiAnalysis => '分析照片',
  TaskType.copy => '复制照片',
  TaskType.fullBackup => '备份整卡',
  TaskType.sync => '同步',
};

String _taskSubtitle(TaskSummary task) {
  final source = task.sourceBatch?.trim();
  final parts = <String>[
    if (source != null && source.isNotEmpty) '来源拍摄记录：$source',
    if (task.state == TaskRunState.completed && task.finishedAt != null) '完成于 ${_formatTime(task.finishedAt!)}',
    '处理 ${_count(task.processed)}/${_count(task.total)} 张',
    if ((task.failedCount ?? 0) > 0) '失败 ${_count(task.failedCount!)} 张',
  ];
  return parts.join(' · ');
}

String _formatTime(DateTime value) {
  final local = value.toLocal();
  String two(int part) => part.toString().padLeft(2, '0');
  return '${local.month}月${local.day}日 ${two(local.hour)}:${two(local.minute)}';
}

String _count(int value) {
  final digits = value.toString();
  final buffer = StringBuffer();
  for (var index = 0; index < digits.length; index++) {
    if (index > 0 && (digits.length - index) % 3 == 0) buffer.write(',');
    buffer.write(digits[index]);
  }
  return buffer.toString();
}

IconData _typeIcon(TaskType type) => switch (type) {
  TaskType.importIndex => Icons.sd_card_outlined,
  TaskType.aiAnalysis => Icons.image_search_outlined,
  TaskType.copy => Icons.copy_all_outlined,
  TaskType.fullBackup => Icons.backup_outlined,
  TaskType.sync => Icons.sync_rounded,
};

class _NeedItem {
  const _NeedItem({
    required this.taskId,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.actionLabel,
    required this.onTap,
    this.hot = false,
  });

  final String taskId;
  final IconData icon;
  final String title;
  final String subtitle;
  final String actionLabel;
  final VoidCallback onTap;
  final bool hot;
}
