import 'dart:async';
import 'dart:convert';
import 'package:aves/bird_companion/features/recognition/recognition_repository.dart';
import 'package:aves/bird_companion/features/smart_follow/presentation/entry/smart_follow_creation_service.dart';
import 'package:aves/bird_companion/features/smart_follow/presentation/entry/smart_follow_configuration_controller.dart';

import 'package:aves/bird_companion/core/data/app_data_change_bus.dart';
import 'package:aves/bird_companion/core/models/batch_models.dart';
import 'package:aves/bird_companion/core/models/device_models.dart';
import 'package:aves/bird_companion/core/models/job_models.dart';
import 'package:aves/bird_companion/core/network/event_client.dart';
import 'package:aves/bird_companion/core/network/api_exception.dart';
import 'package:aves/bird_companion/core/session/device_session.dart';
import 'package:aves/bird_companion/core/session/device_session_cubit.dart';
import 'package:aves/bird_companion/core/storage/pending_operation_store.dart';
import 'package:aves/bird_companion/core/sync/pending_operation.dart';
import 'package:aves/bird_companion/features/batches/domain/batch_repository.dart';
import 'package:aves/bird_companion/features/batches/domain/project_create_request.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_models.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_job_repository.dart';
import 'package:aves/bird_companion/features/copy/domain/copy_repository.dart';
import 'package:aves/bird_companion/features/device/domain/device_repository.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_create_requests.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_report.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_page.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_repository.dart';
import 'package:aves/bird_companion/features/jobs/data/import_analysis_service.dart';
import 'package:aves/bird_companion/features/jobs/domain/import_analysis_models.dart';
import 'package:aves/bird_companion/features/connection/domain/request_id_factory.dart';
import 'package:aves/bird_companion/features/storage/domain/card_scan_result.dart';
import 'package:aves/bird_companion/features/storage/domain/storage_repository.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_experience.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_home_capability_resolver.dart';
import 'package:aves/bird_companion/features/tasks/presentation/adapters/job_status_view_adapter.dart';
import 'package:flutter/widgets.dart';
import 'package:aves/bird_companion/features/tasks/presentation/production_task_experience_data_source.dart';
import 'package:aves/bird_companion/features/tasks/presentation/task_experience_controller.dart';
import 'package:flutter/foundation.dart';

/// Coordinates the production task flow using box-authoritative state.
class RepositoryTaskExperienceController extends TaskExperienceController {
  RepositoryTaskExperienceController({
    required DeviceRepository deviceRepository,
    required StorageRepository storageRepository,
    required BatchRepository batchRepository,
    required JobRepository jobRepository,
    required CopyRepository copyRepository,
    CopyJobRepository? copyJobRepository,
    required EventClient eventClient,
    required DeviceSessionCubit deviceSessionCubit,
    required PendingOperationStore pendingOperationStore,
    AppDataChangeBus? dataChangeBus,
    RecognitionRepository? recognitionRepository,
    SmartFollowCreationService? smartFollowCreation,
    SmartFollowConfigurationReader Function(String)? smartFollowConfiguration,
    ImportAnalysisService? importAnalysis,
    SmartFollowConfigurationReader Function()? importSmartFollowConfiguration,
    // 历史参数：轮询周期曾是它，2026-11-18 起退化轮询统一 1.5s（见
    // _configurePolling）。保留入参避免既有测试/调用点破坏，值不再透传。
    @Deprecated('Polling cadence is fixed by _configurePolling; kept for call-site compatibility.') Duration pollInterval = const Duration(seconds: 4),
  }) : this._(
         storageRepository: storageRepository,
         deviceRepository: deviceRepository,
         batchRepository: batchRepository,
         jobRepository: jobRepository,
         copyRepository: copyRepository,
         copyJobRepository: copyJobRepository,
         eventClient: eventClient,
         deviceSessionCubit: deviceSessionCubit,
         pendingOperationStore: pendingOperationStore,
         dataChangeBus: dataChangeBus,
         recognitionRepository: recognitionRepository,
         smartFollowCreation: smartFollowCreation,
         smartFollowConfiguration: smartFollowConfiguration,
         importAnalysis: importAnalysis,
         importSmartFollowConfiguration: importSmartFollowConfiguration,
       );

  RepositoryTaskExperienceController._({
    required this._deviceRepository,
    required this._storageRepository,
    required this._batchRepository,
    required this._jobRepository,
    required this.copyRepository,
    required this._copyJobRepository,
    required this._eventClient,
    required this._deviceSessionCubit,
    required this._pendingOperationStore,
    required this._dataChangeBus,
    required this.recognitionRepository,
    required this.smartFollowCreation,
    required this.smartFollowConfiguration,
    required this.importAnalysis,
    required this.importSmartFollowConfiguration,
  }) : super(const ProductionTaskExperienceDataSource()) {
    setConnectionState(_mapConnection(_deviceSessionCubit.state.phase));
    _lastEventConnectionState = _eventClient.currentState;
    _sessionSubscription = _deviceSessionCubit.stream.listen(_onSession);
    _eventSubscription = _eventClient.events.listen(_onEvent);
    _eventConnectionSubscription = _eventClient.connectionStates.listen(
      _onEventConnectionState,
    );
    _pendingOperationSubscription = _pendingOperationStore.changes.listen((_) {
      _recomputeExecutableTaskTypes();
    });
    _recomputeExecutableTaskTypes();
  }

