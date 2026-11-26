import 'package:aves/bird_companion/app/bird_route_args.dart';
import 'package:aves/bird_companion/app/theme/app_theme.dart';
import 'package:aves/bird_companion/features/tasks/demo/demo_task_experience_data_source.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_experience.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/task_home_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/task_experience_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('「N 张还没定」直接进这批照片，并带上未标记筛选', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final controller = TaskExperienceController(const _PendingReviewDataSource());
    addTearDown(controller.dispose);
    GalleryArgs? openedGallery;
    String? openedTask;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskHomePage(
          controller: controller,
          onOpenTask: (taskId) => openedTask = taskId,
          onOpenGallery: (args) => openedGallery = args,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final item = find.byKey(const Key('task-need-pending-review'));
    await tester.scrollUntilVisible(item, 240, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(item);
    await tester.pumpAndSettle();
    await tester.tap(item);
    await tester.pumpAndSettle();

    expect(openedTask, isNull, reason: '不该再绕到任务详情');
    expect(openedGallery?.batchId, 'batch-42');
    expect(openedGallery?.pendingCount, 38);
    expect(openedGallery?.initialQuery.keepState, 'pending');
    expect(openedGallery?.restoreSavedView, isFalse, reason: '否则会被上次保存的视图覆盖');
  });

  testWidgets('没有批次号时「N 张还没定」退回任务详情', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(420, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final controller = TaskExperienceController(const _PendingReviewDataSource(withBatch: false));
    addTearDown(controller.dispose);
    GalleryArgs? openedGallery;
    String? openedTask;

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskHomePage(
          controller: controller,
          onOpenTask: (taskId) => openedTask = taskId,
          onOpenGallery: (args) => openedGallery = args,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final item = find.byKey(const Key('task-need-pending-review'));
    await tester.scrollUntilVisible(item, 240, scrollable: find.byType(Scrollable).first);
    await tester.ensureVisible(item);
    await tester.pumpAndSettle();
    await tester.tap(item);
    await tester.pumpAndSettle();

    expect(openedGallery, isNull);
    expect(openedTask, 'pending-review');
  });
}

class _PendingReviewDataSource implements TaskExperienceDataSource {
  const _PendingReviewDataSource({this.withBatch = true});

  final bool withBatch;

  @override
  List<TaskSummary> initialTasks() => [
    TaskSummary(
      id: 'pending-review',
      type: TaskType.aiAnalysis,
      title: 'AI分析',
      processed: 60,
      total: 98,
      progressPercent: 61,
      remainingMinutes: 4,
      state: TaskRunState.running,
      sourceBatch: '东滩晨拍',
      sourceBatchId: withBatch ? 'batch-42' : null,
      reviewedCount: 60,
      pendingReviewCount: 38,
      connectionState: TaskConnectionState.connected,
    ),
  ];

  @override
  List<TaskType> executableTaskTypes() => const [TaskType.aiAnalysis];

  @override
  SdCardSnapshot initialSdCard() => const DemoTaskExperienceDataSource().initialSdCard();

  @override
  CopyEstimate copyEstimate(CopyMode mode) => const DemoTaskExperienceDataSource().copyEstimate(mode);

  @override
  TaskCompletion completion() => const DemoTaskExperienceDataSource().completion();
}
