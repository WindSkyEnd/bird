import 'dart:async';

import 'package:aves/bird_companion/features/connection/domain/provisioning_error.dart';
import 'package:aves/bird_companion/features/connection/domain/provisioning_models.dart';
import 'package:flutter/services.dart';

enum WifiJoinOutcome { joined, userCancelled, deniedNoInternet, systemDenied, unavailable, failed }

final class BirdBoxWifiNetwork {
  const BirdBoxWifiNetwork({required this.handle, required this.ssid});
  final String handle;
  final String ssid;

  @override
  String toString() => 'BirdBoxWifiNetwork(handle: <opaque>, ssid: $ssid)';
}

final class WifiJoinResult {
  const WifiJoinResult({required this.outcome, this.network, this.errorCode});
  final WifiJoinOutcome outcome;
  final BirdBoxWifiNetwork? network;
  final String? errorCode;

  bool get joined => outcome == WifiJoinOutcome.joined && network != null;
}

final class WifiNetworkLoss {
  const WifiNetworkLoss({required this.handle, required this.ssid, required this.reason});

  final String handle;
  final String ssid;
  final String reason;

  @override
  String toString() => 'WifiNetworkLoss(handle: <opaque>, ssid: <redacted>, reason: $reason)';
}

abstract interface class BirdBoxWifiPlatform {
  Stream<WifiNetworkLoss> get networkLosses;
  Future<bool> ensurePermissions();
  Future<WifiJoinResult> joinDirectAp({required String ssid, required String passphrase, WifiSecurity security = WifiSecurity.wpa2Personal, String? attemptId});
  Future<void> bindProcessToNetwork(BirdBoxWifiNetwork network);
  Future<void> releaseNetwork({String reason = 'user_cancelled'});
  BirdBoxWifiNetwork? get boundNetwork;
  Future<void> dispose();
}

/// App-only observations. Reuse acquires a monitor for an already associated
/// exact SSID, never opens a system selector or claims business readiness.
abstract interface class BirdBoxWifiRecoveryPlatform {
  Future<BirdBoxWifiNetwork?> reuseCurrentNetwork({required String ssid, required String attemptId});
  Stream<Map<String, dynamic>> get requestDiagnostics;
}

final class MethodChannelBirdBoxWifiPlatform implements BirdBoxWifiPlatform, BirdBoxWifiRecoveryPlatform {
  factory MethodChannelBirdBoxWifiPlatform({
    MethodChannel channel = const MethodChannel(
      'bird_companion/birdbox_wifi/methods',
    ),
    Stream<Object?>? networkEvents,
  }) {
    final platform = MethodChannelBirdBoxWifiPlatform._(channel);
    platform._networkEventSubscription = (networkEvents ?? const EventChannel('bird_companion/birdbox_wifi/network_events').receiveBroadcastStream()).listen(
      platform._handleNetworkEvent,
      onError: platform._networkLosses.addError,
    );
    return platform;
  }

  MethodChannelBirdBoxWifiPlatform._(this._channel);

  final MethodChannel _channel;
  final StreamController<WifiNetworkLoss> _networkLosses = StreamController<WifiNetworkLoss>.broadcast(sync: true);
  final _requestDiagnostics = StreamController<Map<String, dynamic>>.broadcast();
  @override
  Stream<Map<String, dynamic>> get requestDiagnostics => _requestDiagnostics.stream;
  late final StreamSubscription<Object?> _networkEventSubscription;
  BirdBoxWifiNetwork? _boundNetwork;
  bool _disposed = false;

  @override
  Stream<WifiNetworkLoss> get networkLosses => _networkLosses.stream;

  @override
  BirdBoxWifiNetwork? get boundNetwork => _boundNetwork;

  @override
  Future<bool> ensurePermissions() async => (await _invoke<bool>('ensurePermissions')) ?? false;

  @override
  Future<WifiJoinResult> joinDirectAp({
    required String ssid,
    required String passphrase,
    WifiSecurity security = WifiSecurity.wpa2Personal,
    String? attemptId,
  }) async {
    final raw = await _invoke<Map<Object?, Object?>>('joinDirectAp', {
      'ssid': ssid,
      'passphrase': passphrase,
      'security': security.wireValue,
      'attemptId': ?attemptId,
    });
    if (raw == null) {
      throw const ProvisioningException(
        code: ProvisioningErrorCode.systemWifiJoinDenied,
        retryable: true,
      );
    }
    final outcome = switch (raw['outcome']) {
      'joined' => WifiJoinOutcome.joined,
      'user_cancelled' => WifiJoinOutcome.userCancelled,
      'denied_no_internet' => WifiJoinOutcome.deniedNoInternet,
      'system_denied' => WifiJoinOutcome.systemDenied,
      'unavailable' => WifiJoinOutcome.unavailable,
      _ => WifiJoinOutcome.failed,
    };
    final handle = raw['handle'];
    final returnedSsid = raw['ssid'];
    final errorCode = raw['errorCode'];
    if (errorCode != null && errorCode is! String) {
      throw const ProvisioningProtocolException('wifi_join.errorCode', 'must be a string or null');
    }
    final network = outcome == WifiJoinOutcome.joined && handle is String && handle.isNotEmpty && returnedSsid is String ? BirdBoxWifiNetwork(handle: handle, ssid: returnedSsid) : null;
    if (outcome == WifiJoinOutcome.joined && network == null) {
      throw const ProvisioningProtocolException('wifi_join', 'joined outcome requires an opaque handle and SSID');
    }
    return WifiJoinResult(
      outcome: outcome,
      network: network,
      errorCode: errorCode as String?,
    );
  }

