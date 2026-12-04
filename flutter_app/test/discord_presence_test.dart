// Discord 播放動態 (官方 Discord Social SDK). 原生 SDK 換成假的: 這裡測的是
// 對應、節流、token 生命週期、帳號隔離、舊資料清除, 不是 Discord 本身.
import 'dart:async';

import 'package:agp_mobile/src/api/client.dart';
import 'package:agp_mobile/src/state/cast.dart';
import 'package:agp_mobile/src/state/discord_presence.dart';
import 'package:agp_mobile/src/state/prefs.dart';
import 'package:discord_social_sdk/discord_social_sdk.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

Future<void> until(bool Function() condition, {String what = 'condition'}) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) fail('Timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<void> settle([int ms = 120]) =>
    Future<void>.delayed(Duration(milliseconds: ms));

DiscordTokens tokens(String tag, {int expiresIn = 604800}) => DiscordTokens(
    accessToken: 'access-$tag',
    refreshToken: 'refresh-$tag',
    expiresIn: expiresIn,
    scope: 'openid sdk.social_layer_presence');

const invalidGrant = DiscordSdkException('http',
    errorType: 2, httpStatus: 400, message: 'invalid_grant');
const offline = DiscordSdkException('network', errorType: 1, retryable: true);

class FakeSdk implements DiscordSdkApi {
  final _events = StreamController<DiscordSdkEvent>.broadcast();
  DiscordSdkAvailability availabilityValue = const DiscordSdkAvailability(
      supported: true,
      applicationId: '1555902211140231211',
      sdkVersion: '1.11.24259');

  final log = <String>[];
  final connects = <String>[];
  final refreshes = <String>[];
  final revoked = <String>[];
  final activities = <DiscordActivity>[];
  int clears = 0, disconnects = 0, shutdowns = 0, initializes = 0;

  Completer<DiscordTokens>? pendingAuthorize;
  Object? authorizeError;
  DiscordTokens Function() nextAuthorize = () => tokens('a');
  Object? refreshError;
  DiscordTokens Function() nextRefresh = () => tokens('r');
  Object? connectError;
  final updateErrors = <Object>[];
  bool autoReady = true;
  Completer<void>? shutdownGate;

  void emit(DiscordSdkEvent event) => _events.add(event);
  void status(DiscordClientStatus status,
          [DiscordClientError error = DiscordClientError.none, int detail = 0]) =>
      emit(DiscordStatusEvent(status, error, detail));

  @override
  Stream<DiscordSdkEvent> get events => _events.stream;
  @override
  Future<DiscordSdkAvailability> availability() async => availabilityValue;
  @override
  Future<String?> licenseNotices() async => 'notices';
  @override
  Future<void> initialize() async {
    initializes++;
    log.add('initialize');
  }

  @override
  Future<void> shutdown() async {
    shutdowns++;
    log.add('shutdown');
    final gate = shutdownGate;
    if (gate != null) await gate.future;
    log.add('shutdown done');
  }

  @override
  Future<DiscordTokens> authorize() async {
    log.add('authorize');
    if (authorizeError != null) throw authorizeError!;
    final pending = pendingAuthorize;
    if (pending != null) return pending.future;
    return nextAuthorize();
  }

  @override
  Future<void> abortAuthorize() async => log.add('abortAuthorize');

  @override
  Future<DiscordTokens> refreshToken(String refreshToken) async {
    refreshes.add(refreshToken);
    log.add('refresh');
    if (refreshError != null) throw refreshError!;
    return nextRefresh();
  }

  @override
  Future<DiscordUser> fetchCurrentUser(String accessToken) async =>
      DiscordUser(id: '42', name: 'Tester-$accessToken');

  @override
  Future<void> connect(String accessToken) async {
    connects.add(accessToken);
    log.add('connect');
    if (connectError != null) throw connectError!;
    if (autoReady) {
      scheduleMicrotask(() {
        status(DiscordClientStatus.connecting);
        status(DiscordClientStatus.ready);
      });
    }
  }

  @override
  Future<void> disconnect() async {
    disconnects++;
    log.add('disconnect');
    scheduleMicrotask(() => status(DiscordClientStatus.disconnected));
  }

  @override
  Future<void> revokeToken(String token) async {
    revoked.add(token);
    log.add('revoke');
  }

  @override
  Future<void> updateRichPresence(DiscordActivity activity) async {
    log.add('update');
    if (updateErrors.isNotEmpty) throw updateErrors.removeAt(0);
    activities.add(activity);
  }

  @override
  Future<void> clearRichPresence() async {
    clears++;
    log.add('clear');
  }
}

/// CastController 的 notifyListeners 是 protected; 測試自己推一下
class TestCast extends CastController {
  void changed() => notifyListeners();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeSdk sdk;
  late Prefs prefs;
  late DateTime now;
  var webDataCleared = 0;
  const storage = FlutterSecureStorage();

  Future<DiscordPresence> make(
      {Map<String, String> stored = const {},
      Map<String, Object> preferences = const {},
      bool supported = true}) async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues(Map.of(stored));
    // Prefs 是整個行程共用的一份: 每個測試自己把 Discord 相關的值設回來
    prefs = await Prefs.load();
    await prefs.setDiscordPresence(preferences['agp-discord-presence'] == true);
    await prefs.setDiscordAccount(
        (preferences['agp-discord-account'] as String?) ?? '');
    await prefs.setDiscordLegacyPurged(false);
    await prefs.setDiscordLegacyNotice(false);
    final presence = DiscordPresence(prefs,
        storage: storage,
        sdk: sdk,
        platformSupported: supported,
        clock: () => now,
        clearLegacyWebData: () async => webDataCleared++,
        updateInterval: const Duration(milliseconds: 40),
        idleDisconnect: const Duration(milliseconds: 150),
        retryDelay: const Duration(milliseconds: 30));
    addTearDown(presence.dispose);
    return presence;
  }

  Future<DiscordPresence> linked() async {
    final presence = await make(preferences: {'agp-discord-presence': true});
    await presence.useAccount('http://server', 'alice');
    await presence.authorize();
    return presence;
  }

  void play(DiscordPresence presence,
      {double position = 120,
      bool playing = true,
      double rate = 1,
      String sn = '123',
      String episode = '第 2 集',
      String cover = 'https://p2.bahamut.com.tw/B/ACG/c/12/0000123412.JPG'}) {
    presence.update(
        sn: sn,
        title: '測試動畫',
        episode: episode,
        position: position,
        duration: 1440,
        playing: playing,
        rate: rate,
        cover: cover);
  }

  setUp(() {
    sdk = FakeSdk();
    now = DateTime.utc(2026, 12, 4, 12);
    webDataCleared = 0;
  });

  group('Presence payload', () {
    test('watching activity with name, title, episode, artwork and timestamps',
        () {
      const playback = DiscordPlayback(
          sn: '1',
          title: '測試動畫',
          episode: '第 2 集',
          position: 120,
          duration: 1440,
          playing: true,
          rate: 2,
          cover: 'https://p2.bahamut.com.tw/cover.jpg');
      final activity = playback.toActivity(now);
      expect(activity.type, DiscordActivityType.watching);
      expect(activity.type.value, 3);
      expect(activity.name, 'aniGamerPlus');
      expect(activity.details, '測試動畫');
      expect(activity.state, '第 2 集');
      final ms = now.millisecondsSinceEpoch;
      // 兩倍速: 已經播了 60 秒的實際時間, 剩下 660 秒
      expect(activity.startMs, ms - 60000);
      expect(activity.endMs, ms + 660000);
      expect(activity.largeImage, 'https://p2.bahamut.com.tw/cover.jpg');
      expect(activity.largeText, '測試動畫');
    });

    test('paused shows the suffix and no running timer', () {
      final activity = const DiscordPlayback(
              sn: '1',
              title: 'T1',
              episode: '第 2 集',
              position: 10,
              duration: 100,
              playing: false)
          .toActivity(now);
      expect(activity.state, '第 2 集 · 已暫停');
      expect(activity.startMs, isNull);
      expect(activity.endMs, isNull);
    });

    test('only public https artwork is sent to Discord', () {
      for (final url in [
        'http://p2.bahamut.com.tw/a.jpg',
        'https://192.168.1.2:5000/thumbnail.webp?id=1',
        'https://user:secret@example.com/a.jpg',
        'https://localhost/a.jpg',
        'https://nas/a.jpg',
        'https://example.com/${'x' * 300}',
        'not a url',
      ]) {
        expect(discordImageUrl(url), isEmpty, reason: url);
      }
      expect(discordImageUrl('https://p2.bahamut.com.tw/a.jpg'),
          'https://p2.bahamut.com.tw/a.jpg');
    });

    test('text respects Discord length limits without splitting emoji', () {
      expect(discordText('', fallback: '動畫'), '動畫');
      expect(discordText('A', fallback: '動畫'), '動畫');
      expect(discordText('x' * 300, fallback: '').length, 128);
      final emoji = '${'x' * 127}😀';
      final trimmed = discordText(emoji, fallback: '');
      expect(trimmed.length, 127);
      expect(trimmed.endsWith('x'), isTrue);
      // 速度不合理時當作 1 倍
      final activity = const DiscordPlayback(
              sn: '1',
              title: 'T1',
              episode: 'E1',
              position: 10,
              duration: 20,
              playing: true,
              rate: double.nan)
          .toActivity(now);
      expect(activity.endMs! - activity.startMs!, 20000);
    });

    test('change detection: seek, pause, rate and episode, not normal drift',
        () {
      const base = DiscordPlayback(
          sn: '1',
          title: 'T',
          episode: 'E1',
          position: 100,
          duration: 1000,
          playing: true);
      const later = DiscordPlayback(
          sn: '1',
          title: 'T',
          episode: 'E1',
          position: 110.5,
          duration: 1000,
          playing: true);
      expect(later.differsFrom(base, const Duration(seconds: 10)), isFalse);
      expect(later.differsFrom(base, const Duration(seconds: 2)), isTrue,
          reason: 'jumped ahead = seek');
      expect(
          const DiscordPlayback(
                  sn: '1',
                  title: 'T',
                  episode: 'E1',
                  position: 100,
                  duration: 1000,
                  playing: false)
              .differsFrom(base, Duration.zero),
          isTrue);
      expect(
          const DiscordPlayback(
                  sn: '1',
                  title: 'T',
                  episode: 'E1',
                  position: 100,
                  duration: 1000,
                  playing: true,
                  rate: 1.5)
              .differsFrom(base, Duration.zero),
          isTrue);
      expect(
          const DiscordPlayback(
                  sn: '2',
                  title: 'T',
                  episode: 'E2',
                  position: 0,
                  duration: 1000,
                  playing: true)
              .differsFrom(base, Duration.zero),
          isTrue);
      expect(base.differsFrom(null, Duration.zero), isTrue);
    });
  });

  group('Authorization', () {
    test('official authorization stores scoped tokens securely', () async {
      final presence = await make();
      await presence.useAccount('http://server', 'Alice');
      expect(presence.linked, isFalse);
      expect(presence.status, '尚未連結 Discord');
      await presence.authorize();
      expect(sdk.log.take(2).toList(), ['initialize', 'authorize']);
      expect(presence.linked, isTrue);
      expect(presence.name, 'Tester-access-a');
      final all = await storage.readAll();
      expect(all.keys.single, startsWith('agp-discord-oauth-v1-'));
      expect(all.values.single, contains('refresh-a'));
      // 帳號名稱大小寫不分, 同一份
      await presence.useAccount('http://server', 'alice');
      expect(presence.linked, isTrue);
      expect(tokens('x').toString(), isNot(contains('access-x')));
    });

    test('cancelled or failed authorization leaves the account unlinked',
        () async {
      final presence = await make();
      await presence.useAccount('http://server', 'alice');
      sdk.authorizeError = const DiscordSdkException('aborted', errorType: 7);
      await expectLater(
          presence.authorize(),
          throwsA(isA<ApiException>()
              .having((e) => e.message, 'message', '已取消 Discord 授權')));
      expect(presence.linked, isFalse);
      expect(presence.authorizing, isFalse);
      sdk.authorizeError = offline;
      await expectLater(presence.authorize(), throwsA(isA<ApiException>()));
      expect(await storage.readAll(), isEmpty);
    });

    test('switching accounts during authorization keeps tokens isolated',
        () async {
      final presence = await make();
      await presence.useAccount('http://server', 'alice');
      sdk.pendingAuthorize = Completer();
      final pending = presence.authorize();
      await until(() => sdk.log.contains('authorize'));
      await presence.useAccount('http://server', 'bob');
      sdk.pendingAuthorize!.complete(tokens('alice'));
      await expectLater(pending, throwsA(isA<ApiException>()));
      expect(presence.linked, isFalse, reason: 'bob must not get alice');
      await presence.useAccount('http://server', 'alice');
      expect(presence.linked, isTrue, reason: 'alice keeps her own link');
    });

    test('re-authorizing rebuilds the client instead of swapping tokens live',
        () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.isNotEmpty, what: 'first activity');
      sdk.log.clear();
      sdk.nextAuthorize = () => tokens('other');
      await presence.authorize();
      expect(presence.name, 'Tester-access-other');
      // 舊帳號那條連線上的動態先清掉, 關掉 client, 再用新的 token 重新連
      await until(() => sdk.connects.last == 'access-other', what: 'reconnect');
      expect(sdk.log.indexOf('clear'), lessThan(sdk.log.indexOf('shutdown')));
      expect(sdk.log.indexOf('shutdown'),
          lessThan(sdk.log.lastIndexOf('initialize')));
      await until(() => sdk.activities.length >= 2, what: 'republished');
      expect(sdk.revoked, isEmpty,
          reason: 'revoking would also kill the new token of the same user');
    });

    test('unsupported platforms never touch the SDK', () async {
      final presence = await make(supported: false);
      await presence.useAccount('http://server', 'alice');
      expect(presence.supported, isFalse);
      await expectLater(presence.authorize(), throwsA(isA<ApiException>()));
      play(presence);
      await settle(60);
      expect(sdk.log, isEmpty);
      expect(await presence.licenseNotices(), isNull);
    });

    test('Android TV availability disables the feature with an explanation',
        () async {
      sdk.availabilityValue =
          const DiscordSdkAvailability(supported: false, reason: 'television');
      final presence = await make();
      await presence.useAccount('http://server', 'alice');
      await presence.prepare();
      expect(presence.supported, isFalse);
      expect(presence.status, contains('Android TV'));
      await expectLater(presence.authorize(), throwsA(isA<ApiException>()));
      expect(sdk.initializes, 0);
    });
  });

  group('Playback lifecycle', () {
    test('connects on playback, publishes, pauses, seeks and clears', () async {
      final presence = await linked();
      expect(sdk.connects, isEmpty, reason: 'no connection until playback');
      play(presence);
      await until(() => sdk.activities.length == 1, what: 'first activity');
      expect(sdk.connects, ['access-a']);
      expect(presence.status, '正在顯示播放動態');
      final first = sdk.activities.single;
      expect(first.details, '測試動畫');
      expect(first.state, '第 2 集');

      // 正常往前播: 不重送
      now = now.add(const Duration(seconds: 3));
      play(presence, position: 123);
      await settle();
      expect(sdk.activities, hasLength(1));

      play(presence, position: 123, playing: false);
      await until(() => sdk.activities.length == 2, what: 'pause');
      expect(sdk.activities.last.state, '第 2 集 · 已暫停');
      expect(sdk.activities.last.endMs, isNull);

      play(presence, position: 600);
      await until(() => sdk.activities.length == 3, what: 'resume + seek');
      expect(sdk.activities.last.startMs,
          now.millisecondsSinceEpoch - 600000);

      play(presence, position: 600, rate: 1.5);
      await until(() => sdk.activities.length == 4, what: 'speed');

      presence.stopPlayback();
      await until(() => sdk.clears == 1, what: 'clear');
      // 閒置後整個 client 關掉 (原生端的回呼輪詢一起停)
      await until(() => sdk.shutdowns == 1, what: 'idle shutdown');
      expect(presence.status, '待播放');

      // 再播一次: 建新的 client 重新連線
      play(presence, position: 700);
      await until(() => sdk.initializes == 2 && sdk.activities.length == 5,
          what: 'restart after idle');
    });

    test('a restart never overlaps the previous client shutting down',
        () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      sdk.shutdownGate = Completer();
      presence.stopPlayback();
      await until(() => sdk.log.contains('shutdown'), what: 'idle shutdown');
      play(presence, position: 200);
      await settle(60);
      expect(sdk.initializes, 1, reason: 'waits for the old client to go away');
      sdk.shutdownGate!.complete();
      await until(() => sdk.activities.length == 2, what: 'republished');
      expect(sdk.log.indexOf('shutdown done'),
          lessThan(sdk.log.lastIndexOf('initialize')));
    });

    test('a client lost on the native side is rebuilt', () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      sdk.updateErrors.add(const DiscordSdkException('not_initialized'));
      play(presence, position: 300);
      await until(() => sdk.initializes == 2 && sdk.activities.length == 2,
          what: 'rebuilt client');
      expect(sdk.activities.last.startMs, now.millisecondsSinceEpoch - 300000);
    });

    test('rapid updates are coalesced and the latest state wins', () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      for (var i = 1; i <= 20; i++) {
        play(presence, position: 120.0 + i * 30);
      }
      await settle();
      expect(sdk.activities.length, 2);
      expect(sdk.activities.last.startMs,
          now.millisecondsSinceEpoch - (120 + 20 * 30) * 1000);
    });

    test('automatic next episode replaces the activity without a clear',
        () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      // 播放頁換集時會先停一下再報新的一集
      presence.stopPlayback();
      play(presence, sn: '124', episode: '第 3 集', position: 0);
      await until(() => sdk.activities.length == 2);
      expect(sdk.clears, 0);
      expect(sdk.activities.last.state, '第 3 集');
    });

    test('disabling the feature clears presence; enabling restores it',
        () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      await presence.setEnabled(false);
      await until(() => sdk.clears == 1);
      play(presence, position: 125);
      await settle();
      expect(sdk.activities, hasLength(1));
      await until(() => sdk.shutdowns == 1, what: 'idle after disable');
      await presence.setEnabled(true);
      play(presence, position: 130);
      await until(() => sdk.activities.length == 2);
    });

    test('rate limits are respected before retrying', () async {
      final presence = await linked();
      sdk.updateErrors.add(const DiscordSdkException('http',
          errorType: 2, httpStatus: 429, retryable: true, retryAfter: 0.2));
      play(presence);
      await until(() => sdk.log.contains('update'));
      await settle(80);
      expect(sdk.activities, isEmpty, reason: 'still waiting for Retry-After');
      now = now.add(const Duration(seconds: 1));
      play(presence, position: 121);
      await until(() => sdk.activities.length == 1);
    });

    test('Chromecast keeps presence after leaving the player, until it ends',
        () async {
      final presence = await linked();
      final cast = TestCast();
      addTearDown(cast.dispose);
      play(presence);
      await until(() => sdk.activities.length == 1);
      cast
        ..deviceName = '客廳'
        ..media = CastMedia(
            sn: '123',
            source: 'mp4',
            url: Uri.parse('http://server/video?id=123'),
            contentType: 'video/mp4',
            title: '測試動畫',
            subtitle: '第 2 集',
            poster: Uri.parse('https://p2.bahamut.com.tw/c.jpg'),
            duration: 1440)
        ..playback = CastPlayback.playing
        ..duration = 1440;
      cast.position.value = 300;
      presence.leavePlayback(cast: cast);
      await until(() => sdk.activities.length == 2, what: 'cast seek');
      expect(sdk.activities.last.startMs,
          now.millisecondsSinceEpoch - 300000);
      expect(sdk.clears, 0);
      cast
        ..playback = CastPlayback.paused
        ..changed();
      await until(() => sdk.activities.length == 3, what: 'cast pause');
      expect(sdk.activities.last.state, contains('已暫停'));
      cast
        ..deviceName = null
        ..media = null
        ..playback = CastPlayback.idle
        ..changed();
      await until(() => sdk.clears == 1, what: 'cast ended');
    });

    test('leaving the player without casting clears presence', () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      presence.leavePlayback(cast: TestCast());
      await until(() => sdk.clears == 1);
    });
  });

  group('Tokens and connection', () {
    test('expiring token is refreshed and saved before connecting', () async {
      final presence = await make(preferences: {'agp-discord-presence': true});
      await presence.useAccount('http://server', 'alice');
      sdk.nextAuthorize = () => tokens('old', expiresIn: 3600);
      await presence.authorize();
      sdk.nextRefresh = () => tokens('new');
      play(presence);
      await until(() => sdk.activities.length == 1);
      expect(sdk.refreshes, ['refresh-old']);
      expect(sdk.connects, ['access-new']);
      final stored = (await storage.readAll()).values.single;
      expect(stored, contains('refresh-new'));
      expect(stored, isNot(contains('refresh-old')));
    });

    test('token expiration callback refreshes and updates the connection',
        () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      sdk.nextRefresh = () => tokens('renewed');
      sdk.emit(const DiscordTokenExpiringEvent());
      await until(() => sdk.connects.length == 2);
      expect(sdk.connects.last, 'access-renewed');
      expect(presence.linked, isTrue);
    });

    test('revoked authorization unlinks and asks to link again', () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      sdk.refreshError = invalidGrant;
      sdk.status(DiscordClientStatus.disconnected,
          DiscordClientError.unexpectedClose, 4004);
      await until(() => !presence.linked, what: 'unlinked');
      expect(presence.status, contains('已失效或已被撤銷'));
      expect(await storage.readAll(), isEmpty);
      expect(sdk.shutdowns, greaterThan(0));
    });

    test('network loss reconnects with backoff and republishes', () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      sdk.connectError = offline;
      sdk.status(DiscordClientStatus.disconnected,
          DiscordClientError.connectionFailed);
      await until(() => sdk.connects.length >= 2, what: 'retry');
      expect(presence.linked, isTrue);
      sdk.connectError = null;
      await until(() => sdk.activities.length == 2, what: 'republished');
      expect(sdk.activities.last, sdk.activities.first);
    });

    test('unlink revokes, clears presence and deletes local tokens', () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      await presence.unlink();
      expect(sdk.revoked, ['refresh-a']);
      expect(sdk.clears, 1);
      expect(sdk.shutdowns, 1);
      expect(presence.linked, isFalse);
      expect(await storage.readAll(), isEmpty);
    });

    test('logging out or switching accounts clears presence and isolates tokens',
        () async {
      final presence = await linked();
      play(presence);
      await until(() => sdk.activities.length == 1);
      await presence.useAccount('http://server', 'bob');
      expect(sdk.clears, 1);
      expect(sdk.shutdowns, 1, reason: 'alice\'s token leaves the SDK');
      expect(presence.linked, isFalse);
      play(presence);
      await settle(60);
      expect(sdk.connects, hasLength(1), reason: 'bob is not linked');
      await presence.useAccount('http://other-server', 'alice');
      expect(presence.linked, isFalse, reason: 'per server, too');
      await presence.useAccount('http://server', 'alice');
      expect(presence.linked, isTrue);
    });
  });

  group('Legacy migration', () {
    test('old Gateway user tokens are deleted once and never reused', () async {
      final legacyA = 'agp-discord-${'a' * 64}';
      final legacyB = 'agp-discord-${'0123456789abcdef' * 4}';
      final presence = await make(stored: {
        legacyA: '{"token":"fake-user-token","name":"old"}',
        legacyB: '{"token":"fake-user-token-2","name":"old"}',
        'unrelated': 'keep',
      }, preferences: {
        'agp-discord-presence': true,
        'agp-discord-account': 'alice',
      });
      await presence.useAccount('http://server', 'alice');
      final all = await storage.readAll();
      expect(all.keys, ['unrelated']);
      expect(presence.linked, isFalse);
      expect(presence.needsRelink, isTrue);
      expect(presence.status, contains('重新連結'));
      expect(webDataCleared, 1);
      expect(sdk.log, isEmpty, reason: 'legacy tokens never reach the SDK');
      expect(prefs.discordLegacyPurged, isTrue);

      await presence.authorize();
      expect(presence.needsRelink, isFalse);
      await presence.useAccount('http://server', 'bob');
      expect(webDataCleared, 1, reason: 'migration runs once');
    });

    test('fresh installs migrate silently', () async {
      final presence = await make();
      await presence.useAccount('http://server', 'alice');
      expect(presence.needsRelink, isFalse);
      expect(prefs.discordLegacyPurged, isTrue);
    });
  });

  test('app termination clears presence and disconnects', () async {
    final presence = await linked();
    play(presence);
    await until(() => sdk.activities.length == 1);
    presence.didChangeAppLifecycleState(AppLifecycleState.detached);
    await until(() => sdk.clears == 1 && sdk.disconnects == 1);
  });
}
