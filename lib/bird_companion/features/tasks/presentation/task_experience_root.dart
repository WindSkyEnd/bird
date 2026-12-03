import 'dart:async';
import 'package:aves/bird_companion/core/widgets/navigation_guard.dart';
import 'package:aves/bird_companion/core/models/job_models.dart';
import 'package:aves/bird_companion/features/jobs/domain/import_analysis_models.dart';
import 'package:aves/bird_companion/features/recognition/recognition_widgets.dart';
import 'package:aves/bird_companion/features/smart_follow/presentation/entry/smart_follow_task_tile.dart';
import 'package:aves/bird_companion/features/smart_follow/presentation/entry/smart_follow_entry_section.dart';
import 'package:aves/bird_companion/features/smart_follow/presentation/entry/smart_follow_configuration_controller.dart';
import 'package:aves/bird_companion/features/smart_follow/presentation/entry/smart_follow_creation_service.dart';
import 'package:aves/bird_companion/features/copy/presentation/widgets/active_copy_jobs_banner.dart';

import 'package:aves/bird_companion/app/app_dependencies.dart';
import 'package:aves/bird_companion/app/theme/app_colors.dart';
import 'package:aves/bird_companion/app/app_router.dart';
import 'package:aves/bird_companion/app/bird_route_args.dart';
import 'package:aves/bird_companion/core/errors/user_message_mapper.dart';
import 'package:aves/bird_companion/core/sync/pending_operation.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_experience.dart';
import 'package:aves/bird_companion/features/tasks/domain/task_destination_resolver.dart';
import 'package:aves/bird_companion/features/jobs/domain/job_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/batch_setup_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/sd_card_flow_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/task_detail_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/task_home_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/production_task_result_page.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/task_sync_result_sheet.dart';
import 'package:aves/bird_companion/features/tasks/presentation/pages/task_sync_job_summary_sheet.dart';
import 'package:aves/bird_companion/features/tasks/presentation/repository_task_experience_controller.dart';
import 'package:flutter/material.dart';

/// Production task tab backed by the box storage, project and job APIs.
class TaskExperienceRoot extends StatefulWidget {
  const TaskExperienceRoot({
    super.key,
    required this.onOpenGallery,
    this.onAnalysisCompleted,
  });

  final ValueChanged<GalleryArgs> onOpenGallery;
  final ValueChanged<String>? onAnalysisCompleted;

  @override
  State<TaskExperienceRoot> createState() => _TaskExperienceRootState();
}

