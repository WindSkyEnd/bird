import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:aves/bird_companion/core/diagnostics/http_request_diagnostics.dart';
import 'package:aves/bird_companion/features/connection/domain/request_id_factory.dart';

import 'repair_acceptance_profile.dart';
import 'repair_acceptance_workflow.dart';

export 'repair_acceptance_profile.dart';

/// Shared simulated box. Legacy fixtures remain the default; the embedded
/// demonstration explicitly enables continuous-copy and metadata simulation.
class MockBoxServer {
  MockBoxServer({
    int? photoCount,
    Directory? assetDirectory,
    this.logRequests = true,
    this.requireAuthentication = false,
    this.deviceId = 'mock-k7-001',
    this.pairingCode = '2468',
    this.pairingSessionId = 'ps_mock_pairing_session',
    this.pairingSessionLifetime = const Duration(minutes: 10),
    this.tokenLifetime = const Duration(minutes: 10),
    this.signedUrlLifetime = const Duration(minutes: 2),
    this.progressiveMedia = false,
    this.emitAssetReadyEvents = true,
    this.workflowAutoAdvance = false,
    this.autoSmartFollow = false,
    this.importAnalysisWorkflow = false,
    this.importAnalysisNoCandidates = false,
    this.stateFile,
    this.networkModeProvider,
    bool embeddedDemo = false,
    this.acceptanceProfile,
    this.httpDiagnostic,
    this.requestOverride,
    void Function(String message)? requestLogSink,
    DateTime Function()? clock,
  }) : photoCount = acceptanceProfile?.total ?? photoCount ?? 1200,
       embeddedDemo = embeddedDemo || acceptanceProfile != null,
       assetDirectory = assetDirectory ?? Directory('tool/mock_box_server/assets'),
       requestLogSink = requestLogSink ?? ((message) => stdout.writeln(message)) {
    _clock = clock ?? DateTime.now;
    _pairingSessionExpiresAt = _clock().toUtc().add(pairingSessionLifetime);
    _assetEventsEnabled = emitAssetReadyEvents;
    if (acceptanceProfile != null && photoCount != null && photoCount != acceptanceProfile!.total) {
      throw ArgumentError('Acceptance profile photo count is fixed.');
    }
    if (this.photoCount <= 0) {
      throw ArgumentError.value(photoCount, 'photoCount', '必须大于 0');
    }
    _photos = List.generate(this.photoCount, (index) {
      final photo = _buildPhoto(index);
      return acceptanceProfile?.seed(photo, index) ?? photo;
    }, growable: false);
    _acceptanceWorkflow = acceptanceProfile == null ? null : RepairAcceptanceWorkflow(acceptanceProfile!, _photos);
    _photosById = {for (final photo in _photos) photo['file_id'] as String: photo};
    _photoAssetNames = {
      for (final photo in _photos) photo['file_id'] as String: Uri.parse(photo['thumb_ref'] as String).pathSegments.last,
    };
    if (progressiveMedia) _initializeProgressiveMedia();
    _scenes = _buildScenes();
    _groups = _buildGroups();
    _restoreState();
  }

  final bool embeddedDemo;
  final RepairAcceptanceProfile? acceptanceProfile;

  /// Explicit lab hooks. Default demo and production entrypoints do not set them.
  final void Function(Map<String, dynamic>)? httpDiagnostic;
  final Future<bool> Function(HttpRequest)? requestOverride;
  late final RepairAcceptanceWorkflow? _acceptanceWorkflow;
  final String Function()? networkModeProvider;
  String get _networkMode => networkModeProvider?.call() ?? 'direct_ap';
  final Map<String, List<String>> _selectionAssets = {};
  final Map<String, String> _aliases = {};
  final Map<String, Map<String, dynamic>> _metadataUpdates = {};
  final Map<String, Map<String, dynamic>> _archivedSessions = {};
  final Map<String, List<Map<String, dynamic>>> _archivedSessionItems = {};
  int _demoSequence = 0;
  final int photoCount;
  final Directory assetDirectory;
  final bool logRequests;
  final bool requireAuthentication;
  final String deviceId;
  final String pairingCode;
  final String pairingSessionId;
  final Duration pairingSessionLifetime;
  late DateTime _pairingSessionExpiresAt;
  String? _pairingSessionClientId;
  String? _registeredPairingSessionId;
  int pairingExchangeCount = 0;
  bool failNextPairingExchange = false;

  /// In-process test adapter hook; never exposed as a production HTTP endpoint.
  void registerPairingSession(String value, {required String clientId, required Duration lifetime}) {
    _registeredPairingSessionId = value;
    _pairingSessionClientId = clientId;
    _pairingSessionExpiresAt = _clock().toUtc().add(lifetime);
    _pairingSessionConsumed = false;
  }

  final Duration tokenLifetime;
  final Duration signedUrlLifetime;
  final bool progressiveMedia;
  final bool emitAssetReadyEvents;

  /// 时间驱动的 workflow 任务推进器开关。测试钩子（completeJob/failJob/固定
  /// clock）路径默认关闭，保证既有测试行为零变化；演示启动脚本（server.dart）
  /// 默认开启。
  final bool workflowAutoAdvance;

  /// SmartFollow 自动驱动器开关。
  ///
  /// 带 `smart_follow_session_id` 的分析任务会被 [_tickWorkflowJobs] 刻意跳过
  /// （见该处注释），进度只能由 `POST /mock/control/smart-follow` 驱动；演示
  /// 现场没人去 curl 这个测试端点，于是「边识别边复制」永远停在 0%。开启后
  /// 每 tick 自动 commit 一批识别结果，等价于把人工驱动内置化。
  ///
  /// 默认关闭：测试钩子与契约测试的行为保持零变化。
  final bool autoSmartFollow;
  final bool importAnalysisWorkflow, importAnalysisNoCandidates;
  String importSourceCardId = 'card-mock-001';
  final Map<String, Map<String, dynamic>> _importWorkflows = {};
  final File? stateFile;
  final void Function(String message) requestLogSink;
  late final DateTime Function() _clock;

  late final List<Map<String, dynamic>> _photos;
  late final Map<String, Map<String, dynamic>> _photosById;
  late final Map<String, String> _photoAssetNames;
  late final List<Map<String, dynamic>> _scenes;
  late final List<Map<String, dynamic>> _groups;
  final Map<String, Map<String, dynamic>> _decisions = {};
  final Map<String, List<Map<String, dynamic>>> _history = {};
  final Map<String, Map<String, dynamic>> _createdProjects = {};
  final Map<String, Map<String, dynamic>> _jobs = {};
  // workflow 任务推进器（import/analysis/sync）：按 job id 记 wall-clock
  // 计时态。挂在平行 map 而不是 job 对象里——`_json` 直接序列化 job map
  // 本身，内部字段漏进 wire 会污染 birdbox-v1 契约。
  final Map<String, int> _workflowElapsedMs = {};
  final Map<String, DateTime> _workflowLastTickAt = {};
  Timer? _workflowTicker;
  Timer? _smartFollowTicker;
  // SmartFollow 边识别边复制内存态（联合开发任务书 §6.3–§6.7）。
  // 只模拟状态机与接口，不做真识别/真复制；推进靠 POST /mock/control/smart-follow。
  String? _smartFollowSessionId;
  String _smartFollowJobId = '';
  String _smartFollowState = 'created';
  int _smartFollowVersion = 0;
  int _smartFollowRecognized = 0;
  int _smartFollowEligible = 0;
  int _smartFollowSealed = 0;
  int _smartFollowCopied = 0;
  int _smartFollowFailed = 0;
  String? _smartFollowErrorCode;
  String? _smartFollowErrorMessage;
  int _smartFollowChildSeq = 0;
  final List<Map<String, dynamic>> _smartFollowChildren = [];
  final Set<int> _smartFollowEligibleSeqs = {};
  // birdbox-copy-v1 RC3 任务闭环内存态（§13.5/§13.6）：copy 任务不进通用
  // /api/v1/jobs 表（审计 P0-3），独立存储、惰性时间推进。
  final Map<String, Map<String, dynamic>> _copyJobsV1 = {};
  final Map<String, List<Map<String, dynamic>>> _previewItemsByToken = {};
  final Map<String, String> _safeRemovedDevicesV1 = {};
  final Map<String, _CachedHttpResponse> _idempotentResponses = {};
  final Map<String, Completer<_CachedHttpResponse>> _idempotentInFlight = {};
  final Map<HttpRequest, String> _idempotencyByRequest = {};
  final Map<HttpRequest, Map<String, dynamic>> _bufferedBatchBodies = {};
  final Map<String, String> _batchIdempotentParameters = {};
  final Map<String, int> _projectVersions = {};
  final Set<WebSocket> _eventSockets = {};
  final Map<String, int> _assetRevisions = {};
  Future<void> _stateWrite = Future<void>.value();
  String? _currentCreatedProjectId;
  bool _currentProjectAvailable = true;
  int _projectSequence = 0;
  int _jobSequence = 0;
  String? _activeToken;
  DateTime? _tokenExpiresAt;
  String? lastPairAuthorizationHeader;
  String? lastRc4PairingClientId;
  bool lastRc4PairingIncludedCode = false;
  String? lastSignedAssetAuthorizationHeader;
  int jobListRequestCount = 0;
  int _eventSequence = 0;
  late bool _assetEventsEnabled;
  bool _pairingSessionConsumed = false;

  HttpServer? _server;

  Uri? get baseUri {
    final server = _server;
    if (server == null) return null;
    final host = server.address.type == InternetAddressType.IPv6 ? '[${server.address.address}]' : server.address.address;
    return Uri.parse('http://$host:${server.port}');
  }

  void revokeAccessToken() {
    _activeToken = null;
    _tokenExpiresAt = null;
  }

  void setCurrentProjectAvailable(bool value) {
    _currentProjectAvailable = value;
  }

  Future<void> setMediaAssetStatus(
    String fileId,
    String kind,
    String status, {
    bool emitEvent = true,
  }) async {
    if (!progressiveMedia) {
      throw StateError('Progressive media is not enabled.');
    }
    if (!const {'thumbnail', 'preview'}.contains(kind)) {
      throw ArgumentError.value(kind, 'kind', 'Unknown media kind.');
    }
    if (!const {
      'not_requested',
      'pending',
      'ready',
      'failed',
    }.contains(status)) {
      throw ArgumentError.value(status, 'status', 'Unknown media status.');
    }
    final photo = _photosById[fileId];
    if (photo == null) {
      throw ArgumentError.value(fileId, 'fileId', 'Unknown photo.');
    }
    photo[_statusField(kind)] = status;
    if (status == 'ready') {
      final key = _assetKey(fileId, kind);
      _assetRevisions[key] = (_assetRevisions[key] ?? 0) + 1;
      if (emitEvent && _assetEventsEnabled) {
        await _emitAssetReady(fileId, kind);
      }
    }
  }

  Future<void> setAssetEventsEnabled(bool enabled) async {
    _assetEventsEnabled = enabled;
    if (enabled) return;
    for (final socket in List<WebSocket>.of(_eventSockets)) {
      await socket.close();
    }
    _eventSockets.clear();
  }

  List<Map<String, dynamic>> get jobs => _jobs.values.map(Map<String, dynamic>.of).toList();

  Future<void> completeJob(String jobId, {bool emitEvent = true}) async {
    final job = _jobs[jobId];
    if (job == null) throw ArgumentError.value(jobId, 'jobId', 'Unknown job');
    // 收尾结束后阶段回到 completed，别让已完成任务继续挂着 finalizing。
    if (job['workflow_stage'] != null) job['workflow_stage'] = 'completed';
    job
      ..['job_state'] = 'completed'
      ..['progress'] = 1.0
      ..['finished_count'] = job['total_count']
      ..['available_actions'] = <String>['delete']
      ..['version'] = (job['version'] as int) + 1
      ..['updated_at'] = _clock().toUtc().toIso8601String();
    // 导入完成必须回填项目照片数（真实盒子导入后会上报 total_files）。
    // 此前新建项目永远 total_files=0，App 门控「批次无照片」会永久锁死
    // AI 分析入口——现场演示发现的第四个保真度缺口。
    final sourceProjectId = job['source_project_id']?.toString();
    if (job['job_type'] == 'import' && sourceProjectId != null && sourceProjectId.isNotEmpty) {
      final project = _createdProjects[sourceProjectId];
      if (project != null) {
        project['total_files'] = job['total_count'];
        project['state'] = 'ready_to_review';
      }
    }
    if (job['job_type'] == 'analysis') {
      // 分析完成 → 批次进入可审阅，计数随照片状态刷新（真实盒子会主动更新摘要）。
      _syncCreatedProjectCounts();
      _refreshJobPendingCounts();
      final analysisProjectId = job['source_project_id']?.toString();
      if (analysisProjectId != null && analysisProjectId.isNotEmpty) {
        _createdProjects[analysisProjectId]?['state'] = 'ready_to_review';
      }
    }
    await _dispatchImportWorkflows();
    await _persistState();
    if (emitEvent) await _emitJob(job);
  }

  Future<void> failJob(
    String jobId, {
    int failedCount = 2,
    bool emitEvent = true,
  }) async {
    final job = _jobs[jobId];
    if (job == null) {
      throw ArgumentError.value(jobId, 'jobId', 'Unknown job');
    }
    final total = job['total_count'] as int;
    final failures = failedCount.clamp(1, total);
    job
      ..['job_state'] = 'failed'
      ..['progress'] = 1.0
      ..['finished_count'] = total
      ..['failed_count'] = failures
      ..['available_actions'] = <String>[
        'retry_failed',
        'skip_failed',
        'delete',
      ]
      ..['version'] = (job['version'] as int) + 1
      ..['updated_at'] = _clock().toUtc().toIso8601String();
    await _dispatchImportWorkflows();
    await _persistState();
    if (emitEvent) await _emitJob(job);
  }

