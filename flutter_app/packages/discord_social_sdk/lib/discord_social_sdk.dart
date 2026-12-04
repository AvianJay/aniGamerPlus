/// Flutter bindings for the official Discord Social SDK.
///
/// Only what a media app needs for Rich Presence is exposed: OAuth2
/// authorization through [Client::Authorize] (Discord app first, browser
/// fallback, PKCE handled by the SDK), token refresh and revocation, the SDK
/// connection, and activity updates. Tokens are returned to the caller for
/// secure storage and are never logged by this package.
library;

import 'dart:async';

import 'package:flutter/services.dart';

/// `discordpp::Client::Status`.
enum DiscordClientStatus {
  disconnected,
  connecting,
  connected,
  ready,
  reconnecting,
  disconnecting,
  httpWait,
  unknown;

  static DiscordClientStatus of(Object? value) =>
      value is int && value >= 0 && value < unknown.index
          ? DiscordClientStatus.values[value]
          : unknown;
}

/// `discordpp::Client::Error`.
enum DiscordClientError {
  none,
  connectionFailed,
  unexpectedClose,
  connectionCanceled,
  unknown;

  static DiscordClientError of(Object? value) =>
      value is int && value >= 0 && value < unknown.index
          ? DiscordClientError.values[value]
          : unknown;
}

/// `discordpp::ActivityTypes`.
enum DiscordActivityType {
  playing(0),
  streaming(1),
  listening(2),
  watching(3),
  competing(5);

  const DiscordActivityType(this.value);
  final int value;
}

class DiscordSdkAvailability {
  const DiscordSdkAvailability({
    required this.supported,
    this.reason = '',
    this.applicationId = '',
    this.sdkVersion = '',
  });

  /// `television`, `no_application_id`, `load_failed`, `unsupported_platform`
  /// or `missing_plugin` when [supported] is false.
  final bool supported;
  final String reason;
  final String applicationId;
  final String sdkVersion;

  static const unsupportedPlatform =
      DiscordSdkAvailability(supported: false, reason: 'unsupported_platform');
}

/// OAuth2 tokens from Client::GetToken / Client::RefreshToken.
class DiscordTokens {
  const DiscordTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresIn,
    this.scope = '',
  });

  final String accessToken;
  final String refreshToken;
  final String scope;

  /// Seconds until [accessToken] expires.
  final int expiresIn;

  static DiscordTokens fromMap(Map<Object?, Object?> map) {
    final access = map['accessToken'], refresh = map['refreshToken'];
    final expires = map['expiresIn'], scope = map['scope'];
    if (access is! String || access.isEmpty || refresh is! String) {
      throw const DiscordSdkException('invalid_response');
    }
    return DiscordTokens(
        accessToken: access,
        refreshToken: refresh,
        expiresIn: expires is int ? expires : 0,
        scope: scope is String ? scope : '');
  }

  @override
  String toString() => 'DiscordTokens(<redacted>)';
}

class DiscordUser {
  const DiscordUser({required this.id, required this.name});
  final String id;
  final String name;
}

/// A Rich Presence activity (`discordpp::Activity`).
class DiscordActivity {
  const DiscordActivity({
    required this.name,
    required this.details,
    required this.state,
    this.type = DiscordActivityType.watching,
    this.startMs,
    this.endMs,
    this.largeImage = '',
    this.largeText = '',
  });

  final DiscordActivityType type;

  /// Sent as-is, but the SDK documents that `UpdateRichPresence` overwrites
  /// it with the application's name from the Developer Portal.
  final String name;
  final String details;
  final String state;

  /// Unix epoch milliseconds.
  final int? startMs;
  final int? endMs;

  /// An uploaded asset key or an https URL (external asset).
  final String largeImage;
  final String largeText;

  Map<String, Object?> toMap() => {
        'type': type.value,
        'name': name,
        'details': details,
        'state': state,
        'startMs': startMs ?? 0,
        'endMs': endMs ?? 0,
        'largeImage': largeImage,
        'largeText': largeText,
      };

