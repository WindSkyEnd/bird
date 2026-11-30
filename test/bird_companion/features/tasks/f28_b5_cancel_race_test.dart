import 'package:aves/bird_companion/core/models/job_models.dart';
import 'package:aves/bird_companion/core/network/api_exception.dart';
import 'package:aves/bird_companion/features/jobs/data/import_analysis_service.dart';
import 'package:aves/bird_companion/features/jobs/domain/import_analysis_models.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_create_requests.dart';
import 'package:flutter_test/flutter_test.dart';

import 'import_analysis_service_test.dart' as fixture;

/// F28-B5: the confirmed cancel intent is bound to the analysis job the user
/// saw, not to the version that was current while the dialog was open. This box
/// validates the version like the protocol does, so every POST here proves that
/// a real request reached it with a version it accepted.
void main() {
  test('a task that progressed is cancelled on the version the box reports now', () async {
    final env = Env();
    final started = await env.start();
    expect(started.analysisJob.version, 1);
    env.box.addProgress();
    env.box.addProgress();
    final cancelled = await env.cancel('analysis-project-1');
    expect(cancelled.state, BirdJobState.cancelled);
    expect(env.box.controls, hasLength(1));
    expect(env.box.controls.single.$3, 3);
    expect(env.box.controls.single.$4, 'import-analysis-analysis-project-1-cancel-3');
    expect(env.service.cancelPending('analysis-project-1'), isFalse);
    expect(env.box.current.analysisJob.state, BirdJobState.cancelled);
  });

  test('an explicit version conflict is retried on the current version within the bound', () async {
    final env = Env();
    await env.start();
    env.box.refuseWithConflict = 2;
    final cancelled = await env.cancel('analysis-project-1');
    expect(cancelled.state, BirdJobState.cancelled);
    expect(env.box.controls.map((c) => c.$3).toList(), [1, 2, 3]);
    expect(env.box.controls.map((c) => c.$4).toSet(), hasLength(3));
    expect(env.service.cancelPending('analysis-project-1'), isFalse);
  });

  test('a conflict that never clears stops at the bound without claiming the cancel', () async {
    final env = Env();
    await env.start();
    env.box.refuseWithConflict = 99;
    await expectLater(env.cancel('analysis-project-1'), throwsA(isA<ApiException>().having((e) => e.statusCode, 'status', 409)));
    expect(env.box.controls, hasLength(3));
    // The box refused every attempt, so nothing is unknown and the task must not
    // keep showing a pending cancellation.
    expect(env.service.cancelPending('analysis-project-1'), isFalse);
    expect(env.service.snapshot('project-1')!.analysisJob.state, BirdJobState.running);
  });

  test('ten rapid confirmations share one request and one key', () async {
    final env = Env();
    await env.start();
    final results = await Future.wait([for (var i = 0; i < 10; i++) env.cancel('analysis-project-1')]);
    expect(results.map((job) => job.state).toSet(), {BirdJobState.cancelled});
    expect(env.box.controls, hasLength(1));
  });

  test('losing the ACK keeps the original key across a restart and cancels once', () async {
    final env = Env();
    await env.start();
    env.box.dropFirst = true;
    await expectLater(env.cancel('analysis-project-1'), throwsA(isA<ImportAnalysisPending>().having((e) => e.cancel, 'cancel', true)));
    expect(env.service.cancelPending('analysis-project-1'), isTrue);
    expect(env.service.snapshot('project-1')!.analysisJob.state, BirdJobState.running);
    env.restart();
    final recovered = await env.cancel('analysis-project-1');
    expect(recovered.state, BirdJobState.cancelled);
    expect(env.box.controls.map((c) => c.$4).toSet(), hasLength(1));
    expect(env.box.controls, hasLength(2));
    expect(env.service.cancelPending('analysis-project-1'), isFalse);
  });

  test('an accepted cancel that is not cancelled yet stays pending', () async {
    final env = Env();
    await env.start();
    env.box.ackQueued = true;
    await expectLater(env.cancel('analysis-project-1'), throwsA(isA<ImportAnalysisPending>()));
    expect(env.service.cancelPending('analysis-project-1'), isTrue);
    expect(env.service.snapshot('project-1')!.analysisJob.state, BirdJobState.running);
  });

  test('a task that finishes first is reported completed, never cancelled', () async {
    final env = Env();
    await env.start();
    env.box.completeBeforeControl = true;
    final finished = await env.cancel('analysis-project-1');
    expect(finished.state, BirdJobState.completed);
    expect(env.service.cancelPending('analysis-project-1'), isFalse);
    expect(env.service.snapshot('project-1')!.analysisJob.state, BirdJobState.completed);
  });

  test('progress alone never resolves a pending cancellation', () async {
    final env = Env();
    await env.start();
    env.box.dropFirst = true;
    await expectLater(env.cancel('analysis-project-1'), throwsA(isA<ImportAnalysisPending>()));
    // Ordinary progress advances the version; it is not proof that the lost
    // request was skipped, so the pending record survives and keeps its identity.
    env.box.addProgress();
    await env.service.refresh('project-1');
    expect(env.service.cancelPending('analysis-project-1'), isTrue);
    final retried = await env.cancel('analysis-project-1');
    expect(retried.state, BirdJobState.cancelled);
    // The original key is replayed first; only the box's explicit refusal moves
    // the request to a newer version.
    expect(env.box.controls, hasLength(3));
    expect(env.box.controls[1].$4, env.box.controls[0].$4);
    expect(env.box.controls[1].$3, 1);
    expect(env.box.controls[2].$3, 2);
    expect(env.service.cancelPending('analysis-project-1'), isFalse);
  });

  test('switching boxes mid-flight cannot write the intent into the new box', () async {
    final env = Env();
    await env.start();
    env.box.beforeControl = () {
      env.device = 'box-b';
      env.context = 'box-b|endpoint';
    };
    await expectLater(env.cancel('analysis-project-1'), throwsStateError);
    expect(env.store.values.keys.where((key) => key.endsWith(':box-b')), isEmpty);
  });

  test('an intent for another analysis job is refused before any request', () async {
    final env = Env();
    await env.start();
    await expectLater(env.service.controlAnalysis('project-1', 'cancel', jobId: 'analysis-other'), throwsA(isA<Exception>()));
    expect(env.box.controls, isEmpty);
  });
}

