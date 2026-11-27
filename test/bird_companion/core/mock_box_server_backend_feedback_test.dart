import 'dart:io';

import 'package:aves/bird_companion/core/models/job_models.dart';
import 'package:aves/bird_companion/core/models/review_models.dart';
import 'package:aves/bird_companion/core/network/api_client.dart';
import 'package:aves/bird_companion/features/copy/data/copy_api.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_models.dart';
import 'package:aves/bird_companion/features/jobs/data/job_api.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_create_requests.dart';
import 'package:aves/bird_companion/features/review/data/review_api.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../../tool/mock_box_server/mock_box_server.dart';

/// 模拟盒子对 2026-11-27 后端回执（P1 / P4 / P5 / P6）的字段补齐。
void main() {
  late MockBoxServer server;
  late Uri baseUri;
  late ApiClient client;
  var now = DateTime.utc(2026, 11, 27, 8);

  setUp(() async {
    now = DateTime.utc(2026, 11, 27, 8);
    server = MockBoxServer(
      photoCount: 60,
      assetDirectory: Directory('tool/mock_box_server/assets'),
      logRequests: false,
      clock: () => now,
    );
    baseUri = await server.start();
    client = ApiClient()..configure(baseUri);
  });

  tearDown(() => server.close());

  Future<CopyPreview> preview() async {
    final copyApi = CopyApi(client);
    final devices = (await copyApi.devices()).devices;
    return copyApi.preview(
      CopyRequestDraft(
        batchId: 'mock-batch-current',
        scope: CopyScope.batchAllAssets,
        sourceMediaId: devices.firstWhere((device) => device.canBeSource).mediaId,
        targetMediaId: devices.firstWhere((device) => device.canBeTarget).mediaId,
        conflictStrategy: ConflictStrategy.skip,
        reviewExport: const ReviewExportConfig.disabled(),
      ),
    );
  }

  test('复制预检带 pending_review_count，口径是本次计划复制的文件数', () async {
    final value = await preview();
    expect(value.pendingReviewCount, isNotNull);
    expect(value.pendingReviewCount, greaterThan(0));
    expect(value.pendingReviewCount, lessThanOrEqualTo(value.plannedFileCount));
  });

  test('jobs 列表和详情都带 pending_review_count 与 pending_cancellation', () async {
    final api = JobApi(client);
    final created = await api.createImport('mock-batch-current', const ImportJobRequest());
    final detail = await api.detail(created.id);
    expect(detail.pendingReviewCount, isNotNull);
    expect(detail.pendingCancellation, false);

    final page = await api.page();
    final listed = page.items.firstWhere((job) => job.id == created.id);
    expect(listed.pendingReviewCount, detail.pendingReviewCount);
    expect(listed.pendingCancellation, false);
  });

  test('审阅摘要把 AI 首选留在候选里，人工鸟种初始为空', () async {
    final reviewApi = ReviewApi(client);
    final detail = await reviewApi.detail('photo-0002');
    final summary = detail.photo.summary;
    expect(summary.recognition?.candidates, isNotEmpty);
    expect(summary.speciesSource, 'ai');
    expect(summary.userSpeciesId, isNull);
    expect(summary.userSpecies, isNull);
    expect(summary.hasManualSpecies, false);
    expect(detail.decision?.userSpeciesId, isNull);
    expect(detail.decision?.userSpecies, isNull);
  });

  test('保存人工鸟种后文件摘要的 species_source 变成 human', () async {
    final reviewApi = ReviewApi(client);
    final detail = await reviewApi.detail('photo-0003');
    final saved = await reviewApi.saveWithPhoto(
      UserDecisionPatch(
        fileId: 'photo-0003',
        userSpeciesId: const PatchField.value('little-egret'),
        userSpecies: const PatchField.value('白鹭'),
        version: detail.decision?.version,
      ),
    );
    expect(saved.speciesSource, 'human');
    expect(saved.hasManualSpecies, true);
    expect(saved.userSpecies, '白鹭');
  });

  test('workflow 推进器先发 finalizing（进度 100%）再完成', () async {
    await server.close();
    await client.dispose();
    server = MockBoxServer(
      photoCount: 60,
      assetDirectory: Directory('tool/mock_box_server/assets'),
      logRequests: false,
      workflowAutoAdvance: true,
      clock: () => now,
    );
    baseUri = await server.start();
    client = ApiClient()..configure(baseUri);
    final api = JobApi(client);
    final created = await api.createImport('mock-batch-current', const ImportJobRequest());

    now = now.add(const Duration(seconds: 11));
    await Future<void>.delayed(const Duration(milliseconds: 1150));
    final mid = await api.detail(created.id);
    expect(mid.state, BirdJobState.running);
    expect(mid.workflowStage, 'finalizing');
    expect(mid.progress, 1.0);
    expect(mid.isFinishing, true);

    now = now.add(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 1150));
    final done = await api.detail(created.id);
    expect(done.state, BirdJobState.completed);
    expect(done.workflowStage, 'completed');
    expect(done.pendingCancellation, false);
  });
}