  @override
  bool operator ==(Object other) =>
      other is DiscordActivity &&
      other.type == type &&
      other.name == name &&
      other.details == details &&
      other.state == state &&
      other.startMs == startMs &&
      other.endMs == endMs &&
      other.largeImage == largeImage &&
      other.largeText == largeText;

  @override
  int get hashCode => Object.hash(
      type, name, details, state, startMs, endMs, largeImage, largeText);
}

/// A failed SDK operation. [toString] deliberately omits the SDK message.
class DiscordSdkException implements Exception {
  const DiscordSdkException(
    this.code, {
    this.errorType = 0,
    this.httpStatus = 0,
    this.errorCode = 0,
    this.retryable = false,
    this.retryAfter = 0,
    this.message = '',
  });

  /// `discordpp::ErrorType` names: `network`, `http`, `not_ready`,
  /// `disabled`, `destroyed`, `validation`, `aborted`, `authorization`, `rpc`;
  /// or plugin states: `unavailable`, `not_initialized`, `busy`,
  /// `invalid_response`, `unknown`.
  final String code;
  final int errorType;
  final int httpStatus;
  final int errorCode;
  final bool retryable;

  /// Seconds to wait before retrying when rate limited.
  final double retryAfter;
  final String message;

  static const _types = {
    1: 'network',
    2: 'http',
    3: 'not_ready',
    4: 'disabled',
    5: 'destroyed',
    6: 'validation',
    7: 'aborted',
    8: 'authorization',
    9: 'rpc',
  };

  static DiscordSdkException fromPlatform(PlatformException error) {
    final details = error.details;
    if (error.code != 'discord_error' || details is! Map) {
      return DiscordSdkException(error.code, message: error.message ?? '');
    }
    int number(String key) {
      final value = details[key];
      return value is num ? value.toInt() : 0;
    }

    final type = number('type');
    final after = details['retryAfter'];
    return DiscordSdkException(_types[type] ?? 'unknown',
        errorType: type,
        httpStatus: number('httpStatus'),
        errorCode: number('errorCode'),
        retryable: details['retryable'] == true,
        retryAfter: after is num ? after.toDouble() : 0,
        message: error.message ?? '');
  }

  bool get aborted => code == 'aborted';

  /// The refresh or access token is no longer valid (`invalid_grant`,
  /// revoked authorization, deleted or banned account).
  bool get invalidGrant =>
      (code == 'http' && (httpStatus == 400 || httpStatus == 401)) ||
      code == 'authorization';

  /// Worth retrying later without asking the user to authorize again.
  bool get transient =>
      retryable || code == 'network' || code == 'not_ready' || retryAfter > 0;

  @override
  String toString() => 'DiscordSdkException($code, http=$httpStatus)';
}

sealed class DiscordSdkEvent {
  const DiscordSdkEvent();
}

class DiscordStatusEvent extends DiscordSdkEvent {
  const DiscordStatusEvent(this.status, this.error, this.detail);
  final DiscordClientStatus status;
  final DiscordClientError error;

  /// Close code or HTTP status for [error], e.g. 4004 for a rejected token.
  final int detail;
}

class DiscordTokenExpiringEvent extends DiscordSdkEvent {
  const DiscordTokenExpiringEvent();
}

/// What the app needs from the SDK. Tests substitute a fake.
abstract class DiscordSdkApi {
  Stream<DiscordSdkEvent> get events;
  Future<DiscordSdkAvailability> availability();
  Future<String?> licenseNotices();
  Future<void> initialize();
  Future<void> shutdown();
  Future<DiscordTokens> authorize();
  Future<void> abortAuthorize();
  Future<DiscordTokens> refreshToken(String refreshToken);
  Future<DiscordUser> fetchCurrentUser(String accessToken);
  Future<void> connect(String accessToken);
  Future<void> disconnect();
  Future<void> revokeToken(String token);
  Future<void> updateRichPresence(DiscordActivity activity);
  Future<void> clearRichPresence();
}