  final DeviceRepository _deviceRepository;
  final RecognitionRepository? recognitionRepository;
  final SmartFollowCreationService? smartFollowCreation;
  final SmartFollowConfigurationReader Function(String)? smartFollowConfiguration;
  final ImportAnalysisService? importAnalysis;
  final SmartFollowConfigurationReader Function()? importSmartFollowConfiguration;
  bool get pendingImportStart => importAnalysis?.hasPendingStart == true;
  String? _importIntentId;
  void beginImportConfiguration() => _importIntentId = SecureRequestIdFactory().create();
  final StorageRepository _storageRepository;
  final BatchRepository _batchRepository;
  final JobRepository _jobRepository;
  final CopyRepository copyRepository;

  /// RC3 能力声明来源；null 时不做远端门控（完全回退本地推导）。
  final CopyJobRepository? _copyJobRepository;
  CopyJobRepository? get copyJobRepository => _copyJobRepository;
  CopyCapabilities? _remoteCopyCapabilities;
  final EventClient _eventClient;
  final DeviceSessionCubit _deviceSessionCubit;
  final PendingOperationStore _pendingOperationStore;
  final AppDataChangeBus? _dataChangeBus;
  final Map<String, BirdJobStatus> _jobs = {};

  /// loadMore 拉到的页；刷新第一页时不能把它们一起清掉。
  final Map<String, BirdJobStatus> _pagedJobs = {};
  String? _jobsDeviceId;

  /// 仅在「分析任务创建请求在途」时去重；是否已存在分析任务一律以盒子返回的
  /// 权威任务列表为准（见 [_createAnalysis]），避免陈旧标记把级联永久挡死。
  final Set<String> _analysisInFlight = {};
  final Map<String, Future<String>> _analysisRequests = {};
  final StreamController<String> _analysisCompleted = StreamController<String>.broadcast();
  final StreamController<BirdJobStatus> _analysisCompletedJobs = StreamController<BirdJobStatus>.broadcast();
  final StreamController<String> _copyCompleted = StreamController<String>.broadcast();

  StreamSubscription<DeviceSessionState>? _sessionSubscription;
  StreamSubscription<DeviceEvent>? _eventSubscription;
  StreamSubscription<EventConnectionState>? _eventConnectionSubscription;
  StreamSubscription<List<PendingOperation>>? _pendingOperationSubscription;
  Timer? _pollTimer;
  String? _currentJobId;
  bool _refreshing = false;
  bool _refreshRequested = false;
  bool _refreshRequestedIncludeScan = false;
  bool _authorityReady = false;
  bool _disposed = false;
  bool _loadingMoreJobs = false;
  bool _hasMoreJobs = false;
  String? _nextJobsCursor;
  DeviceStatus? _deviceStatus;
  BatchSummary? _currentProject;
  CardScanResult? _currentScan;
  EventConnectionState? _lastEventConnectionState;

  Stream<String> get analysisCompletedProjects => _analysisCompleted.stream;
  Stream<BirdJobStatus> get analysisCompletedJobs => _analysisCompletedJobs.stream;
  Stream<String> get copyCompletedJobs => _copyCompleted.stream;
  String? get currentJobId => _currentJobId;
  List<BirdJobStatus> get jobs => List.unmodifiable(_jobs.values);
  @override
  bool get hasMoreTasks => _hasMoreJobs;
  @override
  bool get loadingMoreTasks => _loadingMoreJobs;
  bool get homeInputsReady => _authorityReady;

  @override
  List<TaskHomeActionCapability> get taskHomeCapabilities {
    final activeDeviceId = _deviceSessionCubit.state.device?.id.trim();
    final hasPendingOperations =
        activeDeviceId != null &&
        activeDeviceId.isNotEmpty &&
        _pendingOperationStore.readAll().any(
          (operation) => operation.deviceId == activeDeviceId,
        );
    return TaskHomeCapabilityResolver.resolveCapabilities(
      connected: _deviceSessionCubit.state.isConnected,
      authorityReady: _authorityReady,
      deviceStatus: _deviceStatus,
      currentProject: _currentProject,
      currentScan: _currentScan,
      jobs: _jobs.values,
      hasPendingOperations: hasPendingOperations,
      remote: _remoteCopyCapabilities,
    );
  }

  @override
  bool get canSubmitTaskWrites => super.canSubmitTaskWrites && _authorityReady;

  Future<void> initialize() async {
    if (!_deviceSessionCubit.state.isConnected) return;
    await refreshFromBox(includeScan: true);
  }

