import 'dart:async';

import 'package:aves/bird_companion/app/app_router.dart';
import 'package:aves/bird_companion/app/bird_route_args.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_models.dart';
import 'package:aves/bird_companion/features/copy/presentation/copy_config_cubit.dart';
import 'package:aves/bird_companion/features/copy/presentation/copy_confirmation_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes/fake_copy_environment.dart';

/// 后端 2026-11-27 回执 P1：复制前未确认提醒。
Future<CopyConfigCubit> ready(FakeCopyEnvironment repository, {CopyScope scope = CopyScope.batchAllAssets, String batchId = 'batch'}) async {
  final cubit = CopyConfigCubit(repository, batchId: batchId, scope: scope, pollInterval: Duration.zero);
  addTearDown(cubit.close);
  await cubit.initialize();
  cubit.selectTarget('target');
  cubit.setConflictStrategy(ConflictStrategy.skip);
  expect(await cubit.fetchPreview(), true);
  return cubit;
}

Future<void> until(bool Function() predicate) async {
  for (var i = 0; i < 200; i++) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('State did not settle');
}

void main() {
  test('preview 解析：字段缺失按未知，不变成 0', () {
    Map<String, dynamic> device(String id, {required bool source}) => {
      'media_id': id,
      'display_name': id,
      'kind': source ? 'card_reader' : 'usb_flash',
      'kind_confidence': 'high',
      'detail': '',
      'capacity_bytes': 1000000,
      'free_bytes': 1000000,
      'filesystem': 'exfat',
      'label': '',
      'role_state': 'available',
      'can_be_source': source,
      'can_be_target': !source,
      'target_block_reasons': const <String>[],
      'identity_confidence': 'stable_uuid',
    };
    CopyPreview parse(Map<String, dynamic> json) => CopyPreview.fromJson({
      'preview_token': 'token',
      'expires_at': DateTime.now().add(const Duration(minutes: 5)).toIso8601String(),
      'source': device('source', source: true),
      'target': device('target', source: false),
      'logical_photo_count': 1,
      'actual_file_count': 1,
      'total_bytes': 100,
      'raw_count': 1,
      'jpeg_count': 0,
      'video_count': 0,
      'companion_count': 0,
      'estimated_date_directories': 1,
      'conflict_count': 0,
      'target_free_bytes': 1000000,
      'safety_reserve_bytes': 100,
      ...json,
    });

    expect(parse(const {}).pendingReviewCount, isNull);
    expect(parse(const {'pending_review_count': 0}).pendingReviewCount, 0);
    expect(parse(const {'pending_review_count': 38}).pendingReviewCount, 38);
  });

  test('数量大于 0：提交前先核对，不创建任务', () async {
    final repository = FakeCopyEnvironment()..pendingReviewCount = 38;
    final cubit = await ready(repository);
    expect(await cubit.submit(), false);
    expect(cubit.state.pendingReviewPrompt?.count, 38);
    expect(cubit.state.pendingReviewPrompt?.previewToken, isNotEmpty);
    expect(cubit.state.submitting, false);
    expect(cubit.state.checkingPlan, false);
    expect(repository.createCalls, 0);
  });

  test('仍然复制当前范围：再次预检数量一致后创建任务', () async {
    final repository = FakeCopyEnvironment()..pendingReviewCount = 2;
    final cubit = await ready(repository);
    expect(await cubit.submit(), false);
    expect(cubit.state.pendingReviewPrompt, isNotNull);
    cubit.keepPendingReviewAndContinue();
    await until(() => cubit.state.submitted || cubit.state.error != null);
    expect(repository.createCalls, 1);
    expect(cubit.state.pendingReviewPrompt, isNull);
  });

  test('两次预检之间数量变化：重新核对而不是静默创建', () async {
    final repository = FakeCopyEnvironment()..pendingReviewCount = 2;
    final cubit = await ready(repository);
    expect(await cubit.submit(), false);
    expect(cubit.state.pendingReviewPrompt?.count, 2);
    repository.pendingReviewCount = 5;
    cubit.keepPendingReviewAndContinue();
    await until(() => cubit.state.pendingReviewPrompt?.count == 5);
    expect(repository.createCalls, 0);
    cubit.keepPendingReviewAndContinue();
    await until(() => cubit.state.submitted);
    expect(repository.createCalls, 1);
  });

  test('数量为 0：按原流程直接创建', () async {
    final repository = FakeCopyEnvironment()..pendingReviewCount = 0;
    final cubit = await ready(repository);
    expect(await cubit.submit(), true);
    expect(cubit.state.pendingReviewPrompt, isNull);
    expect(repository.createCalls, 1);
  });

  test('字段缺失：未知不当 0，也不拦复制', () async {
    final repository = FakeCopyEnvironment();
    final cubit = await ready(repository);
    expect(cubit.state.preview!.pendingReviewCount, isNull);
    expect(await cubit.submit(), true);
    expect(cubit.state.pendingReviewPrompt, isNull);
    expect(repository.createCalls, 1);
  });

  test('全量备份不弹待确认核对框', () async {
    final repository = FakeCopyEnvironment()..pendingReviewCount = 9;
    final cubit = await ready(repository, scope: CopyScope.mediaFullBackup);
    expect(await cubit.submit(), true);
    expect(cubit.state.pendingReviewPrompt, isNull);
    expect(repository.createCalls, 1);
  });

  test('关掉核对框不自动提交，可以重新点开始复制', () async {
    final repository = FakeCopyEnvironment()..pendingReviewCount = 4;
    final cubit = await ready(repository);
    expect(await cubit.submit(), false);
    cubit.dismissPendingReviewPrompt();
    expect(cubit.state.pendingReviewPrompt, isNull);
    expect(repository.createCalls, 0);
    expect(await cubit.submit(), false);
    expect(cubit.state.pendingReviewPrompt?.count, 4);
  });

  Future<CopyConfigCubit> pumpFlow(WidgetTester tester, FakeCopyEnvironment repository, void Function(String?, Object?) onRoute) async {
    final cubit = CopyConfigCubit(repository, batchId: 'batch-1', scope: CopyScope.batchAllAssets, pollInterval: Duration.zero);
    addTearDown(cubit.close);
    await tester.pumpWidget(
      MaterialApp(
        onGenerateRoute: (settings) {
          onRoute(settings.name, settings.arguments);
          return MaterialPageRoute<void>(
            settings: settings,
            builder: (_) => settings.name == '/flow'
                ? BlocProvider<CopyConfigCubit>.value(value: cubit, child: const CopyConfigFlow(batchId: 'batch-1'))
                : const Scaffold(body: Text('相册占位')),
          );
        },
        home: const Scaffold(body: Text('home')),
      ),
    );
    unawaited(tester.state<NavigatorState>(find.byType(Navigator)).pushNamed('/flow'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await cubit.initialize();
    await tester.pump(const Duration(milliseconds: 100));
    cubit.selectTarget('target');
    cubit.setConflictStrategy(ConflictStrategy.skip);
    await cubit.fetchPreview();
    await tester.pump(const Duration(milliseconds: 100));
    return cubit;
  }

  testWidgets('核对弹窗：仍然复制当前范围 → 创建任务', (tester) async {
    final repository = FakeCopyEnvironment()..pendingReviewCount = 7;
    final cubit = await pumpFlow(tester, repository, (_, _) {});
    expect(await cubit.submit(), false);
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.byKey(const Key('copy-pending-review-prompt')), findsOneWidget);
    expect(find.text('7 个文件还没定'), findsOneWidget);
    expect(find.text('仍然复制当前范围'), findsOneWidget);
    expect(find.text('先去确认'), findsOneWidget);
    await tester.tap(find.byKey(const Key('copy-pending-review-keep-copying')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(cubit.state.submitted, true, reason: 'error=${cubit.state.error} plan=${cubit.state.planNotice} preflight=${cubit.state.preflightNotice} submitting=${cubit.state.submitting}');
    expect(repository.createCalls, 1);
  });

  testWidgets('核对弹窗：先去确认 → 打开未标记相册，回来重新预检且不自动开始', (tester) async {
    final repository = FakeCopyEnvironment()..pendingReviewCount = 7;
    final routes = <String?>[];
    final arguments = <Object?>[];
    final cubit = await pumpFlow(tester, repository, (name, args) {
      routes.add(name);
      arguments.add(args);
    });
    expect(await cubit.submit(), false);
    await tester.pump(const Duration(milliseconds: 200));
    final previewCallsBefore = repository.previewCalls;
    await tester.tap(find.byKey(const Key('copy-pending-review-go-review')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('相册占位'), findsOneWidget);
    final galleryIndex = routes.indexOf(BirdRoutes.gallery);
    expect(galleryIndex, isNot(-1));
    final args = arguments[galleryIndex];
    expect(args, isA<GalleryArgs>());
    final gallery = args! as GalleryArgs;
    expect(gallery.batchId, 'batch-1');
    expect(gallery.initialQuery.keepState, 'pending');
    expect(gallery.restoreSavedView, false);
    expect(repository.createCalls, 0);
    Navigator.of(tester.element(find.text('相册占位'))).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(repository.previewCalls, greaterThan(previewCallsBefore));
    expect(repository.createCalls, 0);
  });
}