/// The platform implementation (Android JNI / iOS Objective-C++).
class DiscordSocialSdk implements DiscordSdkApi {
  DiscordSocialSdk({
    MethodChannel channel = const MethodChannel(channelName),
    EventChannel eventChannel = const EventChannel('$channelName/events'),
  })  : _channel = channel,
        _eventChannel = eventChannel;

  static const channelName = 'tw.avianjay/discord_social_sdk';

  final MethodChannel _channel;
  final EventChannel _eventChannel;
  Stream<DiscordSdkEvent>? _events;

  @override
  Stream<DiscordSdkEvent> get events =>
      _events ??= _eventChannel.receiveBroadcastStream().map(_event).where(
          (event) => event != null).cast<DiscordSdkEvent>();

  static DiscordSdkEvent? _event(Object? raw) {
    if (raw is! Map) return null;
    switch (raw['event']) {
      case 'status':
        final detail = raw['detail'];
        return DiscordStatusEvent(DiscordClientStatus.of(raw['status']),
            DiscordClientError.of(raw['error']), detail is int ? detail : 0);
      case 'tokenExpiring':
        return const DiscordTokenExpiringEvent();
    }
    return null;
  }

  Future<T?> _call<T>(String method, [Map<String, Object?>? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on PlatformException catch (error) {
      throw DiscordSdkException.fromPlatform(error);
    } on MissingPluginException {
      throw const DiscordSdkException('unavailable', message: 'missing_plugin');
    }
  }

  @override
  Future<DiscordSdkAvailability> availability() async {
    final Map<Object?, Object?>? value;
    try {
      value = await _call<Map<Object?, Object?>>('availability');
    } on DiscordSdkException {
      return const DiscordSdkAvailability(
          supported: false, reason: 'missing_plugin');
    }
    if (value == null) return DiscordSdkAvailability.unsupportedPlatform;
    String text(String key) => value![key] is String ? value[key] as String : '';
    return DiscordSdkAvailability(
        supported: value['supported'] == true,
        reason: text('reason'),
        applicationId: text('applicationId'),
        sdkVersion: text('sdkVersion'));
  }

  @override
  Future<String?> licenseNotices() async {
    try {
      return await _call<String>('licenseNotices');
    } on DiscordSdkException {
      return null;
    }
  }

  @override
  Future<void> initialize() => _call<void>('initialize');

  @override
  Future<void> shutdown() => _call<void>('shutdown');

  @override
  Future<DiscordTokens> authorize() async {
    final value = await _call<Map<Object?, Object?>>('authorize');
    if (value == null) throw const DiscordSdkException('invalid_response');
    return DiscordTokens.fromMap(value);
  }

  @override
  Future<void> abortAuthorize() => _call<void>('abortAuthorize');

  @override
  Future<DiscordTokens> refreshToken(String refreshToken) async {
    final value = await _call<Map<Object?, Object?>>(
        'refreshToken', {'refreshToken': refreshToken});
    if (value == null) throw const DiscordSdkException('invalid_response');
    return DiscordTokens.fromMap(value);
  }

  @override
  Future<DiscordUser> fetchCurrentUser(String accessToken) async {
    final value = await _call<Map<Object?, Object?>>(
        'fetchCurrentUser', {'accessToken': accessToken});
    final id = value?['id'], name = value?['name'];
    if (id is! String || name is! String) {
      throw const DiscordSdkException('invalid_response');
    }
    return DiscordUser(id: id, name: name);
  }

  @override
  Future<void> connect(String accessToken) =>
      _call<void>('connect', {'accessToken': accessToken});

  @override
  Future<void> disconnect() => _call<void>('disconnect');

  @override
  Future<void> revokeToken(String token) =>
      _call<void>('revokeToken', {'token': token});

  @override
  Future<void> updateRichPresence(DiscordActivity activity) =>
      _call<void>('updateRichPresence', activity.toMap());

  @override
  Future<void> clearRichPresence() => _call<void>('clearRichPresence');
}