  Future<void> refreshFromBox({bool includeScan = false}) async {
    if (_disposed || !_deviceSessionCubit.state.isConnected) return;
    if (_refreshing) {
      _refreshRequested = true;
      _refreshRequestedIncludeScan |= includeScan;
      return;
    }
    final requestedDeviceId = _deviceSessionCubit.state.device?.id.trim();
    if (requestedDeviceId == null || requestedDeviceId.isEmpty) return;
    if (_jobsDeviceId != null && _jobsDeviceId != requestedDeviceId) {
      // 换盒子后旧任务和旧分页都不属于当前设备。
      _pagedJobs.clear();
      _jobs.clear();
    }
    _jobsDeviceId = requestedDeviceId;
    _refreshing = true;
    setBusyState(loading: true, clearError: true);
    try {
      final results = await Future.wait<Object?>([
        _deviceRepository.fetchStatus(),
        _jobRepository.page(),
        _batchRepository.current(),
        if (includeScan) _storageRepository.currentScan(),
      ]);
      if (_disposed || !_isCurrentDevice(requestedDeviceId)) return;
      final deviceStatus = results[0] as DeviceStatus;
      _guardProductionId(deviceStatus.connection.id, 'device_id');
      if (deviceStatus.connection.id != requestedDeviceId) {
        throw StateError('The REST snapshot belongs to a different device session');
      }
      _deviceStatus = deviceStatus;
      final jobPage = results[1] as JobPage;
      final authoritativeJobs = <String, BirdJobStatus>{
        for (final job in jobPage.items) job.id: job,
      };
      final currentJob = deviceStatus.currentJob;
      if (currentJob != null) {
        final listed = authoritativeJobs[currentJob.id];
        if (listed == null || currentJob.canReplace(listed)) authoritativeJobs[currentJob.id] = currentJob;
      }
      // “加载更多”拉到的旧任务不在第一页里；刷新时保留它们，不能每 4 秒
      // 把用户已加载的历史页清空。若事件已带来更新版本，以更新版本为准。
      for (final paged in _pagedJobs.values) {
        if (authoritativeJobs.containsKey(paged.id)) continue;
        final current = _jobs[paged.id];
        authoritativeJobs[paged.id] = current != null && (current.version ?? -1) > (paged.version ?? -1) ? current : paged;
      }
      _replaceJobs(authoritativeJobs.values);
      _hasMoreJobs = jobPage.hasMore && jobPage.nextCursor != null;
      _nextJobsCursor = jobPage.nextCursor;
      final currentProject = results[2] as BatchSummary?;
      _currentProject = currentProject;
      if (currentProject != null) {
        final projectId = currentProject.id;
        _guardProductionId(projectId, 'project_id');
        activeBatchId = projectId;
      } else {
        // The box is authoritative. Do not retain a project selected before a
        // device switch or after the server has cleared its current project.
        activeBatchId = null;
      }
      if (includeScan) {
        _applyScan(results[3]! as CardScanResult);
      }
      await _fetchCopyCapabilities();
      if (_disposed || !_isCurrentDevice(requestedDeviceId)) return;
      await _refreshRecognition();
      if (_disposed || !_isCurrentDevice(requestedDeviceId)) return;
      if (currentProject != null) await importAnalysis?.ensureOwner(currentProject.id);
      if (_disposed || !_isCurrentDevice(requestedDeviceId)) return;
      await importAnalysis?.restoreActive();
      if (_disposed || !_isCurrentDevice(requestedDeviceId)) return;
      _mergeWorkflowSnapshots();
      await _createAnalysisForCompletedImports();
      if (_disposed || !_isCurrentDevice(requestedDeviceId)) return;
      _authorityReady = true;
      _recomputeExecutableTaskTypes();
    } catch (caught) {
      if (!_disposed && _isCurrentDevice(requestedDeviceId)) {
        _authorityReady = false;
        _recomputeExecutableTaskTypes();
        setBusyState(error: caught);
      }
    } finally {
      _refreshing = false;
      if (!_disposed) {
        setBusyState(loading: false);
        _configurePolling();
      }
      if (_refreshRequested && !_disposed) {
        final nextIncludeScan = _refreshRequestedIncludeScan;
        _refreshRequested = false;
        _refreshRequestedIncludeScan = false;
        if (_deviceSessionCubit.state.isConnected) {
          unawaited(refreshFromBox(includeScan: nextIncludeScan));
        }
      }
    }
  }

  @override
  Future<void> loadMoreTasks() async {
    final cursor = _nextJobsCursor;
    if (_loadingMoreJobs || !_hasMoreJobs || cursor == null) return;
    _loadingMoreJobs = true;
    notifyListeners();
    try {
      final page = await _jobRepository.page(cursor: cursor);
      for (final job in page.items) {
        _guardProductionId(job.id, 'job_id');
        final retained = _jobs.putIfAbsent(job.id, () => job);
        _pagedJobs[job.id] = retained;
      }
      _hasMoreJobs = page.hasMore && page.nextCursor != null && page.nextCursor != cursor;
      _nextJobsCursor = page.nextCursor;
      _syncTaskSnapshots();
      _recomputeExecutableTaskTypes();
    } catch (caught) {
      setBusyState(error: caught);
    } finally {
      _loadingMoreJobs = false;
      notifyListeners();
    }
  }

  Future<void> rescan() async {
    if (acting) return;
    setBusyState(acting: true, clearError: true);
    replaceSdCard(sdCard.copyWith(state: SdCardReadState.scanning));
    final previousScan = _currentScan;
    _currentScan = CardScanResult(
      state: CardScanState.scanning,
      cardId: previousScan?.cardId,
      cardName: previousScan?.cardName,
      photoCount: previousScan?.photoCount ?? 0,
      rawCount: previousScan?.rawCount ?? 0,
      jpegCount: previousScan?.jpegCount ?? 0,
      requiredBytes: previousScan?.requiredBytes ?? 0,
    );
    _recomputeExecutableTaskTypes();
    try {
      final scanJob = await _storageRepository.rescan();
      _guardProductionId(scanJob.id, 'job_id');
      _mergeJob(scanJob);
      _currentJobId = scanJob.id;
      final scan = await _storageRepository.currentScan();
      _applyScan(scan);
    } catch (caught) {
      setBusyState(error: caught);
      rethrow;
    } finally {
      setBusyState(acting: false);
    }
  }

