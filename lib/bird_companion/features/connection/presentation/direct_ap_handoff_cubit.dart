import 'dart:async';
import 'dart:io';

import 'package:aves/bird_companion/core/network/api_exception.dart';
import 'package:aves/bird_companion/core/storage/diagnostic_storage.dart';
import 'package:aves/bird_companion/features/connection/data/connection_api.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_repository.dart';
import 'package:dio/dio.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import '../domain/request_id_factory.dart';

enum DirectApHandoffPhase { idle, waitingForPhoneApJoin, joiningPhoneAp, verifyingDirectApHttp, directApConnected, directApJoinTimeout, failure }

final class PendingDirectAp {
  const PendingDirectAp({required this.deviceId, required this.baseUri, required this.operationId, this.ssid, this.networkMode = ProvisioningNetworkMode.directAp, this.attemptId});
  final String deviceId;
  final Uri baseUri;
  final String operationId;
  final String? ssid;
  final ProvisioningNetworkMode networkMode;
  final String? attemptId;
  bool get isSta => networkMode == ProvisioningNetworkMode.infrastructureSta;
  ProvisioningCompletion get completion => ProvisioningCompletion(deviceId: deviceId, baseUri: baseUri, networkMode: networkMode);
  // Persist public endpoint metadata only. STA SSIDs and all credentials are excluded.
  Map<String, dynamic> toJson() => {'device_id': deviceId, 'base_uri': baseUri.toString(), 'operation_id': operationId, 'ssid': isSta ? null : ssid, 'network_mode': networkMode.wireValue, 'attempt_id': attemptId};
  factory PendingDirectAp.fromJson(Map json) {
    final uri = Uri.parse(json['base_uri'] as String);
    final id = json['device_id'] as String;
    if (!RegExp(r'^bbx-[0-9a-f]{32}$').hasMatch(id) || !{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment) {
      throw const FormatException('Invalid direct AP endpoint');
    }
    final mode = ProvisioningNetworkModeWireValue.parse(json['network_mode'] as String? ?? 'direct_ap');
    if (mode == ProvisioningNetworkMode.none) throw const FormatException('No active network');
    return PendingDirectAp(deviceId: id, baseUri: uri, operationId: json['operation_id'] as String, ssid: json['ssid'] as String?, networkMode: mode, attemptId: json['attempt_id'] as String?);
  }
}

final class DirectApHandoffState {
  const DirectApHandoffState({this.phase = DirectApHandoffPhase.idle, this.pending, this.attempt = 0, this.remainingSeconds = 90, this.message, this.firstError, this.lastError, this.networkStage});
  final DirectApHandoffPhase phase;
  final PendingDirectAp? pending;
  final int attempt, remainingSeconds;
  final String? message;
  final String? firstError;
  final String? lastError;
  final PhoneNetworkStage? networkStage;
  bool get active => pending != null && phase != DirectApHandoffPhase.idle;
  bool get canContinue => phase != DirectApHandoffPhase.failure || lastError == 'ProvisioningCredentialSaveException';
}

/// One cancellable network handoff (legacy name kept for persisted AP compatibility).
/// STA and AP share identity/authentication checks; neither reissues a BLE command.
final class DirectApHandoffCubit extends Cubit<DirectApHandoffState> {
  DirectApHandoffCubit({
    required this.store,
    required this.verify,
    this.prepareNetwork,
    this.prepareManualNetwork,
    this.onCancel,
    this.activeChanged,
    this.onBegin,
    this.isIntentCurrent,
    this.onVerificationStopped,
    this.window = const Duration(seconds: 90),
    this.retryUnit = const Duration(seconds: 1),
    this.diagnostic,
    Stream<DirectApNetworkProgress>? networkProgress,
  }) : super(const DirectApHandoffState()) {
    _networkProgress = networkProgress?.listen((progress) {
      if (isClosed || progress.attemptId != state.pending?.attemptId || state.phase != DirectApHandoffPhase.joiningPhoneAp) return;
      _networkStage = progress.stage;
      _emit(state.phase);
    });
  }
  StreamSubscription<DirectApNetworkProgress>? _networkProgress;
  PhoneNetworkStage? _networkStage;
  static const pendingKey = 'connection:pending-direct-ap:v1';
  final DiagnosticStorage store;
  final Future<void> Function(PendingDirectAp, CancelToken) verify;
  final Future<void> Function(PendingDirectAp, CancelToken)? prepareNetwork;
  final Future<void> Function(PendingDirectAp, CancelToken)? prepareManualNetwork;
  bool _manualRescue = false;
  bool get canUseManualRescue => prepareManualNetwork != null && state.pending?.isSta == false;
  bool get manualRescue => _manualRescue;