class Env {
  Env({Box? box}) : box = box ?? Box();
  final Box box;
  final store = fixture.Store();
  final projects = fixture.Projects();
  String device = 'box-a', context = 'box-a|endpoint';
  Map<String, dynamic> caps = fixture.capability();
  late ImportAnalysisService service = make();
  ImportAnalysisService make() => ImportAnalysisService(repository: box, batches: projects, cache: store, readCapabilities: () async => caps, deviceId: () => device, contextKey: () => context);
  void restart() => service = make();
  Future<ImportStartResult> start() => service.start(name: 'B5 cancel', cardId: 'card-1', analysis: const AutoAnalysisRequest());
  Future<BirdJobStatus> cancel(String jobId) => service.controlAnalysis('project-1', 'cancel', jobId: jobId);
}

/// Version-checking stand-in for the box: a control request is only accepted
/// when its version is the task's current one, exactly like the real protocol.
class Box extends Fake implements ImportWorkflowRepository {
  Box();
  ImportStartResult current = fixture.result('project-1', version: 1, state: BirdJobState.running, dispatch: 'dispatched');
  final controls = <(String, String, int, String)>[];
  bool dropFirst = false, ackQueued = false, completeBeforeControl = false;
  int refuseWithConflict = 0;
  void Function()? beforeControl;

  void addProgress() => current = fixture.result('project-1', version: (current.analysisJob.version ?? 0) + 1, state: BirdJobState.running, dispatch: 'dispatched');

  @override
  Future<ImportStartResult> startImportWorkflow(String projectId, Map<String, dynamic> request, String key) async => fixture.result(projectId);

  @override
  Future<ImportStartResult> importWorkflow(String projectId) async => current;

  @override
  Future<BirdJobStatus> controlWorkflowJob(String jobId, String action, int version, String key) async {
    controls.add((jobId, action, version, key));
    beforeControl?.call();
    beforeControl = null;
    if (completeBeforeControl) {
      completeBeforeControl = false;
      current = fixture.result('project-1', version: (current.analysisJob.version ?? 0) + 1, state: BirdJobState.completed, dispatch: 'dispatched');
      throw const ApiException(message: 'task already completed', code: 'job_version_conflict', statusCode: 409);
    }
    if (refuseWithConflict > 0) {
      refuseWithConflict--;
      addProgress();
      throw const ApiException(message: 'Reload the latest job before controlling it', code: 'job_version_conflict', statusCode: 409);
    }
    if (version != current.analysisJob.version) throw const ApiException(message: 'Reload the latest job before controlling it', code: 'job_version_conflict', statusCode: 409);
    if (dropFirst) {
      dropFirst = false;
      throw StateError('response never returned');
    }
    if (ackQueued) {
      current = fixture.result('project-1', version: version + 1, state: BirdJobState.running, dispatch: 'dispatched');
      return current.analysisJob;
    }
    current = fixture.result('project-1', version: version + 1, state: BirdJobState.cancelled, dispatch: 'dispatched');
    return current.analysisJob;
  }
}