  @override
  Future<String> startImportBatch(String batchName, {Map<String, dynamic>? smartFollow, SmartFollowConfiguredIntent? smartFollowIntent}) async {
    if (smartFollow != null && (smartFollowIntent == null || smartFollowCreation == null)) throw StateError('请先完整确认跟随复制配置。');
    if (acting) {
      throw StateError('A task action is already in progress');
    }
    if (!_deviceSessionCubit.state.isConnected) {
      throw StateError('The box is not connected');
    }
    if (!_authorityReady || _refreshing || loading) {
      throw StateError('The task home state is refreshing');
    }
    final normalizedName = batchName.trim();
    if (normalizedName.isEmpty) {
      throw ArgumentError.value(
        batchName,
        'batchName',
        'Batch name cannot be empty',
      );
    }
    final requestedDevice = _deviceSessionCubit.state.device?.id;
    final requestedContext = importAnalysis?.contextKey();
    void checkStartContext() {
      if (_disposed || requestedDevice == null || !_isCurrentDevice(requestedDevice) || (importAnalysis != null && importAnalysis!.contextKey() != requestedContext)) throw StateError('盒子连接已变化，请重新确认开始参数');
    }

    var scan = await _storageRepository.currentScan();
    checkStartContext();
    _applyScan(scan);
    if (!scan.canCreateProject) {
      throw StateError('The current SD card is not ready');
    }
    final cardId = scan.cardId!.trim();
    _guardProductionId(cardId, 'card_id');

    setBusyState(acting: true, clearError: true);
    try {
      final workflow = importAnalysis;
      final workflowAvailable = workflow != null && (await workflow.capability()).available;
      checkStartContext();
      if (workflowAvailable) {
        if (smartFollowIntent != null) {
          if (smartFollow == null || jsonEncode(smartFollow) != jsonEncode(smartFollowIntent.request.toJson())) throw StateError('复制选择与已确认配置不一致');
          final reader = importSmartFollowConfiguration;
          if (reader == null) throw StateError('请重新确认复制配置');
          await smartFollowCreation!.validateForImport(smartFollowIntent, reader());
          checkStartContext();
        }
        final result = await workflow.start(
          name: normalizedName,
          cardId: cardId,
          analysis: AutoAnalysisRequest(smartFollow: smartFollowIntent?.request),
          intentId: _importIntentId ??= SecureRequestIdFactory().create(),
        );
        checkStartContext();
        _applyStartedWorkflow(result);
        await refreshFromBox(includeScan: true);
        return result.workflow.projectId;
      }
      final project = await _batchRepository.create(
        ProjectCreateRequest(name: normalizedName, cardId: cardId),
      );
      _guardProductionId(project.id, 'project_id');
      await recognitionRepository?.rememberAnalysisOption(project.id, smartFollow);
      if (smartFollowIntent != null) await smartFollowCreation!.stageForBatch(project.id, smartFollowIntent);
      final importJob = await _jobRepository.createImport(
        project.id,
        const ImportJobRequest(),
      );
      _guardProductionId(importJob.id, 'job_id');

      // Commit local identifiers only after both server writes succeeded.
      activeBatchId = project.id;
      _currentProject = project;
      _currentJobId = importJob.id;
      _mergeJob(importJob);
      selectGroup(TaskGroup.active);
      _dataChangeBus?.publish(
        {
          AppDataResource.batches,
          AppDataResource.photos,
          AppDataResource.jobs,
          AppDataResource.device,
        },
        reason: 'import_project_created',
      );
      return project.id;
    } catch (caught) {
      setBusyState(error: caught);
      rethrow;
    } finally {
      _mergeWorkflowSnapshots();
      setBusyState(acting: false);
    }
  }

  Future<void> resumePendingImport() async {
    final workflow = importAnalysis;
    if (workflow == null || acting || !_deviceSessionCubit.state.isConnected) return;
    setBusyState(acting: true, clearError: true);
    try {
      _applyStartedWorkflow(await workflow.resumePending());
    } catch (error) {
      setBusyState(error: error);
      rethrow;
    } finally {
      _mergeWorkflowSnapshots();
      setBusyState(acting: false);
    }
  }

  void _applyStartedWorkflow(ImportStartResult result) {
    if (_disposed) return;
    activeBatchId = result.workflow.projectId;
    _mergeJob(result.importJob);
    _mergeJob(result.analysisJob);
    // Keep the stable workflow detail route on the analysis ID; its progress
    // view displays the linked import until that task actually completes.
    _currentJobId = result.analysisJob.id;
    selectGroup(TaskGroup.active);
    _dataChangeBus?.publish({AppDataResource.batches, AppDataResource.photos, AppDataResource.jobs, AppDataResource.device}, reason: 'import_workflow_started');
  }

  void _mergeWorkflowSnapshots() {
    if (_disposed) return;
    for (final result in importAnalysis?.snapshots ?? <ImportStartResult>[]) {
      _mergeJob(result.importJob);
      _mergeJob(result.analysisJob);
    }
  }

  @override
  ImportAnalysisTaskProgress? importAnalysisProgress(String taskId) {
    for (final result in importAnalysis?.snapshots ?? <ImportStartResult>[]) {
      if (taskId != result.importJob.id && taskId != result.analysisJob.id) continue;
      final importTask = taskByIdOrNull(result.importJob.id);
      final analysisTask = taskByIdOrNull(result.analysisJob.id);
      if (importTask != null && analysisTask != null) return ImportAnalysisTaskProgress(importTask: importTask, analysisTask: analysisTask);
    }
    return null;
  }