  @override
  Future<BirdBoxWifiNetwork?> reuseCurrentNetwork({required String ssid, required String attemptId}) async {
    final raw = await _invoke<Map<Object?, Object?>>('reuseCurrentNetwork', {'ssid': ssid, 'attemptId': attemptId});
    if (raw == null) return null;
    if (raw['handle'] is! String || (raw['handle'] as String).isEmpty || raw['ssid'] != ssid) {
      throw const ProvisioningProtocolException('wifi_current_network', 'requires an exact SSID and opaque handle');
    }
    return BirdBoxWifiNetwork(handle: raw['handle'] as String, ssid: ssid);
  }

  @override
  Future<void> bindProcessToNetwork(BirdBoxWifiNetwork network) async {
    await _invoke<void>('bindProcessToNetwork', {'handle': network.handle});
    _boundNetwork = network;
  }

  @override
  Future<void> releaseNetwork({String reason = 'user_cancelled'}) async {
    await _invoke<void>('releaseNetwork', {'reason': reason});
    _boundNetwork = null;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    try {
      await _invoke<void>('dispose');
    } finally {
      _boundNetwork = null;
      await _networkEventSubscription.cancel();
      await _networkLosses.close();
      await _requestDiagnostics.close();
    }
  }

  void _handleNetworkEvent(Object? raw) {
    try {
      if (raw is! Map) {
        throw const ProvisioningProtocolException('wifi_network_event', 'must be a map');
      }
      final event = Map<Object?, Object?>.from(raw);
      if (event['type'] == 'request') {
        // Only known bounded scalars enter diagnostics. Never forward a native
        // payload, SSID, BSSID, passphrase or an exception message.
        final safe = <String, dynamic>{};
        for (final key in const [
          'event',
          'attempt_id',
          'request_generation',
          'elapsed_ms',
          'timeout_ms',
          'security',
          'target_hash',
          'target_utf8_bytes',
          'candidate_count',
          'candidate_read_status',
          'candidate_frequency_mhz',
          'ssid_match',
          'source',
          'component',
          'error_code',
          'link_address_count',
          'has_ipv4',
        ]) {
          final value = event[key];
          if (value is bool || value is num || value is String && value.length <= 180) safe[key] = value;
        }
        if (safe['event'] is! String || safe['attempt_id'] is! String || safe['request_generation'] is! int) {
          throw const ProvisioningProtocolException('wifi_request_event', 'missing request identity');
        }
        _requestDiagnostics.add(safe);
        return;
      }
      if (event['type'] != 'lost') {
        throw const ProvisioningProtocolException('wifi_network_event.type', 'must be lost');
      }
      final handle = event['handle'];
      final ssid = event['ssid'];
      final reason = event['reason'];
      if (handle is! String || handle.isEmpty || ssid is! String || reason is! String || reason.isEmpty) {
        throw const ProvisioningProtocolException('wifi_network_event', 'contains invalid fields');
      }
      if (_boundNetwork?.handle == handle) _boundNetwork = null;
      _networkLosses.add(WifiNetworkLoss(handle: handle, ssid: ssid, reason: reason == 'network_lost' ? reason : 'unknown'));
    } catch (error, stackTrace) {
      _networkLosses.addError(error, stackTrace);
    }
  }

  Future<T?> _invoke<T>(String method, [Map<String, dynamic>? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (error) {
      throw ProvisioningException(
        code: switch (error.code) {
          'wifi_permission_denied' => ProvisioningErrorCode.localNetworkPermissionDenied,
          'wifi_change_network_state_missing' => ProvisioningErrorCode.localNetworkPermissionMisconfigured,
          'wifi_unsupported' => ProvisioningErrorCode.capabilityUnsupported,
          'wifi_join_denied' => ProvisioningErrorCode.systemWifiJoinDenied,
          'wifi_bind_failed' => ProvisioningErrorCode.networkSwitchFailed,
          'wifi_target_mismatch' => ProvisioningErrorCode.networkSwitchFailed,
          'wifi_security_unsupported' => ProvisioningErrorCode.wifiSecurityUnsupported,
          'invalid_request' => ProvisioningErrorCode.invalidRequest,
          _ => ProvisioningErrorCode.networkInternalError,
        },
        retryable: error.code == 'wifi_join_failed' || error.code == 'wifi_bind_failed' || error.code == 'invalid_state',
        diagnosticMessage: 'Android Wi-Fi platform error: ${error.code}',
      );
    }
  }
}
