import 'dart:async';
import 'dart:convert';

import 'package:aves/bird_companion/core/network/reconnect_policy.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

enum EventConnectionState { disconnected, connecting, connected, reconnecting }

typedef EventChannelConnector =
    WebSocketChannel Function(
      Uri endpoint,
      Map<String, dynamic> headers,
    );

class DeviceEvent {
  const DeviceEvent({
    required this.type,
    required this.payload,
    required this.timestamp,
    this.eventId,
    this.connectionGeneration,
  });
  final String type;
  final Map<String, dynamic> payload;
  final DateTime timestamp;
  final String? eventId;
  final int? connectionGeneration;

  factory DeviceEvent.fromJson(Map<String, dynamic> json, {int? connectionGeneration}) => DeviceEvent(
    type: json['event_type']?.toString() ?? 'unknown',
    payload: json['payload'] is Map ? Map<String, dynamic>.from(json['payload'] as Map) : json,
    timestamp: DateTime.tryParse(json['timestamp']?.toString() ?? '') ?? DateTime.now(),
    eventId: json['event_id']?.toString(),
    connectionGeneration: connectionGeneration,
  );
}

class EventClient {
  EventClient({
    ReconnectPolicy? reconnectPolicy,
    EventChannelConnector? connector,
    // 僵尸连接探活：默认无 ping 时 Wi-Fi 抖动/省电断 TCP 后双方都不知情，
    // App 侧 WS 状态一直显示 connected，任务事件流静默死亡且 REST 轮询被
    // 抑制（_configurePolling），任务进度会冻结——2026-11-18 演示反馈。
    // 20s ping 让半开连接在两个周期内暴露，走既有重连与 REST 恢复链路。
    this.pingInterval = const Duration(seconds: 20),
  }) : _reconnectPolicy = reconnectPolicy ?? const ReconnectPolicy(),
       _connector =
           connector ??
           ((endpoint, headers) => IOWebSocketChannel.connect(
             endpoint,
             headers: headers,
             connectTimeout: const Duration(seconds: 5),
             pingInterval: pingInterval,
           ));

  final Duration pingInterval;
  void Function(Map<String, dynamic>)? diagnostic;
  void _record(String event, [Map<String, dynamic> fields = const {}]) {
    try {
      diagnostic?.call({'event': event, 'ws_generation': _connectionGeneration, 'ws_state': _currentState.name, ...fields});
    } catch (_) {}
  }

  final ReconnectPolicy _reconnectPolicy;
  final EventChannelConnector _connector;
  static const _closeTimeout = Duration(seconds: 2);

  final _events = StreamController<DeviceEvent>.broadcast();
  final _connectionStates = StreamController<EventConnectionState>.broadcast();
  final _authenticationFailures = StreamController<int>.broadcast();
  StreamSubscription<dynamic>? _subscription;
  WebSocketChannel? _channel;
  Completer<void>? _channelDone;
  final Map<WebSocketChannel, Future<void>> _closingChannels = Map.identity();
  Uri? _endpoint;
  String? _accessToken;
  String _apiVersion = 'v1';
  Timer? _retryTimer;
  bool _manualDisconnect = false;
  bool _authenticationBlocked = false;
  int _attempt = 0;
  int _connectionGeneration = 0;
  EventConnectionState _currentState = EventConnectionState.disconnected;

  Stream<DeviceEvent> get events => _events.stream;
  Stream<EventConnectionState> get connectionStates => _connectionStates.stream;
  Stream<int> get authenticationFailures => _authenticationFailures.stream;
  EventConnectionState get currentState => _currentState;
  bool isFromCurrentConnection(DeviceEvent event) => event.connectionGeneration == _connectionGeneration;

  void _emitState(EventConnectionState value) {
    if (_currentState == value) return;
    _currentState = value;
    _record('websocket_state_changed');
    _connectionStates.add(value);
  }