  Future<String> startAnalysisForActiveProject({Map<String, dynamic>? smartFollow}) async {
    if (smartFollow != null) throw StateError('跟随复制必须使用已确认的创建入口。');
    if (!_deviceSessionCubit.state.isConnected) {
      throw StateError('The box is not connected');
    }
    if (!_authorityReady || _refreshing || loading) {
      throw StateError('The task home state is refreshing');
    }
    final projectId = activeBatchId?.trim();
    if (projectId == null || projectId.isEmpty) {
      throw StateError('There is no active project to analyze');
    }
    _guardProductionId(projectId, 'project_id');

    if (importAnalysis != null && await importAnalysis!.ensureOwner(projectId)) {
      _mergeWorkflowSnapshots();
      final owned = importAnalysis!.snapshot(projectId);
      if (owned == null) throw const ImportAnalysisPending();
      return owned.analysisJob.id;
    }
    final inFlight = _analysisRequests[projectId];
    if (smartFollowCreation?.hasPending(projectId) == true || smartFollowCreation?.hasStaged(projectId) == true) throw const SmartFollowCreationPending();
    if (inFlight != null) return inFlight;
    if (acting) {
      throw StateError('A task action is already in progress');
    }

    for (final job in _jobs.values) {
      if (job.type == BirdJobType.analysis && job.sourceProjectId == projectId && (job.state == BirdJobState.queued || job.state == BirdJobState.running || job.state == BirdJobState.paused)) {
        _currentJobId = job.id;
        return job.id;
      }
    }

    final request = _submitManualAnalysis(projectId, smartFollow);
    _analysisRequests[projectId] = request;
    try {
      return await request;
    } finally {
      if (identical(_analysisRequests[projectId], request)) {
        final _ = _analysisRequests.remove(projectId);
      }
    }
  }

  Future<String> _submitManualAnalysis(String projectId, Map<String, dynamic>? smartFollow) async {
    if (smartFollow != null) throw StateError('跟随复制必须使用已确认的创建入口。');
    setBusyState(acting: true, clearError: true);
    _analysisInFlight.add(projectId);
    try {
      final job = await _jobRepository.createAnalysis(
        projectId,
        AnalysisJobRequest(smartFollow: smartFollow),
      );
      _guardProductionId(job.id, 'job_id');
      _mergeJob(job);
      return job.id;
    } catch (caught) {
      setBusyState(error: caught);
      rethrow;
    } finally {
      _analysisInFlight.remove(projectId);
      setBusyState(acting: false);
    }
  }

  Future<void> controlJob(String taskId, TaskAction action) async {
    if (!_deviceSessionCubit.state.isConnected) {
      throw StateError('The box is not connected');
    }
    if (!_authorityReady || _refreshing || loading) {
      throw StateError('The task state is refreshing');
    }
    if (acting) return;
    final current = _jobs[taskId];
    if (current == null) {
      throw ArgumentError.value(taskId, 'taskId', 'Unknown task');
    }
    final wireAction = switch (action) {
      TaskAction.pause => 'pause',
      TaskAction.resume => 'resume',
      TaskAction.cancel => 'cancel',
      TaskAction.retry => 'retry_failed',
      TaskAction.skipFailed => 'skip_failed',
      TaskAction.exportLog => null,
    };
    if (wireAction == null) {
      await _jobRepository.exportLogs(scope: 'jobs', jobId: taskId);
      return;
    }
    if (wireAction == 'cancel' && current.pendingCancellation && current.isTerminal) {
      await refreshJobDetail(taskId);
      return;
    }
    if (!jobControlActions.contains(wireAction) || (!current.allowsControl(wireAction) && !(wireAction == 'cancel' && importAnalysis?.cancelPending(current.id) == true))) {
      throw StateError('$wireAction is unavailable for $taskId');
    }

    setBusyState(acting: true, clearError: true);
    try {
      final project = current.sourceProjectId;
      if (project != null) await importAnalysis?.ensureOwner(project);
      if (project != null && importAnalysis?.owns(project) == true && current.type == BirdJobType.import) throw StateError('请通过原识别任务取消后续识别');
      final managed = project != null && importAnalysis?.owns(project) == true && current.type == BirdJobType.analysis;
      // The box-owned workflow binds the confirmed intent to this job; the
      // version the page saw is not a CAS precondition, because normal progress
      // raises it and must not block a cancellation the user already confirmed.
      final version = current.version;
      if (!managed && version == null) {
        throw StateError('The task version is unavailable');
      }
      final updated =
          managed
          ? await importAnalysis!.controlAnalysis(project, wireAction, jobId: taskId)
          : await _jobRepository.control(
              taskId,
              wireAction,
              version: version!,
            );
      _mergeJob(updated);
    } catch (caught) {
      if (caught is ApiException && caught.statusCode == 409) {
        try {
          await refreshJobDetail(taskId);
        } catch (_) {
          // Preserve the original conflict. The next explicit refresh can
          // recover if the detail request is also temporarily unavailable.
        }
      }
      setBusyState(error: caught);
      rethrow;
    } finally {
      _mergeWorkflowSnapshots();
      _syncTaskSnapshots();
      setBusyState(acting: false);
    }
  }

