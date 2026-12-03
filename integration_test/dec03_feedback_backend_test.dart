import 'dart:async';
import 'dart:io';

import 'package:aves/bird_companion/core/network/api_client.dart';
import 'package:aves/bird_companion/core/network/api_exception.dart';
import 'package:aves/bird_companion/core/network/event_client.dart';
import 'package:aves/bird_companion/features/copy/data/copy_api.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_models.dart';
import 'package:aves/bird_companion/features/gallery/data/photo_api.dart';
import 'package:aves/bird_companion/features/gallery/domain/photo_query.dart';
import 'package:aves/bird_companion/features/jobs/data/job_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const target = String.fromEnvironment('BIRDBOX_FEEDBACK_TEST_BASE');
  testWidgets('two app clients use December feedback HTTP and WebSocket contracts', (tester) async {
    await runFeedbackBackendContract(target);
  }, skip: target.isEmpty);
}

Future<void> runFeedbackBackendContract(String target) async {
  HttpOverrides.global = null;
  final uri = Uri.parse(target);
  final first = ApiClient()..configure(uri);
  final second = ApiClient()..configure(uri);
  final events = EventClient();
  addTearDown(first.dispose);
  addTearDown(second.dispose);
  addTearDown(events.dispose);
  expect((await first.get('/fixture/dec03'))['fixture'], 'dec03-feedback');
  final deviceId = (await first.get('/health'))['device_id'] as String;
  final run = DateTime.now().microsecondsSinceEpoch;
  Future<String> pair(ApiClient client, String label) async {
    final data = await client.post('/api/v1/pairing', data: {'device_id': deviceId, 'client_id': 'dec03-$label-$run', 'pairing_code': '123456', 'client_name': label});
    final token = data['access_token'] as String;
    client.setSession(accessToken: token);
    return token;
  }

  await pair(first, 'writer');
  final readerToken = await pair(second, 'reader');
  final photos = PhotoApi(second);
  const kept = PhotoQuery(keepState: 'keep');
  final initial = await photos.page('p', kept);
  expect(initial.items, isEmpty);
  expect(initial.projectVersion, isNotNull);

  final changed = Completer<DeviceEvent>();
  final subscription = events.events.where((event) => event.type == 'project_updated' && event.payload['project_id'] == 'p').take(1).listen(changed.complete);
  addTearDown(subscription.cancel);
  await events.connect(
    uri.replace(scheme: 'ws', path: '/api/v1/events'),
    accessToken: readerToken,
  );
  final original = await PhotoApi(first).photoSnapshot('0');
  await first.post('/api/v1/files/0/decision', data: {'version': original.photo.version, 'keep_state': 'keep'}, idempotencyKey: 'dec03-keep-$run');
  final event = await changed.future.timeout(const Duration(seconds: 5));
  expect(events.isFromCurrentConnection(event), isTrue);
  final filtered = await photos.page('p', kept);
  expect(filtered.items.map((item) => item.id), ['0']);
  expect(filtered.projectVersion, event.payload['version']);

  final copy = CopyApi(first);
  final devices = await copy.devices();
  expect(devices.devices.map((device) => device.mediaId), containsAll(['source', 'target']));
  await first.post('/fixture/storage-failure/true');
  try {
    await expectLater(
      copy.devices(),
      throwsA(
        isA<ApiException>()
            .having((error) => error.code, 'code', 'COPY_STORAGE_UNAVAILABLE')
            .having((error) => error.details['device_state'], 'device state', 'unknown')
            .having((error) => error.details['request_id'], 'request ID', isNotEmpty),
      ),
    );
  } finally {
    await first.post('/fixture/storage-failure/false');
  }
  const draft = CopyRequestDraft(
    batchId: 'p',
    scope: CopyScope.batchAllAssets,
    sourceMediaId: 'source',
    sourceBindingToken: 'source',
    targetMediaId: 'target',
    conflictStrategy: ConflictStrategy.skip,
    reviewExport: ReviewExportConfig.disabled(),
  );
  final preview = await copy.preview(draft);
  expect(preview.logicalPhotoCount, 2);
  expect(preview.plannedFileCount, 2);
  expect(preview.rawCount, 2);
  expect(preview.jpegCount, 0);
  await expectLater(copy.preview(draft.copyWith(pairPolicy: PairPolicy.jpegOnly)), throwsA(isA<ApiException>().having((error) => error.details['reason'], 'reason', 'format_policy_excluded')));
  await first.post('/fixture/block-copy/true');
  try {
    final created = await copy.createJob(draft, preview.previewToken);
    final active = await CopyApi(second).listActiveJobs();
    expect(active.items.map((job) => job.copyJobId), contains(created.copyJobId));
  } finally {
    await first.post('/fixture/block-copy/false');
  }

  final jobApi = JobApi(first);
  final originalJob = await jobApi.detail('j');
  await jobApi.controlWorkflowJob('j', 'cancel', originalJob.version!, 'dec03-cancel-$run');
  final round = await second.get('/api/v1/jobs/j/round-cancellation');
  expect(round['analysis_job_id'], 'j');
  expect(round['state'], 'cancelled');
  expect((await JobApi(second).detail('j')).pendingCancellation, isFalse);
}
