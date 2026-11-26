import 'package:aves/bird_companion/app/theme/app_theme.dart';
import 'package:aves/bird_companion/features/tasks/demo/demo_task_experience_data_source.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_experience.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/task_detail_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/task_home_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/task_experience_controller.dart';
import 'package:aves/bird_companion/features/tasks/presentation/widgets/task_nature_background.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('任务首页按四段组织：正在运行 / 需要你处理 / 开始新的 / 以前的任务', (tester) async {
    final controller = TaskExperienceController(
      const DemoTaskExperienceDataSource(),
    );
    addTearDown(controller.dispose);
    await tester.binding.setSurfaceSize(const Size(426, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskHomePage(controller: controller),
      ),
    );

    expect(find.byType(TaskNatureBackground), findsOneWidget);
    expect(find.text('任务'), findsOneWidget);
    expect(find.text('正在运行'), findsOneWidget);
    expect(find.text('需要你处理'), findsOneWidget);
    expect(find.text('开始新的'), findsOneWidget);
    expect(find.text('以前的任务'), findsOneWidget);

    // 动词化命名，不再出现「导入/索引」「AI分析」这类名词短语。
    expect(find.text('导入照片'), findsWidgets);
    expect(find.text('复制照片'), findsWidgets);
    expect(find.text('导入/索引'), findsNothing);
    expect(find.text('AI分析'), findsNothing);

    // 大字版不再用 40 号百分比，改成「已完成 / 还剩」。
    expect(find.text('65%'), findsNothing);
    expect(find.textContaining('已完成'), findsWidgets);
    expect(find.textContaining('还剩'), findsWidgets);

    for (final forbidden in ['NAS 访问', 'SD 卡照片分拣', '其他任务', '开始新任务', '下一步']) {
      expect(find.text(forbidden), findsNothing);
    }
  });

  testWidgets('筛选按钮与操作入口保持大触控尺寸', (tester) async {
    final controller = TaskExperienceController(
      const DemoTaskExperienceDataSource(),
    );
    addTearDown(controller.dispose);
    await tester.binding.setSurfaceSize(const Size(426, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskHomePage(controller: controller),
      ),
    );

    for (final key in ['task-history-all', 'task-history-problems']) {
      final control = find.byKey(Key(key));
      expect(control, findsOneWidget);
      expect(tester.getSize(control).height, greaterThanOrEqualTo(48));
    }

    // 开始卡片：每个可用类型一张，每张至少 100 高。
    final tileTypes = controller.taskHomeCapabilities
        .where((item) => item.type != TaskType.sync)
        .map((item) => item.type)
        .toList(growable: false);
    expect(tileTypes, isNotEmpty);
    for (final type in tileTypes) {
      final tile = find.byKey(Key('task-action-${type.name}'));
      expect(tile, findsOneWidget);
      expect(tester.getSize(tile).height, greaterThanOrEqualTo(100));
    }

    // 同步降级为维护行，不再是第五张卡片。
    expect(find.byKey(const Key('task-action-sync')), findsOneWidget);
  });

  testWidgets('断开连接时状态胶囊与页内提示同时说明', (tester) async {
    final controller = TaskExperienceController(
      const DemoTaskExperienceDataSource(),
    )..setConnectionState(TaskConnectionState.disconnected);
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskHomePage(controller: controller),
      ),
    );

    expect(find.byKey(const Key('task-connection-chip')), findsOneWidget);
    expect(find.text('已断开'), findsOneWidget);
    expect(find.textContaining('盒子任务可能仍在运行'), findsOneWidget);
  });

  testWidgets('任务级失败且没有失败项时不显示“失败 0 项”', (tester) async {
    final controller = TaskExperienceController(
      const DemoTaskExperienceDataSource(),
    );
    addTearDown(controller.dispose);
    controller.replaceRepositoryTasks([
      const TaskSummary(
        id: 'job-failed-without-items',
        type: TaskType.copy,
        title: '复制照片',
        processed: 0,
        total: 10,
        progressPercent: 0,
        remainingMinutes: 0,
        state: TaskRunState.failed,
        failedCount: 0,
      ),
    ]);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskDetailPage(controller: controller, taskId: 'job-failed-without-items'),
      ),
    );

    expect(find.text('失败 0 项'), findsNothing);
    expect(find.text('失败'), findsWidgets);
  });

  testWidgets('已不存在的任务显示占位而不是抛 firstWhere 异常', (tester) async {
    final controller = TaskExperienceController(
      const DemoTaskExperienceDataSource(),
    );
    addTearDown(controller.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: TaskDetailPage(controller: controller, taskId: 'job-missing'),
      ),
    );

    expect(tester.takeException(), isNull);
    expect(find.textContaining('已不在当前任务列表'), findsOneWidget);
  });
}