  Future<BirdJobStatus> refreshJobDetail(String jobId) async {
    if (!_deviceSessionCubit.state.isConnected) {
      throw StateError('The box is not connected');
    }
    _guardProductionId(jobId, 'job_id');
    final deviceId = _deviceSessionCubit.state.device?.id.trim();
    try {
      final job = await _jobRepository.detail(jobId);
      if (_disposed || deviceId == null || !_isCurrentDevice(deviceId)) throw StateError('盒子连接已变化，请重新打开任务');
      _mergeJob(job);
      return _jobs[job.id] ?? job;
    } catch (caught) {
      // 盒子重启或项目被删后，本地缓存里的任务会 404；剔掉它，避免幽灵任务继续
      // 出现在任务列表里，也被当成“该项目已有分析任务”而挡掉级联。
      if (caught is ApiException && caught.statusCode == 404) _forgetJob(jobId);
      setBusyState(error: caught);
      rethrow;
    }
  }

  void _forgetJob(String jobId) {
    _jobs.remove(jobId);
    _pagedJobs.remove(jobId);
  }

  Future<JobReport> report(String jobId) => _jobRepository.report(jobId);

  Future<void> _onSession(DeviceSessionState state) async {
    if (_disposed) return;
    final previous = connectionState;
    if (!state.isConnected) _authorityReady = false;
    setConnectionState(_mapConnection(state.phase));
    _recomputeExecutableTaskTypes();
    if (state.isConnected && previous != TaskConnectionState.connected) {
      await refreshFromBox(includeScan: true);
    } else {
      _configurePolling();
    }
  }

  void _onEventConnectionState(EventConnectionState state) {
    if (_disposed) return;
    final previous = _lastEventConnectionState;
    _lastEventConnectionState = state;
    _configurePolling();
    if (state == EventConnectionState.connected && previous != null && previous != EventConnectionState.connected && _deviceSessionCubit.state.isConnected) {
      // Events may have been missed while the socket was unavailable. REST is
      // the frozen v1 source of truth, so always converge with a full snapshot
      // before accepting new task writes after event recovery.
      unawaited(refreshFromBox(includeScan: true));
    }
  }

  void _onEvent(DeviceEvent event) {
    if (_disposed || !_deviceSessionCubit.state.isConnected) return;
    if (event.type == 'RecognitionResultCommitted' || event.type == 'SmartFollowStateChanged') {
      final job = event.payload['recognition_job_id']?.toString();
      if (job != null) unawaited(_refreshRecognition(jobId: job));
      return;
    }
    if (!event.type.contains('job')) return;
    if (!_authorityReady) {
      // Reconnect first reconciles REST; an event arriving during that read
      // requests another snapshot instead of reviving the pre-offline view.
      unawaited(refreshFromBox());
      return;
    }
    try {
      final raw = event.payload['job'];
      final payload = raw is Map ? Map<String, dynamic>.from(raw) : event.payload;
      final job = BirdJobStatus.fromJson(payload);
      _guardProductionId(job.id, 'job_id');
      if (job.type == BirdJobType.analysis && job.state == BirdJobState.cancelled) {
        unawaited(refreshJobDetail(job.id).then<void>((_) {}, onError: (Object _) {}));
        return;
      }
      final previousState = _jobs[job.id]?.state;
      if (!_mergeJob(job)) return;
      if (job.state == BirdJobState.completed && previousState != BirdJobState.completed) {
        unawaited(_afterJobUpdate(job));
      }
    } catch (_) {
      // Unknown heartbeat and partial event payloads are ignored. REST
      // recovery remains authoritative.
    }
  }

  Future<void> _afterJobUpdate(BirdJobStatus job) async {
    if (job.type == BirdJobType.import && job.state == BirdJobState.completed) {
      await _createAnalysis(job.sourceProjectId);
    } else if (job.type == BirdJobType.analysis && job.state == BirdJobState.completed) {
      final projectId = job.sourceProjectId;
      if (projectId != null && projectId.isNotEmpty && !_disposed) {
        final deviceId = _deviceSessionCubit.state.device?.id.trim();
        if (deviceId != null && deviceId.isNotEmpty) {
          _dataChangeBus?.publishChange(
            AnalysisCompleted(
              deviceId: deviceId,
              projectId: projectId,
            ),
          );
        }
        _analysisCompleted.add(projectId);
        _analysisCompletedJobs.add(job);
      }
    } else if (job.type == BirdJobType.copy && job.state == BirdJobState.completed && !_disposed) {
      _copyCompleted.add(job.id);
    }
  }

  /// RC3：单独拉取 copy-capabilities（**不进** refreshFromBox 的 Future.wait——
  /// 那里用 results[0..3] 数值索引）。失败静默吞掉并回退本地推导，
  /// 绝不置 _authorityReady=false。
  Future<void> _fetchCopyCapabilities() async {
    final repository = _copyJobRepository;
    if (repository == null) return;
    try {
      _remoteCopyCapabilities = await repository.capabilities();
    } catch (_) {
      _remoteCopyCapabilities = null;
    }
  }

  Future<void> _createAnalysisForCompletedImports() async {
    for (final job in List<BirdJobStatus>.of(_jobs.values)) {
      if (job.type == BirdJobType.import && job.state == BirdJobState.completed) {
        await _createAnalysis(job.sourceProjectId);
      }
    }
  }

