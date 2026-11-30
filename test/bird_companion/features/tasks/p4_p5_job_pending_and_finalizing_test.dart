import 'package:aves/bird_companion/core/models/job_models.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_experience.dart';
import 'package:aves/bird_companion/features/tasks/presentation/adapters/job_status_view_adapter.dart';
import 'package:flutter_test/flutter_test.dart';

/// 后端 2026-11-27 回执 P4 / P5：jobs 待确认数量、取消待确认、收尾阶段。
Map<String, dynamic> jobJson({
  String state = 'running',
  String stage = 'analyzing',
  double progress = .5,
  int total = 100,
  int finished = 50,
  int? pendingReviewCount,
  bool? pendingCancellation,
}) {
  final json = <String, dynamic>{
    'job_id': 'job-1',
    'job_type': 'analysis',
    'job_state': state,
    'workflow_stage': stage,
    'progress': progress,
    'total_count': total,
    'finished_count': finished,
    'failed_count': 0,
    'skipped_count': 0,
    'available_actions': state == 'running' ? const ['pause', 'cancel'] : const <String>[],
  };
  if (pendingReviewCount != null) json['pending_review_count'] = pendingReviewCount;
  if (pendingCancellation != null) json['pending_cancellation'] = pendingCancellation;
  return json;
}

void main() {
  test('pending_review_count 缺失保持未知，不当 0', () {
    expect(BirdJobStatus.fromJson(jobJson()).pendingReviewCount, isNull);
    expect(BirdJobStatus.fromJson(jobJson(pendingReviewCount: 0)).pendingReviewCount, 0);
    expect(BirdJobStatus.fromJson(jobJson(pendingReviewCount: 38)).pendingReviewCount, 38);
  });

  test('pending_cancellation 缺失按 false，true 要带出来', () {
    expect(BirdJobStatus.fromJson(jobJson()).pendingCancellation, false);
    expect(BirdJobStatus.fromJson(jobJson(pendingCancellation: true)).pendingCancellation, true);
  });

  test('adapter 把待确认数与取消待确认带到任务视图', () {
    final task = JobStatusViewAdapter.toTaskSummary(BirdJobStatus.fromJson(jobJson(pendingReviewCount: 38, pendingCancellation: true)))!;
    expect(task.pendingReviewCount, 38);
    expect(task.pendingCancellation, true);
  });

  test('workflow_stage=finalizing 即收尾，进度不必到 100%', () {
    final task = JobStatusViewAdapter.toTaskSummary(BirdJobStatus.fromJson(jobJson(stage: 'finalizing', progress: .93)))!;
    expect(task.state, TaskRunState.running);
    expect(task.isFinishing, true);
    expect(task.etaLabel, '正在收尾，等待盒子确认完成');
  });

  test('兼容旧服务：运行中进度 100% 仍是收尾', () {
    final task = JobStatusViewAdapter.toTaskSummary(BirdJobStatus.fromJson(jobJson(stage: 'analyzing', progress: 1)))!;
    expect(task.isFinishing, true);
  });

  test('完成态不再显示收尾', () {
    final status = BirdJobStatus.fromJson(jobJson(state: 'completed', stage: 'completed', progress: 1, finished: 100));
    final task = JobStatusViewAdapter.toTaskSummary(status)!;
    expect(task.isFinishing, false);
    expect(task.etaLabel, isNot('正在收尾，等待盒子确认完成'));
  });

  test('未在已知列表里的 finalizing 不再上报未知阶段', () {
    final reported = <String>[];
    JobStatusViewAdapter.unknownWorkflowStageReporter = reported.add;
    addTearDown(() => JobStatusViewAdapter.unknownWorkflowStageReporter = null);
    JobStatusViewAdapter.toTaskSummary(BirdJobStatus.fromJson(jobJson(stage: 'finalizing')));
    expect(reported, isEmpty);
  });
}
