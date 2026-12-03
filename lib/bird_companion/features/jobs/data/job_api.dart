import 'package:aves/bird_companion/core/models/job_models.dart';
import 'package:aves/bird_companion/core/models/protocol_validation.dart';
import 'package:aves/bird_companion/core/network/api_client.dart';
import 'package:aves/bird_companion/core/network/api_exception.dart';
import 'package:aves/bird_companion/core/network/api_endpoints.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_failure.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_create_requests.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_report.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_page.dart';
import 'package:aves/bird_companion/features/jobs/data/job_read_diagnostics.dart';
import 'package:aves/bird_companion/features/jobs/domain/import_analysis_models.dart';

enum _RoundStopStatus { finished, stopping, unconfirmed }

class JobApi {
  JobApi(this._c, {this.diagnostics});
  final ApiClient _c;
  final JobReadDiagnostics? diagnostics;
  int? _roundGeneration;
  Future<bool>? _roundCapability;
  final _roundReads = <(String, int?), Future<_RoundStopStatus>>{};
  final _roundFinished = <(String, int?)>{};

  Future<BirdJobStatus> _withRoundStatus(BirdJobStatus job) async {
    if (job.type != BirdJobType.analysis || job.state != BirdJobState.cancelled) return job;
    final generation = _c.sessionGeneration;
    if (_roundGeneration != generation) {
      _roundGeneration = generation;
      _roundCapability = null;
      _roundReads.clear();
      _roundFinished.clear();
    }
    final key = (job.id, job.version);
    if (_roundFinished.contains(key)) return job;
    final read = _roundReads.putIfAbsent(key, () => _readRoundStatus(job.id, generation));
    try {
      final status = await read;
      if (status == _RoundStopStatus.finished) {
        if (generation == _c.sessionGeneration) _roundFinished.add(key);
        return job;
      }
      return BirdJobStatus.fromJson({
        ...job.toJson(),
        'pending_cancellation': true,
        'round_stopping': status == _RoundStopStatus.stopping,
        'available_actions': const <String>[],
      });
    } finally {
      if (identical(_roundReads[key], read)) _roundReads.removeWhere((entry, _) => entry == key);
    }
  }

  Future<bool> _supportsRoundStatus() async {
    try {
      final data = await _c.get('/api/v1/feedback-capabilities');
      return data['round_cancellation'] == true;
    } on ApiException catch (error) {
      if (error.statusCode != 404) rethrow;
      return false;
    }
  }

  Future<_RoundStopStatus> _readRoundStatus(String jobId, int generation) async {
    final capability = _roundCapability ??= _supportsRoundStatus();
    try {
      final supported = await capability;
      if (generation != _c.sessionGeneration) return _RoundStopStatus.unconfirmed;
      if (!supported) return _RoundStopStatus.finished;
    } catch (_) {
      if (identical(_roundCapability, capability)) _roundCapability = null;
      return _RoundStopStatus.unconfirmed;
    }
    try {
      final path = ApiEndpoints.jobDetail.replaceFirst('{jobId}', Uri.encodeComponent(jobId));
      final data = await _c.get('$path/round-cancellation');
      if (generation != _c.sessionGeneration) return _RoundStopStatus.unconfirmed;
      if (data.isEmpty) return _RoundStopStatus.finished;
      if (data['analysis_job_id'] != jobId || data['contract_version'] != 'round-cancellation-v1') return _RoundStopStatus.unconfirmed;
      return switch (data['state']) {
        'stopping' => _RoundStopStatus.stopping,
        'cancelled' => _RoundStopStatus.finished,
        _ => _RoundStopStatus.unconfirmed,
      };
    } catch (_) {
      // The persisted job status alone cannot confirm the safe write boundary.
      return _RoundStopStatus.unconfirmed;
    }
  }
  Future<JobPage> page({
    String? cursor,
    int pageSize = 50,
    String? state,
    String? type,
  }) async {
    _validatePageSize(pageSize);
    final d = await _c.get(
      ApiEndpoints.jobs,
      queryParameters: {
        'page_size': pageSize,
        if (cursor?.isNotEmpty == true) 'cursor': cursor,
        if (state?.isNotEmpty == true) 'state': state,
        if (type?.isNotEmpty == true) 'type': type,
      },
    );
    final items = (d['items'] as List? ?? const []).whereType<Map>().map((x) => BirdJobStatus.fromJson(Map<String, dynamic>.from(x))).toList(growable: false);
    final checked = <BirdJobStatus>[];
    for (var start = 0; start < items.length; start += 6) {
      checked.addAll(await Future.wait(items.skip(start).take(6).map(_withRoundStatus)));
    }
    return JobPage(
      items: checked,
      hasMore: d['has_more'] == true,
      nextCursor: _cursor(d['next_cursor']),
    );
  }