  Future<void> _createAnalysis(String? projectId) async {
    if (_disposed || projectId == null || projectId.trim().isEmpty) return;
    _guardProductionId(projectId, 'project_id');
    final workflow = importAnalysis;
    if (workflow?.owns(projectId) == true) {
      try {
        await workflow!.refresh(projectId);
        _mergeWorkflowSnapshots();
      } catch (error) {
        if (!_disposed) setBusyState(error: error);
      }
      return;
    }
    // 去重只看盒子返回的权威任务：该项目只要已有分析任务（任何状态）就不再建。
    //
    // 旧实现用一个只增不减的 `_analysisRequestedProjects` 集合去重，盒子重启后
    // project_id 会被回收复用（project-0001 指向了新批次），残留在集合里的陈迹
    // 会让后续导入的级联永远被挡掉——表现为「导入 100% 但 AI 分析不启动」。
    if (_jobs.values.any((job) => job.type == BirdJobType.analysis && job.sourceProjectId == projectId)) return;
    if (!_analysisInFlight.add(projectId)) return;
    try {
      if (workflow != null && await workflow.ensureOwner(projectId)) {
        _mergeWorkflowSnapshots();
        return;
      }
      if (smartFollowCreation?.hasPending(projectId) == true && smartFollowCreation?.hasCreationRecord(projectId) != true) return;
      final service = smartFollowCreation;
      final configuration = smartFollowConfiguration;
      final hasStaged = service?.hasStaged(projectId) == true;
      final hasRecord = service?.hasCreationRecord(projectId) == true;
      final hasFollowIntent = recognitionRepository?.analysisOption(projectId) != null || hasStaged || hasRecord;
      if (hasFollowIntent && service != null && configuration != null && (hasStaged || hasRecord)) {
        final session = hasRecord ? await service.recover(projectId) : await service.startStaged(projectId, configuration(projectId));
        if (_disposed) return;
        await recognitionRepository?.rememberAnalysisOption(projectId, null);
        final job = await _jobRepository.detail(session.recognitionJobId);
        if (!_disposed) _mergeJob(job);
        return;
      }
      // 有跟随意图却已没有可用的暂存/记录（盒子重启、项目被删后的残留配置）：
      // 清掉陈旧选项退回普通分析，别让一条死配置把演示卡住。
      if (hasFollowIntent) await recognitionRepository?.rememberAnalysisOption(projectId, null);
      final job = await _jobRepository.createAnalysis(
        projectId,
        const AnalysisJobRequest(),
      );
      if (_disposed) return;
      _guardProductionId(job.id, 'job_id');
      _currentJobId = job.id;
      _mergeJob(job);
    } catch (caught) {
      if (caught is ApiException && caught.code == 'import_analysis_owned' && workflow != null) {
        try {
          await workflow.reconcileOwned(projectId);
          _mergeWorkflowSnapshots();
          return;
        } catch (_) {
          /* Preserve ownership; never issue a second analysis. */
        }
      }
      if (!_disposed) setBusyState(error: caught);
    } finally {
      _analysisInFlight.remove(projectId);
    }
  }

  Future<void> _refreshRecognition({String? jobId}) async {
    final repo = recognitionRepository;
    if (repo == null) return;
    try {
      final caps = await repo.capabilities();
      if ((caps['incremental_recognition_results'] as Map?)?['available'] != true) return;
      final ids = jobId == null ? _jobs.values.where((j) => j.type == BirdJobType.analysis).map((j) => j.id).toList(growable: false) : <String>[jobId];
      for (final id in ids) {
        try {
          await repo.sync(id);
          if (jobId != null && !_disposed) await refreshJobDetail(id);
        } on ApiException catch (error) {
          if (error.statusCode != 404) rethrow;
        }
      }
    } catch (caught) {
      // Old servers do not have this additive API. Existing task flow stays usable.
      if (jobId != null && !_disposed) setBusyState(error: caught);
    }
  }

  void _replaceJobs(Iterable<BirdJobStatus> jobs) {
    final previous = Map<String, BirdJobStatus>.of(_jobs);
    _jobs
      ..clear()
      ..addEntries(
        jobs.map((job) {
          _guardProductionId(job.id, 'job_id');
          final current = previous[job.id];
          return MapEntry(job.id, current != null && !job.canReplace(current) ? current : job);
        }),
      );
    _syncTaskSnapshots();
    _recomputeExecutableTaskTypes();
    for (final job in _jobs.values) {
      if (job.state == BirdJobState.completed && previous[job.id]?.state != BirdJobState.completed && previous.containsKey(job.id)) {
        unawaited(_afterJobUpdate(job));
      }
    }
  }

  bool _mergeJob(BirdJobStatus job) {
    _guardProductionId(job.id, 'job_id');
    final current = _jobs[job.id];
    if (current != null && !job.canReplace(current)) {
      return false;
    }
    if (_jobs.containsKey(job.id)) {
      _jobs[job.id] = job;
    } else {
      final previous = Map<String, BirdJobStatus>.of(_jobs);
      _jobs
        ..clear()
        ..[job.id] = job
        ..addAll(previous);
    }
    if (_pagedJobs.containsKey(job.id)) _pagedJobs[job.id] = job;
    _currentJobId = job.id;
    _syncTaskSnapshots();
    _recomputeExecutableTaskTypes();
    _configurePolling();
    return true;
  }