  Future<void> continueAfterManualJoin() {
    if (!canUseManualRescue || !{DirectApHandoffPhase.failure, DirectApHandoffPhase.directApJoinTimeout}.contains(state.phase)) return Future<void>.value();
    _manualRescue = true;
    return continueVerification();
  }

  final Future<void> Function(String deviceId)? onCancel;
  final void Function(bool active)? activeChanged;
  final bool Function(PendingDirectAp pending, bool restored)? onBegin;
  final bool Function(PendingDirectAp pending)? isIntentCurrent;
  final void Function(String? message)? onVerificationStopped;
  final void Function(Map<String, dynamic>)? diagnostic;
  final Duration window, retryUnit;
  CancelToken? _cancel;
  Timer? _deadlineTimer, _countdown;
  Timer? _retryTimer;
  Completer<void>? _wake;
  Future<void>? _running;
  int _generation = 0;
  bool _backgrounded = false;
  bool _initialized = false;
  Future<void> _writes = Future<void>.value();
  static final _storageWrites = Expando<Future<void>>();

  Future<void> _persist(Future<void> Function() operation) {
    final previous = _storageWrites[store] ?? Future<void>.value();
    _writes = previous.catchError((Object _) {}).then((_) => operation());
    _storageWrites[store] = _writes;
    return _writes;
  }

  void _log(String type, [Map<String, dynamic> extra = const {}]) {
    diagnostic?.call({'event': type, 'phase': state.phase.name, 'occurred_at': DateTime.now().toUtc().toIso8601String(), ...?state.pending?.toJson(), 'attempt': state.attempt, ...extra});
  }

  Future<bool> restore() async {
    final raw = store.read<Map>(pendingKey);
    if (raw == null) return false;
    try {
      await begin(PendingDirectAp.fromJson(raw), restored: true);
      return state.active;
    } on FormatException {
      await store.remove(pendingKey);
      return false;
    } on TypeError {
      await store.remove(pendingKey);
      return false;
    }
  }

  Future<void> begin(PendingDirectAp pending, {bool restored = false}) async {
    if (isClosed || state.active) return;
    PendingDirectAp.fromJson(pending.toJson());
    if (pending.attemptId == null) {
      pending = PendingDirectAp(deviceId: pending.deviceId, baseUri: pending.baseUri, operationId: pending.operationId, ssid: pending.ssid, networkMode: pending.networkMode, attemptId: SecureRequestIdFactory().create());
    }
    if (onBegin?.call(pending, restored) == false) return;
    _manualRescue = false;
    _networkStage = null;
    final generation = ++_generation;
    _initialized = false;
    activeChanged?.call(true);
    emit(DirectApHandoffState(phase: DirectApHandoffPhase.waitingForPhoneApJoin, pending: pending));
    _log(restored ? 'direct_ap_pending_restored' : 'direct_ap_ready');
    try {
      await _persist(() => store.write(pendingKey, pending.toJson()));
      if (isClosed || generation != _generation) return;
      _initialized = true;
      unawaited(continueVerification());
    } catch (_) {
      if (!isClosed && generation == _generation) _emit(DirectApHandoffPhase.failure, message: '无法保存待完成连接，请返回后重试。');
    }
  }