  Future<Uri> start({
    InternetAddress? address,
    int port = 0,
  }) async {
    if (_server != null) throw StateError('Mock box server is already running.');
    final server = await HttpServer.bind(address ?? InternetAddress.loopbackIPv4, port);
    _server = server;
    if (workflowAutoAdvance) {
      // 真实盒子会主动推送 job_updated（完整 Job、version 递增，回执 P2-9）；
      // 纯读时惰性推进在 WS 在线时永远不会被 App 看到（App 连着 WS 就不再
      // 轮询 REST）。1s 一推：进度肉眼可见，版本抖动又足够低，用户点暂停/
      // 取消多数时候仍能命中当前版本。
      _workflowTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        unawaited(_tickWorkflowJobs());
      });
    }
    // Embedded/repair workflows already advance this session from their ticker.
    // Keep one owner when both CLI switches are enabled.
    if (autoSmartFollow && !(workflowAutoAdvance && embeddedDemo)) {
      // 「边识别边复制」演示自走：1s 一批，60 张约 8s 识别完，再由同一状态机
      // 走 draining → complete_children 收尾。
      _smartFollowTicker = Timer.periodic(const Duration(seconds: 1), (_) {
        unawaited(_driveSmartFollow());
      });
    }
    unawaited(
      server.forEach((request) async {
        final clock = Stopwatch()..start();
        final supplied = request.headers.value('X-Request-Id');
        final requestId = supplied != null && isUuidV4(supplied) ? supplied.toLowerCase() : SecureRequestIdFactory().create();
        if (httpDiagnostic != null) request.response.headers.set('X-Request-Id', requestId);
        try {
          if (await requestOverride?.call(request) != true) await _handle(request);
        } catch (error, stackTrace) {
          // Never print the raw exception value. URI and decoding exceptions can
          // contain request material, including short-lived credentials.
          stderr.writeln(
            'Mock box request failed: ${error.runtimeType}\n$stackTrace',
          );
          try {
            await _json(
              request,
              HttpStatus.internalServerError,
              {
                'error_code': 'mock_internal_error',
                'error_message': 'Mock box request failed.',
              },
              envelope: false,
            );
          } catch (_) {
            await request.response.close();
          }
        } finally {
          try {
            httpDiagnostic?.call({
              'event': request.uri.path == '/api/v1/events' ? 'websocket_handshake' : 'api_request',
              'request_id': requestId,
              'method': request.method,
              'route': HttpRequestDiagnostics.safeRoute(request.uri),
              'status': request.response.statusCode,
              'elapsed_ms': clock.elapsedMilliseconds,
              'finished_at': DateTime.now().toUtc().toIso8601String(),
              'environment': 'lan_virtual_box',
            });
          } catch (_) {}
        }
      }),
    );
    return baseUri!;
  }

  Future<void> close() async {
    _workflowTicker?.cancel();
    _workflowTicker = null;
    _smartFollowTicker?.cancel();
    _smartFollowTicker = null;
    for (final socket in List<WebSocket>.of(_eventSockets)) {
      await socket.close();
    }
    _eventSockets.clear();
    final server = _server;
    _server = null;
    await server?.close(force: true);
    await _stateWrite;
  }

  Future<void> _handle(HttpRequest request) async {
    if (logRequests) {
      // Query strings may contain short-lived signatures. Never print them.
      requestLogSink('${request.method} ${request.uri.path}');
    }
    _cors(request.response);
    if (request.method == 'OPTIONS') {
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
      return;
    }

    final method = request.method;
    final path = request.uri.path;

    if (method == 'GET' && path == '/health') {
      await _json(
        request,
        HttpStatus.ok,
        {
          'status': 'ok',
          'device_id': deviceId,
          'protocol_version': '1.0-rc4',
          'api_version': 'v1',
          'active_mode': _networkMode,
          'server_time': _clock().toUtc().toIso8601String(),
        },
        envelope: false,
      );
      return;
    }
    if (method == 'GET' && path == '/healthz') {
      await _json(request, HttpStatus.ok, {
        'status': 'ok',
        'photos': photoCount,
        'progressive_media': progressiveMedia,
      });
      return;
    }
    if (method == 'GET' && path == '/api/v1/device/status') {
      await _json(request, HttpStatus.ok, _deviceStatus());
      return;
    }
    if (method == 'POST' && path == '/api/v1/device/pair') {
      if (await _replayOrRegisterIdempotent(request)) return;
      await _pair(request);
      return;
    }
    if (method == 'POST' && path == '/api/v1/pairing') {
      if (await _replayOrRegisterIdempotent(request)) return;
      await _exchangePairingSession(request);
      return;
    }
    if (method == 'POST' && path == '/mock/control/assets' && progressiveMedia) {
      await _controlMediaAsset(request);
      return;
    }
    if (method == 'POST' && path == '/mock/control/events' && progressiveMedia) {
      final body = await _requestJson(request);
      final enabled = body['enabled'];
      if (enabled is! bool) {
        await _json(
          request,
          HttpStatus.unprocessableEntity,
          {
            'error_code': 'mock_control_invalid',
            'error_message': 'enabled must be a boolean.',
          },
          envelope: false,
        );
        return;
      }
      await setAssetEventsEnabled(enabled);
      await _json(request, HttpStatus.ok, {'enabled': enabled});
      return;
    }
    if (method == 'GET' && path.startsWith('/mock/media/')) {
      await _serveMedia(request);
      return;
    }
    final progressiveAsset = RegExp(
      r'^/api/v1/files/([^/]+)/(thumbnail|preview)$',
    ).firstMatch(path);
    if (method == 'GET' && progressiveAsset != null && progressiveMedia) {
      await _serveProgressiveMedia(
        request,
        progressiveAsset.group(1)!,
        progressiveAsset.group(2)!,
      );
      return;
    }
    if (method == 'GET' && path.startsWith('/mock/logs/')) {
      await _serveLog(request);
      return;
    }
    if (method == 'GET' && path == '/api/v1/events') {
      if (!await _authorize(request)) return;
      await _serveEvents(request);
      return;
    }
    if (!await _authorize(request)) return;
    if (method == 'POST' && path == '/mock/control/acceptance' && acceptanceProfile != null) {
      await _controlAcceptance(request);
      return;
    }
    // SmartFollow 联调推进器：控制端点不要求幂等键（它是测试工具，不是业务写）。
    // 必须先于下面的全局 POST 幂等门，否则会被要求 X-Idempotency-Key。
    if (method == 'POST' && path == '/mock/control/smart-follow') {
      final body = await _requestJson(request);
      final error = _advanceSmartFollow(body);
      if (error != null) {
        await _json(request, HttpStatus.unprocessableEntity, {
          'error_code': 'mock_control_invalid',
          'error_message': error,
        }, envelope: false);
      } else {
        if (_acceptanceWorkflow != null) await _persistAcceptanceProgress();
        await _json(request, HttpStatus.ok, _smartFollowSnapshot() ?? const {});
      }
      return;
    }
    if (method == 'POST' && await _replayOrRegisterIdempotent(request)) {
      return;
    }
    if (method == 'POST' && path == '/api/v1/logs/export') {
      final body = await _requestJson(request);
      if (!const {
        'device',
        'jobs',
        'device_and_jobs',
      }.contains(body['scope'])) {
        await _json(
          request,
          HttpStatus.unprocessableEntity,
          {
            'error_code': 'log_export_scope_invalid',
            'error_message': 'A valid log export scope is required.',
          },
          envelope: false,
        );
        return;
      }
      await _json(request, HttpStatus.ok, {
        'export_id': 'mock-log-export',
        'state': 'ready',
        'download_url': _signedPath('/mock/logs/diagnostics.txt'),
        'expires_at': _clock().toUtc().add(signedUrlLifetime).toIso8601String(),
      });
      return;
    }
    if (await _handleDemoExtensions(request, method, path)) return;
    if (method == 'GET' && path == '/api/v1/projects/current') {
      if (!_currentProjectAvailable) {
        await _json(request, HttpStatus.ok, const {});
        return;
      }
      await _json(request, HttpStatus.ok, {
        'batch': _currentCreatedProjectId == null ? _currentBatch() : _createdProjects[_currentCreatedProjectId],
      });
      return;
    }
    if (method == 'POST' && path == '/api/v1/projects') {
      await _createProject(request);
      return;
    }
    if (method == 'GET' && path == '/api/v1/projects') {
      await _json(
        request,
        HttpStatus.ok,
        _projectPage(request.uri.queryParameters),
      );
      return;
    }
    if (method == 'GET' && path == '/api/v1/storage/cards/current/scan') {
      await _json(request, HttpStatus.ok, _cardScan());
      return;
    }
    if (method == 'POST' && path == '/api/v1/storage/cards/current/rescan') {
      final job = _newJob('sync', null, workflowStage: 'scanning');
      await _json(request, HttpStatus.accepted, job);
      return;
    }
    if (method == 'GET' && path == '/api/v1/jobs') {
      jobListRequestCount++;
      final query = request.uri.queryParameters;
      var items = _jobs.values.toList().reversed.toList();
      final state = query['state'];
      final type = query['type'];
      if (state?.isNotEmpty == true) {
        items = items.where((job) => job['job_state'] == state).toList();
      }
      if (type?.isNotEmpty == true) {
        items = items.where((job) => job['job_type'] == type).toList();
      }
      final pageSize = (int.tryParse(query['page_size'] ?? '') ?? 50).clamp(1, 100);
      final cursor = (int.tryParse(query['cursor'] ?? '') ?? 0).clamp(0, items.length);
      final end = min(cursor + pageSize, items.length);
      await _json(request, HttpStatus.ok, {
        'items': items.sublist(cursor, end),
        'has_more': end < items.length,
        if (end < items.length) 'next_cursor': '$end',
      });
      return;
    }

    final copyEstimate = RegExp(
      r'^/api/v1/projects/([^/]+)/copy/estimate$',
    ).firstMatch(path);
    if (method == 'GET' && copyEstimate != null) {
      await _serveCopyEstimate(
        request,
        copyEstimate.group(1)!,
      );
      return;
    }
    final copyCreate = RegExp(
      r'^/api/v1/projects/([^/]+)/copy$',
    ).firstMatch(path);
    if (method == 'POST' && copyCreate != null) {
      await _createCopyJob(request, copyCreate.group(1)!);
      return;
    }
    // birdbox-copy-v1 endpoints (拍鸟盒子_复制全量备份与多存储设备三端协议).
    if (method == 'GET' && path == '/api/v1/storage/devices') {
      await _serveStorageDevices(request);
      return;
    }
    // RC3 联调补齐（B6 验收 2026-10-23 §3：独立模拟器已补、仓库 mock 缺失）。
    if (method == 'GET' && path == '/api/v1/storage/source') {
      await _serveStorageSource(request);
      return;
    }
    if (method == 'GET' && path == '/api/v1/copy-preferences') {
      await _serveCopyPreferences(request);
      return;
    }
    if (method == 'POST' && path == '/api/v1/copy-preferences') {
      await _saveCopyPreferences(request);
      return;
    }
    if (method == 'POST' && path == '/api/v1/copy-scope-options') {
      await _serveCopyScopeOptions(request);
      return;
    }
    if (method == 'POST' && path == '/api/v1/copy-jobs/preview') {
      await _serveCopyJobPreview(request);
      return;
    }
    if (method == 'POST' && path == '/api/v1/copy-jobs') {
      await _createCopyV1Job(request);
      return;
    }
    // RC3 任务闭环（§13.5/§13.6）。
    if (method == 'GET' && path == '/api/v1/copy-capabilities') {
      await _serveCopyCapabilities(request);
      return;
    }
    if (method == 'GET' && path == '/api/v1/copy-jobs') {
      await _serveCopyJobList(request);
      return;
    }
    final copyPreviewItems = RegExp(
      r'^/api/v1/copy-previews/([^/]+)/items$',
    ).firstMatch(path);
    if (method == 'GET' && copyPreviewItems != null) {
      await _serveCopyPreviewItems(request, copyPreviewItems.group(1)!);
      return;
    }
    final copyJobItems = RegExp(r'^/api/v1/copy-jobs/([^/]+)/items$').firstMatch(path);
    if (method == 'GET' && copyJobItems != null) {
      await _serveCopyJobItems(request, copyJobItems.group(1)!);
      return;
    }
    final copyJobEvents = RegExp(r'^/api/v1/copy-jobs/([^/]+)/events$').firstMatch(path);
    if (method == 'GET' && copyJobEvents != null) {
      await _serveCopyJobEvents(request, copyJobEvents.group(1)!);
      return;
    }
    final copyJobReport = RegExp(r'^/api/v1/copy-jobs/([^/]+)/report$').firstMatch(path);
    if (method == 'GET' && copyJobReport != null) {
      await _serveCopyJobReport(request, copyJobReport.group(1)!);
      return;
    }
    final copyJobAction = RegExp(
      r'^/api/v1/copy-jobs/([^/]+)/actions/([^/]+)$',
    ).firstMatch(path);
    if (method == 'POST' && copyJobAction != null) {
      await _copyJobActionV1(request, copyJobAction.group(1)!, copyJobAction.group(2)!);
      return;
    }
    final safeRemove = RegExp(
      r'^/api/v1/storage/devices/([^/]+)/safe-remove$',
    ).firstMatch(path);
    if (method == 'POST' && safeRemove != null) {
      await _serveSafeRemove(request, safeRemove.group(1)!);
      return;
    }
    final copyJobDetailV1 = RegExp(r'^/api/v1/copy-jobs/([^/]+)$').firstMatch(path);
    if (method == 'GET' && copyJobDetailV1 != null) {
      await _serveCopyJobDetail(request, copyJobDetailV1.group(1)!);
      return;
    }

    // ---- SmartFollow 边识别边复制（联合开发任务书 §6.3–§6.7）----
    // 信息统一更新在 mock 里声明为不可用：后端本身也可能本期不做（问询单第 6 条），
    // App 必须能在 capability=false 时不出现入口，这里正好用来验那条。
    if (method == 'GET' && path == '/api/v1/recognition-capabilities') {
      await _json(request, HttpStatus.ok, _recognitionCapabilitiesMock());
      return;
    }
    final recognitionEvents = RegExp(r'^/api/v1/jobs/([^/]+)/recognition-events$').firstMatch(path);
    if (method == 'GET' && recognitionEvents != null) {
      await _json(request, HttpStatus.ok, _recognitionEventsMock(recognitionEvents.group(1)!, request.uri.queryParameters));
      return;
    }
    final smartFollowStart = RegExp(r'^/api/v1/jobs/([^/]+)/smart-follow-sessions$').firstMatch(path);
    if (method == 'POST' && smartFollowStart != null) {
      // 幂等由上面的全局 POST 门统一处理，这里**不要**再调一次（会自锁在同一个
      // in-flight completer 上，请求永远不返回——本次踩过）。
      final body = await _requestJson(request);
      final started = _startSmartFollowMock(smartFollowStart.group(1)!, body);
      if (started == null) {
        await _json(request, HttpStatus.unprocessableEntity, {
          'error_code': 'SMART_FOLLOW_TARGET_UNAVAILABLE',
          'error_message': 'target_media_id is required.',
        }, envelope: false);
      } else {
        await _json(request, HttpStatus.created, started);
      }
      return;
    }
    // 会话列表：App 启动/回前台时用它恢复「边识别边复制」卡片
    // （SmartFollowRepository.discoverSessions，2026-11-18 队友提交 d19b80bca
    // 引入）。缺这条路由时 App 每次进任务页都吃 404，卡片在 App 重启后不恢复。
    if (method == 'GET' && path == '/api/v1/smart-follow-sessions') {
      final snapshot = _smartFollowSnapshot();
      await _json(request, HttpStatus.ok, {
        'items': snapshot == null ? <Map<String, dynamic>>[] : [snapshot],
        'has_more': false,
        'next_cursor': null,
      });
      return;
    }
    final smartFollowSession = RegExp(r'^/api/v1/smart-follow-sessions/([^/]+)$').firstMatch(path);
    if (method == 'GET' && smartFollowSession != null) {
      final snapshot = smartFollowSession.group(1) == _smartFollowSessionId ? _smartFollowSnapshot() : _archivedSessions[smartFollowSession.group(1)];
      if (snapshot == null) {
        await _notFound(request, 'Unknown smart follow session: ${smartFollowSession.group(1)}');
      } else {
        await _json(request, HttpStatus.ok, snapshot);
      }
      return;
    }
    final smartFollowCopyJobs = RegExp(r'^/api/v1/smart-follow-sessions/([^/]+)/copy-jobs$').firstMatch(path);
    if (method == 'GET' && smartFollowCopyJobs != null) {
      await _json(request, HttpStatus.ok, _smartFollowChildJobsPage(request.uri.queryParameters));
      return;
    }
    final smartFollowActions = RegExp(r'^/api/v1/smart-follow-sessions/([^/]+)/actions$').firstMatch(path);
    if (method == 'POST' && smartFollowActions != null) {
      final body = await _requestJson(request);
      await _applySmartFollowAction(request, body);
      return;
    }

    final importJob = RegExp(r'^/api/v1/projects/([^/]+)/imports$').firstMatch(path);
    if (method == 'POST' && importJob != null) {
      await _createWorkflowJob(request, importJob.group(1)!, 'import');
      return;
    }
    final importStatus = RegExp(r'^/api/v1/projects/([^/]+)/import-analysis$').firstMatch(path);
    if (method == 'GET' && importStatus != null && importAnalysisWorkflow) {
      final project = importStatus.group(1)!;
      await _dispatchImportWorkflows();
      final flow = _importWorkflows[project];
      if (flow == null) {
        await _json(request, 404, {'error_code': 'import_analysis_not_found', 'error_message': 'No box-owned workflow'}, envelope: false);
      } else {
        await _json(request, 200, {...flow, 'import_job': _jobs[flow['import_job_id']], 'analysis_job': _jobs[flow['analysis_job_id']]});
      }
      return;
    }
    final analysisJob = RegExp(
      r'^/api/v1/projects/([^/]+)/analysis-jobs$',
    ).firstMatch(path);
    if (method == 'POST' && analysisJob != null) {
      await _createWorkflowJob(
        request,
        analysisJob.group(1)!,
        'analysis',
      );
      return;
    }
    final jobAction = RegExp(r'^/api/v1/jobs/([^/]+)/actions$').firstMatch(path);
    if (method == 'POST' && jobAction != null) {
      await _controlJob(request, jobAction.group(1)!);
      return;
    }
    final jobFailures = RegExp(
      r'^/api/v1/jobs/([^/]+)/failures$',
    ).firstMatch(path);
    if (method == 'GET' && jobFailures != null) {
      await _serveJobFailures(request, jobFailures.group(1)!);
      return;
    }
    final jobReport = RegExp(r'^/api/v1/jobs/([^/]+)/report$').firstMatch(path);
    if (method == 'GET' && jobReport != null) {
      await _serveJobReport(request, jobReport.group(1)!);
      return;
    }
    final jobDetail = RegExp(r'^/api/v1/jobs/([^/]+)$').firstMatch(path);
    if (method == 'DELETE' && jobDetail != null && importAnalysisWorkflow) {
      final id = jobDetail.group(1)!;
      final active = _importWorkflows.values.any((flow) => (flow['import_job_id'] == id || flow['analysis_job_id'] == id) && !const {'completed', 'failed', 'cancelled'}.contains(_jobs[flow['analysis_job_id']]?['job_state']));
      if (active) {
        await _json(request, 409, {'error_code': 'import_analysis_active', 'error_message': 'Active workflow cannot be deleted'}, envelope: false);
      } else {
        _jobs.remove(id);
        await _persistState();
        await _json(request, 200, <String, dynamic>{});
      }
      return;
    }
    if (method == 'GET' && jobDetail != null) {
      final job = _jobs[jobDetail.group(1)!];
      if (job == null) {
        await _notFound(request, 'Unknown job: ${jobDetail.group(1)}');
      } else {
        await _json(request, HttpStatus.ok, job);
      }
      return;
    }
    if (method == 'GET' && path == '/api/v1/species') {
      await _json(request, HttpStatus.ok, {'items': _speciesSearch(request.uri.queryParameters['search'])});
      return;
    }
    final projectFiles = RegExp(r'^/api/v1/projects/([^/]+)/files$').firstMatch(path);
    if (method == 'GET' && projectFiles != null) {
      if (!_isKnownBatch(projectFiles.group(1)!)) {
        await _notFound(request, 'Unknown project: ${projectFiles.group(1)}');
        return;
      }
      await _json(request, HttpStatus.ok, _photoPage(request.uri.queryParameters));
      return;
    }

    final projectScenes = RegExp(r'^/api/v1/projects/([^/]+)/scenes$').firstMatch(path);
    if (method == 'GET' && projectScenes != null) {
      await _json(request, HttpStatus.ok, {'items': _scenes});
      return;
    }

    final projectGroups = RegExp(r'^/api/v1/projects/([^/]+)/groups$').firstMatch(path);
    if (method == 'GET' && projectGroups != null) {
      final sceneId = request.uri.queryParameters['scene_id'];
      final groups = sceneId == null ? _groups : _groups.where((group) => group['scene_id'] == sceneId);
      await _json(request, HttpStatus.ok, {
        'items': groups.map(_groupWithMembers).toList(growable: false),
      });
      return;
    }

    final projectActions = RegExp(r'^/api/v1/projects/([^/]+)/files/actions$').firstMatch(path);
    if (method == 'POST' && projectActions != null) {
      await _applyBatchAction(request, projectActions.group(1)!);
      return;
    }

    final projectResume = RegExp(r'^/api/v1/projects/([^/]+)/resume$').firstMatch(path);
    if (method == 'POST' && projectResume != null) {
      await _json(request, HttpStatus.ok, {'project_id': projectResume.group(1), 'resumed': true});
      return;
    }

    final detail = RegExp(r'^/api/v1/files/([^/]+)$').firstMatch(path);
    if (method == 'GET' && detail != null) {
      await _serveDetail(request, detail.group(1)!);
      return;
    }

    final history = RegExp(r'^/api/v1/files/([^/]+)/history$').firstMatch(path);
    if (method == 'GET' && history != null) {
      await _serveHistory(request, history.group(1)!);
      return;
    }

    final decision = RegExp(r'^/api/v1/files/([^/]+)/decision$').firstMatch(path);
    if (method == 'POST' && decision != null) {
      await _saveDecision(request, decision.group(1)!);
      return;
    }

    await _notFound(request, 'Unknown mock endpoint: $path');
  }

  Map<String, dynamic> _cardScan() => {
    'scan_state': 'detected',
    'card_id': 'card-mock-001',
    'card_name': 'MOCK-SD',
    'photo_count': photoCount,
    'raw_count': (photoCount * .68).round(),
    'jpeg_count': photoCount - (photoCount * .68).round(),
    'required_bytes': photoCount * 24 * 1024 * 1024,
  };

  Future<bool> _handleDemoExtensions(HttpRequest request, String method, String path) async {
    final alias = RegExp(r'^/api/v1/storage/devices/([^/]+)/alias$').firstMatch(path);
    if (method == 'POST' && alias != null) {
      final body = await _requestJson(request);
      _aliases[alias.group(1)!] = body['alias']?.toString() ?? '';
      await _json(request, 200, {'media_id': alias.group(1), 'alias': _aliases[alias.group(1)]});
      return true;
    }
    if (method == 'GET' && RegExp(r'^/api/v1/batches/[^/]+/copy-assets$').hasMatch(path)) {
      await _json(request, 200, {
        'manifest_revision': 1,
        'items': [
          for (final photo in _photos) {'asset_id': photo['file_id'], 'file_id': photo['file_id']},
        ],
        'has_more': false,
      });
      return true;
    }
    if (method == 'POST' && RegExp(r'^/api/v1/batches/[^/]+/copy-selection-sessions$').hasMatch(path)) {
      final id = 'demo-selection-${++_demoSequence}';
      _selectionAssets[id] = [];
      await _json(request, 201, {'session_id': id, 'manifest_revision': 1});
      return true;
    }
    final chunk = RegExp(r'^/api/v1/copy-selection-sessions/([^/]+)/(chunks|seal)$').firstMatch(path);
    if (method == 'POST' && chunk != null) {
      final body = await _requestJson(request);
      final id = chunk.group(1)!;
      final assets = _selectionAssets.putIfAbsent(id, () => []);
      if (chunk.group(2) == 'chunks') {
        assets.addAll((body['asset_ids'] as List? ?? []).map((value) => value.toString()));
        await _json(request, 200, {'accepted': true});
      } else {
        await _json(request, 200, {'selection_id': id, 'unique_asset_count': assets.toSet().length, 'asset_count': assets.toSet().length, 'manifest_revision': 1, 'client_revision': 1});
      }
      return true;
    }
    if (method == 'GET' && path == '/api/v1/smart-follow-sessions') {
      await _json(request, 200, {
        'items': [..._archivedSessions.values, if (_smartFollowSnapshot() != null) _smartFollowSnapshot()],
        'has_more': false,
      });
      return true;
    }
    final detail = RegExp(r'^/api/v1/smart-follow-sessions/([^/]+)/(items|events|metadata-update-availability|metadata-updates/preview|metadata-updates)$').firstMatch(path);
    if (detail != null) {
      final action = detail.group(2)!;
      if (method == 'GET' && action == 'items') {
        final query = request.uri.queryParameters;
        final items = (detail.group(1) == _smartFollowSessionId ? _demoFileItems() : _archivedSessionItems[detail.group(1)] ?? <Map<String, dynamic>>[]).where((item) => query['state'] == null || item['state'] == query['state']).toList();
        final start = (int.tryParse(query['cursor'] ?? '') ?? 0).clamp(0, items.length);
        final end = min(start + (int.tryParse(query['page_size'] ?? '') ?? 50).clamp(1, 100), items.length);
        await _json(request, 200, {'items': items.sublist(start, end), 'has_more': end < items.length, 'next_cursor': end < items.length ? '$end' : null});
        return true;
      }
      if (method == 'GET' && action == 'events') {
        await _json(request, 200, {'items': [], 'has_more': false, 'last_event_seq': _smartFollowVersion, 'session': _smartFollowSnapshot()});
        return true;
      }
      if (!embeddedDemo && action.startsWith('metadata')) return false;
      if (method == 'GET' && action == 'metadata-update-availability') {
        await _json(request, 200, {'available': _smartFollowCopied > 0, 'updatable_asset_count': _smartFollowCopied, 'blocked_asset_count': 0, 'active_update_id': null});
        return true;
      }
      if (method == 'POST' && action == 'metadata-updates/preview') {
        await _json(request, 200, _demoMetadataPreview());
        return true;
      }
      if (method == 'POST' && action == 'metadata-updates') {
        final body = await _requestJson(request);
        if (body['preview_token'] != 'demo-metadata-token') {
          await _json(request, 409, {'error_code': 'preview_invalid', 'error_message': '请重新生成演示预览。'}, envelope: false);
          return true;
        }
        final id = 'demo-metadata-${++_demoSequence}';
        final now = _clock().toUtc().toIso8601String();
        final update = <String, dynamic>{
          'update_id': id,
          'state': 'completed',
          'state_version': 1,
          'child_job_count': 0,
          'updated_asset_count': _smartFollowCopied,
          'updated_file_count': _smartFollowCopied,
          'failed_count': 0,
          'unchanged_count': 0,
          'blocked_count': 0,
          'child_jobs': [],
          'created_at': now,
          'updated_at': now,
          'finished_at': now,
        };
        _metadataUpdates[id] = update;
        await _json(request, 201, update);
        return true;
      }
    }
    if (method == 'GET' && path.startsWith('/api/v1/smart-follow-metadata-previews/')) {
      await _json(request, 200, _demoMetadataPreview());
      return true;
    }
    if (method == 'GET' && path.startsWith('/api/v1/smart-follow-metadata-updates/')) {
      final update = _metadataUpdates[path.split('/').last];
      if (update == null) {
        await _notFound(request, 'Unknown demonstration metadata update.');
      } else {
        await _json(request, 200, update);
      }
      return true;
    }
    return false;
  }

  List<Map<String, dynamic>> _demoFileItems() =>
      _acceptanceWorkflow?.items ??
      [
        for (var i = 0; i < _smartFollowEligible; i++)
          {
            'item_id': 'demo-item-$i',
            'file_id': _photos[i % photoCount]['file_id'],
            'name': _photos[i % photoCount]['filename'] ?? 'DSC_${i + 1}.JPG',
            'state': i < _smartFollowCopied ? 'copied' : 'queued',
            'attempt_count': i < _smartFollowCopied ? 1 : 0,
            'target_relative_path': 'BirdBox/DSC_${i + 1}.JPG',
          },
      ];

  Map<String, dynamic> _demoMetadataPreview() => {
    'preview_id': 'demo-metadata-preview',
    'preview_token': 'demo-metadata-token',
    'state': 'ready',
    'expires_at': _clock().toUtc().add(const Duration(minutes: 5)).toIso8601String(),
    'target_media_id': 'media_7f9a76e6c97690b61aedf6fd',
    'target_display_name': 'USB 演示目标盘',
    'child_job_count': 0,
    'updatable_asset_count': _smartFollowCopied,
    'updatable_file_count': _smartFollowCopied,
    'unchanged_count': 0,
    'blocked_count': 0,
    'conflict_count': 0,
    'estimated_bytes': _smartFollowCopied * 1024,
    'write_mode': 'safe_embed_first',
    'requires_partial_confirmation': false,
    'blocked_reasons': <String>[],
  };

  Future<void> _serveCopyEstimate(
    HttpRequest request,
    String projectId,
  ) async {
    if (!_isKnownBatch(projectId)) {
      await _notFound(request, 'Unknown project: $projectId');
      return;
    }
    final mode = request.uri.queryParameters['mode'];
    if (!const {'keep', 'all', 'dual'}.contains(mode)) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'error_code': 'copy_mode_invalid',
          'error_message': 'A valid copy mode is required.',
        },
        envelope: false,
      );
      return;
    }
    final fileCount = switch (mode) {
      'all' => photoCount,
      'dual' => photoCount * 2,
      _ =>
        _photos
            .where(
              (photo) => photo['keep_state'] == 'keep' || photo['keep_state'] == 'featured',
            )
            .length,
    };
    await _json(request, HttpStatus.ok, {
      'mode': mode,
      'file_count': fileCount,
      'required_bytes': fileCount * 24 * 1024 * 1024,
      'pending_count': _photos.where((photo) => photo['keep_state'] == 'pending').length,
      'version': 0,
      'targets': [
        {
          'id': 'mock-usb-1',
          'name': 'MOCK-USB',
          'free_bytes': 256 * 1024 * 1024 * 1024,
          'total_bytes': 512 * 1024 * 1024 * 1024,
          'online': true,
        },
        {
          'id': 'mock-offline',
          'name': 'MOCK-OFFLINE',
          'free_bytes': 0,
          'total_bytes': 512 * 1024 * 1024 * 1024,
          'online': false,
        },
      ],
    });
  }

  Future<void> _createCopyJob(
    HttpRequest request,
    String projectId,
  ) async {
    if (!_isKnownBatch(projectId)) {
      await _notFound(request, 'Unknown project: $projectId');
      return;
    }
    final body = await _requestJson(request);
    final valid = const {'keep', 'all', 'dual'}.contains(body['mode']) && body['target_id'] == 'mock-usb-1' && body['xmp_enabled'] is bool && body['verify_after_copy'] is bool && body['version'] == 0;
    if (!valid) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'error_code': 'copy_request_invalid',
          'error_message': 'The copy request does not match birdbox-v1.',
        },
        envelope: false,
      );
      return;
    }
    final job = _newJob(
      'copy',
      projectId,
      workflowStage: 'copying',
    );
    await _json(request, HttpStatus.accepted, job);
    await _emitJob(job);
  }

  Future<void> _serveStorageDevices(HttpRequest request) async {
    await _json(request, HttpStatus.ok, {
      'devices': [
        {
          'media_id': 'media_2d6dee77bb5ecc73e3d34787',
          'display_name': '相机卡（读卡器）',
          'user_alias': _aliases['media_2d6dee77bb5ecc73e3d34787'],
          'kind': 'card_reader',
          'kind_confidence': 'high',
          'detail': '双逻辑槽位读卡器 · 119.2 GB · EXFAT',
          'capacity_bytes': 128000000000,
          'free_bytes': 96400000000,
          'filesystem': 'exfat',
          'label': '',
          'role_state': 'available',
          'can_be_source': true,
          'can_be_target': false,
          'target_block_reasons': ['当前任务源设备'],
          'identity_confidence': 'stable_uuid',
          'last_seen_at': _clock().toIso8601String(),
        },
        {
          'media_id': 'media_7f9a76e6c97690b61aedf6fd',
          'display_name': 'U 盘 Ee',
          'user_alias': _aliases['media_7f9a76e6c97690b61aedf6fd'],
          'kind': 'usb_flash',
          'kind_confidence': 'medium',
          'detail': 'SanDisk Ultra USB 3.0 · 28.7 GB · EXFAT',
          'capacity_bytes': 30765203456,
          'free_bytes': 30500000000,
          'filesystem': 'exfat',
          'label': 'Ee',
          'role_state': 'available',
          'can_be_source': false,
          'can_be_target': true,
          'target_block_reasons': <String>[],
          'identity_confidence': 'stable_uuid',
          'last_seen_at': _clock().toIso8601String(),
        },
      ],
    });
  }

  Future<void> _serveStorageSource(HttpRequest request) async {
    await _json(request, HttpStatus.ok, {
      'source_media_id': 'media_2d6dee77bb5ecc73e3d34787',
      'display_name': '相机卡（读卡器）',
      'user_alias': _aliases['media_2d6dee77bb5ecc73e3d34787'],
      'source_binding_token': 'source_binding_mock_${_clock().millisecondsSinceEpoch}',
      'expires_at': _clock().add(const Duration(minutes: 30)).toIso8601String(),
      'verified_read_only': true,
    });
  }

  int _copyPreferencesVersion = 1;
  String _copyPairPolicy = 'raw_only';

  Future<void> _serveCopyPreferences(HttpRequest request) async {
    await _json(request, HttpStatus.ok, {
      'pair_policy': _copyPairPolicy,
      'preferences_version': _copyPreferencesVersion,
      'origin': 'server_default',
      'updated_at': _clock().toIso8601String(),
    });
  }

  Future<void> _saveCopyPreferences(HttpRequest request) async {
    final body = await _requestJson(request);
    final expected = body['expected_preferences_version'];
    if (expected is! int || expected != _copyPreferencesVersion) {
      await _copyV1Error(request, HttpStatus.conflict, 'COPY_PREFERENCES_CONFLICT');
      return;
    }
    final policy = body['pair_policy']?.toString();
    if (!const {'raw_only', 'jpeg_only', 'both'}.contains(policy)) {
      await _copyV1Error(request, HttpStatus.unprocessableEntity, 'COPY_PAIR_POLICY_INVALID');
      return;
    }
    _copyPairPolicy = policy!;
    _copyPreferencesVersion += 1;
    await _json(request, HttpStatus.ok, {
      'pair_policy': _copyPairPolicy,
      'preferences_version': _copyPreferencesVersion,
      'origin': 'app',
      'updated_at': _clock().toIso8601String(),
    });
  }

  Future<void> _serveCopyScopeOptions(HttpRequest request) async {
    await _requestJson(request);
    // RC3：固定五个复制范围；selected_assets 无相册选择时不可用，全量备份未开放。
    await _json(request, HttpStatus.ok, {
      'options': [
        {
          'scope': 'selected_assets',
          'available': false,
          'count_state': 'selection_required',
          'unavailable_reason': 'selection_required',
          'navigation_action': 'go_to_selection',
        },
        {
          'scope': 'filtered_assets',
          'available': true,
          'logical_assets': 21,
          'count_state': 'known',
          'navigation_action': 'none',
        },
        {
          'scope': 'recognized_assets',
          'available': true,
          'logical_assets': 47,
          'count_state': 'known',
          'navigation_action': 'none',
        },
        {
          'scope': 'batch_all_assets',
          'available': true,
          'logical_assets': 120,
          'count_state': 'known',
          'navigation_action': 'none',
        },
        {
          'scope': 'media_full_backup',
          // 与 copy-capabilities 的 supported_scopes 保持一致：那里声明支持
          // media_full_backup，这里却标 unsupported 会把全量备份入口直接
          // 卡死在预检前（App canFetchPreview 要求 scope option 可用）。
          'available': true,
          'count_state': 'requires_preview',
          'unavailable_reason': null,
          'navigation_action': 'none',
        },
      ],
    });
  }

  Future<void> _serveCopyJobPreview(HttpRequest request) async {
    final body = await _requestJson(request);
    final scope = body['scope']?.toString();
    if (!const {
      'selected_assets',
      'filtered_assets',
      'recognized_assets',
      'kept_assets',
      'batch_all_assets',
      'media_full_backup',
    }.contains(scope)) {
      await _copyV1Error(request, HttpStatus.unprocessableEntity, 'COPY_SCOPE_INVALID');
      return;
    }
    // 镜像真实后端（联调 01 §二 P0-2）的全量备份口径已过时：capabilities 与
    // scope-options 均已声明支持 media_full_backup，预检不再拒绝；行为与
    // 其余 scope 一致，走正常预检流程（full_backup 的 logical 数量见下方）。
    if (body['conflict_strategy'] == null) {
      await _copyV1Error(request, HttpStatus.unprocessableEntity, 'COPY_CONFLICT_STRATEGY_REQUIRED');
      return;
    }
    final logical = switch (scope) {
      'kept_assets' => 34,
      'batch_all_assets' => 120,
      'filtered_assets' => 21,
      'recognized_assets' => 47,
      // 全量备份按相机卡全卡计（mock 卡容量 119.2 GB ≈ 2480 个 RAW+JPEG 对）。
      'media_full_backup' => 2480,
      _ => _selectionAssets[body['selection_id']]?.toSet().length ?? (body['selection_id']?.toString().length ?? 4) % 9 + 2,
    };
    final files = logical * 2 - 1;
    final conflictCount = min(3, max(0, files - 1));
    final skipped = body['conflict_strategy'] == 'skip' ? conflictCount : 0;
    final previewToken = 'preview_mock_${_clock().millisecondsSinceEpoch}';
    _previewItemsByToken[previewToken] = [
      for (var i = 0; i < files; i++)
        {
          'copy_item_id': 'item_${i.toString().padLeft(4, '0')}',
          'source_relative_path': 'DCIM/100MSDCF/DSC0${5000 + i}',
          'source_size': 24 * 1024 * 1024,
          'source_mtime_ns': 1726000000000000000 + i * 1000000000,
          'target_relative_directory': '20260901',
          'target_filename': 'DSC0${5000 + i}${i.isEven ? '.ARW' : '.JPG'}',
          'state': 'pending',
          if (i < conflictCount) 'conflict_decision': body['conflict_strategy'],
          'plan_state': i < skipped ? 'skip_conflict' : 'copy',
        },
    ];
    await _json(request, HttpStatus.ok, {
      'preview_token': previewToken,
      'expires_at': _clock().add(const Duration(minutes: 15)).toIso8601String(),
      'source': _mockCameraDevice(),
      'target': _mockUsbDevice(),
      'logical_photo_count': logical,
      'actual_file_count': files - skipped,
      'total_bytes': (files - skipped) * 24 * 1024 * 1024,
      'raw_count': logical,
      'jpeg_count': logical - 1,
      'video_count': 0,
      'companion_count': 2,
      'estimated_date_directories': 2,
      'conflict_count': conflictCount,
      'target_free_bytes': 30500000000,
      'safety_reserve_bytes': 1538260172,
      'unsupported_count': 0,
      'missing_count': 1,
      // 后端 P1：本次计划复制的文件里人工 keep_state=pending 的数量，按文件计。
      // 模拟盒子按当前批次待确认照片折算 RAW+JPEG 对，演示时能真的弹出核对框。
      'pending_review_count': min(files, ((_photoSummaryCounts()['pending_review_count'] as int) * 2).clamp(0, files)),
    });
  }

  Future<void> _createCopyV1Job(HttpRequest request) async {
    final body = await _requestJson(request);
    if (body['conflict_strategy'] == null) {
      await _copyV1Error(request, HttpStatus.unprocessableEntity, 'COPY_CONFLICT_STRATEGY_REQUIRED');
      return;
    }
    final previewToken = body['preview_token']?.toString();
    if (previewToken == null || body['scope'] == null) {
      // 协议 §15：COPY_PREVIEW_EXPIRED 为 409 可重试（非 422）。
      await _copyV1Error(request, HttpStatus.conflict, 'COPY_PREVIEW_EXPIRED');
      return;
    }
    // RC3 任务保留完整预检计划（B6 验收 2026-10-23 §3.3）；预检失效时回退演示项。
    final now = _clock();
    final jobId = 'copy_job_${now.millisecondsSinceEpoch}';
    final previewItems = _previewItemsByToken[previewToken];
    final items = <Map<String, dynamic>>[
      if (previewItems != null)
        for (var i = 0; i < previewItems.length; i++)
          {
            'copy_item_id': 'copy_item_${(i + 1).toString().padLeft(4, '0')}',
            ...previewItems[i],
            // 预检判定为跳过的项直接进入跳过终态，不参与复制推进。
            'state': previewItems[i]['plan_state'] == 'skip_conflict' ? 'skipped_conflict' : 'pending',
            'will_fail': i == previewItems.length - 1,
          }
      else ...[
        _copyJobItemWire('copy_item_0001', 'DSC05001.ARW', willFail: false),
        _copyJobItemWire('copy_item_0002', 'DSC05002.JPG', willFail: true),
      ],
    ];
    final job = <String, dynamic>{
      'copy_job_id': jobId,
      'state': 'queued',
      'state_version': 1,
      'event_seq': 1,
      'scope': body['scope']?.toString(),
      'batch_id': body['batch_id']?.toString(),
      'selection_id': body['selection_id']?.toString(),
      'created_at': now.toIso8601String(),
      'started_at': null,
      'finished_at': null,
      'phase_started_at': now.toIso8601String(),
      'running_active_ms': 0,
      'running_last_tick': null,
      'source_device': _mockCameraDevice(),
      'target_device': _mockUsbDevice(),
      'items': items,
      'events': <Map<String, dynamic>>[
        {
          'seq': 1,
          'type': 'job_created',
          'message': '复制任务已创建',
          'created_at': now.toIso8601String(),
        },
      ],
    };
    _copyJobsV1[jobId] = job;
    await _json(request, HttpStatus.accepted, {
      'copy_job_id': jobId,
      'state': job['state'],
      'event_seq': job['event_seq'],
      'created_at': job['created_at'],
    });
  }

  Map<String, dynamic> _mockCameraDevice() => {
    'media_id': 'media_2d6dee77bb5ecc73e3d34787',
    'display_name': '相机卡（读卡器）',
    'user_alias': _aliases['media_2d6dee77bb5ecc73e3d34787'],
    'kind': 'card_reader',
    'kind_confidence': 'high',
    'detail': '双逻辑槽位读卡器 · 119.2 GB · EXFAT',
    'capacity_bytes': 128000000000,
    'free_bytes': 96400000000,
    'filesystem': 'exfat',
    'label': '',
    'role_state': 'available',
    'can_be_source': true,
    'can_be_target': false,
    'target_block_reasons': ['当前任务源设备'],
    'identity_confidence': 'stable_uuid',
  };

  Map<String, dynamic> _mockUsbDevice() => {
    'media_id': 'media_7f9a76e6c97690b61aedf6fd',
    'display_name': 'U 盘 Ee',
    'user_alias': _aliases['media_7f9a76e6c97690b61aedf6fd'],
    'kind': 'usb_flash',
    'kind_confidence': 'medium',
    'detail': 'SanDisk Ultra USB 3.0 · 28.7 GB · EXFAT',
    'capacity_bytes': 30765203456,
    'free_bytes': 30500000000,
    'filesystem': 'exfat',
    'label': 'Ee',
    'role_state': 'available',
    'can_be_source': false,
    'can_be_target': true,
    'target_block_reasons': <String>[],
    'identity_confidence': 'stable_uuid',
  };

  /// 协议 §13.1 错误包络：{"request_id","error":{code,message,details}}。
  Future<void> _copyV1Error(
    HttpRequest request,
    int status,
    String code,
  ) => _json(
    request,
    status,
    {
      'request_id': 'req_${_clock().millisecondsSinceEpoch}',
      'error': {
        'code': code,
        'message': 'The copy request does not match birdbox-copy-v1.',
        'details': <String, dynamic>{},
      },
    },
    envelope: false,
  );

  // ---- RC3 任务闭环（§13.5/§13.6，惰性时间推进，与 MockCopyRepository 同节奏）----

  Map<String, dynamic> _copyJobItemWire(
    String id,
    String filename, {
    required bool willFail,
  }) => {
    'copy_item_id': id,
    'source_relative_path': 'DCIM/100MSDCF/${filename.replaceAll(RegExp(r'\.\w+$'), '')}',
    'source_size': 28 * 1024 * 1024,
    'source_mtime_ns': 1726000000000000000,
    'target_relative_directory': '20260901',
    'target_filename': filename,
    'state': 'pending',
    'will_fail': willFail,
  };

  Future<void> _serveCopyCapabilities(HttpRequest request) async {
    await _json(request, HttpStatus.ok, {
      'revision': '1.0-rc3',
      'copy_ready': true,
      'supported_scopes': [
        'selected_assets',
        'filtered_assets',
        'recognized_assets',
        'batch_all_assets',
        'media_full_backup',
      ],
      'recognition_policy_version': 'recognized-assets-v1',
      'missing_requirements': <String>[],
    });
  }

  Future<void> _serveCopyJobList(HttpRequest request) async {
    final jobs = _copyJobsV1.values.toList()..sort((a, b) => (b['created_at'] as String).compareTo(a['created_at'] as String));
    await _json(request, HttpStatus.ok, {
      'items': [
        for (final job in jobs) {if (request.uri.queryParameters['grouped'] == 'true') 'kind': 'copy', ..._copyJobListEntry(job)},
        if (request.uri.queryParameters['grouped'] == 'true')
          for (final entry in _archivedSessions.entries) {'kind': 'smart_follow', 'session_id': entry.key, 'data': entry.value},
        if (request.uri.queryParameters['grouped'] == 'true' && _smartFollowSnapshot() != null) {'kind': 'smart_follow', 'session_id': _smartFollowSessionId, 'data': _smartFollowSnapshot()},
      ],
      'has_more': false,
    });
  }

  Map<String, dynamic> _copyJobListEntry(Map<String, dynamic> job) => {
    'copy_job_id': job['copy_job_id'],
    'state': job['state'],
    'scope': job['scope'],
    'stats': _copyJobStatsWire(job),
    'created_at': job['created_at'],
  };

  Future<void> _serveCopyJobDetail(HttpRequest request, String copyJobId) async {
    final job = _requireCopyJobV1(request, copyJobId);
    if (job == null) return;
    await _json(request, HttpStatus.ok, _copyJobDetailWire(job));
  }

  Future<void> _serveCopyJobItems(HttpRequest request, String copyJobId) async {
    final job = _requireCopyJobV1(request, copyJobId);
    if (job == null) return;
    final state = request.uri.queryParameters['state'];
    var items = (job['items'] as List<Map<String, dynamic>>).toList();
    if (state != null && state.isNotEmpty) {
      items = items.where((item) => item['state'] == state).toList();
    }
    final cursor = int.tryParse(request.uri.queryParameters['cursor'] ?? '') ?? 0;
    final page = items.skip(cursor).take(20).toList();
    final hasMore = cursor + page.length < items.length;
    await _json(request, HttpStatus.ok, {
      'items': [for (final item in page) _copyItemPublicWire(item)],
      'has_more': hasMore,
      if (hasMore) 'next_cursor': '${cursor + page.length}',
    });
  }

  Future<void> _serveCopyPreviewItems(HttpRequest request, String previewId) async {
    final items = _previewItemsByToken[previewId];
    if (items == null) {
      await _copyV1Error(request, HttpStatus.notFound, 'COPY_PREVIEW_EXPIRED');
      return;
    }
    final cursor = int.tryParse(request.uri.queryParameters['cursor'] ?? '') ?? 0;
    final page = items.skip(cursor).take(20).toList();
    final hasMore = cursor + page.length < items.length;
    await _json(request, HttpStatus.ok, {
      'items': page,
      'has_more': hasMore,
      if (hasMore) 'next_cursor': '${cursor + page.length}',
    });
  }

  Future<void> _serveCopyJobEvents(HttpRequest request, String copyJobId) async {
    final job = _requireCopyJobV1(request, copyJobId);
    if (job == null) return;
    final afterSeq = int.tryParse(request.uri.queryParameters['after_seq'] ?? '') ?? 0;
    final events = (job['events'] as List<Map<String, dynamic>>).where((event) => (event['seq'] as int) > afterSeq).toList();
    await _json(request, HttpStatus.ok, {'events': events, 'has_more': false});
  }

  Future<void> _serveCopyJobReport(HttpRequest request, String copyJobId) async {
    final job = _requireCopyJobV1(request, copyJobId);
    if (job == null) return;
    if (!_copyJobIsTerminal(job['state'] as String)) {
      await _copyV1Error(request, HttpStatus.conflict, 'COPY_REPORT_NOT_READY');
      return;
    }
    final stats = _copyJobStatsWire(job);
    await _json(request, HttpStatus.ok, {
      'copy_job_id': job['copy_job_id'],
      'selection_id': job['selection_id'],
      'actual_file_count': stats['total_files'],
      'copied_files': stats['copied_files'],
      'failed_files': stats['failed_files'],
      'skipped_files': stats['skipped_files'],
      'not_applicable_files': stats['not_applicable_files'],
      'total_bytes': stats['total_bytes'],
      'copied_bytes': stats['copied_bytes'],
      'elapsed_seconds': stats['elapsed_seconds'],
      'bytes_per_second': stats['bytes_per_second'],
      'source_device': job['source_device'],
      'target_device': job['target_device'],
      'generated_at': _clock().toIso8601String(),
    });
  }

  Future<void> _copyJobActionV1(
    HttpRequest request,
    String copyJobId,
    String action,
  ) async {
    final job = _requireCopyJobV1(request, copyJobId);
    if (job == null) return;
    final body = await _requestJson(request);
    final expected = body['expected_state_version'];
    if (expected is! int || expected != job['state_version']) {
      await _copyV1Error(request, HttpStatus.conflict, 'COPY_STATE_VERSION_CONFLICT');
      return;
    }
    final now = _clock();
    final state = job['state'] as String;
    switch (action) {
      case 'pause':
        if (state == 'running' || state == 'acquiring_target') {
          _copyJobTransition(job, 'pause_requested', now, '已请求暂停，当前文件完成后暂停');
        }
      case 'resume':
        if (state == 'paused') {
          _copyJobTransition(job, 'running', now, '任务已继续');
          job['running_last_tick'] = now.toIso8601String();
        }
      case 'cancel':
        if (!_copyJobIsTerminal(state)) {
          _copyJobTransition(job, 'cancel_requested', now, '已请求取消，已完成的副本不会删除');
        }
      case 'retry_failed':
        if (state == 'failed' || state == 'completed_with_errors') {
          for (final item in job['items'] as List<Map<String, dynamic>>) {
            if (item['state'] == 'failed') {
              item['state'] = 'pending';
              item['entered_at_ms'] = 0;
            }
          }
          job['running_active_ms'] = 0;
          job['item_start_ms'] = 0;
          _copyJobTransition(job, 'running', now, '已开始重试失败项');
          job['running_last_tick'] = now.toIso8601String();
        }
      case 'safe_remove_source' || 'safe_remove_target':
        // App 走 safe-remove 端点；动作路由仅做版本校验兜底。
        break;
      default:
        await _copyV1Error(request, HttpStatus.unprocessableEntity, 'COPY_ACTION_UNSUPPORTED');
        return;
    }
    await _json(request, HttpStatus.ok, {'copy_job': _copyJobDetailWire(job)});
  }

  Future<void> _serveSafeRemove(HttpRequest request, String mediaId) async {
    final body = await _requestJson(request);
    final role = body['role']?.toString() ?? 'target';
    // 有进行中的任务占用该设备时不得拔出（§4.5 安全移除条件）。
    final busy = _copyJobsV1.values.any((job) {
      if (_copyJobIsTerminal(job['state'] as String)) return false;
      final source = (job['source_device'] as Map<String, dynamic>)['media_id'];
      final target = (job['target_device'] as Map<String, dynamic>)['media_id'];
      return source == mediaId || target == mediaId;
    });
    if (busy) {
      await _json(request, HttpStatus.ok, {
        'safe_to_remove': false,
        'reason': '有复制任务正在使用该设备，任务结束后再移除',
      });
      return;
    }
    _safeRemovedDevicesV1[mediaId] = role;
    await _json(request, HttpStatus.ok, {
      'safe_to_remove': true,
      'keep_until': _clock().add(const Duration(seconds: 60)).toIso8601String(),
    });
  }

  Map<String, dynamic>? _requireCopyJobV1(HttpRequest request, String copyJobId) {
    final job = _copyJobsV1[copyJobId];
    if (job == null) {
      _copyV1Error(request, HttpStatus.notFound, 'COPY_JOB_NOT_FOUND');
      return null;
    }
    _advanceCopyJob(job, _clock());
    return job;
  }

  Map<String, dynamic> _copyJobDetailWire(Map<String, dynamic> job) => {
    'copy_job_id': job['copy_job_id'],
    'state': job['state'],
    'state_version': job['state_version'],
    'event_seq': job['event_seq'],
    'scope': job['scope'],
    'batch_id': job['batch_id'],
    'selection_id': job['selection_id'],
    'stats': _copyJobStatsWire(job),
    'source_device': job['source_device'],
    'target_device': job['target_device'],
    'allowed_actions': _copyJobAllowedActions(job['state'] as String).map((action) => action).toList(growable: false),
    'created_at': job['created_at'],
    'started_at': job['started_at'],
    'finished_at': job['finished_at'],
  };

  List<String> _copyJobAllowedActions(String state) => switch (state) {
    'running' || 'acquiring_target' => ['pause', 'cancel'],
    'paused' => ['resume', 'cancel'],
    'pause_requested' || 'cancel_requested' => <String>[],
    'failed' || 'completed_with_errors' => ['retry_failed'],
    'cancelled' || 'completed' => ['safe_remove_target'],
    _ => ['cancel'],
  };

  Map<String, dynamic> _copyJobStatsWire(Map<String, dynamic> job) {
    var copied = 0;
    var failed = 0;
    var skipped = 0;
    var notApplicable = 0;
    for (final item in job['items'] as List<Map<String, dynamic>>) {
      switch (item['state'] as String) {
        case 'copied':
          copied++;
        case 'failed':
          failed++;
        case 'skipped_conflict':
          skipped++;
        case 'not_applicable':
          notApplicable++;
      }
    }
    final total = (job['items'] as List).length;
    const itemBytes = 28 * 1024 * 1024;
    final state = job['state'] as String;
    final startedAt = job['started_at'] as String?;
    final now = _clock();
    // 终态耗时冻结（B6 2026-10-23 §3.4）：以 finished_at 为止点，不随读数继续增长。
    final finishedAt = _copyJobIsTerminal(state) ? DateTime.tryParse(job['finished_at'] as String? ?? '') : null;
    final elapsedEnd = finishedAt ?? now;
    return {
      'total_files': total,
      'copied_files': copied,
      'failed_files': failed,
      'skipped_files': skipped,
      'not_applicable_files': notApplicable,
      'total_bytes': total * itemBytes,
      'copied_bytes': copied * itemBytes,
      'elapsed_seconds': startedAt == null ? null : elapsedEnd.difference(DateTime.parse(startedAt)).inSeconds,
      'eta_seconds': _copyJobIsTerminal(state) || total == 0 ? null : max(total - copied - failed - skipped - notApplicable, 1) * 2,
      'bytes_per_second': state == 'running' ? itemBytes ~/ 2 : null,
      'current_file': state == 'running'
          ? (job['items'] as List<Map<String, dynamic>>).firstWhere(
              (item) => item['state'] == 'copying' || item['state'] == 'verifying',
              orElse: () => (job['items'] as List<Map<String, dynamic>>).first,
            )['target_filename']
          : null,
      'progress_percent': total == 0 ? null : (copied + failed + skipped + notApplicable) / total,
    };
  }

  bool _copyJobIsTerminal(String state) => state == 'completed' || state == 'completed_with_errors' || state == 'cancelled' || state == 'failed';

  void _copyJobTransition(
    Map<String, dynamic> job,
    String next,
    DateTime now,
    String message,
  ) {
    job['state'] = next;
    job['state_version'] = (job['state_version'] as int) + 1;
    job['phase_started_at'] = now.toIso8601String();
    if (next == 'running' && job['started_at'] == null) job['started_at'] = now.toIso8601String();
    if (_copyJobIsTerminal(next)) job['finished_at'] = now.toIso8601String();
    final events = job['events'] as List<Map<String, dynamic>>;
    job['event_seq'] = (job['event_seq'] as int) + 1;
    events.add({
      'seq': job['event_seq'],
      'type': 'state_changed',
      'message': message,
      'created_at': now.toIso8601String(),
    });
  }

  /// 惰性推进：queued(1.2s) → acquiring_target(1.2s) → running（文件项串行
  /// 1.8s/个，第 2 项校验失败）→ completed_with_errors，总计约 6.4s。
  /// 循环追赶直到该时刻不再有可推进的转移（读大幅跳跃时一次追平）。
  void _advanceCopyJob(Map<String, dynamic> job, DateTime now) {
    var progressed = true;
    while (progressed && !_copyJobIsTerminal(job['state'] as String)) {
      progressed = _advanceCopyJobOnce(job, now);
    }
  }

  bool _advanceCopyJobOnce(Map<String, dynamic> job, DateTime now) {
    final state = job['state'] as String;
    final phaseStart = DateTime.parse(job['phase_started_at'] as String);
    switch (state) {
      case 'queued':
        final due = phaseStart.add(const Duration(milliseconds: 1200));
        if (now.isBefore(due)) return false;
        _copyJobTransitionTimed(job, 'acquiring_target', due, '正在获取目标盘');
        return true;
      case 'acquiring_target':
        final due = phaseStart.add(const Duration(milliseconds: 1200));
        if (now.isBefore(due)) return false;
        _copyJobTransitionTimed(job, 'running', due, '开始复制文件');
        job['running_last_tick'] = due.toIso8601String();
        return true;
      case 'running':
        final lastTick = job['running_last_tick'] as String?;
        job['running_active_ms'] = (job['running_active_ms'] as int) + (lastTick == null ? 0 : now.difference(DateTime.parse(lastTick)).inMilliseconds);
        job['running_last_tick'] = now.toIso8601String();
        _advanceCopyJobItems(job);
        if ((job['items'] as List<Map<String, dynamic>>).every(
          (item) => const {
            'copied',
            'failed',
            'skipped_conflict',
            'not_applicable',
          }.contains(item['state']),
        )) {
          final failed = (job['items'] as List<Map<String, dynamic>>).where((item) => item['state'] == 'failed').length;
          _copyJobTransitionTimed(
            job,
            failed > 0 ? 'completed_with_errors' : 'completed',
            now,
            failed > 0 ? '任务部分完成：$failed 个文件失败' : '任务完成',
          );
          return true;
        }
        return false;
      case 'pause_requested':
        final due = phaseStart.add(const Duration(milliseconds: 800));
        if (now.isBefore(due)) return false;
        _copyJobTransitionTimed(job, 'paused', due, '任务已暂停');
        return true;
      case 'cancel_requested':
        final due = phaseStart.add(const Duration(milliseconds: 800));
        if (now.isBefore(due)) return false;
        _copyJobTransitionTimed(job, 'cancelled', due, '任务已取消，已完成的副本不会删除');
        return true;
      default:
        return false;
    }
  }

  /// workflow 任务推进器（import/analysis/sync）：时间驱动、按 tick 间真实
  /// 流逝时间累积，与 `_advanceCopyJob` 同一风格。设计约束：
  ///
  /// - 只在 `workflowAutoAdvance` 开启时激活（演示启动脚本默认开，测试钩子
  ///   路径默认关，既有测试行为零变化）。
  ///
  /// - 计时态挂在 `_workflowElapsedMs`（按 job id），绝不写进 job map——
  ///   `_json` 直接序列化 job 本身，内部字段漏进 wire 会污染契约。
  ///
  /// - 每次推进 version +1 并广播完整 Job（回执 P2-9：事件必须携带完整
  ///   Job 且版本递增，App 按 job_id/version 去重，不递增会被当旧版本丢弃）。
  ///
  /// - 暂停期间不累积（state != running 时跳过累积但继续刷新 lastTick，
  ///   resume 后从原进度继续，不会把暂停时长算进进度）。
  ///
  /// - SmartFollow 关联的分析任务（带 smart_follow_session_id）跳过：其
  ///   传统模式由 /mock/control/smart-follow 驱动；embeddedDemo 模式在上方统一推进会话。
  void _syncAcceptanceCounters() {
    final workflow = _acceptanceWorkflow;
    if (workflow == null) return;
    _smartFollowState = workflow.state;
    _smartFollowVersion = workflow.version;
    _smartFollowRecognized = workflow.processed;
    _smartFollowEligible = workflow.accepted.length;
    _smartFollowCopied = workflow.copied.length;
    _smartFollowFailed = workflow.failed.length;
    _smartFollowSealed = workflow.copied.length + workflow.failed.length + workflow.stopped.length;
    _smartFollowErrorCode = workflow.errorCode;
    _smartFollowErrorMessage = workflow.errorMessage;
    _smartFollowEligibleSeqs
      ..clear()
      ..addAll(workflow.accepted);
  }

  Future<void> _persistAcceptanceProgress() async {
    final workflow = _acceptanceWorkflow!;
    _jobs[_smartFollowJobId]?['smart_follow'] = _smartFollowSnapshot();
    if (_jobs[_smartFollowJobId]?['job_state'] == 'running') {
      await _syncSmartFollowRecognitionJob(complete: workflow.recognitionFinished);
    }
    await _persistState();
  }

  Future<void> _tickAcceptanceWorkflow({int recognitionCount = 5, bool completeWrites = true}) async {
    if (_importWorkflows.values.any((flow) => flow['analysis_job_id'] == _smartFollowJobId && flow['dispatch_state'] == 'waiting')) return;
    final workflow = _acceptanceWorkflow!;
    final before = workflow.version;
    workflow.tick(recognitionCount: recognitionCount, completeWrites: completeWrites, recognitionRunning: _jobs[_smartFollowJobId]?['job_state'] == 'running');
    _syncAcceptanceCounters();
    if (workflow.version != before) await _persistAcceptanceProgress();
  }

  Future<void> _controlAcceptance(HttpRequest request) async {
    final body = await _requestJson(request);
    String? error;
    if (body['action'] == 'set_analysis_state') {
      final photo = _photosById[body['file_id']];
      final state = body['analysis_state'];
      if (photo == null || !const {'completed', 'skipped', 'processing', 'failed'}.contains(state)) {
        error = 'invalid file or analysis state';
      } else {
        photo['analysis_state'] = state;
        await _persistState();
      }
    } else if (_smartFollowSessionId == null) {
      error = 'create an analysis and continuous-copy session first';
    } else if (body['action'] == 'tick') {
      final count = body['recognition_count'] ?? 5;
      final writes = body['complete_writes'] ?? true;
      if (count is! int || count < 0 || count > photoCount || writes is! bool) {
        error = 'invalid tick controls';
      } else {
        await _tickAcceptanceWorkflow(recognitionCount: count, completeWrites: writes);
      }
    } else {
      error = _advanceSmartFollow(body);
      if (error == null) await _persistAcceptanceProgress();
    }
    if (error != null) {
      await _json(request, HttpStatus.unprocessableEntity, {'error_code': 'mock_control_invalid', 'error_message': error}, envelope: false);
    } else {
      await _json(request, HttpStatus.ok, {'acceptance_profile': acceptanceProfile!.id, 'batch': _currentBatch(), 'session': _smartFollowSnapshot()});
    }
  }

  Future<void> _tickWorkflowJobs() async {
    final now = _clock();
    // The demonstration runs without a separate control terminal.
    if (_acceptanceWorkflow != null && _smartFollowSessionId != null) {
      await _tickAcceptanceWorkflow();
    } else if (embeddedDemo && _smartFollowSessionId != null) {
      final versionBeforeTick = _smartFollowVersion;
      final job = _jobs[_smartFollowJobId];
      if (_smartFollowState == 'following' && job != null && job['job_state'] == 'running') {
        final total = (job['total_count'] as num?)?.toInt() ?? photoCount;
        final remaining = total - _smartFollowRecognized;
        if (remaining > 0) _advanceSmartFollow({'action': 'commit', 'count': min(5, remaining)});
        if (_smartFollowRecognized >= total) _advanceSmartFollow({'action': 'finish_recognition'});
      }
      if (_smartFollowState == 'following' || _smartFollowState == 'draining') {
        _advanceSmartFollow({'action': 'complete_children'});
      }
      if (_smartFollowVersion != versionBeforeTick) await _persistState();
    }
    for (final id in List<String>.of(_workflowElapsedMs.keys)) {
      final job = _jobs[id];
      if (job == null) {
        _workflowElapsedMs.remove(id);
        _workflowLastTickAt.remove(id);
        continue;
      }
      final state = job['job_state'] as String?;
      if (const {'completed', 'failed', 'cancelled'}.contains(state)) {
        _workflowElapsedMs.remove(id);
        _workflowLastTickAt.remove(id);
        continue;
      }
      if (job['smart_follow_session_id'] != null) continue;
      final lastTick = _workflowLastTickAt[id];
      _workflowLastTickAt[id] = now;
      if (state != 'running') continue;
      final deltaMs = lastTick == null ? 0 : now.difference(lastTick).inMilliseconds;
      if (deltaMs <= 0) continue;
      final total = (job['total_count'] as num?)?.toInt() ?? 0;
      if (total <= 0) continue;
      final elapsed = (_workflowElapsedMs[id] ?? 0) + min<int>(deltaMs, 15000);
      _workflowElapsedMs[id] = elapsed;
      // 全程约 12s——演示秒级完成比仿真真实时长更重要。
      const totalMs = 12000;
      if (elapsed >= totalMs) {
        job['estimated_remaining_seconds'] = 0;
        await completeJob(id);
        _workflowElapsedMs.remove(id);
        _workflowLastTickAt.remove(id);
        continue;
      }
      // P5 收尾态：进度先到 100%，盒子还要核对结果才能给 completed。留约
      // 1.2s 的 finalizing 窗口，真机上「正在收尾」才看得到。
      const finalizingAtMs = 10800;
      if (elapsed >= finalizingAtMs && job['workflow_stage'] != 'finalizing') {
        job
          ..['workflow_stage'] = 'finalizing'
          ..['progress'] = 1.0
          ..['finished_count'] = total
          ..['estimated_remaining_seconds'] = 0
          ..['version'] = (job['version'] as int) + 1
          ..['updated_at'] = now.toUtc().toIso8601String();
        await _emitJob(job);
        continue;
      }
      final finished = min(total, total * elapsed ~/ totalMs);
      if (finished <= (job['finished_count'] as int)) continue;
      job
        ..['finished_count'] = finished
        ..['progress'] = finished / total
        ..['estimated_remaining_seconds'] = ((totalMs - elapsed) / 1000).ceil()
        ..['version'] = (job['version'] as int) + 1
        ..['updated_at'] = now.toUtc().toIso8601String();
      await _emitJob(job);
    }
  }

  /// 时间驱动的转移：phaseStart 回溯到「本应发生的时刻」。
  void _copyJobTransitionTimed(
    Map<String, dynamic> job,
    String next,
    DateTime at,
    String message,
  ) {
    job['state'] = next;
    job['state_version'] = (job['state_version'] as int) + 1;
    job['phase_started_at'] = at.toIso8601String();
    if (next == 'running' && job['started_at'] == null) job['started_at'] = at.toIso8601String();
    if (_copyJobIsTerminal(next)) job['finished_at'] = at.toIso8601String();
    final events = job['events'] as List<Map<String, dynamic>>;
    job['event_seq'] = (job['event_seq'] as int) + 1;
    events.add({
      'seq': job['event_seq'],
      'type': 'state_changed',
      'message': message,
      'created_at': at.toIso8601String(),
    });
  }

  void _advanceCopyJobItems(Map<String, dynamic> job) {
    final activeMs = job['running_active_ms'] as int;
    var itemStartMs = job['item_start_ms'] as int? ?? 0;
    var progressed = true;
    while (progressed) {
      progressed = false;
      for (final item in job['items'] as List<Map<String, dynamic>>) {
        if (const {
          'copied',
          'failed',
          'skipped_conflict',
          'not_applicable',
        }.contains(item['state'])) {
          continue; // 终态项跳过，继续找下一个待处理项
        }
        switch (item['state'] as String) {
          case 'pending':
            if (activeMs >= itemStartMs) {
              item['state'] = 'copying';
              item['entered_at_ms'] = itemStartMs;
              progressed = true;
            }
          case 'copying':
            if (activeMs >= (item['entered_at_ms'] as int) + 1200) {
              item['state'] = 'verifying';
              item['entered_at_ms'] = (item['entered_at_ms'] as int) + 1200;
              progressed = true;
            }
          case 'verifying':
            if (activeMs >= (item['entered_at_ms'] as int) + 600) {
              final willFail = item['will_fail'] == true;
              item['state'] = willFail ? 'failed' : 'copied';
              itemStartMs = (item['entered_at_ms'] as int) + 600;
              job['item_start_ms'] = itemStartMs;
              final events = job['events'] as List<Map<String, dynamic>>;
              job['event_seq'] = (job['event_seq'] as int) + 1;
              events.add({
                'seq': job['event_seq'],
                'type': willFail ? 'item_failed' : 'item_copied',
                'message': willFail ? '文件 ${item['target_filename']} 校验失败（COPY_HASH_MISMATCH）' : '文件 ${item['target_filename']} 已复制并通过校验',
                'created_at': _clock().toIso8601String(),
              });
              progressed = true;
            }
          default:
            break;
        }
        // 串行：同一时刻只推进一个非终态项（B6 2026-10-23 §3.5），即使未到期也不再拉起后续项
        break;
      }
    }
  }

  Map<String, dynamic> _copyItemPublicWire(Map<String, dynamic> item) => {
    'copy_item_id': item['copy_item_id'],
    'source_relative_path': item['source_relative_path'],
    'source_size': item['source_size'],
    'source_mtime_ns': item['source_mtime_ns'],
    'target_relative_directory': item['target_relative_directory'],
    'target_filename': item['target_filename'],
    'state': item['state'],
  };

  Future<void> _createProject(HttpRequest request) async {
    final body = await _requestJson(request);
    final name = body['name']?.toString().trim() ?? '';
    final cardId = body['card_id']?.toString();
    if (name.isEmpty || cardId != (importAnalysisWorkflow ? importSourceCardId : 'card-mock-001')) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'error_code': 'project_invalid',
          'error_message': 'name and the current card_id are required.',
        },
        envelope: false,
      );
      return;
    }
    final id = 'project-${(++_projectSequence).toString().padLeft(4, '0')}';
    final project = <String, dynamic>{
      'project_id': id,
      'version': 0,
      'name': name,
      if (importAnalysisWorkflow) 'card_id': cardId,
      'created_at': _clock().toUtc().toIso8601String(),
      'state': 'created',
      'total_files': 0,
      'analyzed_count': 0,
      'pending_review_count': 0,
      'keep_count': 0,
      'discard_count': 0,
      'pending_copy_count': 0,
      'copy_state': 'idle',
      'scene_count': 0,
      'burst_group_count': 0,
    };
    _createdProjects[id] = project;
    _currentCreatedProjectId = id;
    await _json(request, HttpStatus.created, project);
  }

  Future<void> _createWorkflowJob(
    HttpRequest request,
    String projectId,
    String type,
  ) async {
    if (!_createdProjects.containsKey(projectId) && !_isKnownBatch(projectId)) {
      await _notFound(request, 'Unknown project: $projectId');
      return;
    }
    final body = await _requestJson(request);
    if (importAnalysisWorkflow && type == 'analysis' && _importWorkflows.containsKey(projectId)) {
      await _json(request, 409, {'error_code': 'import_analysis_owned', 'error_message': 'Box owns this workflow', 'details': _importWorkflows[projectId]}, envelope: false);
      return;
    }
    if (importAnalysisWorkflow && type == 'import' && body.containsKey('auto_analysis')) {
      await _createImportAnalysis(request, projectId, body);
      return;
    }
    final valid = type == 'import' ? body['source'] == 'card' && body['read_only'] == true : (body['mode'] == 'standard' || embeddedDemo && const {'all', 'unrecognized', 'filtered'}.contains(body['mode']));
    if (!valid) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'error_code': 'job_request_invalid',
          'error_message': 'The job request does not match birdbox-v1.',
        },
        envelope: false,
      );
      return;
    }
    final existing = _jobs.values.where(
      (job) => job['job_type'] == type && job['source_project_id'] == projectId && (embeddedDemo ? const {'running', 'paused', 'queued'}.contains(job['job_state']) : job['job_state'] != 'cancelled'),
    );
    if (existing.isNotEmpty) {
      await _json(
        request,
        HttpStatus.conflict,
        {
          'error_code': 'job_already_exists',
          'error_message': 'The workflow job already exists.',
        },
        envelope: false,
      );
      return;
    }
    final job = _newJob(
      type,
      projectId,
      workflowStage: type == 'import' ? 'importing' : 'analyzing',
    );
    // 联合任务书 §6.2：识别任务与跟随会话在同一请求里原子创建。
    final smartFollow = body['smart_follow'];
    if (type == 'analysis' && smartFollow is Map) {
      final previous = _smartFollowSnapshot();
      if (previous != null) {
        _archivedSessions[_smartFollowSessionId!] = previous;
        _archivedSessionItems[_smartFollowSessionId!] = _demoFileItems();
      }
      _advanceSmartFollow({'action': 'reset'});
      _smartFollowJobId = job['job_id'].toString();
      _smartFollowSessionId ??= embeddedDemo ? 'sf_demo_${_clock().microsecondsSinceEpoch}' : 'sf_mock_1';
      if (_smartFollowState == 'created') {
        _smartFollowState = 'following';
        _smartFollowVersion++;
      }
      job['smart_follow_session_id'] = _smartFollowSessionId;
      _acceptanceWorkflow?.start((smartFollow['target_media_id'] ?? 'media_7f9a76e6c97690b61aedf6fd').toString());
      _syncAcceptanceCounters();
      job['smart_follow'] = _smartFollowSnapshot();
    }
    await _json(request, HttpStatus.accepted, job);
    await _emitJob(job);
  }

  Future<void> _createImportAnalysis(HttpRequest request, String project, Map<String, dynamic> body) async {
    final automatic = body['auto_analysis'];
    if (body['source'] != 'card' || body['read_only'] != true || automatic is! Map || automatic['mode'] != 'new_only' || automatic['existing_result_policy'] != 'skip' || automatic['include_grouping'] is! bool) {
      await _json(request, 422, {'error_code': 'import_analysis_invalid', 'error_message': 'Invalid auto_analysis'}, envelope: false);
      return;
    }
    if (_createdProjects[project]?['card_id'] != importSourceCardId) {
      await _json(request, 409, {'error_code': 'source_card_changed', 'error_message': 'Source card changed'}, envelope: false);
      return;
    }
    if (_importWorkflows.containsKey(project)) {
      await _json(request, 409, {'error_code': 'import_analysis_conflict', 'error_message': 'Workflow already exists'}, envelope: false);
      return;
    }
    final follow = automatic['smart_follow'];
    if (follow != null &&
        (follow is! Map ||
            follow['target_media_id'] is! String ||
            (follow['target_media_id'] as String).startsWith('/') ||
            follow['eligibility_mode'] != 'recognized_only_v1' ||
            !const {'raw_only', 'jpeg_only', 'both'}.contains(follow['pair_policy']) ||
            !const {'skip', 'overwrite', 'keep_both'}.contains(follow['conflict_strategy']) ||
            follow['review_export_enabled'] is! bool)) {
      await _json(request, 422, {'error_code': 'smart_follow_invalid', 'error_message': 'Invalid confirmed copy configuration'}, envelope: false);
      return;
    }
    final imported = _newJob('import', project, workflowStage: 'importing')..['available_actions'] = <String>[];
    final analysis = _newJob('analysis', project, workflowStage: 'waiting_import')
      ..['job_state'] = 'queued'
      ..['total_count'] = 0
      ..['estimated_remaining_seconds'] = null
      ..['available_actions'] = <String>['cancel'];
    String? session;
    if (follow is Map) {
      session = _startSmartFollowMock(analysis['job_id'] as String, Map<String, dynamic>.from(follow))!['session_id'] as String;
      analysis['smart_follow_session_id'] = session;
    }
    final workflow = <String, dynamic>{
      'contract_version': 'import-analysis-v1',
      'owner': 'box',
      'project_id': project,
      'import_job_id': imported['job_id'],
      'analysis_job_id': analysis['job_id'],
      'smart_follow_session_id': session,
      'dispatch_state': 'waiting',
      'auto_analysis': automatic,
    };
    _importWorkflows[project] = workflow;
    await _json(request, 202, {'data': imported, 'workflow': workflow, 'analysis_job': analysis}, envelope: false);
    await _emitJob(imported);
    await _emitJob(analysis);
  }

  Future<void> _dispatchImportWorkflows() async {
    var changed = false;
    for (final workflow in _importWorkflows.values) {
      if (workflow['dispatch_state'] != 'waiting') continue;
      final imported = _jobs[workflow['import_job_id']], analysis = _jobs[workflow['analysis_job_id']];
      if (imported == null || analysis == null) continue;
      if (analysis['job_state'] == 'cancelled') {
        workflow['dispatch_state'] = 'stopped';
      } else if (const {'failed', 'cancelled'}.contains(imported['job_state'])) {
        workflow['dispatch_state'] = 'stopped';
        analysis
          ..['job_state'] = 'failed'
          ..['error_code'] = imported['job_state'] == 'cancelled' ? 'source_import_cancelled' : 'source_import_failed'
          ..['available_actions'] = <String>[];
      } else if (imported['job_state'] == 'completed') {
        workflow['dispatch_state'] = importAnalysisNoCandidates ? 'no_candidates' : 'dispatched';
        analysis
          ..['job_state'] = importAnalysisNoCandidates ? 'completed' : 'running'
          ..['workflow_stage'] = importAnalysisNoCandidates ? 'completed' : 'analyzing'
          ..['total_count'] = importAnalysisNoCandidates ? 0 : imported['total_count']
          ..['progress'] = importAnalysisNoCandidates ? 1.0 : 0.0
          ..['available_actions'] = importAnalysisNoCandidates ? <String>[] : <String>['cancel'];
        _workflowLastTickAt[analysis['job_id'] as String] = _clock();
      } else {
        continue;
      }
      changed = true;
      analysis
        ..['version'] = (analysis['version'] as int) + 1
        ..['updated_at'] = _clock().toUtc().toIso8601String();
      if (workflow['dispatch_state'] != 'dispatched' && workflow['smart_follow_session_id'] == _smartFollowSessionId && _smartFollowSessionId != null) {
        _smartFollowState = workflow['dispatch_state'] == 'no_candidates' ? 'completed' : 'completed_partial';
        _smartFollowVersion++;
      }
      await _emitJob(analysis);
    }
    if (changed) await _persistState();
  }

  Map<String, dynamic> _newJob(
    String type,
    String? projectId, {
    required String workflowStage,
  }) {
    final id = 'job-$type-${(++_jobSequence).toString().padLeft(4, '0')}';
    final project = projectId == null ? null : _createdProjects[projectId] ?? (projectId == 'mock-batch-current' ? _currentBatch() : null);
    final job = <String, dynamic>{
      'job_id': id,
      'job_type': type,
      'job_state': 'running',
      'workflow_stage': workflowStage,
      'source_project_id': ?projectId,
      'source_project_name': ?project?['name'],
      'progress': 0.0,
      'total_count': photoCount,
      'finished_count': 0,
      'failed_count': 0,
      'skipped_count': 0,
      'estimated_remaining_seconds': 240,
      'available_actions': <String>['pause', 'cancel'],
      'created_at': _clock().toUtc().toIso8601String(),
      'updated_at': _clock().toUtc().toIso8601String(),
      'version': 0,
      // 后端 2026-11-27 回执：通用 jobs 同步返回所属项目的待确认数，并显式
      // 给出 pending_cancellation=false。缺了它任务页的「N 张还没定」永远是空。
      'pending_review_count': (project?['pending_review_count'] as num?)?.toInt() ?? 0,
      'pending_cancellation': false,
    };
    _jobs[id] = job;
    // 推进器接管所有进 _jobs 表的任务（import/analysis/sync 与 legacy
    // birdbox-v1 copy）；RC3 copy 走 _copyJobsV1 独立推进，不经过这里。
    if (workflowAutoAdvance) {
      _workflowElapsedMs[id] = 0;
      _workflowLastTickAt[id] = _clock();
    }
    return job;
  }

  Future<void> _controlJob(HttpRequest request, String jobId) async {
    final job = _jobs[jobId];
    if (job == null) {
      await _notFound(request, 'Unknown job: $jobId');
      return;
    }
    final body = await _requestJson(request);
    final version = body['version'];
    if (version != job['version']) {
      await _json(
        request,
        HttpStatus.conflict,
        {
          'error_code': 'job_version_conflict',
          'error_message': 'Reload the latest job before controlling it.',
        },
        envelope: false,
      );
      return;
    }
    final action = body['action']?.toString() ?? '';
    final available = (job['available_actions'] as List).cast<String>();
    if (!available.contains(action)) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'error_code': 'job_action_unavailable',
          'error_message': 'The action is not currently available.',
        },
        envelope: false,
      );
      return;
    }
    switch (action) {
      case 'pause':
        job
          ..['job_state'] = 'paused'
          ..['available_actions'] = <String>['resume', 'cancel'];
      case 'resume':
      case 'retry_failed':
        job
          ..['job_state'] = 'running'
          ..['failed_count'] = 0
          ..['available_actions'] = <String>['pause', 'cancel'];
      case 'cancel':
        job
          ..['job_state'] = 'cancelled'
          ..['available_actions'] = <String>['delete'];
      case 'skip_failed':
        final failed = job['failed_count'] as int;
        job
          ..['job_state'] = 'completed'
          ..['progress'] = 1.0
          ..['finished_count'] = job['total_count']
          ..['skipped_count'] = (job['skipped_count'] as int) + failed
          ..['failed_count'] = 0
          ..['available_actions'] = <String>['delete'];
    }
    job
      ..['version'] = (job['version'] as int) + 1
      ..['updated_at'] = _clock().toUtc().toIso8601String();
    await _dispatchImportWorkflows();
    await _json(request, HttpStatus.ok, job);
    await _emitJob(job);
  }

  Future<void> _serveJobReport(
    HttpRequest request,
    String jobId,
  ) async {
    final job = _jobs[jobId];
    if (job == null) {
      await _notFound(request, 'Unknown job: $jobId');
      return;
    }
    final total = job['total_count'] as int;
    final failed = job['failed_count'] as int;
    final skipped = job['skipped_count'] as int;
    await _json(request, HttpStatus.ok, {
      'job_id': jobId,
      'result': switch (job['job_state']) {
        'completed' when failed > 0 => 'partial_success',
        'completed' => 'success',
        'cancelled' => 'cancelled',
        _ => 'failed',
      },
      'total_count': total,
      'success_count': (job['finished_count'] as int) - failed - skipped,
      'failed_count': failed,
      'skipped_count': skipped,
      'started_at': job['created_at'],
      'finished_at': job['updated_at'],
    });
  }

  Future<void> _serveJobFailures(
    HttpRequest request,
    String jobId,
  ) async {
    final job = _jobs[jobId];
    if (job == null) {
      await _notFound(request, 'Unknown job: $jobId');
      return;
    }
    final failedCount = job['failed_count'] as int;
    final query = request.uri.queryParameters;
    final pageSize = (int.tryParse(query['page_size'] ?? '') ?? 50).clamp(1, 100);
    final cursor = (int.tryParse(query['cursor'] ?? '') ?? 0).clamp(0, failedCount);
    final end = min(cursor + pageSize, failedCount);
    await _json(request, HttpStatus.ok, {
      'items': List.generate(
        end - cursor,
        (index) => {
          'file_id': 'mock-failed-${cursor + index + 1}',
          'error_code': 'copy_io_error',
          'reason': 'The target rejected this file.',
          'retryable': true,
        },
      ),
      'has_more': end < failedCount,
      if (end < failedCount) 'next_cursor': '$end',
    });
  }

  Future<void> _emitJob(Map<String, dynamic> job) async {
    final message = jsonEncode({
      'event_type': 'job_updated',
      'timestamp': _clock().toUtc().toIso8601String(),
      'payload': job,
    });
    for (final socket in List<WebSocket>.of(_eventSockets)) {
      try {
        socket.add(message);
      } catch (_) {
        _eventSockets.remove(socket);
      }
    }
  }

  Map<String, dynamic> _deviceStatus() => {
    'connection': {
      'device_id': deviceId,
      'device_name': 'K7 模拟盒子',
      'api_version': 'v1',
      'network_mode': _networkMode,
      'signal_strength': 92,
      'is_paired': !requireAuthentication || _activeToken != null,
    },
    'card': {
      'inserted': true,
      'readable': true,
      'name': 'MOCK-SD',
    },
    'battery_percent': 78,
    'external_power': true,
    'temperature_celsius': 42.5,
    'storage_total': 512 * 1024 * 1024 * 1024,
    'storage_free': 338 * 1024 * 1024 * 1024,
    'software_version': progressiveMedia ? 'mock-box-0.6.2' : 'mock-box-1.0.0',
    'model_version': 'bird-demo-1.0',
    'updated_at': DateTime.now().toUtc().toIso8601String(),
  };

  /// 把审阅计数同步到「本次新建的批次」摘要上。
  ///
  /// 真实盒子在分析完成、单张决定、批量决定之后都会更新批次摘要里的
  /// analyzed / pending_review / keep / discard 计数；缺了这一步，App 相册顶部的
  /// 「待确认 / 已保留 / 已弃选」胶囊在演示时永远停在 0，看起来像没识别过。
  void _syncCreatedProjectCounts() {
    final id = _currentCreatedProjectId;
    if (id == null) return;
    final project = _createdProjects[id];
    if (project == null) return;
    project.addAll(_photoSummaryCounts());
  }

  /// 让已存在任务的 `pending_review_count` 跟上最新的人工审阅状态。
  ///
  /// 真实盒子按「所属项目当前状态」计算该字段（P4），不是任务创建时的快照；
  /// 模拟盒子如果不刷新，演示里审完照片回到任务页仍然是旧数字。
  void _refreshJobPendingCounts() {
    for (final job in _jobs.values) {
      final projectId = job['source_project_id']?.toString();
      if (projectId == null || projectId.isEmpty) continue;
      final project = _createdProjects[projectId] ?? (projectId == 'mock-batch-current' ? _currentBatch() : null);
      if (project == null) continue;
      final pending = (project['pending_review_count'] as num?)?.toInt() ?? 0;
      if (job['pending_review_count'] == pending) continue;
      job
        ..['pending_review_count'] = pending
        ..['updated_at'] = _clock().toUtc().toIso8601String();
    }
  }

  Map<String, dynamic> _photoSummaryCounts() => {
    'analyzed_count': _photos.where((photo) => photo['analysis_state'] == 'completed').length,
    'pending_review_count': _photos.where((photo) => acceptanceProfile == null ? photo['keep_state'] == 'pending' : RepairAcceptanceProfile.requiresReview(photo)).length,
    if (acceptanceProfile != null) ...{
      'recognized_count': _photos.where(RepairAcceptanceProfile.recognized).length,
      'filtered_count': _photos.where((photo) => photo['analysis_state'] == 'skipped').length,
      'acceptance_profile': acceptanceProfile!.id,
    },
    'keep_count': _photos.where((photo) => photo['keep_state'] == 'keep' || photo['keep_state'] == 'featured').length,
    'discard_count': _photos.where((photo) => photo['keep_state'] == 'discard').length,
  };

  Map<String, dynamic> _currentBatch() {
    return {
      'project_id': 'mock-batch-current',
      'version': _projectVersions['mock-batch-current'] ?? 0,
      'name': acceptanceProfile == null ? '2026.07.16 崇明东滩' : '返修验收 ${acceptanceProfile!.total} 张',
      'created_at': '2026-07-16T06:12:00Z',
      'state': 'ready_to_review',
      'total_files': photoCount,
      ..._photoSummaryCounts(),
      'pending_copy_count': 0,
      'copy_state': 'idle',
      'scene_count': _scenes.length,
      'burst_group_count': _groups.length,
      'cover': _previewFor('kingfisher.png', height: 1536),
    };
  }

  List<Map<String, dynamic>> _historyBatches() => [
    {
      'project_id': 'mock-batch-history-01',
      'version': _projectVersions['mock-batch-history-01'] ?? 0,
      'name': '杭州湾湿地',
      'created_at': '2026-07-10T06:30:00Z',
      'state': 'completed',
      'total_files': 2184,
      'analyzed_count': 2184,
      'pending_review_count': 0,
      'keep_count': 734,
      'discard_count': 1450,
      'pending_copy_count': 0,
      'copy_state': 'completed',
      'scene_count': 5,
      'burst_group_count': 82,
      'cover': _previewFor('sandpiper.png', height: 1792),
    },
    {
      'project_id': 'mock-batch-history-02',
      'name': '鄱阳湖',
      'created_at': '2026-06-28T05:50:00Z',
      'state': 'failed',
      'total_files': 5621,
      'analyzed_count': 5621,
      'pending_review_count': 0,
      'keep_count': 1812,
      'discard_count': 3809,
      'pending_copy_count': 0,
      'copy_state': 'failed',
      'scene_count': 7,
      'burst_group_count': 143,
      'cover': _previewFor('egret.png', height: 1536),
    },
    {
      'project_id': 'mock-batch-history-03',
      'name': '江苏盐城湿地',
      'created_at': '2026-06-20T05:40:00Z',
      'state': 'analyzing',
      'total_files': 896,
      'analyzed_count': 412,
      'pending_review_count': 0,
      'keep_count': 0,
      'discard_count': 0,
      'pending_copy_count': 0,
      'copy_state': 'idle',
      'scene_count': 3,
      'burst_group_count': 32,
      'cover': _previewFor('warbler.png', height: 1536),
    },
  ];

  Map<String, dynamic> _projectPage(Map<String, String> query) {
    var items = <Map<String, dynamic>>[
      ..._createdProjects.values.toList().reversed,
      _currentBatch(),
      ..._historyBatches(),
    ];
    final requestedState = query['state']?.trim().toLowerCase();
    if (requestedState?.isNotEmpty == true) {
      items = items.where((project) => _matchesProjectState(project, requestedState!)).toList(growable: false);
    }
    if (query['sort'] == 'created_at_desc') {
      items = [...items]
        ..sort(
          (left, right) => right['created_at'].toString().compareTo(
            left['created_at'].toString(),
          ),
        );
    }
    final pageSize = (int.tryParse(query['page_size'] ?? '') ?? 30).clamp(
      1,
      100,
    );
    final cursor = (int.tryParse(query['cursor'] ?? '') ?? 0).clamp(
      0,
      items.length,
    );
    final end = min(cursor + pageSize, items.length);
    return {
      'items': items.sublist(cursor, end),
      'has_more': end < items.length,
      if (end < items.length) 'next_cursor': '$end',
    };
  }

  bool _matchesProjectState(
    Map<String, dynamic> project,
    String requestedState,
  ) {
    final state = _normalizeProjectState(project['state']);
    final copyState = _normalizeProjectState(project['copy_state']);
    const failedStates = {'failed', 'error', 'errored'};
    const inProgressStates = {
      'created',
      'scanning',
      'importing',
      'analyzing',
      'processing',
      'running',
      'resuming',
    };
    const reviewStates = {'ready_to_review', 'review', 'pending_review'};

    return switch (_normalizeProjectState(requestedState)) {
      'failed' => failedStates.contains(state) || failedStates.contains(copyState),
      'in_progress' => inProgressStates.contains(state) || copyState == 'running',
      'review' =>
        reviewStates.contains(state) || (!failedStates.contains(state) && !failedStates.contains(copyState) && !inProgressStates.contains(state) && copyState != 'running' && ((project['pending_review_count'] as num?)?.toInt() ?? 0) > 0),
      final value => state == value,
    };
  }

  String _normalizeProjectState(Object? value) =>
      value?.toString().trim().toLowerCase().replaceAll(
        RegExp(r'[\s-]+'),
        '_',
      ) ??
      '';

  Map<String, dynamic> _photoPage(Map<String, String> query) {
    var items = _photos.where((photo) => _matches(photo, query)).toList(growable: false);
    items = [...items]..sort((left, right) => _compare(left, right, query['sort']));
    final pageSize = (int.tryParse(query['page_size'] ?? '') ?? 60).clamp(1, 200);
    final cursor = (int.tryParse(query['cursor'] ?? '') ?? 0).clamp(0, items.length);
    final end = min(cursor + pageSize, items.length);
    return {
      'items': items.sublist(cursor, end).map(_withFreshSignedReferences).toList(growable: false),
      'has_more': end < items.length,
      if (end < items.length) 'next_cursor': '$end',
    };
  }

  bool _matches(Map<String, dynamic> photo, Map<String, String> query) {
    bool same(String key, String field) {
      final expected = query[key];
      return expected == null || expected.isEmpty || photo[field]?.toString() == expected;
    }

    if (!same('keep_state', 'keep_state') || !same('analysis_state', 'analysis_state') || !same('clarity_state', 'clarity_state') || !same('group_id', 'group_id') || !same('scene_id', 'scene_id')) {
      return false;
    }
    final rating = Map<String, dynamic>.from(photo['rating'] as Map);
    final recognition = Map<String, dynamic>.from(photo['recognition'] as Map);
    final candidates = recognition['species_topn'] as List? ?? const [];
    final minScore = double.tryParse(query['min_score'] ?? '');
    if (minScore != null && (rating['total_score'] as num).toDouble() < minScore) return false;
    final minConfidence = double.tryParse(query['min_confidence'] ?? '');
    if (minConfidence != null && (candidates.isEmpty || ((candidates.first as Map)['confidence'] as num).toDouble() < minConfidence)) {
      return false;
    }
    if (query['recommended_only'] == 'true' && photo['is_recommended'] != true) return false;
    final recognitionState = query['recognition_state'];
    if (recognitionState == 'recognized' && (acceptanceProfile == null ? candidates.isEmpty || recognition['low_confidence'] == true : !RepairAcceptanceProfile.recognized(photo))) return false;
    if (recognitionState == 'needs_review' && (acceptanceProfile == null ? recognition['low_confidence'] != true : !RepairAcceptanceProfile.requiresReview(photo))) return false;
    if (recognitionState == 'unknown' && candidates.isNotEmpty) return false;

    final tags = (query['tags'] ?? '').split(',').where((tag) => tag.isNotEmpty);
    final photoTags = (photo['user_tags'] as List? ?? const []).map((tag) => tag.toString()).toSet();
    if (!tags.every(photoTags.contains)) return false;

    final search = (query['search'] ?? query['species'] ?? '').trim().toLowerCase();
    if (search.isNotEmpty) {
      final species = candidates.whereType<Map>().map((candidate) => candidate['name']).join(' ');
      final searchable = '${photo['filename']} $species ${photoTags.join(' ')}'.toLowerCase();
      if (!searchable.contains(search)) return false;
    }
    return true;
  }

  int _compare(Map<String, dynamic> left, Map<String, dynamic> right, String? sort) {
    double score(Map<String, dynamic> photo) => ((photo['rating'] as Map)['total_score'] as num).toDouble();
    double confidence(Map<String, dynamic> photo) {
      final candidates = ((photo['recognition'] as Map)['species_topn'] as List? ?? const []);
      return candidates.isEmpty ? -1 : ((candidates.first as Map)['confidence'] as num).toDouble();
    }

    return switch (sort) {
      'score_desc' => score(right).compareTo(score(left)),
      'confidence_desc' => confidence(right).compareTo(confidence(left)),
      'recommended_desc' => ((right['is_recommended'] == true ? 1 : 0).compareTo(left['is_recommended'] == true ? 1 : 0)),
      _ => right['captured_at'].toString().compareTo(left['captured_at'].toString()),
    };
  }

  Future<void> _serveDetail(HttpRequest request, String fileId) async {
    final photo = _photosById[fileId];
    if (photo == null) {
      await _notFound(request, 'Unknown file: $fileId');
      return;
    }
    // Batch actions update the photo snapshot. Keep previously opened review
    // decisions in sync too, including state restored from older server builds.
    final decision = _decisions[fileId] = {
      ...(_decisions[fileId] ?? _initialDecision(photo)),
      'keep_state': photo['keep_state'],
      'user_tags': photo['user_tags'],
      'version': photo['version'] ?? 1,
    };
    await _json(request, HttpStatus.ok, {
      'file': _withFreshSignedReferences(photo),
      'subjects': [
        {
          'bbox': {'x': .31, 'y': .18, 'width': .42, 'height': .58},
          'confidence': .94,
          'subject_type': 'bird',
        },
      ],
      'tags': [
        {'tag_id': 'wetland', 'tag_name': '湿地', 'source': 'system', 'editable': false},
        {'tag_id': 'bird', 'tag_name': '鸟类', 'source': 'system', 'editable': false},
      ],
      'exif': {
        'camera': 'Mock K7 Camera',
        'lens': '600mm F4',
        'shutter': '1/2000s',
        'aperture': 'f/5.6',
        'iso': 800,
        'focal_length': '600mm',
      },
      'decision': decision,
    });
  }

  Future<void> _serveHistory(HttpRequest request, String fileId) async {
    if (!_photosById.containsKey(fileId)) {
      await _notFound(request, 'Unknown file: $fileId');
      return;
    }
    final items = _history.putIfAbsent(
      fileId,
      () => acceptanceProfile != null
          ? <Map<String, dynamic>>[]
          : [
              {
                'version': 1,
                'source': 'box',
                'updated_at': '2026-07-16T08:00:00Z',
                'summary': '盒子完成自动识别与评分',
              },
            ],
    );
    await _json(request, HttpStatus.ok, {'items': items});
  }

  Future<void> _saveDecision(HttpRequest request, String fileId) async {
    final photo = _photosById[fileId];
    if (photo == null) {
      await _notFound(request, 'Unknown file: $fileId');
      return;
    }
    final body = await _requestJson(request);
    final current = _decisions[fileId] ?? _initialDecision(photo);
    final requestedVersion = body['version'];
    final currentVersion = (current['version'] as num?)?.toInt() ?? 0;
    if (requestedVersion is! int) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'error_code': 'decision_version_required',
          'error_message': 'A review decision version is required.',
        },
        envelope: false,
      );
      return;
    }
    if (requestedVersion != currentVersion) {
      await _json(
        request,
        HttpStatus.conflict,
        {
          'error_code': 'decision_version_conflict',
          'error_message': 'The photo decision changed on the box. Reload before saving.',
          'details': {
            'requested_version': requestedVersion,
            'current_version': currentVersion,
          },
        },
        envelope: false,
      );
      return;
    }
    final version = currentVersion + 1;
    final updated = {
      ...current,
      ...body,
      'file_id': fileId,
      'version': version,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };
    _decisions[fileId] = updated;
    _advanceProjectVersion('mock-batch-current');
    if (_currentCreatedProjectId != null) _advanceProjectVersion(_currentCreatedProjectId!);
    photo['keep_state'] = updated['keep_state'] ?? photo['keep_state'];
    photo['user_tags'] = updated['user_tags'] ?? photo['user_tags'];
    // 真实后端的文件摘要会带人工鸟种；模拟盒子同步一份，否则审完再回相册
    // 列表会看不到刚选的人工鸟种。
    photo['user_species_id'] = updated['user_species_id'];
    photo['user_species'] = updated['user_species'];
    photo['species_source'] = _speciesSourceFor(updated, photo);
    photo['version'] = version;
    _syncCreatedProjectCounts();
    _refreshJobPendingCounts();
    final history = _history.putIfAbsent(fileId, () => []);
    history.add({
      'version': version,
      'source': 'app',
      'updated_at': updated['updated_at'],
      'summary': '用户更新照片审阅结果',
    });
    await _json(request, HttpStatus.ok, {'decision': updated});
  }

  void _advanceProjectVersion(String projectId) {
    final next = (_projectVersions[projectId] ?? 0) + 1;
    _projectVersions[projectId] = next;
    _createdProjects[projectId]?['version'] = next;
  }

  Future<void> _applyBatchAction(HttpRequest request, String projectId) async {
    final body = await _requestJson(request);
    if (!_isKnownBatch(projectId)) {
      await _notFound(request, 'Unknown project: $projectId');
      return;
    }
    final currentVersion = _projectVersions[projectId] ?? 0;
    if (body['version'] is! int || (body['version'] as int) < 0) {
      await _json(request, HttpStatus.unprocessableEntity, {'error_code': 'project_version_required', 'error_message': 'A project version is required.'}, envelope: false);
      return;
    }
    if (body['version'] != currentVersion) {
      await _json(request, HttpStatus.conflict, {
        'error_code': 'VERSION_CONFLICT',
        'error_message': 'The project changed.',
        'details': {'current_version': currentVersion, 'version_scope': 'project'},
      }, envelope: false);
      return;
    }
    final ids = (body['file_ids'] as List? ?? const []).map((id) => id.toString()).toSet().toList();
    final operation = body['operation']?.toString() ?? '';
    final value = body['value'];
    final succeeded = <String>[];
    final failed = <Map<String, dynamic>>[];
    for (final id in ids) {
      final photo = _photosById[id];
      if (photo == null) {
        failed.add({'file_id': id, 'reason': '照片不存在'});
        continue;
      }
      if (const {'pending', 'keep', 'discard', 'featured'}.contains(operation)) {
        photo['keep_state'] = operation;
      } else if (operation == 'add_tags' || operation == 'remove_tags') {
        final tags = (photo['user_tags'] as List? ?? const []).map((tag) => tag.toString()).toSet();
        final changed = (value as List? ?? const []).map((tag) => tag.toString());
        operation == 'add_tags' ? tags.addAll(changed) : tags.removeAll(changed);
        photo['user_tags'] = tags.toList(growable: false);
      } else {
        failed.add({'file_id': id, 'reason': '不支持的操作：$operation'});
        continue;
      }
      final version = ((photo['version'] as num?)?.toInt() ?? 1) + 1;
      final updatedAt = DateTime.now().toUtc().toIso8601String();
      photo['version'] = version;
      _decisions[id] = {
        ...(_decisions[id] ?? _initialDecision(photo)),
        'keep_state': photo['keep_state'],
        'user_tags': photo['user_tags'],
        'version': version,
        'updated_at': updatedAt,
      };
      _history.putIfAbsent(id, () => []).add({
        'version': version,
        'source': 'app',
        'updated_at': updatedAt,
        'summary': '用户批量更新照片审阅结果',
      });
      succeeded.add(id);
    }
    _syncCreatedProjectCounts();
    _refreshJobPendingCounts();
    if (succeeded.isNotEmpty) _advanceProjectVersion(projectId);
    await _json(request, HttpStatus.ok, {
      'succeeded_ids': succeeded,
      'failed': failed,
      'version': _projectVersions[projectId] ?? 0,
    });
  }

  Future<void> _exchangePairingSession(HttpRequest request) async {
    pairingExchangeCount++;
    final body = await _requestJson(request);
    lastRc4PairingIncludedCode = body.containsKey('pairing_code');
    lastRc4PairingClientId = body['client_id']?.toString();
    const expected = {
      'device_id',
      'client_id',
      'client_name',
      'pairing_session_id',
    };
    if (!body.keys.toSet().containsAll(expected) || !expected.containsAll(body.keys.toSet())) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'code': 'INVALID_REQUEST',
          'message': 'The rc4 pairing request shape is invalid.',
          'retryable': false,
          'retry_after_ms': 0,
        },
        envelope: false,
      );
      return;
    }
    if (body['device_id'] != deviceId || body['pairing_session_id'] != (_registeredPairingSessionId ?? pairingSessionId) || (_pairingSessionClientId != null && body['client_id'] != _pairingSessionClientId)) {
      await _json(
        request,
        HttpStatus.forbidden,
        {
          'code': 'PAIRING_SESSION_INVALID',
          'message': 'The pairing session is invalid.',
          'retryable': false,
          'retry_after_ms': 0,
        },
        envelope: false,
      );
      return;
    }
    if (_pairingSessionConsumed) {
      await _json(
        request,
        HttpStatus.conflict,
        {
          'code': 'PAIRING_SESSION_USED',
          'message': 'The pairing session was already consumed.',
          'retryable': false,
          'retry_after_ms': 0,
        },
        envelope: false,
      );
      return;
    }
    if (!_pairingSessionExpiresAt.isAfter(_clock().toUtc())) {
      await _json(request, HttpStatus.forbidden, {
        'code': 'PAIRING_SESSION_EXPIRED',
        'message': 'The pairing session expired.',
        'retryable': false,
        'retry_after_ms': 0,
      }, envelope: false);
      return;
    }
    if (failNextPairingExchange) {
      failNextPairingExchange = false;
      await _json(request, HttpStatus.serviceUnavailable, {
        'code': 'NETWORK_INTERNAL_ERROR',
        'message': 'Simulated exchange service failure.',
        'retryable': true,
        'retry_after_ms': 0,
      }, envelope: false);
      return;
    }
    final clientId = body['client_id'];
    if (clientId is! String ||
        !RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
          caseSensitive: false,
        ).hasMatch(clientId)) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'code': 'INVALID_REQUEST',
          'message': 'client_id must be a UUID v4.',
          'retryable': false,
          'retry_after_ms': 0,
        },
        envelope: false,
      );
      return;
    }
    _pairingSessionConsumed = true;
    const expiresIn = 2592000;
    final expiresAt = _clock().toUtc().add(
      const Duration(seconds: expiresIn),
    );
    final token = 'mock-rc4-access-${expiresAt.microsecondsSinceEpoch}';
    _activeToken = token;
    _tokenExpiresAt = expiresAt;
    await _json(
      request,
      HttpStatus.created,
      {
        'token_type': 'Bearer',
        'access_token': token,
        'expires_in': expiresIn,
        'device_id': deviceId,
        'client_id': clientId,
      },
      envelope: false,
    );
  }

  Future<void> _pair(HttpRequest request) async {
    lastPairAuthorizationHeader = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    final body = await _requestJson(request);
    if (body['pairing_code']?.toString() != pairingCode) {
      await _json(
        request,
        HttpStatus.forbidden,
        {
          'error_code': 'pairing_code_invalid',
          'error_message': '配对码无效或已过期。',
          'retryable': false,
        },
        envelope: false,
      );
      return;
    }
    final expiresAt = _clock().toUtc().add(tokenLifetime);
    final token = 'mock-access-$deviceId-${expiresAt.microsecondsSinceEpoch}';
    _activeToken = token;
    _tokenExpiresAt = expiresAt;
    await _json(request, HttpStatus.ok, {
      'access_token': token,
      'expires_at': expiresAt.toIso8601String(),
      'device_id': deviceId,
      'api_version': 'v1',
    });
  }

  Future<bool> _authorize(HttpRequest request) async {
    if (!requireAuthentication) return true;
    final authorization = request.headers.value(HttpHeaders.authorizationHeader);
    if (authorization == null || authorization.isEmpty) {
      await _authenticationError(
        request,
        HttpStatus.unauthorized,
        'authorization_required',
      );
      return false;
    }
    if (authorization != 'Bearer $_activeToken' || _activeToken == null) {
      await _authenticationError(
        request,
        HttpStatus.forbidden,
        'authorization_invalid',
      );
      return false;
    }
    if (!_tokenExpiresAt!.isAfter(_clock().toUtc())) {
      await _authenticationError(
        request,
        HttpStatus.unauthorized,
        'authorization_expired',
      );
      return false;
    }
    return true;
  }

  Future<void> _authenticationError(
    HttpRequest request,
    int statusCode,
    String code,
  ) => _json(
    request,
    statusCode,
    {
      'error_code': code,
      'error_message': '设备授权无效，请重新配对。',
      'retryable': false,
    },
    envelope: false,
  );

  Future<void> _serveEvents(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      await _json(
        request,
        HttpStatus.badRequest,
        {
          'error_code': 'websocket_upgrade_required',
          'error_message': 'WebSocket upgrade required.',
        },
        envelope: false,
      );
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    _eventSockets.add(socket);
    socket.add(
      jsonEncode({
        'event_type': 'device.status',
        'timestamp': _clock().toUtc().toIso8601String(),
        'payload': _deviceStatus(),
      }),
    );
    // Keep consuming frames without holding the server's request dispatcher;
    // REST and signed-asset requests must continue while WS is open.
    socket.listen(
      (_) {},
      onError: (_) => _eventSockets.remove(socket),
      onDone: () => _eventSockets.remove(socket),
    );
  }

  String _signedPath(String path) {
    if (!requireAuthentication) return path;
    final expires = _clock().toUtc().add(signedUrlLifetime).millisecondsSinceEpoch ~/ 1000;
    return Uri(
      path: path,
      queryParameters: {
        'expires': '$expires',
        'signature': 'mock-signed-v1',
      },
    ).toString();
  }

  Future<bool> _validateSignedRequest(HttpRequest request) async {
    if (!requireAuthentication) return true;
    final expires = int.tryParse(request.uri.queryParameters['expires'] ?? '');
    final signature = request.uri.queryParameters['signature'];
    if (expires == null || signature != 'mock-signed-v1') {
      await _authenticationError(
        request,
        HttpStatus.forbidden,
        'signed_url_invalid',
      );
      return false;
    }
    final expiresAt = DateTime.fromMillisecondsSinceEpoch(
      expires * 1000,
      isUtc: true,
    );
    if (!expiresAt.isAfter(_clock().toUtc())) {
      await _authenticationError(
        request,
        HttpStatus.unauthorized,
        'signed_url_expired',
      );
      return false;
    }
    return true;
  }

  Future<void> _serveMedia(HttpRequest request) async {
    lastSignedAssetAuthorizationHeader = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    if (!await _validateSignedRequest(request)) return;
    final name = request.uri.pathSegments.last;
    if (!RegExp(r'^[a-z0-9_-]+\.png$').hasMatch(name)) {
      await _notFound(request, 'Unknown mock media: $name');
      return;
    }
    final file = File('${assetDirectory.path}${Platform.pathSeparator}$name');
    if (!await file.exists()) {
      await _notFound(request, 'Unknown mock media: $name');
      return;
    }
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType('image', 'png');
    request.response.headers.set(HttpHeaders.cacheControlHeader, 'public, max-age=3600');
    request.response.contentLength = await file.length();
    await request.response.addStream(file.openRead());
    await request.response.close();
    _logResponseStatus(request, HttpStatus.ok);
  }

  Future<void> _serveProgressiveMedia(
    HttpRequest request,
    String fileId,
    String kind,
  ) async {
    lastSignedAssetAuthorizationHeader = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    if (!await _validateSignedRequest(request)) return;
    final photo = _photosById[fileId];
    final assetName = _photoAssetNames[fileId];
    if (photo == null || assetName == null) {
      await _json(
        request,
        HttpStatus.notFound,
        {
          'error_code': 'file_not_found',
          'error_message': 'Unknown file: $fileId',
          'retryable': false,
          'details': {'file_id': fileId},
        },
        envelope: false,
      );
      return;
    }
    final status = photo[_statusField(kind)]?.toString() ?? 'pending';
    if (status == 'not_requested' || status == 'pending') {
      request.response.headers.set(HttpHeaders.retryAfterHeader, '1');
      await _json(
        request,
        HttpStatus.notFound,
        {
          'error_code': 'asset_not_ready',
          'error_message': '图片仍在生成，请稍后重试',
          'retryable': true,
          'details': {
            'file_id': fileId,
            'kind': kind,
            'status': status,
          },
        },
        envelope: false,
      );
      return;
    }
    if (status == 'failed') {
      await _json(
        request,
        HttpStatus.conflict,
        {
          'error_code': 'asset_failed',
          'error_message': '图片生成失败',
          'retryable': false,
          'details': {
            'file_id': fileId,
            'kind': kind,
            'status': status,
          },
        },
        envelope: false,
      );
      return;
    }
    final etag = _etag(fileId, kind);
    request.response.headers.set(HttpHeaders.etagHeader, etag);
    request.response.headers.set(
      HttpHeaders.cacheControlHeader,
      'public, max-age=60',
    );
    if (request.headers.value(HttpHeaders.ifNoneMatchHeader) == etag) {
      request.response.statusCode = HttpStatus.notModified;
      await request.response.close();
      _logResponseStatus(request, HttpStatus.notModified);
      return;
    }
    final file = File(
      '${assetDirectory.path}${Platform.pathSeparator}$assetName',
    );
    if (!await file.exists()) {
      await _json(
        request,
        HttpStatus.notFound,
        {
          'error_code': 'file_not_found',
          'error_message': 'Mock media bytes are missing.',
          'retryable': false,
          'details': {'file_id': fileId},
        },
        envelope: false,
      );
      return;
    }
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType('image', 'png');
    request.response.contentLength = await file.length();
    await request.response.addStream(file.openRead());
    await request.response.close();
    _logResponseStatus(request, HttpStatus.ok);
  }

  Future<void> _controlMediaAsset(HttpRequest request) async {
    final body = await _requestJson(request);
    final fileId = body['file_id']?.toString() ?? '';
    final kind = body['kind']?.toString() ?? '';
    final status = body['status']?.toString() ?? '';
    final emitEvent = body['emit_event'] != false;
    try {
      await setMediaAssetStatus(
        fileId,
        kind,
        status,
        emitEvent: emitEvent,
      );
    } on ArgumentError catch (error) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'error_code': 'mock_control_invalid',
          'error_message': error.message?.toString() ?? 'Invalid control.',
        },
        envelope: false,
      );
      return;
    }
    await _json(request, HttpStatus.ok, {
      'file_id': fileId,
      'kind': kind,
      'status': status,
      if (status == 'ready') 'etag': _etag(fileId, kind),
    });
  }

  void _initializeProgressiveMedia() {
    for (var index = 0; index < _photos.length; index++) {
      final photo = _photos[index];
      final fileId = photo['file_id'] as String;
      photo
        ..['thumb_ref'] = '/api/v1/files/$fileId/thumbnail'
        ..['preview_ref'] = '/api/v1/files/$fileId/preview'
        ..['thumbnail_status'] = switch (index % 8) {
          0 => 'ready',
          1 => 'failed',
          _ => 'pending',
        }
        ..['preview_status'] = index % 8 == 0 ? 'ready' : 'not_requested';
      _assetRevisions[_assetKey(fileId, 'thumbnail')] = 1;
      _assetRevisions[_assetKey(fileId, 'preview')] = 1;
    }
  }

  String _statusField(String kind) => kind == 'thumbnail' ? 'thumbnail_status' : 'preview_status';

  String _assetKey(String fileId, String kind) => '$fileId:$kind';

  String _etag(String fileId, String kind) => '"mock-$fileId-$kind-v${_assetRevisions[_assetKey(fileId, kind)] ?? 1}"';

  Future<void> _emitAssetReady(String fileId, String kind) async {
    final photo = _photosById[fileId]!;
    final message = jsonEncode({
      'event_id': 'evt-asset-${(++_eventSequence).toString().padLeft(6, '0')}',
      'event_type': 'asset_ready',
      'timestamp': _clock().toUtc().toIso8601String(),
      'payload': {
        'job_id': 'job-analysis-mock',
        'project_id': 'mock-batch-current',
        'file_id': fileId,
        'kind': kind,
        'status': 'ready',
        'etag': _etag(fileId, kind),
        'width': photo['width'],
        'height': photo['height'],
        'generation_mode': kind == 'thumbnail' ? 'embedded_thumbnail' : 'rendered_preview',
      },
    });
    for (final socket in List<WebSocket>.of(_eventSockets)) {
      try {
        socket.add(message);
      } catch (_) {
        _eventSockets.remove(socket);
      }
    }
  }

  Future<void> _serveLog(HttpRequest request) async {
    lastSignedAssetAuthorizationHeader = request.headers.value(
      HttpHeaders.authorizationHeader,
    );
    if (!await _validateSignedRequest(request)) return;
    request.response.statusCode = HttpStatus.ok;
    request.response.headers.contentType = ContentType.text;
    request.response.headers.set(
      HttpHeaders.contentDisposition,
      'attachment; filename="bird-companion-diagnostics.txt"',
    );
    request.response.write('mock diagnostics\nstatus=ok\n');
    await request.response.close();
    _logResponseStatus(request, HttpStatus.ok);
  }

  /// Logs the response status for routes that bypass [_json] (static media,
  /// log export). JSON routes are logged by [_sendCachedResponse].
  void _logResponseStatus(HttpRequest request, int statusCode) {
    if (logRequests) {
      // Query strings may contain short-lived signatures. Never print them.
      requestLogSink('${request.method} ${request.uri.path} -> $statusCode');
    }
  }

  Map<String, dynamic> _buildPhoto(int zeroBasedIndex) {
    final number = zeroBasedIndex + 1;
    const assets = ['kingfisher.png', 'egret.png', 'warbler.png', 'sandpiper.png'];
    const species = [
      ('common-kingfisher', '普通翠鸟', 'Common Kingfisher'),
      ('little-egret', '白鹭', 'Little Egret'),
      ('oriental-reed-warbler', '东方大苇莺', 'Oriental Reed Warbler'),
      ('marsh-sandpiper', '泽鹬', 'Marsh Sandpiper'),
    ];
    final variant = zeroBasedIndex % assets.length;
    final sceneIndex = min(3, zeroBasedIndex * 4 ~/ photoCount);
    final groupIndex = zeroBasedIndex ~/ 14;
    final capturedAt = DateTime.utc(2026, 7, 16, 6, 12).add(Duration(seconds: zeroBasedIndex * 3));
    final totalScore = 3 + (zeroBasedIndex % 20) / 10;
    final confidence = .62 + (zeroBasedIndex % 35) / 100;
    final keepState = switch (zeroBasedIndex % 10) {
      0 => 'featured',
      1 || 2 => 'keep',
      3 => 'discard',
      _ => 'pending',
    };
    final analysisState = switch (zeroBasedIndex % 53) {
      0 => 'processing',
      _ when zeroBasedIndex % 47 == 0 => 'failed',
      _ when zeroBasedIndex % 11 == 0 => 'low_confidence',
      _ => 'completed',
    };
    final clarityState = zeroBasedIndex % 13 == 0
        ? 'blurred'
        : zeroBasedIndex % 7 == 0
        ? 'average'
        : 'clear';
    final noCandidate = zeroBasedIndex % 37 == 0;
    return {
      'file_id': 'photo-${number.toString().padLeft(4, '0')}',
      'filename': 'DSC_${number.toString().padLeft(4, '0')}.JPG',
      'format': 'JPEG',
      ..._previewFor(assets[variant], height: [1536, 1536, 1536, 1792][variant]),
      'analysis_state': analysisState,
      'recognition': {
        'species_topn': noCandidate
            ? const []
            : [
                {
                  'species_id': species[variant].$1,
                  'name': species[variant].$2,
                  'english_name': species[variant].$3,
                  'confidence': double.parse(confidence.toStringAsFixed(2)),
                },
                // 每三张给一个第二候选，真机上才看得到「也可能是它」那块。
                if (zeroBasedIndex % 3 == 0)
                  {
                    'species_id': species[(variant + 1) % species.length].$1,
                    'name': species[(variant + 1) % species.length].$2,
                    'english_name': species[(variant + 1) % species.length].$3,
                    'confidence': double.parse((confidence - .18).clamp(.2, .95).toStringAsFixed(2)),
                  },
              ],
        'low_confidence': analysisState == 'low_confidence' || confidence < .7,
        'model_version': 'bird-demo-1.0',
      },
      'rating': {
        'total_score': double.parse(totalScore.toStringAsFixed(1)),
        'quality_score': 7.8 + (zeroBasedIndex % 20) / 10,
        'eye_score': 7.6 + (zeroBasedIndex % 23) / 10,
        'composition_score': 7.5 + (zeroBasedIndex % 18) / 10,
        'reason_tags': ['鸟眼清晰', '主体完整', if (zeroBasedIndex.isEven) '构图自然'],
      },
      'group_id': 'group-${(groupIndex + 1).toString().padLeft(2, '0')}',
      'scene_id': 'scene-${sceneIndex + 1}',
      'keep_state': keepState,
      'clarity_state': clarityState,
      'is_recommended': zeroBasedIndex % 9 == 0,
      'user_tags': [if (variant == 0) '翠鸟', '湿地'],
      'captured_at': capturedAt.toIso8601String(),
      'version': 1,
      // P6：鸟种来源。模拟盒子不再把 AI 首选写进人工字段，文件摘要明确
      // 说明当前鸟种只是 AI 候选，App 才能显示「AI 建议」和候选二选一。
      'species_source': noCandidate ? 'none' : 'ai',
    };
  }

  List<Map<String, dynamic>> _buildScenes() {
    const names = ['清晨芦苇荡', '潮滩水面', '林缘枝头', '返程沿线'];
    return List.generate(4, (index) {
      final photos = _photos.where((photo) => photo['scene_id'] == 'scene-${index + 1}').toList();
      return {
        'scene_id': 'scene-${index + 1}',
        'project_id': 'mock-batch-current',
        'name': names[index],
        'photo_count': photos.length,
        'burst_group_count': photos.map((photo) => photo['group_id']).toSet().length,
        'captured_from': photos.first['captured_at'],
        'captured_to': photos.last['captured_at'],
        'cover': {
          'thumb_ref': photos.first['thumb_ref'],
          'preview_ref': photos.first['preview_ref'],
          'width': photos.first['width'],
          'height': photos.first['height'],
        },
      };
    });
  }

  List<Map<String, dynamic>> _buildGroups() {
    final count = (photoCount / 14).ceil();
    return List.generate(count, (index) {
      final start = index * 14;
      final end = min(start + 14, _photos.length);
      final members = _photos.sublist(start, end);
      final ranked = [...members]
        ..sort(
          (left, right) => (((right['rating'] as Map)['total_score'] as num).compareTo((left['rating'] as Map)['total_score'] as num)),
        );
      return {
        'group_id': 'group-${(index + 1).toString().padLeft(2, '0')}',
        'group_type': 'burst',
        'representative_file_id': ranked.first['file_id'],
        'member_file_ids': members.map((photo) => photo['file_id']).toList(growable: false),
        'rank_order': ranked.map((photo) => photo['file_id']).toList(growable: false),
        'recommendation_reasons': const ['鸟眼清晰', '主体完整', '构图自然'],
        'scene_id': members.first['scene_id'],
        'captured_from': members.first['captured_at'],
        'captured_to': members.last['captured_at'],
      };
    });
  }

  Map<String, dynamic> _groupWithMembers(Map<String, dynamic> group) => {
    ...group,
    'members': (group['member_file_ids'] as List).map((id) => _photosById[id.toString()]).whereType<Map<String, dynamic>>().map(_withFreshSignedReferences).toList(growable: false),
  };

  Map<String, dynamic> _initialDecision(Map<String, dynamic> photo) {
    if (acceptanceProfile != null) {
      return {'file_id': photo['file_id'], 'keep_state': photo['keep_state'], 'user_score': null, 'user_species_id': null, 'user_species': null, 'user_tags': photo['user_tags'], 'updated_at': null, 'version': photo['version'] ?? 0};
    }
    final candidates = ((photo['recognition'] as Map)['species_topn'] as List? ?? const []);
    return {
      'file_id': photo['file_id'],
      'keep_state': photo['keep_state'],
      'user_score': (photo['rating'] as Map)['total_score'],
      // P6：AI 第一候选只留在 recognition 里，初始人工鸟种为空。以前这里把
      // AI 结果写进 user_species_id，App 只能把它当「人工已确认」，候选二也
      // 因此永远看不到。
      'user_species_id': null,
      'user_species': null,
      'species_source': candidates.isEmpty ? 'none' : 'ai',
      'user_tags': photo['user_tags'],
      'updated_at': '2026-07-16T08:00:00Z',
      'version': photo['version'] ?? 1,
    };
  }

  /// 按最新决定推导鸟种来源：有人工鸟种就是 human，否则看 AI 候选。
  String _speciesSourceFor(Map<String, dynamic> decision, Map<String, dynamic> photo) {
    final hasHuman = decision['user_species']?.toString().trim().isNotEmpty == true || decision['user_species_id']?.toString().trim().isNotEmpty == true;
    if (hasHuman) return 'human';
    final candidates = (photo['recognition'] is Map ? (photo['recognition'] as Map)['species_topn'] : null) as List? ?? const [];
    return candidates.isEmpty ? 'none' : 'ai';
  }

  List<Map<String, dynamic>> _speciesSearch(String? query) {
    final normalized = query?.trim().toLowerCase() ?? '';
    const items = [
      {'species_id': 'common-kingfisher', 'name': '普通翠鸟', 'english_name': 'Common Kingfisher', 'confidence': 1.0},
      {'species_id': 'little-egret', 'name': '白鹭', 'english_name': 'Little Egret', 'confidence': 1.0},
      {'species_id': 'oriental-reed-warbler', 'name': '东方大苇莺', 'english_name': 'Oriental Reed Warbler', 'confidence': 1.0},
      {'species_id': 'marsh-sandpiper', 'name': '泽鹬', 'english_name': 'Marsh Sandpiper', 'confidence': 1.0},
    ];
    if (normalized.isEmpty) return items;
    return items.where((item) => '${item['name']} ${item['english_name']}'.toLowerCase().contains(normalized)).toList(growable: false);
  }

  Map<String, dynamic> _previewFor(String asset, {required int height}) => {
    'thumb_ref': _signedPath('/mock/media/$asset'),
    'preview_ref': _signedPath('/mock/media/$asset'),
    'width': 1024,
    'height': height,
  };

  Map<String, dynamic> _withFreshSignedReferences(
    Map<String, dynamic> photo,
  ) => {
    ...photo,
    if (photo['thumb_ref'] case final String value) 'thumb_ref': _signedPath(Uri.parse(value).path),
    if (photo['preview_ref'] case final String value) 'preview_ref': _signedPath(Uri.parse(value).path),
  };

  bool _isKnownBatch(String value) => _createdProjects.containsKey(value) || value == 'mock-batch-current' || value.startsWith('mock-batch-history-');

  // ---- SmartFollow mock（联合开发任务书 §6.3–§6.7）----
  //
  // 只实现"状态机 + 接口"，不做真识别/真复制：
  //   POST /mock/control/smart-follow {"action":"commit","count":3,"eligible":true}
  //   {"action":"finish_recognition"} / {"action":"complete_children"} / {"action":"wait_target"}
  //   {"action":"fail","code":"...","message":"..."} / {"action":"reset"}
  // 默认批参数 8/2000ms；信息统一更新声明为不可用（capability=false）。

  static const _smartFollowBatchSize = 8;

  Map<String, dynamic> _recognitionCapabilitiesMock() => {
    if (importAnalysisWorkflow)
      'import_analysis_workflow': {
        'available': true,
        'contract_version': 'import-analysis-v1',
        'owner': 'box',
        'request_field': 'auto_analysis',
        'status_path': '/api/v1/projects/{project_id}/import-analysis',
        'smart_follow_available': true,
      },
    'incremental_recognition_results': {'available': true, 'schema_version': 'birdbox.pipeline_result.v1'},
    'smart_follow_copy': {
      'available': true,
      if (embeddedDemo) ...{
        'continuous_queue_available': true,
        'execution_mode': 'continuous_queue',
        'continuous_contract_version': 'smart-follow-continuous-v2.0',
      },
      'contract_version': 'smart-follow-v1',
      'eligibility_mode': 'recognized_only_v1',
      'default_batch_size': _smartFollowBatchSize,
      'default_collect_window_ms': 2000,
      'batch_size_range': [1, 32],
      'collect_window_ms_range': [250, 10000],
    },
    'smart_follow_metadata_update': {'available': embeddedDemo},
  };

  Map<String, dynamic> _recognitionEventsMock(String jobId, Map<String, String> query) {
    final after = int.tryParse(query['after_event_seq'] ?? '0') ?? 0;
    final items = <Map<String, dynamic>>[];
    for (var seq = after + 1; seq <= _smartFollowRecognized; seq++) {
      final photo = acceptanceProfile == null ? null : _photos[seq - 1];
      final eligible = photo == null ? _smartFollowEligibleSeqs.contains(seq) : RepairAcceptanceProfile.recognized(photo);
      items.add({
        'event_seq': seq,
        'recognition_job_id': jobId,
        'project_id': 'mock-batch-current',
        'file_id': photo?['file_id'] ?? 'mock_file_$seq',
        'verdict': photo == null ? (eligible ? 'high' : 'medium') : (photo['recognition'] as Map)['verdict'],
        'top1_class': photo == null ? (eligible ? 'Ithaginis_cruentus' : null) : (photo['recognition'] as Map)['top1_class'],
        'eligible': eligible,
      });
    }
    final running = _smartFollowState == 'created' || _smartFollowState == 'following' || _smartFollowState == 'paused';
    return {
      'recognition_job_id': jobId,
      'items': items,
      'last_event_seq': _smartFollowRecognized,
      'has_more': false,
      'committed_count': _smartFollowRecognized,
      'failed_count': acceptanceProfile == null ? _smartFollowFailed : _photos.take(_smartFollowRecognized).where((photo) => photo['analysis_state'] == 'failed').length,
      'state': _acceptanceWorkflow == null ? (running ? 'running' : 'completed') : (_acceptanceWorkflow.recognitionFinished ? 'completed' : 'running'),
      'smart_follow_session_id': _smartFollowSessionId,
    };
  }

  Map<String, dynamic>? _startSmartFollowMock(String jobId, Map<String, dynamic> body) {
    final target = (body['target_media_id'] ?? '').toString();
    if (target.trim().isEmpty) return null;
    _smartFollowJobId = jobId;
    _smartFollowSessionId ??= embeddedDemo ? 'sf_demo_${_clock().microsecondsSinceEpoch}' : 'sf_mock_1';
    if (_smartFollowState == 'created') {
      _smartFollowState = 'following';
      _smartFollowVersion++;
    }
    if (_acceptanceWorkflow?.state == 'created') _acceptanceWorkflow!.start(target);
    _syncAcceptanceCounters();
    return _smartFollowSnapshot()!;
  }

  Map<String, dynamic>? _smartFollowSnapshot() {
    final sessionId = _smartFollowSessionId;
    if (sessionId == null) return null;
    return {
      'session_id': sessionId,
      if (embeddedDemo) ...{
        'execution_mode': 'continuous_queue',
        'summary':
            _acceptanceWorkflow?.summary ??
            {
              'execution_mode': 'continuous_queue',
              'phase': _smartFollowState,
              'recognition_total': (_jobs[_smartFollowJobId]?['total_count'] as num?)?.toInt() ?? photoCount,
              'recognition_processed': _smartFollowRecognized,
              'eligible_asset_count': _smartFollowEligible,
              'planned_file_count': _smartFollowEligible,
              'copied_bytes': _smartFollowCopied * 25 * 1024 * 1024,
              'file_counts': {'queued': max(0, _smartFollowEligible - _smartFollowCopied), 'copying': 0, 'retry_wait': 0, 'blocked': 0, 'copied': _smartFollowCopied, 'failed': _smartFollowFailed, 'skipped_conflict': 0},
              'asset_counts': {'copied': _smartFollowCopied, 'failed': _smartFollowFailed},
            },
      },
      'recognition_job_id': _smartFollowJobId,
      'state': _smartFollowState,
      'state_version': _smartFollowVersion,
      'eligibility_mode': 'recognized_only_v1',
      'target_media_id': _acceptanceWorkflow?.targetMediaId ?? (embeddedDemo ? 'media_7f9a76e6c97690b61aedf6fd' : 'mock-media-usb-1'),
      'batch_size': _smartFollowBatchSize,
      'collect_window_ms': 2000,
      'last_consumed_event_seq': _acceptanceWorkflow?.cutoff ?? _smartFollowRecognized,
      'cutoff_event_seq': _acceptanceWorkflow?.cutoff,
      'recognized_count': _smartFollowRecognized,
      'eligible_count': _smartFollowEligible,
      'pending_count': _smartFollowEligible - _smartFollowSealed,
      'assigned_count': _smartFollowSealed,
      'copied_asset_count': _smartFollowCopied,
      'copied_file_count': _smartFollowCopied,
      'failed_asset_count': _smartFollowFailed,
      'child_job_count': embeddedDemo ? 0 : _smartFollowChildren.length,
      // Legacy mode does not advertise simulated metadata writes.
      'metadata_update_available': embeddedDemo && _smartFollowState == 'completed',
      'active_metadata_update_id': null,
      'allowed_actions': _smartFollowAllowedActions(),
      'error_code': _smartFollowErrorCode,
      'error_message': _smartFollowErrorMessage,
      'created_at': _clock().toUtc().toIso8601String(),
      'updated_at': _clock().toUtc().toIso8601String(),
      'finished_at': _smartFollowState == 'completed' || _smartFollowState == 'completed_partial' || _smartFollowState == 'failed' ? _clock().toUtc().toIso8601String() : null,
    };
  }

  List<String> _smartFollowAllowedActions() =>
      _acceptanceWorkflow?.allowedActions ??
      switch (_smartFollowState) {
        'following' => const ['pause', 'finish_current_results', 'stop_following'],
        'paused' => const ['resume', 'finish_current_results', 'stop_following'],
        'waiting_for_target' || 'waiting_for_source' => const ['pause', 'stop_following'],
        _ => const <String>[],
      };

  Map<String, dynamic> _smartFollowChildJobsPage(Map<String, String> query) {
    final start = int.tryParse(query['cursor'] ?? '0') ?? 0;
    final pageSize = int.tryParse(query['page_size'] ?? '50') ?? 50;
    final end = (start + pageSize).clamp(0, _smartFollowChildren.length);
    return {
      'items': _smartFollowChildren.sublist(start, end),
      'has_more': end < _smartFollowChildren.length,
      'next_cursor': end < _smartFollowChildren.length ? '$end' : null,
    };
  }

  Future<void> _applySmartFollowAction(HttpRequest request, Map<String, dynamic> body) async {
    final error = _advanceSmartFollow({...body, 'from_action': true});
    if (error != null) {
      await _json(request, HttpStatus.conflict, {
        'error_code': error,
        'error_message': switch (error) {
          'SMART_FOLLOW_STATE_VERSION_CONFLICT' => 'state_version mismatch',
          'SMART_FOLLOW_ACTION_NOT_ALLOWED' => 'action not allowed in current state',
          _ => 'smart follow action rejected',
        },
      }, envelope: false);
      return;
    }
    await _json(request, HttpStatus.ok, _smartFollowSnapshot() ?? const {});
  }

  /// 返回 null 表示成功，否则返回错误码（供动作接口与 /mock/control 共用）。
  /// 把跟随链路的识别进度同步到分析任务本体并广播 job_updated。
  ///
  /// 真实盒子上识别流水线每产出一张就会推进 job.finished_count 并推事件
  /// （回执 P2-9：事件携带完整 Job 且 version 递增）；此前 mock 的 commit
  /// 只更新会话快照、不同步 job，App「识别 X/Y」卡会永远停在 0。
  Future<void> _syncSmartFollowRecognitionJob({bool complete = false}) async {
    final id = _smartFollowJobId;
    if (id.isEmpty) return;
    final job = _jobs[id];
    if (job == null) return;
    final total = (job['total_count'] as num?)?.toInt() ?? 0;
    final finished = complete ? total : min(_smartFollowRecognized, total);
    if (finished <= (job['finished_count'] as int) && !complete) return;
    job
      ..['finished_count'] = finished
      ..['progress'] = total <= 0 ? 0.0 : finished / total
      ..['estimated_remaining_seconds'] = complete ? 0 : ((total - finished) * 2).clamp(0, 600)
      ..['version'] = (job['version'] as int) + 1
      ..['updated_at'] = _clock().toUtc().toIso8601String();
    if (complete) {
      await completeJob(id);
      return;
    }
    await _persistState();
    await _emitJob(job);
  }

  /// 自动驱动器（`--auto-smart-follow`）：把"人工 curl 控制端点"内置化。
  ///
  /// 刻意复用 [_advanceSmartFollow]，与动作端点走完全相同的状态机与副作用
  /// （封批、子任务分页、识别任务 finished_count 同步、job_updated 广播），
  /// 因此不会出现"会话快照与任务进度撕裂"的情况——那正是推进器跳过这类任务
  /// 的原因。
  Future<void> _driveSmartFollow() async {
    if (_importWorkflows.values.any((flow) => flow['analysis_job_id'] == _smartFollowJobId && flow['dispatch_state'] == 'waiting')) return;
    if (_smartFollowSessionId == null) return;
    if (_acceptanceWorkflow != null) {
      // The acceptance state machine owns pause acknowledgements, independent
      // analysis, file outcomes, persistence and job/event synchronization.
      await _tickAcceptanceWorkflow();
      return;
    }
    final total = (_jobs[_smartFollowJobId]?['total_count'] as num?)?.toInt() ?? 0;
    if (_smartFollowState == 'following') {
      if (total > 0 && _smartFollowRecognized >= total) {
        _advanceSmartFollow(const {'action': 'finish_recognition'});
        return;
      }
      final remaining = total > 0 ? total - _smartFollowRecognized : _smartFollowBatchSize;
      final step = min(_smartFollowBatchSize, remaining);
      if (step > 0) {
        _advanceSmartFollow({'action': 'commit', 'count': step, 'eligible': true});
      }
    } else if (_smartFollowState == 'draining') {
      _advanceSmartFollow(const {'action': 'complete_children'});
    }
  }

  String? _advanceSmartFollow(Map<String, dynamic> body) {
    if (_acceptanceWorkflow != null) {
      final error = _acceptanceWorkflow.advance(body);
      _syncAcceptanceCounters();
      if (body['action'] == 'reset' && error == null) _smartFollowSessionId = null;
      return error;
    }
    final action = (body['action'] ?? '').toString();
    if (action.isEmpty) return 'action is required';
    if (body['from_action'] == true) {
      final expected = body['expected_state_version'];
      if (expected is num && expected.toInt() != _smartFollowVersion) return 'SMART_FOLLOW_STATE_VERSION_CONFLICT';
      if (!_smartFollowAllowedActions().contains(action)) return 'SMART_FOLLOW_ACTION_NOT_ALLOWED';
      switch (action) {
        case 'pause':
          _smartFollowState = 'paused';
        case 'resume':
          _smartFollowState = 'following';
        case 'finish_current_results':
          _sealSmartFollowRemainder();
          _smartFollowState = 'draining';
        case 'stop_following':
          _smartFollowState = 'draining';
        case 'retry':
          _smartFollowFailed = 0;
      }
      _smartFollowVersion++;
      return null;
    }
    switch (action) {
      case 'commit':
        final count = (body['count'] as num?)?.toInt() ?? 1;
        final eligible = body['eligible'] != false;
        for (var i = 0; i < count; i++) {
          _smartFollowRecognized++;
          if (eligible) {
            _smartFollowEligible++;
            _smartFollowEligibleSeqs.add(_smartFollowRecognized);
          }
        }
        _sealSmartFollowFilledBatches();
        _smartFollowVersion++;
        unawaited(_syncSmartFollowRecognitionJob());
      case 'finish_recognition':
        _sealSmartFollowRemainder();
        _smartFollowState = 'draining';
        _smartFollowVersion++;
        unawaited(_syncSmartFollowRecognitionJob(complete: true));
      case 'complete_children':
        for (final child in _smartFollowChildren) {
          if (child['state'] != 'completed') {
            final assets = (child['asset_count'] as num?)?.toInt() ?? 0;
            child['state'] = 'completed';
            // 子批次自己的计数也要回填：真实盒子完成一批就写这一批的
            // copied/skipped/failed。只累加总计会让「查看复制详情」里每批都显示
            // 「已复制 0」，而父级却显示已复制 60（2026-11-18 真机实测）。
            child['copied_file_count'] = assets;
            child['skipped_file_count'] = 0;
            child['failed_file_count'] = 0;
            child['finished_at'] = _clock().toUtc().toIso8601String();
            _smartFollowCopied += assets;
          }
        }
        if (_smartFollowState == 'draining') {
          _smartFollowState = 'completed';
        }
        _smartFollowVersion++;
      case 'wait_target':
        _smartFollowErrorCode = 'SMART_FOLLOW_TARGET_UNAVAILABLE';
        _smartFollowErrorMessage = '目标盘已拔出';
        _smartFollowState = 'waiting_for_target';
        _smartFollowVersion++;
      case 'recover':
        _smartFollowErrorCode = null;
        _smartFollowErrorMessage = null;
        _smartFollowState = 'following';
        _smartFollowVersion++;
      case 'fail':
        _smartFollowErrorCode = (body['code'] ?? 'SMART_FOLLOW_RECONCILIATION_REQUIRED').toString();
        _smartFollowErrorMessage = (body['message'] ?? '识别结果需要核对').toString();
        _smartFollowState = 'failed';
        _smartFollowVersion++;
      case 'reset':
        _smartFollowSessionId = null;
        _smartFollowState = 'created';
        _smartFollowVersion = 0;
        _smartFollowRecognized = 0;
        _smartFollowEligible = 0;
        _smartFollowSealed = 0;
        _smartFollowCopied = 0;
        _smartFollowFailed = 0;
        _smartFollowErrorCode = null;
        _smartFollowErrorMessage = null;
        _smartFollowChildren.clear();
        _smartFollowEligibleSeqs.clear();
        _smartFollowChildSeq = 0;
      default:
        return 'unknown action: $action';
    }
    return null;
  }

  void _sealSmartFollowFilledBatches() {
    while (_smartFollowEligible - _smartFollowSealed >= _smartFollowBatchSize) {
      _sealSmartFollowBatch(_smartFollowBatchSize);
    }
  }

  void _sealSmartFollowRemainder() {
    final remainder = _smartFollowEligible - _smartFollowSealed;
    if (remainder > 0) _sealSmartFollowBatch(remainder);
  }

  void _sealSmartFollowBatch(int assets) {
    _smartFollowSealed += assets;
    _smartFollowChildSeq++;
    _smartFollowChildren.add({
      'copy_job_id': 'cj_mock_$_smartFollowChildSeq',
      'index': _smartFollowChildSeq,
      'state': 'running',
      'asset_count': assets,
      'file_count': assets,
      'total_bytes': assets * 1024 * 1024,
      'copied_file_count': 0,
      'skipped_file_count': 0,
      'failed_file_count': 0,
      'created_at': _clock().toUtc().toIso8601String(),
      'finished_at': null,
    });
  }

  Object? _canonicalBatchParameters(Object? value) {
    if (value is Map) {
      final keys = value.keys.map((key) => key.toString()).toList()..sort();
      return {for (final key in keys) key: _canonicalBatchParameters(value[key])};
    }
    if (value is List) return value.map(_canonicalBatchParameters).toList();
    return value;
  }

  Future<Map<String, dynamic>> _requestJson(HttpRequest request) async {
    final buffered = _bufferedBatchBodies.remove(request);
    if (buffered != null) return buffered;
    final raw = await utf8.decoder.bind(request).join();
    if (raw.trim().isEmpty) return {};
    final value = jsonDecode(raw);
    return value is Map ? Map<String, dynamic>.from(value) : {};
  }

  Future<void> _notFound(HttpRequest request, String message) => _json(
    request,
    HttpStatus.notFound,
    {
      'error_code': 'not_found',
      'error_message': message,
    },
    envelope: false,
  );

  Future<void> _json(
    HttpRequest request,
    int statusCode,
    Object payload, {
    bool envelope = true,
  }) async {
    final body = jsonEncode(envelope ? {'data': payload} : payload);
    final cacheKey = _idempotencyByRequest.remove(request);
    if (cacheKey != null) {
      final cached = _CachedHttpResponse(statusCode, body);
      _idempotentResponses[cacheKey] = cached;
      _idempotentInFlight.remove(cacheKey)?.complete(cached);
      await _persistState();
    }
    await _sendCachedResponse(
      request,
      _CachedHttpResponse(statusCode, body),
    );
  }

  Future<bool> _replayOrRegisterIdempotent(HttpRequest request) async {
    final key = request.headers.value('X-Idempotency-Key')?.trim();
    if (key == null || key.length < 8) {
      await _json(
        request,
        HttpStatus.unprocessableEntity,
        {
          'error_code': 'idempotency_key_required',
          'error_message': 'X-Idempotency-Key must contain at least 8 characters.',
        },
        envelope: false,
      );
      return true;
    }
    final cacheKey = '${request.method} ${request.uri.path} $key';
    if (RegExp(r'^/api/v1/projects/[^/]+/files/actions$').hasMatch(request.uri.path) || importAnalysisWorkflow && (request.uri.path == '/api/v1/projects' || RegExp(r'^/api/v1/projects/[^/]+/imports$').hasMatch(request.uri.path))) {
      final body = await _requestJson(request);
      _bufferedBatchBodies[request] = body;
      final fingerprint = jsonEncode(_canonicalBatchParameters(body));
      final previous = _batchIdempotentParameters[cacheKey];
      if (previous == null && _idempotentResponses.containsKey(cacheKey)) {
        _bufferedBatchBodies.remove(request);
        await _json(request, HttpStatus.conflict, {'error_code': 'IDEMPOTENCY_PARAMETERS_UNAVAILABLE', 'error_message': 'Legacy batch parameters cannot be verified.'}, envelope: false);
        return true;
      }
      if (previous != null && previous != fingerprint) {
        _bufferedBatchBodies.remove(request);
        await _json(request, HttpStatus.conflict, {
          'error_code': importAnalysisWorkflow && !request.uri.path.endsWith('/files/actions') ? 'import_analysis_conflict' : 'IDEMPOTENCY_CONFLICT',
          'error_message': 'The same key cannot change request parameters.',
        }, envelope: false);
        return true;
      }
      _batchIdempotentParameters[cacheKey] = fingerprint;
    }
    final cached = _idempotentResponses[cacheKey];
    if (cached != null) {
      _bufferedBatchBodies.remove(request);
      await _sendCachedResponse(request, cached);
      return true;
    }
    final pending = _idempotentInFlight[cacheKey];
    if (pending != null) {
      _bufferedBatchBodies.remove(request);
      await _sendCachedResponse(request, await pending.future);
      return true;
    }
    _idempotentInFlight[cacheKey] = Completer<_CachedHttpResponse>();
    _idempotencyByRequest[request] = cacheKey;
    return false;
  }

  Future<void> _sendCachedResponse(
    HttpRequest request,
    _CachedHttpResponse cached,
  ) async {
    request.response.statusCode = cached.statusCode;
    request.response.headers.contentType = ContentType.json;
    request.response.write(cached.body);
    await request.response.close();
    if (logRequests) {
      // Query strings may contain short-lived signatures. Never print them.
      requestLogSink(
        '${request.method} ${request.uri.path} -> ${cached.statusCode}',
      );
    }
  }

  void _restoreState() {
    final file = stateFile;
    if (file == null || !file.existsSync()) return;
    final decoded = jsonDecode(file.readAsStringSync());
    if (decoded is! Map || decoded['schema_version'] != 1) {
      throw const FormatException('Unsupported mock state schema.');
    }
    final state = Map<String, dynamic>.from(decoded);
    if (state['acceptance_profile'] != acceptanceProfile?.id) {
      throw const FormatException('Mock state belongs to a different acceptance profile. Use a separate state file.');
    }
    _projectSequence = (state['project_sequence'] as num?)?.toInt() ?? 0;
    if (state['project_versions'] is Map) {
      for (final entry in (state['project_versions'] as Map).entries) {
        if (entry.value is int) _projectVersions[entry.key.toString()] = entry.value as int;
      }
    }
    if (state['batch_idempotent_parameters'] is Map) {
      for (final entry in (state['batch_idempotent_parameters'] as Map).entries) {
        _batchIdempotentParameters[entry.key.toString()] = entry.value.toString();
      }
    }
    _jobSequence = (state['job_sequence'] as num?)?.toInt() ?? 0;
    _currentCreatedProjectId = state['current_created_project_id']?.toString();
    _restoreMapOfMaps(state['created_projects'], _createdProjects);
    for (final entry in _createdProjects.entries) {
      final stored = entry.value['version'];
      final version = _projectVersions[entry.key] ?? (stored is int && stored >= 0 ? stored : 0);
      _projectVersions[entry.key] = version;
      entry.value['version'] = version;
    }
    _restoreMapOfMaps(state['jobs'], _jobs);
    _restoreMapOfMaps(state['import_workflows'], _importWorkflows);
    if (importAnalysisWorkflow) {
      for (final flow in _importWorkflows.values) {
        for (final id in [flow['import_job_id'], flow['analysis_job_id']]) {
          final job = _jobs[id];
          if (job != null && !const {'completed', 'cancelled', 'failed'}.contains(job['job_state'])) {
            job
              ..['job_state'] = 'failed'
              ..['error_code'] = 'backend_restarted'
              ..['available_actions'] = <String>[]
              ..['version'] = (job['version'] as int) + 1
              ..['updated_at'] = _clock().toUtc().toIso8601String();
            flow['dispatch_state'] = 'stopped';
          }
        }
      }
    }
    _restoreMapOfMaps(state['copy_jobs'], _copyJobsV1);
    // JSON restores List<dynamic>; copy state transitions use typed item/event
    // lists, so restore those runtime types before serving history or actions.
    for (final job in _copyJobsV1.values) {
      for (final field in const ['items', 'events']) {
        final rows = job[field];
        if (rows is List) job[field] = rows.whereType<Map>().map(Map<String, dynamic>.from).toList();
      }
    }
    _copyPairPolicy = state['copy_pair_policy']?.toString() ?? 'raw_only';
    _copyPreferencesVersion = (state['copy_preferences_version'] as num?)?.toInt() ?? 1;
    _restoreMapOfMaps(state['metadata_updates'], _metadataUpdates);
    _restoreMapOfMaps(state['archived_sessions'], _archivedSessions);
    final archivedItems = state['archived_session_items'];
    if (archivedItems is Map) {
      for (final entry in archivedItems.entries) {
        if (entry.value is List) _archivedSessionItems[entry.key.toString()] = (entry.value as List).whereType<Map>().map(Map<String, dynamic>.from).toList();
      }
    }
    final aliases = state['device_aliases'];
    if (aliases is Map) _aliases.addAll(aliases.map((key, value) => MapEntry(key.toString(), value.toString())));
    _demoSequence = (state['demo_sequence'] as num?)?.toInt() ?? 0;
    final follow = state['smart_follow'];
    if (follow is Map) {
      _smartFollowSessionId = follow['session_id']?.toString();
      _smartFollowJobId = follow['recognition_job_id']?.toString() ?? '';
      _smartFollowState = follow['state']?.toString() ?? 'created';
      _smartFollowVersion = (follow['state_version'] as num?)?.toInt() ?? 0;
      _smartFollowRecognized = (follow['recognized_count'] as num?)?.toInt() ?? 0;
      _smartFollowEligible = (follow['eligible_count'] as num?)?.toInt() ?? 0;
      _smartFollowCopied = (follow['copied_asset_count'] as num?)?.toInt() ?? 0;
      _smartFollowSealed = (follow['assigned_count'] as num?)?.toInt() ?? 0;
      _smartFollowFailed = (follow['failed_asset_count'] as num?)?.toInt() ?? 0;
      final children = state['smart_follow_children'];
      if (children is List) _smartFollowChildren.addAll(children.whereType<Map>().map(Map<String, dynamic>.from));
      _smartFollowChildSeq = _smartFollowChildren.length;
      _smartFollowEligibleSeqs.addAll(List.generate(_smartFollowEligible, (i) => i + 1));
    }

    final selections = state['copy_selections'];
    if (selections is Map) {
      for (final entry in selections.entries) {
        if (entry.value is List) _selectionAssets[entry.key.toString()] = (entry.value as List).map((item) => item.toString()).toList();
      }
    }
    final previews = state['preview_items'];
    if (previews is Map) {
      for (final entry in previews.entries) {
        if (entry.value is List) {
          _previewItemsByToken[entry.key.toString()] = (entry.value as List).whereType<Map>().map(Map<String, dynamic>.from).toList();
        }
      }
    }
    for (final entry in _jobs.entries) {
      if (entry.value['job_state'] == 'running' || entry.value['job_state'] == 'paused') {
        final total = (entry.value['total_count'] as num?)?.toInt() ?? 0;
        final done = (entry.value['finished_count'] as num?)?.toInt() ?? 0;
        _workflowElapsedMs[entry.key] = total == 0 ? 0 : (12000 * done ~/ total);
        _workflowLastTickAt[entry.key] = _clock();
      }
    }
    _restoreMapOfMaps(state['decisions'], _decisions);
    final history = state['history'];
    if (history is Map) {
      for (final entry in history.entries) {
        final items = entry.value;
        if (items is List) {
          _history[entry.key.toString()] = items.whereType<Map>().map(Map<String, dynamic>.from).toList();
        }
      }
    }
    final photoOverrides = state['photo_overrides'];
    if (photoOverrides is Map) {
      for (final entry in photoOverrides.entries) {
        final photo = _photosById[entry.key.toString()];
        final override = entry.value;
        if (photo != null && override is Map) {
          photo.addAll(Map<String, dynamic>.from(override));
        }
      }
    }
    final idempotentResponses = state['idempotent_responses'];
    if (idempotentResponses is Map) {
      for (final entry in idempotentResponses.entries) {
        final value = entry.value;
        if (value is Map && value['status_code'] is num && value['body'] is String) {
          _idempotentResponses[entry.key.toString()] = _CachedHttpResponse(
            (value['status_code'] as num).toInt(),
            value['body'] as String,
          );
        }
      }
    }
    final acceptance = state['acceptance_workflow'];
    if (acceptance is Map && _acceptanceWorkflow != null) {
      _acceptanceWorkflow.restore(acceptance);
      _syncAcceptanceCounters();
    }
  }

  void _restoreMapOfMaps(
    Object? source,
    Map<String, Map<String, dynamic>> target,
  ) {
    if (source is! Map) return;
    for (final entry in source.entries) {
      if (entry.value is Map) {
        target[entry.key.toString()] = Map<String, dynamic>.from(
          entry.value as Map,
        );
      }
    }
  }

  Future<void> _persistState() async {
    final file = stateFile;
    if (file == null) return;
    final snapshot = <String, dynamic>{
      'schema_version': 1,
      'acceptance_profile': acceptanceProfile?.id,
      if (_acceptanceWorkflow != null) 'acceptance_workflow': _acceptanceWorkflow.toJson(),
      'project_sequence': _projectSequence,
      'project_versions': _projectVersions,
      'batch_idempotent_parameters': _batchIdempotentParameters,
      'job_sequence': _jobSequence,
      'current_created_project_id': _currentCreatedProjectId,
      'created_projects': _createdProjects,
      'jobs': _jobs,
      'import_workflows': _importWorkflows,
      'copy_jobs': _copyJobsV1,
      'copy_pair_policy': _copyPairPolicy,
      'copy_preferences_version': _copyPreferencesVersion,
      'preview_items': _previewItemsByToken,
      'copy_selections': _selectionAssets,
      'metadata_updates': _metadataUpdates,
      'smart_follow': _smartFollowSnapshot(),
      'smart_follow_children': _smartFollowChildren,
      'archived_sessions': _archivedSessions,
      'archived_session_items': _archivedSessionItems,
      'device_aliases': _aliases,
      'demo_sequence': _demoSequence,
      'decisions': _decisions,
      'history': _history,
      'photo_overrides': {
        for (final photo in _photos)
          photo['file_id'].toString(): {
            'keep_state': photo['keep_state'],
            'user_tags': photo['user_tags'],
            'version': photo['version'],
            if (acceptanceProfile != null) 'analysis_state': photo['analysis_state'],
          },
      },
      'idempotent_responses': {
        for (final entry in _idempotentResponses.entries)
          if (!entry.key.contains('/api/v1/device/pair') && !entry.key.contains('/api/v1/pairing'))
            entry.key: {
              'status_code': entry.value.statusCode,
              'body': entry.value.body,
            },
      },
    };
    _stateWrite = _stateWrite.then((_) async {
      await file.parent.create(recursive: true);
      await file.writeAsString(jsonEncode(snapshot), flush: true);
    });
    await _stateWrite;
  }

  void _cors(HttpResponse response) {
    response.headers.set(HttpHeaders.accessControlAllowOriginHeader, '*');
    response.headers.set(HttpHeaders.accessControlAllowMethodsHeader, 'GET, POST, OPTIONS');
    response.headers.set(
      HttpHeaders.accessControlAllowHeadersHeader,
      'Content-Type, Authorization, X-Api-Version, X-Idempotency-Key, '
      'If-None-Match',
    );
    response.headers.set(
      HttpHeaders.accessControlExposeHeadersHeader,
      'ETag, Retry-After',
    );
  }
}

class _CachedHttpResponse {
  const _CachedHttpResponse(this.statusCode, this.body);

  final int statusCode;
  final String body;
}
