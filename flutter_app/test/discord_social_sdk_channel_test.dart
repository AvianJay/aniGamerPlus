// 外掛 Dart 端跟原生 (Android JNI / iOS) 之間的訊息格式. 原生端以 mock handler 代替.
import 'package:discord_social_sdk/discord_social_sdk.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(DiscordSocialSdk.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;

  void handle(Future<Object?> Function(MethodCall call) handler) {
    messenger.setMockMethodCallHandler(channel, (call) {
      calls.add(call);
      return handler(call);
    });
  }

  setUp(() => calls = []);
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('presence activity is encoded for the native Activity builder',
      () async {
    handle((_) async => null);
    await DiscordSocialSdk().updateRichPresence(const DiscordActivity(
        name: 'aniGamerPlus',
        details: '測試動畫',
        state: '第 2 集',
        startMs: 1000,
        endMs: 2000,
        largeImage: 'https://p2.bahamut.com.tw/c.jpg',
        largeText: '測試動畫'));
    expect(calls.single.method, 'updateRichPresence');
    expect(calls.single.arguments, {
      'type': 3,
      'name': 'aniGamerPlus',
      'details': '測試動畫',
      'state': '第 2 集',
      'startMs': 1000,
      'endMs': 2000,
      'largeImage': 'https://p2.bahamut.com.tw/c.jpg',
      'largeText': '測試動畫',
    });
  });

  test('tokens and availability are decoded', () async {
    handle((call) async => switch (call.method) {
          'authorize' => {
              'accessToken': 'access',
              'refreshToken': 'refresh',
              'expiresIn': 604800,
              'scope': 'openid sdk.social_layer_presence',
            },
          'availability' => {
              'supported': true,
              'reason': '',
              'applicationId': '1555902211140231211',
              'sdkVersion': '1.11.24259',
            },
          'fetchCurrentUser' => {'id': '42', 'name': 'Tester'},
          _ => null,
        });
    final sdk = DiscordSocialSdk();
    final tokens = await sdk.authorize();
    expect(tokens.accessToken, 'access');
    expect(tokens.refreshToken, 'refresh');
    expect(tokens.expiresIn, 604800);
    expect('$tokens', isNot(contains('access')));
    final availability = await sdk.availability();
    expect(availability.supported, isTrue);
    expect(availability.applicationId, '1555902211140231211');
    expect(availability.sdkVersion, '1.11.24259');
    final user = await sdk.fetchCurrentUser('access');
    expect(user.name, 'Tester');
    expect(calls.last.arguments, {'accessToken': 'access'});
  });

  test('SDK errors keep the ClientResult details but not in toString',
      () async {
    handle((call) async => throw PlatformException(
        code: 'discord_error',
        message: 'invalid_grant',
        details: {
          'type': 2,
          'httpStatus': 400,
          'errorCode': 0,
          'retryable': false,
          'retryAfter': 0.0,
        }));
    try {
      await DiscordSocialSdk().refreshToken('refresh');
      fail('expected an error');
    } on DiscordSdkException catch (error) {
      expect(error.code, 'http');
      expect(error.httpStatus, 400);
      expect(error.invalidGrant, isTrue);
      expect(error.transient, isFalse);
      expect('$error', isNot(contains('invalid_grant')));
    }
    expect(calls.single.arguments, {'refreshToken': 'refresh'});
  });

  test('cancelled authorization and rate limits are recognised', () {
    final aborted = DiscordSdkException.fromPlatform(PlatformException(
        code: 'discord_error', details: {'type': 7}));
    expect(aborted.aborted, isTrue);
    final limited = DiscordSdkException.fromPlatform(PlatformException(
        code: 'discord_error',
        details: {'type': 2, 'httpStatus': 429, 'retryable': true, 'retryAfter': 2.5}));
    expect(limited.retryAfter, 2.5);
    expect(limited.transient, isTrue);
    expect(DiscordSdkException.fromPlatform(PlatformException(code: 'busy')).code,
        'busy');
  });

  test('missing native plugin reports unavailable instead of crashing',
      () async {
    final sdk = DiscordSocialSdk(
        channel: const MethodChannel('tw.avianjay/discord_social_sdk_missing'));
    final availability = await sdk.availability();
    expect(availability.supported, isFalse);
    expect(availability.reason, 'missing_plugin');
    expect(await sdk.licenseNotices(), isNull);
    await expectLater(sdk.initialize(), throwsA(isA<DiscordSdkException>()));
  });

  test('status and token-expiry events are decoded', () async {
    const events = EventChannel('${DiscordSocialSdk.channelName}/events');
    messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(onListen: (arguments, sink) {
          sink.success({'event': 'status', 'status': 3, 'error': 0, 'detail': 0});
          sink.success({'event': 'status', 'status': 0, 'error': 2, 'detail': 4004});
          sink.success({'event': 'tokenExpiring'});
          sink.success({'event': 'unknown'});
          sink.endOfStream();
        }));
    addTearDown(() => messenger.setMockStreamHandler(events, null));
    final received = await DiscordSocialSdk().events.toList();
    expect(received, hasLength(3));
    final ready = received[0] as DiscordStatusEvent;
    expect(ready.status, DiscordClientStatus.ready);
    final closed = received[1] as DiscordStatusEvent;
    expect(closed.status, DiscordClientStatus.disconnected);
    expect(closed.error, DiscordClientError.unexpectedClose);
    expect(closed.detail, 4004);
    expect(received[2], isA<DiscordTokenExpiringEvent>());
  });
}
