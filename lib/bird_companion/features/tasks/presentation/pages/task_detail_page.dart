import 'dart:async';

import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/app/theme/bird_asset_catalog.dart';
import 'package:aves/bird_companion/core/errors/user_message_mapper.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_experience.dart';
import 'package:aves/bird_companion/features/tasks/presentation/task_experience_controller.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_design_components.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_page_frame.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/import_analysis_progress.dart';
import 'package:flutter/material.dart';

class TaskDetailPage extends StatelessWidget {
  const TaskDetailPage({
    super.key,
    required this.controller,
    this.taskId,
    this.onShowResult,
    this.onTaskCompleted,
    this.onControl,
    this.onExportLog,
    this.allowDemoCompletion = false,
    this.incrementalPanel,
    this.onReconnect,
  });

  final TaskExperienceController controller;
  final String? taskId;
  final VoidCallback? onShowResult;
  final ValueChanged<TaskType>? onTaskCompleted;
  final Future<void> Function(String taskId, TaskAction action)? onControl;
  final Future<String> Function(String taskId)? onExportLog;
  final bool allowDemoCompletion;
  final Widget? incrementalPanel;
  final VoidCallback? onReconnect;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: controller,
    builder: (_, _) {
      final task = taskId == null ? controller.currentTaskOrNull : controller.taskByIdOrNull(taskId!);
      if (task == null) {
        return TaskPageFrame(
          title: '任务详情',
          child: TaskSurface(
            padding: const EdgeInsets.all(20),
            child: Text(
              taskId == null ? '当前没有可显示的任务。' : '该任务已不在当前任务列表（可能已被删除或属于其他盒子）。请返回任务列表刷新。',
              style: const TextStyle(color: AppColors.mutedInk, height: 1.5),
            ),
          ),
        );
      }
      final workflow = controller.importAnalysisProgress(task.id);
      final progressTask = workflow?.displayTask ?? task;
      final actionTask = workflow?.analysisTask ?? task;
      return TaskPageFrame(
        title: '任务详情',
        actions: [
          if (_canShowResult(task))
            PopupMenuButton<String>(
              icon: const Icon(Icons.more_horiz_rounded),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              onSelected: (value) {
                if (value == 'result') onShowResult?.call();
              },
              itemBuilder: (_) => [
                PopupMenuItem(
                  value: 'result',
                  child: Text(_resultLabel(task)),
                ),
              ],
            ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (controller.connectionState == TaskConnectionState.disconnected) ...[
              TaskDisconnectedNotice(onReconnect: onReconnect),
              const SizedBox(height: 12),
            ] else if (controller.connectionState == TaskConnectionState.reconnecting) ...[
              _reconnectingNotice(),
              const SizedBox(height: 12),
            ],
            _summaryCard(progressTask),
            if (workflow != null) ...[
              const SizedBox(height: 12),
              ImportAnalysisProgress(progress: workflow, connection: controller.connectionState),
            ],
            const SizedBox(height: 12),
            const Text(
              '任务进度',
              style: TextStyle(color: AppColors.forestDeep, fontSize: 20, fontWeight: FontWeight.w700),
            ),
            const SizedBox(height: 8),
            _timeline(progressTask),
            const SizedBox(height: 10),
            _details(progressTask),
            ?incrementalPanel,
            if (task.failureReason != null) ...[
              const SizedBox(height: 10),
              _failureNotice(task),
            ],
            const SizedBox(height: 12),
            _actions(context, actionTask),
          ],
        ),
      );
    },
  );

  Widget _summaryCard(TaskSummary task) => TaskSurface(
    padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
    child: Stack(
      children: [
        Positioned(
          right: -28,
          bottom: -42,
          width: 150,
          height: 210,
          child: Opacity(opacity: .18, child: Image.asset(BirdAssetCatalog.reedsRight)),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    task.photoPreparation ? task.title : task.type.label,
                    style: const TextStyle(color: AppColors.forestDeep, fontSize: 21, fontWeight: FontWeight.w700),
                  ),
                ),
                TaskStatusChip(label: _stateLabel(task), icon: _stateIcon(task.state)),
              ],
            ),
            const SizedBox(height: 13),
            if (task.pendingCancellation)
              Text(task.roundStopping ? '正在停止本轮处理' : '取消待确认', style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w700))
            else if (task.waitingForImport)
              const Text('等待导入完成', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700))
            else if (task.isFinishing)
              // 数字到顶但任务没结束：给一句话，别让人盯着 100% 猜（07 规范 ②）。
              Text(
                '${_count(task.processed)} 张都做完了，等盒子核对一遍',
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
              )            else ...[
              RichText(
                key: const Key('task-progress-emphasis'),
                text: TextSpan(
                  style: const TextStyle(fontSize: 20, color: AppColors.mutedInk),
                  children: [
                    TextSpan(
                      text: _count(task.processed),
                      style: const TextStyle(color: AppColors.forestPrimary, fontSize: 31, fontWeight: FontWeight.w700),
                    ),
                    TextSpan(text: ' / ${_count(task.total)} 张'),
                  ],
                ),
              ),
              const SizedBox(height: 3),
              Text(
                '${task.progressPercent}%',
                style: const TextStyle(color: AppColors.forestPrimary, fontSize: 42, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 5),
              LinearProgressIndicator(value: task.progressPercent / 100, minHeight: 7),
            ],
            const SizedBox(height: 11),
            Text(task.etaLabel, style: const TextStyle(color: AppColors.mutedInk)),
            if (task.updatedAt != null || task.connectionState != null)
              Text(
                task.freshnessFor(controller.connectionState),
                key: const Key('task-progress-updated-at'),
                style: const TextStyle(color: AppColors.mutedInk),
              ),
            if (task.photoPreparation) const Text('盒子自动准备缩略图与预览，按本任务进度显示；不支持暂停、继续、取消或跳过。'),
          ],
        ),
      ],
    ),
  );

  Widget _timeline(TaskSummary task) {
    final labels = switch (task.type) {
      TaskType.importIndex => const ['读取照片', '建立索引', '生成缩略图', '准备分析'],
      TaskType.aiAnalysis => task.waitingForImport ? const ['等待导入完成', 'AI 识别分析', '质量评分', '生成结果'] : const ['读取批次', 'AI 识别分析', '质量评分', '生成结果'],
      TaskType.copy => const ['确认复制范围', '复制照片', '校验文件', '生成报告'],
      TaskType.fullBackup => const ['扫描摄影资料', '复制文件', '校验文件', '生成报告'],
      TaskType.sync => task.photoPreparation ? const ['读取照片', '生成缩略图', '生成预览', '完成准备'] : const ['准备同步', '同步结果', '校验差异', '完成同步'],
    };
    final position = _workflowPosition(task);
    final currentIndex = position.index;
    return TaskSurface(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 4),
      child: Column(
        children: [
          for (var index = 0; index < labels.length; index++)
            _step(
              index < currentIndex
                  ? Icons.check_circle
                  : index == currentIndex
                  ? Icons.adjust_rounded
                  : Icons.circle_outlined,
              labels[index],
              index < currentIndex
                  ? '已完成'
                  : index == currentIndex
                  ? position.known
                        ? _stateLabel(task)
                        : '处理中'
                  : '等待中',
              last: index == labels.length - 1,
            ),
        ],
      ),
    );
  }

  ({int index, bool known}) _workflowPosition(TaskSummary task) {
    if (task.state == TaskRunState.completed || task.workflowStage == 'completed') {
      return (index: 4, known: true);
    }
    final index = switch ((task.type, task.workflowStage)) {
      (TaskType.importIndex, 'scanning') => 0,
      (TaskType.importIndex, 'importing') => 1,
      (TaskType.aiAnalysis, 'analyzing') => 1,
      (TaskType.aiAnalysis, 'waiting_import') => 0,
      (TaskType.aiAnalysis, 'awaiting_review') => 3,
      (TaskType.aiAnalysis, 'reviewing') => 3,
      (TaskType.copy, 'awaiting_copy') => 0,
      (TaskType.copy, 'copying') => 1,
      (TaskType.copy, 'verifying') => 2,
      (TaskType.copy, 'exporting_xmp') => 3,
      (TaskType.sync, 'scanning') => 0,
      (TaskType.sync, 'importing') => 1,
      (TaskType.sync, 'verifying') => 2,
      _ => 0,
    };
    final known =
        task.workflowStage == null ||
        switch ((task.type, task.workflowStage)) {
          (TaskType.importIndex, 'scanning' || 'importing') => true,
          (TaskType.aiAnalysis, 'waiting_import' || 'analyzing' || 'awaiting_review' || 'reviewing') => true,
          (TaskType.copy, 'awaiting_copy' || 'copying' || 'verifying' || 'exporting_xmp') => true,
          (TaskType.sync, 'scanning' || 'importing' || 'verifying') => true,
          _ => false,
        };
    return (index: index, known: known);
  }

  Widget _details(TaskSummary task) {
    // 一屏字段越少越好（05 文件 §2-4）：来源批次常驻，正在跑时补当前文件，
    // 处理速度不进界面（对用户没有意义），失败数量只在真失败时出现。
    final failed = task.failedCount ?? 0;
    final currentFile = task.currentFile?.trim();
    final rows = <(IconData, String, String)>[
      (Icons.folder_outlined, '来源批次', task.sourceBatch ?? '等待盒子返回'),
      if (task.state != TaskRunState.completed && task.state != TaskRunState.cancelled && currentFile != null && currentFile.isNotEmpty) (Icons.insert_drive_file_outlined, '当前文件', currentFile),
      if (failed > 0) (Icons.gpp_maybe_outlined, '失败数量', '$failed'),
    ];
    return TaskSurface(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 3),
      child: Column(
        children: [
          for (final (index, row) in rows.indexed) _line(row.$1, row.$2, row.$3, divider: index != rows.length - 1),
        ],
      ),
    );
  }

  /// 错误三段式（07 规范 §2）：哪里错 → 为什么 → 已经做完的还在。
  ///
  /// "怎么办"由下面的任务操作区回答，不在这里再放一个按钮。
  Widget _failureNotice(TaskSummary task) {
    final failed = task.failedCount ?? 0;
    final done = task.processed - failed;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(color: AppColors.amberLight, borderRadius: BorderRadius.circular(10)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Icon(Icons.warning_amber_rounded, color: AppColors.warning),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  failed > 0 ? '有 $failed 张没成功' : '这次没能全部完成',
                  style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800, color: AppColors.ink, height: 1.35),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(task.failureReason!, style: const TextStyle(color: AppColors.ink, height: 1.45)),
          if (done > 0) ...[
            const SizedBox(height: 8),
            Text(
              '已经做完的 $done 张没丢。',
              key: const Key('task-failure-safe'),
              style: const TextStyle(color: AppColors.ink, fontWeight: FontWeight.w700, height: 1.45),
            ),
          ],
        ],
      ),
    );
  }

  Widget _reconnectingNotice() => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
    decoration: BoxDecoration(
      color: AppColors.forestSoft.withValues(alpha: .55),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: AppColors.forestPrimary.withValues(alpha: .28)),
    ),
    child: const Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(Icons.sync_rounded, size: 22, color: AppColors.forestPrimary),
        SizedBox(width: 9),
        Expanded(
          child: Text(
            '正在重新连接盒子，任务进度保持不变；连接恢复后将刷新状态。',
            style: TextStyle(color: AppColors.ink, fontSize: 13, height: 1.35),
          ),
        ),
      ],
    ),
  );

  Widget _actions(BuildContext context, TaskSummary task) {
    final actions = task.photoPreparation ? task.availableActions.intersection({TaskAction.exportLog}) : task.availableActions;
    final enabled = controller.canSubmitTaskWrites;
    return Wrap(
      spacing: 10,
      runSpacing: 10,
      children: [
        if (_canShowResult(task)) _actionButton(_resultLabel(task), onShowResult),
        if (task.type == TaskType.aiAnalysis && task.state == TaskRunState.queued && actions.contains(TaskAction.resume))
          _actionButton(
            '开始 AI 分析',
            enabled ? () => _performAction(task, TaskAction.resume) : null,
          ),
        if (allowDemoCompletion && task.state == TaskRunState.running && task.type != TaskType.sync)
          _actionButton(
            switch (task.type) {
              TaskType.importIndex => '演示完成导入',
              TaskType.aiAnalysis => '演示完成 AI 分析',
              TaskType.copy => '演示完成复制',
              TaskType.fullBackup => '演示完成备份',
              TaskType.sync => '',
            },
            enabled
                ? () {
                    controller.completeTask(task.id);
                    onTaskCompleted?.call(task.type);
                  }
                : null,
          ),
        if (actions.contains(TaskAction.pause))
          _actionButton(
            '暂停任务',
            enabled ? () => _performAction(task, TaskAction.pause) : null,
            filled: false,
          ),
        if (actions.contains(TaskAction.resume) && task.state != TaskRunState.queued)
          _actionButton(
            '继续任务',
            enabled ? () => _performAction(task, TaskAction.resume) : null,
          ),
        if (actions.contains(TaskAction.retry))
          _actionButton(
            '重试失败项',
            enabled ? () => _performAction(task, TaskAction.retry) : null,
          ),
        if (actions.contains(TaskAction.skipFailed))
          _actionButton(
            '跳过失败项',
            enabled ? () => _performAction(task, TaskAction.skipFailed) : null,
            filled: false,
          ),
        if (actions.contains(TaskAction.cancel) || task.pendingCancellation)
          _actionButton(
            task.pendingCancellation ? '核对取消结果' : '取消任务',
            enabled ? () => task.pendingCancellation ? _performAction(task, TaskAction.cancel) : _confirmCancel(context, task) : null,
            filled: false,
          ),
        if (actions.contains(TaskAction.exportLog))
          _actionButton(
            '导出日志',
            enabled ? () => unawaited(_exportLog(context, task)) : null,
            filled: false,
          ),
      ],
    );
  }

  bool _canShowResult(TaskSummary task) => onShowResult != null && task.state == TaskRunState.completed && (task.type == TaskType.copy || task.type == TaskType.sync || task.type == TaskType.aiAnalysis);

  String _resultLabel(TaskSummary task) => switch (task.type) {
    TaskType.copy => '查看复制结果',
    TaskType.sync => task.photoPreparation ? '查看图片准备摘要' : '查看同步摘要',
    TaskType.aiAnalysis => '查看相册结果',
    TaskType.importIndex => '查看任务结果',
    TaskType.fullBackup => '查看备份结果',
  };

  Widget _actionButton(String label, VoidCallback? onPressed, {bool filled = true}) => SizedBox(
    width: 164,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: filled
          ? FilledButton(
              onPressed: onPressed,
              child: Text(label, textAlign: TextAlign.center),
            )
          : OutlinedButton(
              onPressed: onPressed,
              child: Text(label, textAlign: TextAlign.center),
            ),
    ),
  );

  void _performAction(TaskSummary task, TaskAction action) {
    if (!controller.canSubmitTaskWrites) {
      return;
    }
    final productionControl = onControl;
    if (productionControl != null) {
      unawaited(productionControl(task.id, action));
      return;
    }
    controller.performAction(task.id, action);
  }

  Future<void> _exportLog(BuildContext context, TaskSummary task) async {
    final export = onExportLog;
    if (export == null) {
      if (!allowDemoCompletion) return;
      _performAction(task, TaskAction.exportLog);
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('演示模式：日志导出请求已记录')),
      );
      return;
    }
    try {
      final path = await export(task.id);
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('任务日志已下载到：$path')),
      );
    } catch (error) {
      if (!context.mounted) return;
      final message = UserMessageMapper.fromError(error);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${message.title}：${message.message}')),
      );
    }
  }

  Widget _step(IconData icon, String title, String state, {bool last = false}) => ConstrainedBox(
    key: ValueKey('task-timeline-step-$title'),
    constraints: const BoxConstraints(minHeight: 55),
    child: IntrinsicHeight(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: 34,
            child: Stack(
              alignment: Alignment.topCenter,
              children: [
                if (!last)
                  Positioned(
                    key: const Key('task-timeline-connector'),
                    top: 29,
                    bottom: -1,
                    child: Container(width: 1.5, color: state == '已完成' ? AppColors.forestPrimary : const Color(0xFFD5D5CF)),
                  ),
                Positioned(top: 8, child: Icon(icon, color: state == '等待中' ? const Color(0xFF9A9D96) : AppColors.forestPrimary, size: 24)),
              ],
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Align(
              alignment: Alignment.centerRight,
              child: Text(
                state,
                textAlign: TextAlign.end,
                style: TextStyle(color: state == '等待中' ? AppColors.mutedInk : AppColors.forestPrimary),
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _line(IconData icon, String label, String value, {bool divider = true}) => Column(
    children: [
      ConstrainedBox(
        key: ValueKey('task-detail-info-row-$label'),
        constraints: const BoxConstraints(minHeight: 38),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(
            children: [
              Icon(icon, key: const Key('task-detail-info-icon'), size: 22, color: AppColors.forestPrimary),
              const SizedBox(width: 12),
              Text(label),
              const Spacer(),
              Flexible(
                child: Text(
                  value,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.end,
                  style: const TextStyle(color: AppColors.mutedInk),
                ),
              ),
            ],
          ),
        ),
      ),
      if (divider) const Divider(height: 1),
    ],
  );

  Future<void> _confirmCancel(BuildContext context, TaskSummary task) async {
    final approved = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('取消任务？'),
        content: const Text('盒子会停止当前任务，已经完成的文件不会被删除。'),
        actions: [
          TextButton(
            key: const Key('task-cancel-continue'),
            onPressed: () => Navigator.of(dialogContext, rootNavigator: true).pop(false),
            child: const Text('继续任务'),
          ),
          FilledButton(
            key: const Key('task-cancel-confirm'),
            onPressed: () => Navigator.of(dialogContext, rootNavigator: true).pop(true),
            child: const Text('确认取消'),
          ),
        ],
      ),
    );
    if (approved == true) _performAction(task, TaskAction.cancel);
  }

  String _stateLabel(TaskSummary task) => task.pendingCancellation
      ? (task.roundStopping ? '正在停止' : '待确认')
      : task.waitingForImport
      ? '等待导入完成'
      : task.isFinishing
      ? '正在收尾'
      : switch (task.state) {
          TaskRunState.queued => '等待中',
          TaskRunState.running => '进行中',
          TaskRunState.paused => '已暂停',
          TaskRunState.failed => _failureLabel(task),
          TaskRunState.completed => '已完成',
          TaskRunState.cancelled => '已取消',
        };

  /// 任务级失败可能没有任何逐文件失败项；不要显示误导性的“失败 0 项”。
  String _failureLabel(TaskSummary task) {
    final failed = task.failedCount ?? 0;
    return failed > 0 ? '失败 $failed 项' : '失败';
  }

  IconData _stateIcon(TaskRunState state) => switch (state) {
    TaskRunState.queued => Icons.schedule_outlined,
    TaskRunState.running => Icons.sync_rounded,
    TaskRunState.paused => Icons.pause_rounded,
    TaskRunState.failed => Icons.error_outline_rounded,
    TaskRunState.completed => Icons.check_circle_outline_rounded,
    TaskRunState.cancelled => Icons.block_outlined,
  };

  String _count(int value) => value.toString().replaceAllMapped(RegExp(r'(\d)(?=(\d{3})+$)'), (match) => '${match[1]},');
}