class _TaskExperienceRootState extends State<TaskExperienceRoot> with WidgetsBindingObserver {
  RepositoryTaskExperienceController? _controller;
  StreamSubscription<BirdJobStatus>? _analysisSubscription;
  StreamSubscription<String>? _copySubscription;
  var _autoOpeningReport = false;
  final Set<String> _openingReportJobs = {};
  var _syncing = false;
  bool _openingTask = false;
  bool _openingCopy = false;
  bool _openingHistory = false;
  bool _visible = false;
  Timer? _copyDiscovery;
  int? _followDiscoveryGeneration;
  bool get _canAutoNavigate => mounted && _visible && !_openingTask && !_openingCopy && !_openingHistory && !_syncing && _controller?.acting != true && (ModalRoute.isCurrentOf(context) ?? true);
  bool _stillCompleted(String jobId) => _controller?.jobs.any((job) => job.id == jobId && job.state == BirdJobState.completed) == true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _copyDiscovery = Timer.periodic(const Duration(seconds: 12), (_) => _discoverCopies());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _followDiscoveryGeneration = null;
      _discoverFollow();
      _discoverCopies();
    }
  }

  void _discoverCopies() {
    if (!mounted || !_visible) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    if (!(ModalRoute.isCurrentOf(context) ?? true)) return;
    unawaited(BirdCompanionScope.of(context).copyJobRecovery.recover());
  }

  void _discoverFollow() {
    if (!mounted || !_visible) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) return;
    if (_controller?.connectionState != TaskConnectionState.connected) {
      _followDiscoveryGeneration = null;
      return;
    }
    final repository = BirdCompanionScope.of(context).smartFollowRepository;
    if (_followDiscoveryGeneration == repository.deviceGeneration) return;
    _followDiscoveryGeneration = repository.deviceGeneration;
    unawaited(
      repository.discoverSessions().catchError((Object _) {
        // Do not block the whole tasks screen on an optional history request.
      }),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (visible && !_visible) {
      _followDiscoveryGeneration = null;
      WidgetsBinding.instance.addPostFrameCallback((_) => _discoverCopies());
    }
    _visible = visible;
    if (_controller != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _discoverFollow());
      return;
    }
    final dependencies = BirdCompanionScope.of(context);
    final controller = RepositoryTaskExperienceController(
      deviceRepository: dependencies.deviceRepository,
      storageRepository: dependencies.storageRepository,
      batchRepository: dependencies.batchRepository,
      jobRepository: dependencies.jobRepository,
      copyRepository: dependencies.copyRepository,
      copyJobRepository: dependencies.copyJobRepository,
      eventClient: dependencies.eventClient,
      deviceSessionCubit: dependencies.deviceSessionCubit,
      pendingOperationStore: dependencies.pendingOperationStore,
      dataChangeBus: dependencies.dataChangeBus,
      recognitionRepository: dependencies.recognitionRepository,
      smartFollowCreation: dependencies.smartFollowCreation,
      smartFollowConfiguration: (batch) => smartFollowConfigurationReader(dependencies, batch),
      importSmartFollowConfiguration: () => smartFollowConfigurationReader(dependencies, null),
      importAnalysis: dependencies.jobRepository is ImportWorkflowRepository ? dependencies.importAnalysisService : null,
    );
    _controller = controller;
    controller.addListener(_discoverFollow);
    _analysisSubscription = controller.analysisCompletedJobs.listen(
      (completedJob) async {
        final projectId = completedJob.sourceProjectId;
        if (projectId == null || !_stillCompleted(completedJob.id)) return;
        if (!_canAutoNavigate || controller.activeBatchId != projectId || controller.connectionState != TaskConnectionState.connected) return;
        final device = dependencies.smartFollowCreation.contextKey();
        if (dependencies.smartFollowCreation.hasStaged(projectId) || dependencies.smartFollowCreation.hasPending(projectId)) return;
        try {
          final capabilities = await dependencies.smartFollowRepository.capabilities();
          if (capabilities.canShowEntry) {
            for (final job in controller.jobs.where((job) => job.sourceProjectId == projectId && job.type.name == 'analysis')) {
              if (job.smartFollowSessionId != null || await dependencies.smartFollowRepository.refreshForJob(job.id) != null) return;
            }
          }
        } catch (_) {
          return; // Do not present recognition completion as follow completion.
        }
        if (!_canAutoNavigate || !_stillCompleted(completedJob.id) || controller.activeBatchId != projectId || controller.connectionState != TaskConnectionState.connected || dependencies.smartFollowCreation.contextKey() != device) return;
        final onAnalysisCompleted = widget.onAnalysisCompleted;
        if (onAnalysisCompleted != null) {
          onAnalysisCompleted(projectId);
        } else {
          widget.onOpenGallery(GalleryArgs(projectId));
        }
      },
    );
    _copySubscription = controller.copyCompletedJobs.listen((jobId) {
      if (!_canAutoNavigate || _autoOpeningReport || !dependencies.settingsStore.read().autoOpenReport) {
        return;
      }
      String? sourceProjectId;
      for (final job in controller.jobs) {
        if (job.id == jobId) {
          sourceProjectId = job.sourceProjectId?.trim();
          break;
        }
      }
      unawaited(
        _openReport(
          jobId,
          sourceProjectId,
          automatic: true,
        ),
      );
    });
    unawaited(controller.initialize());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _copyDiscovery?.cancel();
    _controller?.removeListener(_discoverFollow);
    unawaited(_analysisSubscription?.cancel());
    unawaited(_copySubscription?.cancel());
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    if (controller == null) {
      return const Center(child: CircularProgressIndicator());
    }
    return ListenableBuilder(
      listenable: controller,
      builder: (context, _) => Column(
        children: [
          if (controller.pendingImportStart)
            MaterialBanner(
              content: const Text('上次开始结果待确认，请恢复原请求，避免重复创建批次。'),
              actions: [
                TextButton(
                  onPressed: controller.acting || controller.connectionState != TaskConnectionState.connected
                      ? null
                      : () async {
                          try {
                            await controller.resumePendingImport();
                          } catch (error) {
                            if (context.mounted) _showError(context, error);
                          }
                        },
                  child: const Text('查询并恢复原开始'),
                ),
              ],
            ),
          Expanded(
            child: TaskHomePage(
              controller: controller,
              onOpenSdCard: _openSdCard,
              onOpenTask: _openTask,
              onStartTask: _startTask,
              onOpenCopyJobs: _openCopyJobs,
              onOpenGallery: widget.onOpenGallery,
              onReconnect: () => openReconnectConnection(context),
              onControl: _control,
              copyRecoveryBanner: _buildCopyOverview(context),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildCopyOverview(BuildContext context) {
    final deps = BirdCompanionScope.of(context);
    final repository = deps.smartFollowRepository;
    return ListenableBuilder(
      listenable: repository,
      builder: (context, _) => Column(
        children: [
          for (final session in repository.knownSessions.where((session) => !session.isFinished))
            SmartFollowTaskTile(
              key: ValueKey('home-follow-${session.sessionId}'),
              repository: repository,
              recognitionJobId: session.recognitionJobId,
              onOpenRun: (id) => Navigator.of(context).pushNamed<void>(BirdRoutes.smartFollowRun, arguments: SmartFollowRunArgs(id, recognitionJobId: session.recognitionJobId)),
            ),
          ActiveCopyJobsBanner(recovery: deps.copyJobRecovery),
        ],
      ),
    );
  }

  /// RC3 复制任务列表（独立于通用任务中心，不含 copy_jobs_v1 任务）。
  Future<void> _openCopyJobs() async {
    if (_openingHistory) return;
    _openingHistory = true;
    try {
      await Navigator.of(context).pushNamed<void>(BirdRoutes.copyJobs);
      await _controller?.refreshFromBox();
      _followDiscoveryGeneration = null;
      _discoverFollow();
    } finally {
      _openingHistory = false;
    }
  }

  Future<void> _startTask(TaskType type) => guardBirdNavigation<void>(context, () async {
    final controller = _controller!;
    try {
      if (!controller.canSubmitTaskWrites) {
        throw StateError('The task home state is refreshing');
      }
      switch (type) {
        case TaskType.importIndex:
          _openSdCard();
          return;
        case TaskType.aiAnalysis:
          final dependencies = BirdCompanionScope.of(context);
          final batchId = controller.activeBatchId;
          if (batchId == null || batchId.trim().isEmpty) throw StateError('当前没有可用批次');
          final choice = await chooseRecognitionMode(
            context,
            dependencies.recognitionRepository,
            entryReader: smartFollowEntryReader(dependencies, batchId),
            configurationReader: smartFollowConfigurationReader(dependencies, batchId),
            creationService: dependencies.smartFollowCreation,
          );
          if (choice == null) return;
          if (choice.existingSessionId != null) {
            if (mounted) await Navigator.of(context).pushNamed<void>(BirdRoutes.smartFollowRun, arguments: SmartFollowRunArgs(choice.existingSessionId!));
            return;
          }
          if (choice.existingRecognitionJobId != null) {
            if (mounted) await _openTask(choice.existingRecognitionJobId!);
            return;
          }
          await dependencies.smartFollowCreation.discardStaged(batchId);
          await dependencies.recognitionRepository.rememberAnalysisOption(batchId, null);
          final jobId = await controller.startAnalysisForActiveProject(smartFollow: choice.config);
          if (mounted) await _openTask(jobId);
          return;
        case TaskType.copy:
          if (_openingCopy) return;
          final sourceDeviceId = BirdCompanionScope.of(context).deviceSessionCubit.state.device?.id;
          final batchId = controller.activeBatchId?.trim();
          if (batchId == null || batchId.isEmpty) {
            throw StateError('There is no active project to copy');
          }
          if (mounted) {
            _openingCopy = true;
            try {
              // 未确认的照片不默认流进复制：先把选择权交给用户。
              final pendingReview = _pendingReviewFor(batchId);
              if (pendingReview > 0) {
                final proceed = await _confirmPendingReview(batchId, pendingReview);
                if (proceed != true) {
                  if (mounted) widget.onOpenGallery(GalleryArgs(batchId));
                  return;
                }
              }
              if (!mounted) return;
              await Navigator.of(context).pushNamed<void>(
                BirdRoutes.copyConfirmation,
                arguments: CopyConfirmationArgs(batchId, scope: 'recognized_assets', enableSmartFollow: true, sourceDeviceId: sourceDeviceId),
              );
              await controller.refreshFromBox();
            } finally {
              _openingCopy = false;
            }
          }
          return;
        case TaskType.fullBackup:
          if (mounted) {
            await Navigator.of(context).pushNamed<void>(BirdRoutes.fullBackup);
            await controller.refreshFromBox();
          }
          return;
        case TaskType.sync:
          if (_syncing) return;
          if (controller.connectionState != TaskConnectionState.connected) {
            throw StateError('The box is not connected');
          }
          _syncing = true;
          try {
            final result = await BirdCompanionScope.of(
              context,
            ).birdSyncService.synchronize();
            await controller.refreshFromBox(includeScan: true);
            if (!mounted) return;
            final firstConflictProjectId = result.remainingOperations
                .where(
                  (operation) => operation.status == PendingOperationStatus.conflict && (operation.projectId?.trim().isNotEmpty ?? false),
                )
                .map((operation) => operation.projectId!.trim())
                .firstOrNull;
            await showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              showDragHandle: true,
              backgroundColor: Theme.of(context).scaffoldBackgroundColor,
              builder: (_) => TaskSyncResultSheet(
                result: result,
                onOpenConflicts: firstConflictProjectId == null
                    ? null
                    : () => widget.onOpenGallery(
                        GalleryArgs(firstConflictProjectId),
                      ),
              ),
            );
            if (!mounted) return;
            final refreshError = controller.error;
            if (refreshError != null) _showError(context, refreshError);
          } finally {
            _syncing = false;
          }
          return;
      }
    } catch (error) {
      if (mounted) _showError(context, error);
    }
  });

  void _openSdCard() {
    final controller = _controller!;
    controller.beginImportConfiguration();
    Map<String, dynamic>? selected;
    SmartFollowConfiguredIntent? selectedIntent;
    final configurationReady = ValueNotifier(true);
    Navigator.of(context)
        .push<void>(
          MaterialPageRoute<void>(
            builder: (sdContext) => SdCardFlowPage(
              controller: controller,
              onRescan: controller.rescan,
              onContinue: () {
                selected = null;
                selectedIntent = null;
                configurationReady.value = true;
                unawaited(
                  Navigator.of(sdContext).push<void>(
                    MaterialPageRoute<void>(
                      builder: (batchContext) => ValueListenableBuilder<bool>(
                        valueListenable: configurationReady,
                        builder: (_, ready, _) => BatchSetupPage(
                          controller: controller,
                          canStartImport: ready,
                          analysisOptions: RecognitionOptions(
                            repository: BirdCompanionScope.of(context).recognitionRepository,
                            onChanged: (value) => selected = value,
                            onConfigured: (value) => selectedIntent = value,
                            onReadyChanged: (value) => configurationReady.value = value,
                          ),
                          onStartImport: (batchName) async {
                            try {
                              await controller.startImportBatch(batchName, smartFollow: selected, smartFollowIntent: selectedIntent);
                              if (!batchContext.mounted) return;
                              final jobId = controller.currentJobId;
                              if (jobId == null) return;
                              unawaited(
                                Navigator.of(batchContext).pushReplacement<void, void>(
                                  MaterialPageRoute<void>(
                                    builder: (_) => TaskDetailPage(
                                      controller: controller,
                                      taskId: jobId,
                                      onReconnect: () => openReconnectConnection(context),
                                      incrementalPanel: ListenableBuilder(
                                        listenable: controller,
                                        builder: (_, _) => Column(
                                          children: [
                                            const Text('导入与索引完成后自动开始 AI 识别；浏览图片独立准备，符合条件的结果按已确认设置分批复制。'),
                                            for (final task in controller.tasks.where((task) => task.type == TaskType.aiAnalysis && task.sourceBatchId == controller.taskByIdOrNull(jobId)?.sourceBatchId))
                                              SmartFollowTaskTile(
                                                key: ValueKey('import-follow-${task.id}'),
                                                repository: BirdCompanionScope.of(context).smartFollowRepository,
                                                recognitionJobId: task.id,
                                                onOpenRun: (id) => Navigator.of(context).pushNamed<void>(BirdRoutes.smartFollowRun, arguments: SmartFollowRunArgs(id, recognitionJobId: task.id)),
                                              ),
                                          ],
                                        ),
                                      ),
                                      allowDemoCompletion: false,
                                      onControl: _control,
                                      onExportLog: _exportTaskLog,
                                    ),
                                  ),
                                ),
                              );
                            } catch (error) {
                              if (batchContext.mounted) {
                                _showError(batchContext, error);
                              }
                            }
                          },
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        )
        .whenComplete(configurationReady.dispose);
  }

  Future<void> _openTask(String taskId) async {
    if (_openingTask) return;
    _openingTask = true;
    try {
      await _openTaskOnce(taskId);
    } finally {
      _openingTask = false;
    }
  }

  Future<void> _openTaskOnce(String taskId) async {
    final controller = _controller!;
    try {
      await controller.refreshJobDetail(taskId);
    } catch (error) {
      if (mounted) {
        final message = UserMessageMapper.fromTaskReadError(error);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('${message.title}：${message.message}')));
      }
      return;
    }
    if (!mounted) return;
    final refreshedTask = controller.taskByIdOrNull(taskId);
    if (refreshedTask == null) {
      _showError(context, StateError('任务已不在当前列表，请刷新后重试'));
      return;
    }
    final sourceProjectId = refreshedTask.sourceBatchId?.trim();
    final recognition = BirdCompanionScope.of(context).recognitionRepository;
    if (refreshedTask.type == TaskType.aiAnalysis) {
      try {
        final dependencies = BirdCompanionScope.of(context);
        final device = dependencies.smartFollowCreation.contextKey();
        // Existing sessions remain readable even when admission capability is
        // disabled. A capability check must not block viewing a finished job.
        {
          final session = await dependencies.smartFollowRepository.refreshForJob(taskId);
          if (!mounted || dependencies.smartFollowCreation.contextKey() != device) return;
          if (session != null) {
            await Navigator.of(context).pushNamed<void>(BirdRoutes.smartFollowRun, arguments: SmartFollowRunArgs(session.sessionId, recognitionJobId: taskId));
            return;
          }
        }
        // Incremental results are auxiliary to task navigation. A completed
        // task remains viewable even if the event endpoint is unavailable.
        try {
          await recognition.sync(taskId);
        } catch (_) {
          // Task detail was already refreshed from the authoritative endpoint.
        }
      } catch (_) {
        // Optional follow/event reads must not turn a valid AI detail into a
        // connection-error toast. The detail itself remains authoritative.
      }
      if (!mounted) return;
    }
    final sourceDeviceId = BirdCompanionScope.of(context).deviceSessionCubit.state.device?.id;
    final destination = refreshedTask.type == TaskType.aiAnalysis ? const TaskDestination.detail() : TaskDestinationResolver.resolve(refreshedTask, incrementalRecognition: recognition.snapshot(taskId) != null);
    switch (destination.kind) {
      case TaskDestinationKind.album:
        widget.onOpenGallery(
          GalleryArgs(destination.sourceProjectId!),
        );
        return;
      case TaskDestinationKind.copyResult:
        await _openReport(taskId, sourceProjectId);
        return;
      case TaskDestinationKind.detail:
        break;
    }
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => TaskDetailPage(
          controller: controller,
          taskId: taskId,
          onReconnect: () => openReconnectConnection(context),
          incrementalPanel: refreshedTask.type == TaskType.aiAnalysis
              ? Column(
                  children: [
                    SmartFollowTaskTile(
                      repository: BirdCompanionScope.of(context).smartFollowRepository,
                      recognitionJobId: taskId,
                      recognitionProcessed: refreshedTask.processed,
                      recognitionTotal: refreshedTask.total,
                      onOpenRun: (sessionId) => unawaited(
                        Navigator.of(context).pushNamed<void>(
                          BirdRoutes.smartFollowRun,
                          arguments: SmartFollowRunArgs(
                            sessionId,
                            recognitionJobId: taskId,
                            recognitionProcessed: refreshedTask.processed,
                            recognitionTotal: refreshedTask.total,
                          ),
                        ),
                      ),
                    ),
                    if (sourceProjectId != null)
                      SmartFollowEntrySection(
                        batchId: sourceProjectId,
                        recognitionJobId: taskId,
                        onModeChanged: (_) {},
                        onSnapshot: () => unawaited(Navigator.of(context).pushNamed<void>(BirdRoutes.copyConfirmation, arguments: CopyConfirmationArgs(sourceProjectId, scope: 'recognized_assets', sourceDeviceId: sourceDeviceId))),
                        onOpenRecognition: () => controller.refreshJobDetail(taskId),
                      ),
                  ],
                )
              : null,
          allowDemoCompletion: false,
          onControl: _control,
          onExportLog: _exportTaskLog,
          onShowResult: switch (refreshedTask.type) {
            TaskType.aiAnalysis when sourceProjectId != null => () => widget.onOpenGallery(GalleryArgs(sourceProjectId)),
            TaskType.copy => () => unawaited(
              _openReport(taskId, sourceProjectId),
            ),
            TaskType.sync => () => unawaited(
              _showSyncJobSummary(controller.taskById(taskId)),
            ),
            _ => null,
          },
        ),
      ),
    );
  }

  Future<void> _showSyncJobSummary(TaskSummary task) => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    backgroundColor: Theme.of(context).scaffoldBackgroundColor,
    builder: (_) => TaskSyncJobSummarySheet(task: task),
  );

  Future<void> _openReport(
    String jobId,
    String? sourceProjectId, {
    bool automatic = false,
  }) async {
    final contextKey = BirdCompanionScope.of(context).smartFollowCreation.contextKey();
    if (automatic && (sourceProjectId == null || sourceProjectId.isEmpty)) return;
    if (automatic && (!_canAutoNavigate || !_stillCompleted(jobId) || sourceProjectId != _controller?.activeBatchId)) return;
    if (!_openingReportJobs.add(jobId)) return;
    if (automatic) {
      if (_autoOpeningReport) {
        _openingReportJobs.remove(jobId);
        return;
      }
      _autoOpeningReport = true;
    }
    try {
      final jobRepository = BirdCompanionScope.of(context).jobRepository;
      final report = await _controller!.report(jobId);
      var failurePage = const JobFailurePage.empty();
      Object? failureError;
      if (report.failedCount > 0) {
        try {
          failurePage = await jobRepository.failurePage(jobId);
        } catch (error) {
          failureError = error;
        }
      }
      if (!mounted || BirdCompanionScope.of(context).smartFollowCreation.contextKey() != contextKey || (automatic && (!_canAutoNavigate || !_stillCompleted(jobId) || sourceProjectId != _controller?.activeBatchId))) return;
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => ProductionTaskResultPage(
            report: report,
            initialFailurePage: failurePage,
            initialFailureError: failureError,
            loadFailurePage: (cursor) => jobRepository.failurePage(
              jobId,
              cursor: cursor,
            ),
            onOpenAlbum: sourceProjectId == null || sourceProjectId.isEmpty
                ? null
                : () => widget.onOpenGallery(
                    GalleryArgs(sourceProjectId),
                  ),
          ),
        ),
      );
    } catch (error) {
      if (mounted) _showError(context, error);
    } finally {
      if (automatic) _autoOpeningReport = false;
      _openingReportJobs.remove(jobId);
    }
  }

  Future<void> _control(String taskId, TaskAction action) async {
    try {
      await _controller!.controlJob(taskId, action);
    } catch (error) {
      if (mounted) _showError(context, error);
    }
  }

  Future<String> _exportTaskLog(String taskId) async {
    final dependencies = BirdCompanionScope.of(context);
    final downloaded = await dependencies.logDownloadService.downloadWithRefresh(
      () => dependencies.jobRepository.exportLogs(
        scope: 'jobs',
        jobId: taskId,
      ),
    );
    if (await downloaded.file.length() <= 0) {
      throw StateError('The downloaded task log is empty.');
    }
    return downloaded.file.path;
  }

  /// 当前批次里还没定的照片数量（来自任务摘要，不额外请求接口）。
  int _pendingReviewFor(String batchId) {
    final controller = _controller;
    if (controller == null) return 0;
    var total = 0;
    for (final task in controller.tasks) {
      final taskBatch = task.sourceBatchId?.trim();
      if (taskBatch != null && taskBatch.isNotEmpty && taskBatch != batchId) continue;
      total += task.pendingReviewCount ?? 0;
    }
    return total;
  }

  /// 复制前的闸门：未确认的照片不默认流进复制。
  Future<bool?> _confirmPendingReview(String batchId, int pending) => showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    backgroundColor: AppColors.paper,
    builder: (sheetContext) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.error_outline_rounded, color: AppColors.warning, size: 24),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    '其中 $pending 张还没定',
                    key: const Key('copy-pending-review-gate'),
                    style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800, color: AppColors.forestDeep),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Text(
              '定下来之前，这些照片的鸟种可能是错的，还会一起写进照片信息。',
              style: TextStyle(fontSize: 15, color: AppColors.mutedInk, height: 1.5),
            ),
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              height: 52,
              child: FilledButton(
                key: const Key('copy-pending-review-proceed'),
                onPressed: () => Navigator.of(sheetContext).pop(true),
                child: Text('全部 $pending 张一起复制'),
              ),
            ),
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              height: 50,
              child: OutlinedButton(
                key: const Key('copy-pending-review-first'),
                onPressed: () => Navigator.of(sheetContext).pop(false),
                child: const Text('先去确认'),
              ),
            ),
          ],
        ),
      ),
    ),
  );
  void _showError(BuildContext context, Object error) {
    if (error is SmartFollowCreationPending || error is SmartFollowConfirmationRequired) {
      final text = error is SmartFollowConfirmationRequired ? error.message : error.toString();
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
      return;
    }
    final message = UserMessageMapper.fromError(error);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('${message.title}：${message.message}')),
    );
  }
}