  void _syncTaskSnapshots() {
    final snapshots = _jobs.values
        .map(
          (job) =>
              JobStatusViewAdapter.toTaskSummary(
                job,
                connectionState: connectionState,
              )?.copyWith(
                pendingCancellation: job.pendingCancellation || importAnalysis?.cancelPending(job.id) == true,
                availableActions: job.type == BirdJobType.import && job.sourceProjectId != null && importAnalysis?.owns(job.sourceProjectId!) == true ? {TaskAction.exportLog} : null,
              ),
        )
        .whereType<TaskSummary>()
        .toList();
    final owned = activeBatchId == null ? null : importAnalysis?.snapshot(activeBatchId!);
    final importJob = owned == null ? null : _jobs[owned.importJob.id];
    final analysisJob = owned == null ? null : _jobs[owned.analysisJob.id];
    replaceRepositoryTasks(
      snapshots,
      preferredTaskId: importJob != null && !importJob.isTerminal
          ? importJob.id
          : analysisJob != null && !analysisJob.isTerminal
          ? analysisJob.id
          : null,
    );
  }

  void _applyScan(CardScanResult scan) {
    _currentScan = scan;
    final cardId = scan.cardId?.trim();
    if (cardId != null && cardId.isNotEmpty) {
      _guardProductionId(cardId, 'card_id');
    }
    replaceSdCard(
      SdCardSnapshot(
        state: switch (scan.state) {
          CardScanState.detected => SdCardReadState.detected,
          CardScanState.scanning => SdCardReadState.scanning,
          CardScanState.missing => SdCardReadState.missing,
          CardScanState.unreadable || CardScanState.unknown => SdCardReadState.readFailed,
          CardScanState.empty => SdCardReadState.empty,
        },
        name: scan.cardName ?? '',
        photoCount: scan.photoCount,
        requiredSpaceGb: scan.requiredBytes / (1024 * 1024 * 1024),
        rawCount: scan.rawCount,
        jpegCount: scan.jpegCount,
        captureDate: DateTime.now(),
      ),
      errorCode: scan.errorCode,
      errorMessage: scan.errorMessage,
    );
    _recomputeExecutableTaskTypes();
  }

  void _recomputeExecutableTaskTypes() {
    final activeDeviceId = _deviceSessionCubit.state.device?.id.trim();
    final hasPendingOperations =
        activeDeviceId != null &&
        activeDeviceId.isNotEmpty &&
        _pendingOperationStore.readAll().any(
          (operation) => operation.deviceId == activeDeviceId,
        );
    final next = TaskHomeCapabilityResolver.resolve(
      connected: _deviceSessionCubit.state.isConnected,
      authorityReady: _authorityReady,
      deviceStatus: _deviceStatus,
      currentProject: _currentProject,
      currentScan: _currentScan,
      jobs: _jobs.values,
      hasPendingOperations: hasPendingOperations,
      remote: _remoteCopyCapabilities,
    );
    if (listEquals(executableTaskTypes, next)) return;
    replaceExecutableTaskTypes(next);
  }

  void _configurePolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
    final recent = DateTime.now().subtract(const Duration(seconds: 90));
    final pending = _jobs.values.where((job) => job.pendingCancellation && (job.finishedAt ?? job.updatedAt)?.isAfter(recent) == true).firstOrNull;
    if (_deviceSessionCubit.state.isConnected && pending != null) {
      _pollTimer = Timer(const Duration(seconds: 3), () {
        final lifecycle = WidgetsBinding.instance.lifecycleState;
        if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
        unawaited(refreshJobDetail(pending.id).then<void>((_) {}, onError: (Object _) {
          if (!_disposed) _configurePolling();
        }));
      });
      return;
    }
    final needsPolling =
        _deviceSessionCubit.state.isConnected &&
        _eventClient.currentState != EventConnectionState.connected &&
        _jobs.values.any(
          (job) => job.state == BirdJobState.running || job.state == BirdJobState.queued,
        );
    if (needsPolling) {
      // 2026-11-18 演示反馈：WS 断连期间事件流缺失，4s 轮询 + refreshFromBox
      // 串行请求让任务进度每 4~8s 才跳一格（返回主页后「从 0 稳步涨到 100」）。
      // 事件通道不可用是退化态，用更密的采样把进度追上来；pingInterval 已让
      // 僵尸连接尽快暴露，此轮询只是 WS 恢复前的过渡兜底。
      _pollTimer = Timer.periodic(
        const Duration(milliseconds: 1500),
        (_) => unawaited(refreshFromBox()),
      );
    }
  }

  bool _isCurrentDevice(String deviceId) => _deviceSessionCubit.state.isConnected && _deviceSessionCubit.state.device?.id.trim() == deviceId;

  TaskConnectionState _mapConnection(DeviceSessionPhase phase) => switch (phase) {
    DeviceSessionPhase.connected => TaskConnectionState.connected,
    DeviceSessionPhase.connecting || DeviceSessionPhase.reconnecting => TaskConnectionState.reconnecting,
    DeviceSessionPhase.disconnected || DeviceSessionPhase.incompatible => TaskConnectionState.disconnected,
  };

  void _guardProductionId(String value, String field) {
    if (value.startsWith('demo-')) {
      throw StateError('$field cannot use a demo identifier in production');
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _pollTimer?.cancel();
    unawaited(_sessionSubscription?.cancel());
    unawaited(_eventSubscription?.cancel());
    unawaited(_eventConnectionSubscription?.cancel());
    unawaited(_pendingOperationSubscription?.cancel());
    unawaited(_analysisCompleted.close());
    unawaited(_analysisCompletedJobs.close());
    unawaited(_copyCompleted.close());
    super.dispose();
  }
}