  Future<void> connect(
    Uri uri, {
    required String accessToken,
    String apiVersion = 'v1',
  }) async {
    final generation = ++_connectionGeneration;
    _endpoint = uri;
    _accessToken = accessToken;
    _apiVersion = apiVersion;
    _manualDisconnect = false;
    _authenticationBlocked = false;
    _retryTimer?.cancel();
    await _open(isReconnect: false, generation: generation);
  }

  Future<void> _open({
    required bool isReconnect,
    required int generation,
  }) async {
    final endpoint = _endpoint;
    final accessToken = _accessToken;
    if (generation != _connectionGeneration || endpoint == null || accessToken == null || _manualDisconnect || _authenticationBlocked) return;
    _emitState(isReconnect ? EventConnectionState.reconnecting : EventConnectionState.connecting);
    await _closeActiveChannel();
    if (generation != _connectionGeneration || _manualDisconnect || _authenticationBlocked) return;
    try {
      final channel = _connector(endpoint, {
        'Authorization': 'Bearer $accessToken',
        'X-Api-Version': _apiVersion,
      });
      _channel = channel;
      await channel.ready.timeout(const Duration(seconds: 5));
      if (generation != _connectionGeneration || !identical(channel, _channel) || _manualDisconnect || _authenticationBlocked) {
        await _closeChannel(channel);
        return;
      }
      _attempt = 0;
      _emitState(EventConnectionState.connected);
      final channelDone = Completer<void>();
      _channelDone = channelDone;
      _subscription = channel.stream.listen(
        (message) {
          if (generation == _connectionGeneration && identical(channel, _channel)) {
            _onMessage(message);
          }
        },
        onError: (error, _) => _handleFailure(error, channel, generation),
        onDone: () {
          if (!channelDone.isCompleted) channelDone.complete();
          _handleClosed(channel, generation);
        },
        cancelOnError: false,
      );
    } catch (error) {
      if (generation != _connectionGeneration || _manualDisconnect) return;
      _record('websocket_connect_failed', {'error_class': error.runtimeType.toString(), 'error_code': 'ws_connect_failed'});
      final statusCode = _authenticationStatus(error);
      if (statusCode != null) {
        _blockForAuthentication(statusCode, generation);
        return;
      }
      _scheduleReconnect(generation);
    }
  }

  void _handleFailure(
    Object error,
    WebSocketChannel channel,
    int generation,
  ) {
    if (generation != _connectionGeneration || !identical(channel, _channel)) return;
    _record('websocket_failed', {'error_class': error.runtimeType.toString(), 'error_code': 'ws_stream_failed'});
    final statusCode = _authenticationStatus(error);
    if (statusCode != null) {
      _blockForAuthentication(statusCode, generation);
    } else {
      _scheduleReconnect(generation);
    }
  }

  void _handleClosed(WebSocketChannel channel, int generation) {
    if (generation != _connectionGeneration || !identical(channel, _channel)) return;
    final closeCode = channel.closeCode;
    _record('websocket_closed', {'close_code': closeCode});
    if (closeCode == 4401 || closeCode == 4403) {
      _blockForAuthentication(closeCode == 4401 ? 401 : 403, generation);
    } else {
      _scheduleReconnect(generation);
    }
  }

  int? _authenticationStatus(Object error) {
    final value = error.toString().toLowerCase();
    if (RegExp(r'(status(?: code)?[: ]+|http[/ ]).*401').hasMatch(value)) {
      return 401;
    }
    if (RegExp(r'(status(?: code)?[: ]+|http[/ ]).*403').hasMatch(value)) {
      return 403;
    }
    return null;
  }

  void _blockForAuthentication(int statusCode, int generation) {
    if (generation != _connectionGeneration) return;
    _authenticationBlocked = true;
    _retryTimer?.cancel();
    final channel = _channel;
    final subscription = _subscription;
    final channelDone = _channelDone;
    _channel = null;
    _subscription = null;
    _channelDone = null;
    unawaited(
      _closeChannel(
        channel,
        subscription: subscription,
        channelDone: channelDone?.future,
      ),
    );
    _emitState(EventConnectionState.disconnected);
    _authenticationFailures.add(statusCode);
  }