  Future<BirdJobStatus> detail(String id) async {
    _validateId(id, 'jobId');
    Map<String, dynamic>? raw;
    Object? failure;
    try {
      raw = await _c.get(ApiEndpoints.jobDetail.replaceFirst('{jobId}', Uri.encodeComponent(id)));
      final job = BirdJobStatus.fromJson(raw);
      if (job.id != id) throw const ProtocolCompatibilityException('job_id', '返回的任务与请求不一致');
      return await _withRoundStatus(job);
    } catch (error) {
      failure = error;
      rethrow;
    } finally {
      diagnostics?.record(id, batchId: raw?['source_project_id'], error: failure, responseReceived: raw != null);
    }
  }

  Future<BirdJobStatus> createImport(
    String projectId,
    ImportJobRequest request,
  ) => _c
      .post(
        ApiEndpoints.projectImports.replaceFirst('{projectId}', projectId),
        data: request.toJson(),
        idempotencyKey: request.idempotencyKey,
      )
      .then(BirdJobStatus.fromJson);

  Future<ImportStartResult> startImportWorkflow(String project, Map<String, dynamic> request, String key) async {
    _validateId(project, 'projectId');
    if (request['auto_analysis'] is! Map || key.isEmpty) throw ArgumentError('自动识别配置及原请求键不能为空');
    return ImportStartResult.fromEnvelope(
      await _c.postEnvelope(ApiEndpoints.projectImports.replaceFirst('{projectId}', Uri.encodeComponent(project)), data: request, idempotencyKey: key),
      projectId: project,
    );
  }

  Future<ImportStartResult> importWorkflow(String project) async {
    _validateId(project, 'projectId');
    final result = ImportStartResult.fromSnapshot(await _c.get(ApiEndpoints.importAnalysisStatus(project)), projectId: project);
    return ImportStartResult(workflow: result.workflow, importJob: result.importJob, analysisJob: await _withRoundStatus(result.analysisJob));
  }

  Future<BirdJobStatus> controlWorkflowJob(String id, String action, int version, String key) async {
    _validateId(id, 'jobId');
    if (!jobControlActions.contains(action) || version < 0 || key.isEmpty) throw ArgumentError('无效任务动作');
    final job = BirdJobStatus.fromJson(await _c.post(ApiEndpoints.taskControl.replaceFirst('{jobId}', Uri.encodeComponent(id)), data: {'action': action, 'version': version}, idempotencyKey: key));
    if (job.id != id) throw const ProtocolCompatibilityException('job_id', '动作返回了其他任务');
    return action == 'cancel' ? _withRoundStatus(job) : job;
  }

  Future<BirdJobStatus> createAnalysis(
    String projectId,
    AnalysisJobRequest request,
  ) async {
    final normalizedProjectId = projectId.trim();
    _validateId(normalizedProjectId, 'projectId');
    final job = BirdJobStatus.fromJson(
      await _c.post(
        ApiEndpoints.projectAnalysisJobs.replaceFirst(
          '{projectId}',
          normalizedProjectId,
        ),
        data: request.toJson(),
        idempotencyKey: request.idempotencyKey,
      ),
    );
    if (job.type != BirdJobType.analysis) {
      throw const ProtocolCompatibilityException(
        'job_type',
        'analysis-jobs 必须返回分析任务',
      );
    }
    final sourceProjectId = job.sourceProjectId?.trim();
    if (sourceProjectId != null && sourceProjectId.isNotEmpty && sourceProjectId != normalizedProjectId) {
      throw const ProtocolCompatibilityException(
        'source_project_id',
        '必须与请求项目一致',
      );
    }
    return job;
  }