  Future<void> continueVerification() {
    if (isClosed || !_initialized || !state.active || state.phase == DirectApHandoffPhase.directApConnected || (!state.canContinue && !_manualRescue)) return Future<void>.value();
    if (isIntentCurrent?.call(state.pending!) == false) return Future<void>.value();
    if (_running != null) {
      _wakeRetry();
      return _running!;
    }
    final generation = _generation;
    final future = _run(generation);
    _running = future;
    unawaited(
      future.whenComplete(() {
        if (identical(_running, future)) _running = null;
      }),
    );
    return future;
  }

  void lifecycleChanged({required bool resumed}) {
    _backgrounded = !resumed;
    if (!state.active) return;
    _log(resumed ? 'direct_ap_app_resumed' : 'direct_ap_app_backgrounded');
    if (resumed && _automaticContinuationAllowed) unawaited(continueVerification());
  }

  void networkChanged() {
    if (state.active) {
      _log('direct_ap_network_changed');
      if (_automaticContinuationAllowed) unawaited(continueVerification());
    }
  }

  bool get _automaticContinuationAllowed => state.phase == DirectApHandoffPhase.waitingForPhoneApJoin || state.phase == DirectApHandoffPhase.joiningPhoneAp || state.phase == DirectApHandoffPhase.verifyingDirectApHttp;