  void _onMessage(dynamic message) {
    try {
      final decoded = jsonDecode(message.toString());
      if (decoded is Map) _events.add(DeviceEvent.fromJson(Map<String, dynamic>.from(decoded), connectionGeneration: _connectionGeneration));
    } catch (_) {
      // 忽略非 JSON 心跳/未知事件；最终协议可在 DTO 层适配。
    }
  }

  void _scheduleReconnect(int generation) {
    if (generation != _connectionGeneration || _manualDisconnect || _endpoint == null) return;
    // A broken socket can report both an error and completion. Keep the first
    // pending retry instead of consuming the budget and delaying it twice.
    if (_retryTimer?.isActive == true) {
      _record('websocket_retry_coalesced', {'attempt': _attempt});
      return;
    }
    if (_attempt >= _reconnectPolicy.maxAttempts) {
      _emitState(EventConnectionState.disconnected);
      return;
    }
    final delay = _reconnectPolicy.delayFor(_attempt++);
    _record('websocket_retry_wait', {'attempt': _attempt, 'retry_delay_ms': delay.inMilliseconds});
    _emitState(EventConnectionState.reconnecting);
    _retryTimer?.cancel();
    _retryTimer = Timer(
      delay,
      () => _open(isReconnect: true, generation: generation),
    );
  }

  Future<void> disconnect() async {
    _connectionGeneration++;
    _manualDisconnect = true;
    _authenticationBlocked = false;
    _retryTimer?.cancel();
    await _closeActiveChannel();
    _accessToken = null;
    _emitState(EventConnectionState.disconnected);
  }

  Future<void> _closeActiveChannel() {
    final channel = _channel;
    final subscription = _subscription;
    final channelDone = _channelDone;
    _channel = null;
    _subscription = null;
    _channelDone = null;
    return _closeChannel(
      channel,
      subscription: subscription,
      channelDone: channelDone?.future,
    );
  }

  Future<void> _closeChannel(
    WebSocketChannel? channel, {
    StreamSubscription<dynamic>? subscription,
    Future<void>? channelDone,
  }) {
    if (channel == null) return _cancelSubscription(subscription);
    final closing = _closingChannels[channel];
    if (closing != null) return closing;
    final future = _performClose(
      channel,
      subscription: subscription,
      channelDone: channelDone,
    );
    _closingChannels[channel] = future;
    return future.whenComplete(() => _closingChannels.remove(channel));
  }

  Future<void> _performClose(
    WebSocketChannel channel, {
    StreamSubscription<dynamic>? subscription,
    Future<void>? channelDone,
  }) async {
    var readSubscription = subscription;
    var done = channelDone;
    if (readSubscription == null || done == null) {
      final completer = Completer<void>();
      readSubscription = channel.stream.listen(
        (_) {},
        onError: (_, _) {},
        onDone: () {
          if (!completer.isCompleted) completer.complete();
        },
        cancelOnError: false,
      );
      done = completer.future;
    }
    try {
      // Keep the read subscription alive until the peer acknowledges our
      // close frame. Cancelling it first can strand the server-side socket.
      await channel.sink.close(1000, 'client session closed').timeout(_closeTimeout);
    } catch (_) {
      // A channel that already failed still needs its subscription released.
    }
    try {
      await done.timeout(_closeTimeout);
    } catch (_) {
      // Do not block a replacement session forever when a peer is gone. The
      // final subscription cancellation is the transport's forced fallback.
    }
    await _cancelSubscription(readSubscription);
  }

  Future<void> _cancelSubscription(
    StreamSubscription<dynamic>? subscription,
  ) async {
    try {
      await subscription?.cancel();
    } catch (_) {
      // Cleanup remains best effort after a stream failure.
    }
  }

  Future<void> dispose() async {
    await disconnect();
    await Future.wait(
      _closingChannels.values.toList(growable: false),
    );
    await _events.close();
    await _connectionStates.close();
    await _authenticationFailures.close();
  }
}