  Future<BirdJobStatus> control(
    String id,
    String action, {
    required int version,
  }) {
    _validateId(id, 'jobId');
    if (!jobControlActions.contains(action)) {
      throw ArgumentError.value(
        action,
        'action',
        'must match birdbox-v1',
      );
    }
    if (version < 0) {
      throw ArgumentError.value(version, 'version', 'must be non-negative');
    }
    return _c
        .post(
          ApiEndpoints.taskControl.replaceFirst('{jobId}', id),
          data: {'action': action, 'version': version},
          idempotencyKey: action == 'cancel' ? 'cancel-$id-$version' : null,
        )
        .then(BirdJobStatus.fromJson)
        .then((job) => action == 'cancel' ? _withRoundStatus(job) : job);
  }

  Future<JobReport> report(String id) async {
    _validateId(id, 'jobId');
    final report = JobReport.fromJson(
      await _c.get(ApiEndpoints.jobReport.replaceFirst('{jobId}', id)),
    );
    if (report.jobId != id) {
      throw const ProtocolCompatibilityException(
        'job_id',
        '必须与请求的任务一致',
      );
    }
    return report;
  }

  Future<void> delete(String id) => _c.delete(ApiEndpoints.jobDelete.replaceFirst('{jobId}', id));
  Future<String?> exportLogs({
    String scope = 'device_and_jobs',
    String? jobId,
  }) async {
    if (!const {'device', 'jobs', 'device_and_jobs'}.contains(scope)) {
      throw ArgumentError.value(scope, 'scope', 'must match birdbox-v1');
    }
    if (jobId != null) _validateId(jobId, 'jobId');
    final data = await _c.post(
      ApiEndpoints.logExport,
      data: {
        'scope': scope,
        'job_id': ?jobId,
      },
    );
    ProtocolValidation.requiredId(data, 'export_id');
    final state = ProtocolValidation.requiredId(data, 'state');
    if (state != 'ready') {
      throw const ProtocolCompatibilityException(
        'state',
        '必须是 ready',
      );
    }
    final downloadUrl = ProtocolValidation.requiredId(data, 'download_url');
    if (Uri.tryParse(downloadUrl) == null) {
      throw const ProtocolCompatibilityException(
        'download_url',
        '必须是有效 URI',
      );
    }
    if (ProtocolValidation.optionalDateTime(data, 'expires_at') == null) {
      throw const ProtocolCompatibilityException('expires_at', '不能为空');
    }
    return downloadUrl;
  }

  Future<JobFailurePage> failurePage(
    String jobId, {
    String? cursor,
    int pageSize = 50,
  }) async {
    _validateId(jobId, 'jobId');
    _validatePageSize(pageSize);
    final data = await _c.get(
      ApiEndpoints.jobFailures.replaceFirst('{jobId}', jobId),
      queryParameters: {
        'page_size': pageSize,
        if (cursor?.isNotEmpty == true) 'cursor': cursor,
      },
    );
    final rawItems = data['items'];
    final hasMore = data['has_more'];
    if (rawItems is! List) {
      throw const ProtocolCompatibilityException(
        'items',
        '必须是失败项列表',
      );
    }
    if (hasMore is! bool) {
      throw const ProtocolCompatibilityException(
        'has_more',
        '必须是布尔值',
      );
    }
    final nextCursor = _cursor(data['next_cursor']);
    if (hasMore && nextCursor == null) {
      throw const ProtocolCompatibilityException(
        'next_cursor',
        '存在下一页时不能为空',
      );
    }
    return JobFailurePage(
      items: rawItems.indexed
          .map((entry) {
            final item = entry.$2;
            if (item is! Map) {
              throw ProtocolCompatibilityException(
                'items[${entry.$1}]',
                '必须是对象',
              );
            }
            return JobFailure.fromJson(Map<String, dynamic>.from(item));
          })
          .toList(growable: false),
      hasMore: hasMore,
      nextCursor: nextCursor,
    );
  }

  static void _validateId(String value, String name) {
    if (value.trim().isEmpty) {
      throw ArgumentError.value(value, name, 'must not be empty');
    }
  }

  static void _validatePageSize(int pageSize) {
    if (pageSize < 1 || pageSize > 200) {
      throw RangeError.range(pageSize, 1, 200, 'pageSize');
    }
  }

  static String? _cursor(Object? value) {
    final cursor = value?.toString().trim();
    return cursor == null || cursor.isEmpty ? null : cursor;
  }
}