  Future<void> _run(int generation) async {
    final pending = state.pending!;
    final stopwatch = Stopwatch()..start();
    final token = CancelToken();
    _cancel = token;
    _networkStage = null;
    _emit(DirectApHandoffPhase.waitingForPhoneApJoin, remaining: window.inSeconds);
    final deadline = Timer(window, () {
      token.cancel('Direct AP join deadline');
      _wakeRetry();
    });
    _deadlineTimer = deadline;
    final countdown = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!isClosed && generation == _generation) _emit(state.phase, remaining: ((window - stopwatch.elapsed).inMilliseconds / 1000).ceil().clamp(0, window.inSeconds));
    });
    _countdown = countdown;
    var networkPrepared = false;
    final networkPreparation = _manualRescue ? prepareManualNetwork : prepareNetwork;
    try {
      while (!isClosed && generation == _generation && !token.isCancelled && stopwatch.elapsed < window && isIntentCurrent?.call(pending) != false) {
        if (_backgrounded) {
          await _wait(retryUnit);
          continue;
        }
        try {
          if (!networkPrepared && networkPreparation != null) {
            if (!pending.isSta) _emit(_manualRescue ? DirectApHandoffPhase.verifyingDirectApHttp : DirectApHandoffPhase.joiningPhoneAp);
            _log(
              _manualRescue
                  ? 'direct_ap_manual_rescue_requested'
                  : pending.isSta
                  ? 'sta_network_prepare'
                  : 'direct_ap_system_join_attempt',
            );
            await Future.any<void>([networkPreparation(pending, token), token.whenCancel.then<void>((error) => throw error)]);
            if (isClosed || generation != _generation || token.isCancelled || isIntentCurrent?.call(pending) == false) return;
            networkPrepared = true;
          }
          _emit(DirectApHandoffPhase.verifyingDirectApHttp, attempt: state.attempt + 1);
          _log('direct_ap_http_attempt');
          await Future.any<void>([verify(pending, token), token.whenCancel.then<void>((error) => throw error)]);
          if (isClosed || generation != _generation || isIntentCurrent?.call(pending) == false) return;
          if (token.isCancelled) throw token.cancelError!;
          // Verification has committed. Local cleanup has its own outcome and
          // must never turn an authenticated connection into a join timeout.
          deadline.cancel();
          countdown.cancel();
          activeChanged?.call(false);
          _emit(DirectApHandoffPhase.directApConnected);
          _log('direct_ap_http_verified', {'device_id_verified': true, 'connection_path': _manualRescue ? 'manual_rescue' : 'automatic'});
          unawaited(_clearPending(pending));
          return;
        } catch (error, stack) {
          if (isClosed || generation != _generation || isIntentCurrent?.call(pending) == false) return;
          if (token.isCancelled) break;
          final transient = isTransientDirectApError(error);
          final classification = directApErrorKind(error);
          _log('direct_ap_http_error', {
            'classification': classification,
            'error_class': error.runtimeType.toString(),
            'error_code': classification,
            'stack_frames': stack.toString().split('\n').take(8).map((frame) => frame.replaceAll(RegExp(r'\?.*'), '[redacted]')).join('\n'),
            'transient': transient,
            'first_error': state.firstError ?? classification,
          });
          if (!transient) {
            _emit(DirectApHandoffPhase.failure, remaining: 0, message: directApErrorMessage(error), firstError: classification);
            return;
          }
          _emit(DirectApHandoffPhase.waitingForPhoneApJoin, message: pending.isSta ? '等待盒子与手机处于同一 Wi-Fi，连接恢复后会继续验证。' : '正在等待盒子业务响应，会在当前连接上继续验证。', firstError: classification);
          _log('direct_ap_waiting_for_phone');
        }
        await _wait(retryUnit * state.attempt.clamp(1, 3));
      }
      if (!isClosed && generation == _generation && isIntentCurrent?.call(pending) != false) {
        _emit(DirectApHandoffPhase.directApJoinTimeout, remaining: 0, message: pending.isSta ? '验证暂未完成。请确认手机与盒子连接同一 Wi-Fi，然后继续验证，无需重新配网。' : '等待手机连接热点超时，可连接后继续验证，无需重新配对。');
        _log('direct_ap_join_timeout', {'timeout_ms': window.inMilliseconds, 'final_trigger': 'handoff_deadline'});
      }
    } finally {
      deadline.cancel();
      countdown.cancel();
      if (generation == _generation) _wakeRetry();
      if (identical(_cancel, token)) _cancel = null;
    }
  }

  Future<void> _clearPending(PendingDirectAp pending) async {
    try {
      await _persist(() async {
        final raw = store.read<Map>(pendingKey);
        if (raw?['attempt_id'] == pending.attemptId) await store.remove(pendingKey);
      });
    } catch (_) {
      _log('direct_ap_pending_clear_failed');
    }
  }

  Future<void> _wait(Duration duration) {
    _wakeRetry();
    final wake = Completer<void>();
    _wake = wake;
    _retryTimer = Timer(duration, _wakeRetry);
    return wake.future;
  }

  void _wakeRetry() {
    _retryTimer?.cancel();
    final wake = _wake;
    _wake = null;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  void _emit(DirectApHandoffPhase phase, {int? attempt, int? remaining, String? message, String? firstError}) {
    emit(
      DirectApHandoffState(
        phase: phase,
        pending: state.pending,
        attempt: attempt ?? state.attempt,
        remainingSeconds: remaining ?? state.remainingSeconds,
        message: message,
        firstError: state.firstError ?? firstError,
        lastError: firstError ?? state.lastError,
        networkStage: _networkStage,
      ),
    );
    if (phase == DirectApHandoffPhase.failure || phase == DirectApHandoffPhase.directApJoinTimeout) onVerificationStopped?.call(message);
  }

  Future<void> cancel() async {
    final pending = state.pending;
    ++_generation;
    _cancel?.cancel('User left direct AP connection');
    _running = null;
    _deadlineTimer?.cancel();
    _countdown?.cancel();
    _wakeRetry();
    _log('direct_ap_cancelled');
    _initialized = false;
    emit(const DirectApHandoffState());
    try {
      if (pending != null) await _clearPending(pending);
      if (pending != null && isIntentCurrent?.call(pending) != false) await onCancel?.call(pending.deviceId);
    } finally {
      activeChanged?.call(false);
    }
  }

  @override
  Future<void> close() async {
    ++_generation;
    _cancel?.cancel('Direct AP view disposed');
    _deadlineTimer?.cancel();
    _countdown?.cancel();
    _wakeRetry();
    // Process/view disposal keeps pending metadata for a verified cold restore.
    await _writes.catchError((Object _) {});
    activeChanged?.call(false);
    await _networkProgress?.cancel();
    return super.close();
  }
}

