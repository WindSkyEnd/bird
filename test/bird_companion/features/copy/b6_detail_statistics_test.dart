import 'package:aves/bird_companion/features/copy/domain/copy_job_models.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_job_presentation.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_job_repository.dart';
import 'package:aves/bird_companion/features/copy/presentation/pages/copy_job_detail_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

CopyJobStats stats({int copied = 4, int failed = 0, int skipped = 1, int notApplicable = 0, int total = 5, double? percent, num? elapsed = 47.74, num? speed = 2048}) => CopyJobStats(
  totalFiles: total,
  copiedFiles: copied,
  failedFiles: failed,
  skippedFiles: skipped,
  notApplicableFiles: notApplicable,
  totalBytes: 5000,
  copiedBytes: 4000,
  progressPercent: percent,
  elapsedSeconds: elapsed,
  bytesPerSecond: speed,
);

class _Repository implements CopyJobRepository {
  _Repository(this.current, this.report, {this.events = const []});

  final CopyJobDetail current;
  final CopyReport report;
  final List<CopyJobEvent> events;

  @override
  Future<CopyJobDetail> getJob(String id) async => current;

  @override
  Future<CopyJobItemPage> jobItems(String id, {String? cursor, String? state}) async => const CopyJobItemPage(items: [], hasMore: false);

  @override
  Future<CopyJobEventPage> jobEvents(String id, {int? afterSeq}) async => CopyJobEventPage(events: events.where((event) => (event.seq ?? 0) > (afterSeq ?? 0)).toList(), hasMore: false);