bool isTransientDirectApError(Object error) {
  if (error is TimeoutException || error is SocketException) return true;
  if (error is ApiException) return error.statusCode == null && error.cause is DioException && isTransientDirectApError(error.cause!);
  if (error is DioException) {
    return switch (error.type) {
      DioExceptionType.connectionError || DioExceptionType.connectionTimeout || DioExceptionType.receiveTimeout || DioExceptionType.sendTimeout => true,
      DioExceptionType.unknown => error.error is SocketException,
      _ => false,
    };
  }
  return false;
}

String directApErrorKind(Object error) {
  if (error is ProvisioningException && error.code == ProvisioningErrorCode.networkSwitchFailed && error.diagnosticMessage == 'wifi_request_timeout') return 'wifi_request_timeout';
  if (error is ApiException && error.statusCode != null) return 'http_${error.statusCode}';
  if (error is ProvisioningException) return error.code.name;
  if (error is PairingRequiredException) return 'authorization_required';
  if (error is DioException) return error.type.name;
  return error.runtimeType.toString();
}

String directApErrorMessage(Object error) {
  if (error is DirectApConfigurationUnavailable) return '当前盒子热点配置不可用，请返回连接方式重新取得配置。';
  if (error is ProvisioningException && error.code == ProvisioningErrorCode.deviceIdMismatch) return '设备身份不一致，已停止连接。';
  if (error is ProvisioningCredentialSaveException) return '授权已取得，但手机保存失败。可以继续验证以重试保存，不会再次兑换授权。';
  if (error is ProvisioningException) {
    switch (error.code) {
      case ProvisioningErrorCode.userCancelledWifiDialog:
        return '已取消本次系统连接。自动重试已停止，可返回连接方式重试。';
      case ProvisioningErrorCode.networkSwitchFailed:
        if (error.diagnosticMessage == 'wifi_request_timeout') return '系统连接请求已超时，自动入网已停止。请返回重试；若系统列表没有盒子热点，可使用故障备用连接并回到 App 验证。';
        return '手机与盒子热点的连接未建立。可能是系统未批准、热点不可见或请求超时，请检查后重试。';
      case ProvisioningErrorCode.systemWifiJoinDenied:
        return '手机与盒子热点的连接未建立。可能是系统未批准、热点不可见或请求超时，请检查后重试。';
      case ProvisioningErrorCode.localNetworkPermissionDenied:
        return '缺少连接本地 Wi-Fi 所需权限，请授权后返回重试。';
      case ProvisioningErrorCode.localNetworkPermissionMisconfigured:
        return '当前安装包缺少自动连接热点所需的系统权限，请更新 App。';
      case ProvisioningErrorCode.wifiSecurityUnsupported:
        return '当前手机不支持盒子热点的安全类型，请检查设备配置。';
      case ProvisioningErrorCode.authorizationRequired:
        return '盒子可达，但手机尚未取得有效授权。请返回连接方式完成验证码授权。';
      case ProvisioningErrorCode.pairingSessionExpired:
        return '盒子可达，但配对授权已过期。请返回连接方式重新授权。';
      case ProvisioningErrorCode.pairingSessionUsed:
        return '盒子可达，但本次配对授权已经使用。请返回连接方式重新授权。';
      case ProvisioningErrorCode.pairingSessionInvalid:
        return '盒子可达，但配对授权不匹配。请返回连接方式重新授权。';
      default:
        break;
    }
  }
  if (error is PairingRequiredException ||
      error is ProvisioningException &&
          {ProvisioningErrorCode.authorizationRequired, ProvisioningErrorCode.pairingSessionExpired, ProvisioningErrorCode.pairingSessionUsed, ProvisioningErrorCode.pairingSessionInvalid}.contains(error.code) ||
      error is ApiException && {401, 403}.contains(error.statusCode)) {
    return '盒子可达，但当前授权已失效。请返回连接方式重新安全授权，无需重新启动热点。';
  }
  return '盒子验证未通过，已停止自动重试。请查看连接诊断或返回。';
}