  @override
  Future<CopyReport> jobReport(String id) async => report;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

CopyJobDetail completed({CopyJobStats? progress}) => CopyJobDetail(copyJobId: 'job', state: CopyJobState.completed, stateVersion: 1, eventSeq: 0, allowedActions: const [], stats: progress ?? stats());

void main() {
  testWidgets('N13 取消任务显示 3/10 和真实复制字节，不误报剩余项', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final report = CopyReport.fromJson({
      'copy_job_id': 'job', 'actual_file_count': 10, 'copied_files': 3, 'skipped_files': 0,
      'failed_files': 0, 'not_applicable_files': 0, 'total_bytes': 6000, 'copied_bytes': 1200,
    });
    final detail = CopyJobDetail(copyJobId: 'job', state: CopyJobState.cancelled, stateVersion: 2,
      eventSeq: 0, allowedActions: const [], stats: stats(total: 10, copied: 3, skipped: 0, percent: 1));
    await tester.pumpWidget(MaterialApp(home: CopyJobDetailPage(copyJobId: 'job',
      repository: _Repository(detail, report), deviceReader: () async => const CopyDeviceList(devices: []))));
    await tester.pumpAndSettle();
    expect(find.text('取消时已处理 30%'), findsOneWidget);
    expect(find.text('已复制 3 项，取消后未复制 7 项，共 10 项'), findsWidgets);
    expect(find.byKey(const Key('copy-job-unclassified')), findsNothing);
    await tester.scrollUntilVisible(find.text('实际已复制字节'), 300);
    expect(find.text('计划总字节'), findsOneWidget);
    expect(find.text('1.2 KB'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('N13 取消并不掩盖超量统计，也不猜测缺失字段', () {
    final invalid = CopyTaskProgress.fromStats(stats(total: 2, copied: 3), CopyJobState.cancelled);
    expect(invalid.hasUnexpectedRemainder(CopyJobState.cancelled), isTrue);
    expect(invalid.percent, isNull);
    final missing = CopyTaskProgress.fromReport(const CopyReport(copiedFiles: 3), state: CopyJobState.cancelled);
    expect(missing.unprocessed, isNull);
    expect(missing.copiedBytes, isNull);
  });

  test('v10-11 终态处理数达到文件总数时显示 100%，计数全部来自后端', () {
    expect(CopyTaskProgress.fromStats(stats(percent: .8), CopyJobState.completed).percent, 1);
    expect(CopyTaskProgress.fromStats(stats(copied: 2, failed: 1, skipped: 1, notApplicable: 1), CopyJobState.completedWithErrors).percent, 1);
    // 没有总数（无法证明达到）时不造 100%。
    expect(CopyTaskProgress.fromStats(stats(total: 0), CopyJobState.completed).percent, isNull);
    expect(CopyTaskProgress.fromReport(const CopyReport(actualFileCount: 5, copiedFiles: 4, failedFiles: 1, skippedFiles: 0, notApplicableFiles: 0)).percent, 1);
    expect(CopyTaskProgress.fromReport(const CopyReport(copiedFiles: 4)).percent, isNull);
  });

  testWidgets('v10-11 完成详情：100% 进度、耗时/速度与统计来源', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final repository = _Repository(
      completed(),
      const CopyReport(copyJobId: 'job', actualFileCount: 5, copiedFiles: 4, failedFiles: 0, skippedFiles: 1, notApplicableFiles: 0, elapsedSeconds: 47.74, bytesPerSecond: 2048),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: CopyJobDetailPage(
          copyJobId: 'job',
          repository: repository,
          deviceReader: () async => const CopyDeviceList(devices: []),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.widget<Text>(find.byKey(const Key('copy-outcome-copied'))).data, '4');
    expect(tester.widget<Text>(find.byKey(const Key('copy-outcome-total'))).data, '5');
    expect(find.byKey(const Key('copy-job-progress-bar')), findsNothing, reason: '终态改用四格结果，不再给进度条');
    expect(find.text('耗时（盒子统计）：47.74 秒'), findsOneWidget);
    expect(find.text('速度（盒子统计）：2.0 KB/s'), findsOneWidget);
    expect(find.text('统计来源：终态报告'), findsWidgets);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  testWidgets('v10-11 报告缺失指标时回退同一任务的终态详情', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final repository = _Repository(completed(), const CopyReport(copyJobId: 'job', actualFileCount: 5, copiedFiles: 4, skippedFiles: 1, failedFiles: 0, notApplicableFiles: 0));
    await tester.pumpWidget(
      MaterialApp(
        home: CopyJobDetailPage(
          copyJobId: 'job',
          repository: repository,
          deviceReader: () async => const CopyDeviceList(devices: []),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('耗时（盒子统计）：47.74 秒'), findsOneWidget);
    expect(find.text('速度（盒子统计）：2.0 KB/s'), findsOneWidget);
    expect(find.text('统计来源：任务详情'), findsWidgets);
    expect(tester.widget<Text>(find.byKey(const Key('copy-outcome-total'))).data, '5');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
  testWidgets('detail uses actual copied bytes for labeled average and consumes persisted stage events', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final repository = _Repository(
      completed(progress: CopyJobStats.fromJson({'copied_bytes': 20480})),
      const CopyReport(copyJobId: 'job', actualFileCount: 5, copiedFiles: 4, skippedFiles: 1, failedFiles: 0, notApplicableFiles: 0, elapsedSeconds: 10),
      events: [CopyJobEvent.fromJson({'seq': 1, 'type': 'state_changed', 'payload': {'state': 'running'}, 'created_at': '2026-11-10T01:02:03Z'})],
    );
    await tester.pumpWidget(MaterialApp(home: CopyJobDetailPage(copyJobId: 'job', repository: repository, deviceReader: () async => const CopyDeviceList(devices: []))));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.byKey(const Key('copy-job-speed'))).data, '平均速度（含暂停/等待）：2.0 KB/s');
    await tester.scrollUntilVisible(find.text('已有记录'), 300);
    expect(find.textContaining('已记录进入此阶段；未提供独立结束状态'), findsOneWidget);
    await tester.scrollUntilVisible(find.byKey(const Key('copy-report-outcomes')), 300);
    expect(find.text('平均速度（含暂停/等待）'), findsOneWidget);
    expect(find.text('2.0 KB/s'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });
}
