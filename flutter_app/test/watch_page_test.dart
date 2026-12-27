import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:video_player_pip/index.dart' show VideoPlayerPip;
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:video_player/video_player.dart';
import 'package:wakelock_plus_platform_interface/wakelock_plus_platform_interface.dart';
import 'package:agp_mobile/src/api/models.dart';
import 'package:agp_mobile/src/api/client.dart';
import 'package:agp_mobile/src/pages/watch_page.dart';
import 'package:agp_mobile/src/danmaku/danmaku_overlay.dart';
import 'package:agp_mobile/src/state/app_state.dart';
import 'package:agp_mobile/src/state/downloads.dart';
import 'package:agp_mobile/src/theme.dart';
import 'package:agp_mobile/src/state/tv_remote_host.dart';
import 'package:agp_mobile/src/state/tv_remote_protocol.dart';
import 'package:agp_mobile/src/util/device.dart';
import 'package:agp_mobile/src/util/remote_keys.dart';
import 'package:agp_mobile/src/tv/tv_player_widgets.dart';
import 'package:agp_mobile/src/widgets/intro_skip_prompt.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'support/temp_dir.dart';
import 'support/ui_capture.dart';
import 'support/mp4_fixture.dart';

class Paths extends PathProviderPlatform {
  Paths(this.path);
  final String path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
}

class CachePaths extends Paths {
  CachePaths(super.path);
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class Wake extends WakelockPlusPlatformInterface {
  @override
  Future<void> toggle({required bool enable}) async {}
}

class _NoActions implements TvRemoteActions {
  @override
  ({String server, String user}) get status => (server: '', user: '');
  @override
  void key(RemoteKey key) {}
  @override
  Future<String?> text(String value, {required bool submit}) async => null;
  @override
  Future<String?> play(String sn, {double? at, bool streaming = false}) async =>
      null;
  @override
  Future<String?> configure(String server, String token) async => null;
  @override
  void showPairing(PairingRequest request) {}
  @override
  void connected(String phoneName) {}
}

/// 電視上那一台遙控伺服器, 只記下播放頁跟它說了什麼
class RecordingHost extends TvRemoteHost {
  RecordingHost() : super(actions: _NoActions(), id: 'tv', name: 'tv');

  RemotePlayer? player;
  final published = <NowPlaying?>[];

  @override
  bool get hasClients => true;

  @override
  void attachPlayer(RemotePlayer player) => this.player = player;

  @override
  void detachPlayer(RemotePlayer player) {
    if (this.player == player) this.player = null;
  }

  @override
  void publish(NowPlaying? playing) => published.add(playing);
}

class DelayedPlayer extends VideoPlayerPlatform {
  // 一個 id 一條事件流, 跟真的平台一樣. 共用一條的話, 第二個 controller 建起來
  // 時第一個 (停在架上等使用者回來的那個) 會收到第二份 initialized, 撞上
  // video_player 內部的 '!initializingCompleter.isCompleted'.
  final Map<int, StreamController<VideoEvent>> streams = {};
  Duration actual = const Duration(seconds: 20);
  Duration duration = const Duration(seconds: 600);
  final seeks = <Duration>[];
  double volume = 1;
  bool playing = false;
  double speed = 1;
  int creations = 0;
  final sources = <VideoCreationOptions>[];
  final disposed = <int>[];
  Completer<void>? disposeBarrier;
  bool failInitialisation = false;
  Uint8List? frame;

  /// 跳轉之後回報「在緩衝」—— 真的播放器跳到沒載過的地方就是這樣
  bool bufferOnSeek = false;
  bool seekWaitsForPlay = false;
  bool stallFirstPlayerSeek = false;
  Duration? _nativeSeek;

  /// 第一個播放器的那一條. 多數測試只會有這一個.
  StreamController<VideoEvent> get events => _streamFor(1);

  /// 最新建起來的那一個播放器的那一條
  StreamController<VideoEvent> get latest => _streamFor(creations);

  StreamController<VideoEvent> _streamFor(int id) =>
      streams.putIfAbsent(id, () => StreamController<VideoEvent>.broadcast());

  Future<void> closeStreams() async {
    for (final stream in streams.values) {
      await stream.close();
    }
  }

  @override
  Future<void> init() async {}
  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    sources.add(options);
    creations++;
    return creations;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int id) {
    final stream = _streamFor(id);
    scheduleMicrotask(() {
      if (stream.isClosed) return;
      if (failInitialisation) {
        stream.addError(PlatformException(code: 'VideoError', message: 'fixture'));
        return;
      }
      stream.add(VideoEvent(
          eventType: VideoEventType.initialized,
          duration: duration,
          size: const Size(1920, 1080)));
    });
    return stream.stream;
  }

  @override
  Future<void> dispose(int id) async {
    final barrier = disposeBarrier;
    if (barrier != null) await barrier.future;
    disposed.add(id);
  }

  @override
  Future<void> pause(int id) async {
    playing = false;
  }

  @override
  Future<void> play(int id) async {
    playing = true;
    if (seekWaitsForPlay && _nativeSeek != null &&
        (!stallFirstPlayerSeek || id > 1)) {
      actual = _nativeSeek!;
    }
  }

  @override
  Future<void> seekTo(int id, Duration position) async {
    seeks.add(position);
    _nativeSeek = position;
    if (bufferOnSeek) {
      _streamFor(id).add(VideoEvent(eventType: VideoEventType.bufferingStart));
    }
  }

  @override
  Future<Duration> getPosition(int id) async => actual;
  @override
  Future<void> setLooping(int id, bool looping) async {}
  @override
  Future<void> setMixWithOthers(bool value) async {}
  @override
  Future<void> setVolume(int id, double value) async {
    volume = value;
  }

  @override
  Future<void> setPlaybackSpeed(int id, double value) async {
    speed = value;
  }

  @override
  Widget buildView(int id) => frame == null
      ? const ColoredBox(color: Color(0xFF384054))
      : Image.memory(frame!, fit: BoxFit.cover);
}

/// 假的系統音量與螢幕亮度. 這兩個手勢的重點就是「有沒有真的打到系統那一層」,
/// 所以直接攔在 method channel 上, 把送過去的值收下來驗.
class DeviceLevels {
  double volume = 1;
  double brightness = 1;
  bool reset = false;

  static const _volumeChannel =
      MethodChannel('com.kurenai7968.volume_controller.method');
  static const _brightnessChannel =
      MethodChannel('github.com/aaassseee/screen_brightness');

  void install(WidgetTester tester) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_volumeChannel, (call) async {
      switch (call.method) {
        case 'getVolume':
          return volume;
        case 'setVolume':
          volume = (call.arguments as Map)['volume'] as double;
          return null;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(_brightnessChannel, (call) async {
      switch (call.method) {
        case 'getApplicationScreenBrightness':
          return brightness;
        case 'setApplicationScreenBrightness':
          brightness = (call.arguments as Map)['brightness'] as double;
          return null;
        case 'resetApplicationScreenBrightness':
          reset = true;
          return null;
      }
      return null;
    });
  }

  void remove(WidgetTester tester) {
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(_volumeChannel, null);
    messenger.setMockMethodCallHandler(_brightnessChannel, null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await loadCaptureFonts();
    final fonts = Platform.environment['AGP_FONT_DIR'];
    if (fonts != null) {
      for (final entry in {
        'Roboto': 'roboto-regular.ttf',
        'MaterialIcons': 'materialicons-regular.otf'
      }.entries) {
        final loader = FontLoader(entry.key)
          ..addFont(File('$fonts/${entry.value}')
              .readAsBytes()
              .then((bytes) => ByteData.sublistView(bytes)));
        await loader.load();
      }
    }
  });
  late Directory temp;
  late AppState state;
  late DelayedPlayer player;
  late DeviceLevels levels;
  SharedPreferences? originalPreferences;
  setUp(() async {
    levels = DeviceLevels();
    temp = await Directory.systemTemp.createTemp('agp-player-test-');
    PathProviderPlatform.instance = Paths(temp.path);
    WakelockPlusPlatformInterface.instance = Wake();
    SharedPreferences.setMockInitialValues(
        {'agp-server': 'http://localhost:12345'});
    // Prefs caches the first SharedPreferences object across tests.
    originalPreferences ??= await SharedPreferences.getInstance();
    await originalPreferences!.remove('agp-player-level-gestures');
    await originalPreferences!.remove('agp-player-tap-seek');
    state = await AppState.boot();
    // 同一個 SharedPreferences 也留著上一個測試存下來的劇集表 (agp-cache-*):
    // 不清掉的話, 這一個測試有幾集、能不能按下一集, 要看前面跑過誰.
    await state.prefs.clearCache();
    state.offline = true;
    state.downloads.concurrency = 0;
    await state.prefs.setDownloadAutoDeleteWatched(false);
    player = DelayedPlayer();
    VideoPlayerPlatform.instance = player;
  });
  tearDown(() async {
    // 播放頁離開時會把原生播放器停在架上等使用者回來, 連帶留一個 TTL Timer.
    // 那是正式行為, 但測試結束時不接受還有 Timer 掛著.
    disposeWarmPlayer();
    await player.closeStreams();
    await deleteTempDir(temp);
  });
  Future<void> open(WidgetTester tester,
      {Brightness mode = Brightness.dark,
      double scale = 1,
      Size size = const Size(1000, 800)}) async {
    levels.install(tester);
    addTearDown(() => levels.remove(tester));
    await resizeViewport(tester, size);
    await tester.pumpWidget(RepaintBoundary(
        key: const ValueKey('capture'),
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: captureTheme(buildTheme(brightness: mode, tv: Device.tv)),
            builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context)
                    .copyWith(textScaler: TextScaler.linear(scale)),
                child: Device.tv
                    ? FocusTraversalGroup(
                        policy: ReadingOrderTraversalPolicy(), child: child!)
                    : child!),
            home: WatchPage(state: state, sn: '1'))));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  void seek(WidgetTester tester, double target) {
    final slider = tester.widget<Slider>(find.byType(Slider));
    slider.onChangeStart!(target);
    slider.onChanged!(target);
    slider.onChangeEnd!(target);
  }

  /// 電視沒有那條 Slider. 直接指定位置走的是進度條的 onSeek (滑鼠點在軌道上
  /// 那條路); 控制列收著的話先叫出來.
  Future<void> tvSeek(WidgetTester tester, double target) async {
    final bar = find.byKey(const ValueKey('tv-seek-bar'));
    if (bar.evaluate().isEmpty) {
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
    }
    tester.widget<TvSeekBar>(bar).onSeek!(target);
  }

  double tvPosition(WidgetTester tester) => tester
      .widget<TvSeekBar>(find.byKey(const ValueKey('tv-seek-bar')))
      .position;

  Future<List<File>> seedDownload(WidgetTester tester, String sn) async {
    // 使用短片，這些檔案生命週期測試不需要載入外部片頭資料。
    player.duration = const Duration(seconds: 120);
    final files = <File>[];
    await tester.runAsync(() async {
      final entry = await state.downloads.enqueue(
          VideoItem(sn: sn, animeName: '測試動畫', episode: sn, resolution: 1080),
          withDanmaku: false);
      entry.status = DownloadStatus.done;
      files.addAll([
        state.downloads.videoFile(entry),
        state.downloads.partFile(entry),
        state.downloads.danmakuFile(sn),
        state.downloads.thumbFile(sn),
      ]);
      for (final file in files) {
        await file.writeAsString('fixture');
      }
    });
    return files;
  }

  Future<void> settleIo(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 15)));
      await tester.pump(const Duration(milliseconds: 100));
      if (done()) return;
    }
    fail('等待播放器與下載檔案處理完成逾時');
  }

  Future<void> finishEpisode(WidgetTester tester) async {
    player.actual = player.duration;
    player.events.add(VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(state.watchTimeOf('1')?.ended, isTrue);
  }

  testWidgets('看完退出後，先釋放播放器再自動刪除手機影片與附屬檔案', (tester) async {
    await state.prefs.setDownloadAutoDeleteWatched(true);
    final files = await seedDownload(tester, '1');
    final other = await seedDownload(tester, '2');
    await open(tester);
    await settleIo(tester, () => player.playing);
    await finishEpisode(tester);
    expect(files.every((file) => file.existsSync()), isTrue);

    player.disposeBarrier = Completer<void>();
    await tester.pumpWidget(const SizedBox());
    expect(state.watchTimeOf('1')?.ended, isTrue);
    expect(files.every((file) => file.existsSync()), isTrue,
        reason: '原生播放器尚未釋放檔案');
    player.disposeBarrier!.complete();
    await settleIo(tester, () => files.every((file) => !file.existsSync()));
    expect(player.disposed, contains(1));
    expect(state.downloads.entryFor('1'), isNull);
    expect(state.watchTimeOf('1')?.ended, isTrue);
    expect(other.every((file) => file.existsSync()), isTrue);
  });

  for (final scenario in [
    (enabled: false, finished: true),
    (enabled: true, finished: false),
  ]) {
    testWidgets('保留手機影片：自動刪除=${scenario.enabled}，看完=${scenario.finished}',
        (tester) async {
      await state.prefs.setDownloadAutoDeleteWatched(scenario.enabled);
      final files = await seedDownload(tester, '1');
      await open(tester);
      await settleIo(tester, () => player.playing);
      if (scenario.finished) await finishEpisode(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(state.watchTimeOf('1')?.ended, scenario.finished);
      expect(state.downloads.isDownloaded('1'), isTrue);
      expect(files.every((file) => file.existsSync()), isTrue);
    });
  }

  testWidgets('看完後切到下一集也會刪除上一集，保留下一集與看完紀錄', (tester) async {
    await state.prefs.setDownloadAutoDeleteWatched(true);
    final files = await seedDownload(tester, '1');
    final nextFiles = await seedDownload(tester, '2');
    state.client.seedSeriesJson('1', {
      'videoSn': '1',
      'title': '測試動畫',
      'groups': [
        {
          'name': '第一季',
          'episodes': [
            {'videoSn': '1', 'episode': '1', 'local': true},
            {'videoSn': '2', 'episode': '2', 'local': true},
          ],
        },
      ],
    });
    await open(tester);
    await settleIo(tester, () => player.playing);
    await finishEpisode(tester);
    player.actual = const Duration(seconds: 20);
    await tester.tap(find.byKey(const ValueKey('episode-2')));
    await settleIo(
        tester,
        () =>
            player.creations == 2 && files.every((file) => !file.existsSync()));
    expect(state.watchTimeOf('1')?.ended, isTrue);
    expect(state.downloads.entryFor('1'), isNull);
    expect(state.downloads.isDownloaded('2'), isTrue);
    expect(nextFiles.every((file) => file.existsSync()), isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('看完後跳回前段重看，不會在退出時刪除尚未重看完的影片', (tester) async {
    await state.prefs.setDownloadAutoDeleteWatched(true);
    final files = await seedDownload(tester, '1');
    await open(tester);
    await settleIo(tester, () => player.playing);
    await finishEpisode(tester);
    seek(tester, 30);
    player.actual = const Duration(seconds: 30);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(state.watchTimeOf('1')?.ended, isFalse);
    expect(state.downloads.isDownloaded('1'), isTrue);
    expect(files.every((file) => file.existsSync()), isTrue);
  });

  testWidgets('只有舊的看完紀錄，本次播放失敗時不會自動刪除影片', (tester) async {
    await state.prefs.setDownloadAutoDeleteWatched(true);
    final files = await seedDownload(tester, '1');
    state.watchTimes = {'1': WatchTime(ended: true, duration: 120)};
    player.failInitialisation = true;
    await open(tester);
    expect(player.playing, isFalse);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    expect(state.watchTimeOf('1')?.ended, isTrue);
    expect(state.downloads.isDownloaded('1'), isTrue);
    expect(files.every((file) => file.existsSync()), isTrue);
  });

  Future<void> seedIntro(
    WidgetTester tester, {
    int at = 164,
    (double, double) interval = (160.776, 250.776),
    bool bocchi = false,
    String? episode,
    bool animeSkip = false,
    (double, double)? ending,
    String baseUrl = 'http://localhost:12345',
  }) async {
    final native = bocchi ? 'ぼっち・ざ・ろっく！' : '転生王女と天才令嬢の魔法革命';
    final title = bocchi ? '孤獨搖滾！' : '轉生公主與天才千金的魔法革命';
    final year = bocchi ? 2022 : 2023;
    final duration = bocchi && !animeSkip ? 1440 : 1420;
    http.Response reply(Object data) =>
        http.Response.bytes(utf8.encode(jsonEncode(data)), 200);
    final api = AgpClient(
      baseUrl: baseUrl,
      httpClient: MockClient((request) async {
        switch (request.url.host) {
          case 'api.bgm.tv':
            if (bocchi) expect(jsonDecode(request.body)['keyword'], '孤独摇滚！');
            return reply({
              'data': [
                {
                  'name': native,
                  'name_cn': bocchi ? '孤独摇滚！' : '转生公主与天才千金的魔法革命',
                  'date': bocchi ? '2022-10-08' : '2023-01-04',
                },
              ],
            });
          case 'graphql.anilist.co':
            return reply({
              'data': {
                'Page': {
                  'media': [
                    {
                      'idMal': bocchi ? 47917 : 52736,
                      'id': bocchi ? 130003 : 142193,
                      'title': {'native': native},
                      'startDate': {'year': year},
                    },
                  ],
                },
              },
            });
          case 'api.aniskip.com':
            if (animeSkip) return http.Response('{}', 404);
            if (request.url.queryParameters['types'] == 'ed') {
              return reply({
                'found': ending != null,
                'results': [
                  if (ending != null)
                    {
                      'skipType': 'ed',
                      'episodeLength': duration,
                      'interval': {'startTime': ending.$1, 'endTime': ending.$2}
                    }
                ]
              });
            }
            return reply({
              'found': true,
              'results': [
                {
                  'skipType': 'op',
                  'episodeLength': bocchi ? 1460 : duration,
                  'interval': {
                    'startTime': interval.$1,
                    'endTime': interval.$2,
                  },
                },
              ],
            });
          case 'api.anime-skip.com':
            return reply(
              jsonDecode(
                File(
                  '../tests/fixtures/bocchi_anime_skip.json',
                ).readAsStringSync(),
              ),
            );
        }
        return http.Response('', 404);
      }),
    );
    addTearDown(api.close);
    state = (await tester.runAsync(() => AppState.boot(client: api)))!;
    state.offline = true;
    await state.prefs.setOpeningSkipMode('aniskip-first');
    state.client.seedSeriesJson('1', {
      'videoSn': '1',
      'title': title,
      'seasonStart': bocchi ? '2022/10/09' : '2023/01/04',
      'groups': [
        {
          'name': '',
          'episodes': [
            {
              'videoSn': '1',
              'episode': episode ?? (bocchi ? (animeSkip ? '3' : '1') : '10'),
              'local': true,
            },
            {'videoSn': '2', 'episode': bocchi ? '2' : '11', 'local': true},
          ],
        },
      ],
    });
    state.noteWatchTime(
      '1',
      WatchTime(time: at, duration: duration),
      notify: false,
    );
    player.duration = Duration(seconds: duration);
    player.actual = Duration(milliseconds: (at * 1000).round());
  }

  testWidgets('Bocchi 第六集片頭前 6 秒顯示倒數, 手動跳到 6:33', (tester) async {
    Device.tv = true;
    addTearDown(() => Device.tv = false);
    await seedIntro(
      tester,
      at: 296,
      interval: (303, 393),
      bocchi: true,
      episode: '6',
    );
    await open(tester);
    await settleIo(tester, () => player.playing);
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    player.actual = const Duration(seconds: 297);
    await settleIo(
      tester,
      () => find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty,
    );
    expect(find.text('跳過片頭 · AniSkip'), findsOneWidget);
    expect(find.text('立即跳過 (9)'), findsOneWidget);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    player.actual = const Duration(seconds: 393);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.seeks.last, const Duration(seconds: 393));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('片長稍後才變完整時也會查詢第六集片頭', (tester) async {
    await seedIntro(
      tester,
      at: 0,
      interval: (303, 393),
      bocchi: true,
      episode: '6',
    );
    // 模擬剛開始下載時, 播放器和觀看紀錄都只知道一小段片長.
    state.noteWatchTime('1', WatchTime(time: 0, duration: 120), notify: false);
    player.duration = const Duration(seconds: 120);
    await open(tester);
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    final controller =
        tester.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;
    controller.value = controller.value.copyWith(
      duration: const Duration(seconds: 1420),
    );
    player.actual = const Duration(seconds: 303);
    await settleIo(
      tester,
      () => find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty,
    );
    expect(find.text('跳過片頭 · AniSkip'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Android 跳轉需先續播才回報位置: 時鐘、彈幕、片頭一起恢復', (tester) async {
    Device.tv = true;
    addTearDown(() => Device.tv = false);
    await seedIntro(
      tester,
      at: 20,
      interval: (303, 393),
      bocchi: true,
      episode: '6',
    );
    player.seekWaitsForPlay = true;
    await tester.runAsync(() async {
      final ass = (await File('../tests/fixtures/sample.ass').readAsString())
          .replaceFirst('0:00:00.30', '0:05:03.00')
          .replaceFirst('0:00:08.30', '0:05:11.00');
      await state.downloads.writeCachedDanmaku('1', ass);
    });
    await open(tester);
    await settleIo(
      tester,
      () => player.playing && find.byType(DanmakuOverlay).evaluate().isNotEmpty,
    );
    await tvSeek(tester, 303);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.actual, const Duration(seconds: 303));
    expect(player.playing, isTrue);
    expect(find.byKey(const ValueKey('skip-intro')), findsOneWidget);
    expect(
      tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay)).playing,
      isTrue,
    );
    player.actual = const Duration(seconds: 306);
    await tester.pump(const Duration(milliseconds: 350));
    expect(tvPosition(tester), closeTo(306, 0.5));
    expect(find.text('05:06'), findsOneWidget);
    expect(find.text('24:00'), findsOneWidget);
    // 取消過的片頭倒回後還要能再次操作. 電視上取消就是返回鍵.
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    expect(find.byType(WatchPage), findsOneWidget);
    await tvSeek(tester, 303);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('skip-intro')), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.actual, const Duration(seconds: 393));
    expect(player.playing, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('暫停時的跳轉不用等解碼器輸出, 再按播放能恢復', (tester) async {
    await open(tester);
    player.seekWaitsForPlay = true;
    final controller =
        tester.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;
    await controller.pause();
    await tester.pump();
    seek(tester, 300);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.playing, isFalse);
    expect(find.text('05:00 / 10:00'), findsOneWidget);
    tester
        .widget<InkWell>(
          find.descendant(
            of: find.byTooltip('播放').last,
            matching: find.byType(InkWell),
          ),
        )
        .onTap!();
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.playing, isTrue);
    expect(player.actual, const Duration(seconds: 300));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Bocchi app counts down and skips the recorded first-episode OP',
      (tester) async {
    await seedIntro(tester, at: 120, interval: (115.96, 205.96), bocchi: true);
    await open(tester);
    await settleIo(
        tester,
        () =>
            find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty &&
            player.playing);
    expect(find.text('立即跳過 (9)'), findsOneWidget);
    player.actual += const Duration(seconds: 9);
    await tester.pump(const Duration(milliseconds: 350));
    player.actual = const Duration(milliseconds: 205960);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.seeks.last.inMilliseconds, 205960);
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Bocchi AnimeSkip backup displays its source and counts down',
      (tester) async {
    await seedIntro(tester, at: 225, bocchi: true, animeSkip: true);
    await open(tester);
    await settleIo(
        tester,
        () =>
            find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty &&
            player.playing);
    expect(find.text('跳過片頭 · AnimeSkip'), findsOneWidget);
    expect(find.text('立即跳過 (9)'), findsOneWidget);
    player.actual += const Duration(seconds: 9);
    await tester.pump(const Duration(milliseconds: 350));
    player.actual = const Duration(milliseconds: 311372);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.seeks.last.inMilliseconds, 311372);
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'intro countdown fits above tablet, phone and fullscreen controls',
      (tester) async {
    await seedIntro(tester);
    await open(tester);
    await resizeViewport(tester, const Size(1280, 882));
    for (var i = 0;
        i < 20 && find.byKey(const ValueKey('skip-intro')).evaluate().isEmpty;
        i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final skip = find.byKey(const ValueKey('skip-intro'));
    final card = find.byKey(const ValueKey('intro-countdown'));
    Future<void> captureIntro(String name) async {
      if (Platform.environment['AGP_INTRO_CAPTURE'] != '1') return;
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('capture')));
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('../.agpwork/intro-$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }

    expect(skip, findsOneWidget);
    expect(find.text('立即跳過 (9)'), findsOneWidget);
    var bounds = tester.getRect(card);
    var forward = tester.getRect(find.byTooltip('快轉 10 秒'));
    expect(bounds.width, lessThanOrEqualTo(268));
    expect(bounds.bottom, lessThan(forward.top - 12));
    await captureIntro('tablet');

    for (final width in [390.0, 375.0, 320.0]) {
      await resizeViewport(tester, Size(width, 844));
      await tester.pump(const Duration(milliseconds: 350));
      bounds = tester.getRect(card);
      forward = tester.getRect(find.byTooltip('快轉 10 秒'));
      expect(bounds.bottom, lessThan(forward.top - 12));
      expect(
          bounds.top,
          greaterThanOrEqualTo(tester
              .getTopLeft(find.byKey(const ValueKey('player-surface')))
              .dy));
      await captureIntro('phone-${width.toInt()}');
    }

    await resizeViewport(tester, const Size(1280, 882));
    await tester.pump(const Duration(milliseconds: 350));

    await tester.tap(find.byTooltip('全螢幕'));
    await tester.pump(const Duration(milliseconds: 350));
    bounds = tester.getRect(card);
    forward = tester.getRect(find.byTooltip('快轉 10 秒'));
    expect(bounds.bottom, lessThan(forward.top - 12));
    await captureIntro('fullscreen');
    await tester.tap(skip);
    await tester.pump(const Duration(milliseconds: 350));
    expect(skip, findsNothing);
    player.actual = const Duration(milliseconds: 250776);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    expect(player.seeks.last.inMilliseconds, 250776);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('OP at 03:26 counts from 03:20 and automatically skips at 03:29',
      (tester) async {
    await seedIntro(tester, at: 199, interval: (206, 296));
    await open(tester);
    await settleIo(tester, () => player.playing);
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    player.actual = const Duration(seconds: 200);
    await settleIo(tester,
        () => find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty);
    expect(find.text('立即跳過 (9)'), findsOneWidget);
    for (final position in [206000, 208700]) {
      player.actual = Duration(milliseconds: position);
      await tester.pump(const Duration(milliseconds: 350));
      expect(player.seeks.where((seek) => seek.inSeconds == 296), isEmpty);
      expect(find.text('立即跳過 (${position == 206000 ? 3 : 1})'),
          findsOneWidget);
    }
    player.actual = const Duration(seconds: 209);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(player.seeks.where((seek) => seek.inSeconds == 296),
        hasLength(1));
    player.actual = const Duration(seconds: 296);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    expect(player.playing, isTrue);
    await tester.pump(const Duration(seconds: 3));
    expect(player.seeks.where((seek) => seek.inSeconds == 296),
        hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'player warms OP destination only after foreground buffer is ready',
      (tester) async {
    final movie = sampleMovie(scale: 40);
    var requests = 0;
    final server = (await tester
        .runAsync(() => HttpServer.bind(InternetAddress.loopbackIPv4, 0)))!;
    server.listen((request) async {
      requests++;
      final parts =
          (request.headers.value(HttpHeaders.rangeHeader) ?? 'bytes=0-')
              .substring(6)
              .split('-');
      final start = int.parse(parts[0]);
      final end = int.tryParse(parts[1]) ?? movie.length - 1;
      request.response
        ..statusCode = 206
        ..headers.set(
            HttpHeaders.contentRangeHeader, 'bytes $start-$end/${movie.length}')
        ..headers.set(HttpHeaders.etagHeader, '"op-test"')
        ..contentLength = end - start + 1
        ..add(movie.sublist(start, end + 1));
      await request.response.close();
    });
    addTearDown(() async {
      await state.videoCache?.close();
      await server.close(force: true);
    });
    await seedIntro(tester,
        at: 20, interval: (0, 60), baseUrl: 'http://localhost:${server.port}');
    state.offline = false;
    PathProviderPlatform.instance = CachePaths(temp.path);
    await open(tester);
    await settleIo(tester, () => player.playing);
    final controller =
        tester.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;
    expect(Uri.parse(controller.dataSource).port, state.videoCache!.port);
    await settleIo(tester, () => requests > 0);
    final initialRequests = requests;
    player.events.add(VideoEvent(
        eventType: VideoEventType.bufferingUpdate,
        buffered: [DurationRange(Duration.zero, const Duration(seconds: 24))]));
    await tester.pump(const Duration(seconds: 1));
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    expect(requests, initialRequests,
        reason: 'do not spend bandwidth with only four seconds buffered');
    player.events.add(VideoEvent(
        eventType: VideoEventType.bufferingUpdate,
        buffered: [DurationRange(Duration.zero, const Duration(seconds: 45))]));
    final destination = File('${temp.path}/video-cache/v1-0/3.blk');
    await settleIo(tester, () => destination.existsSync());
    expect(requests, greaterThan(initialRequests));
    expect(player.creations, 1,
        reason: 'preloading never opens another hardware decoder');
    expect(player.seeks.every((at) => at.inSeconds == 20), isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'terminal ED offers next episode early and pauses countdown with playback',
      (tester) async {
    await seedIntro(tester, at: 1331, ending: (1330, 1420));
    await open(tester);
    final offer = find.byKey(const ValueKey('next-episode-countdown'));
    await settleIo(tester, () => offer.evaluate().isNotEmpty);
    expect(state.watchTimeOf('1')?.ended, isFalse,
        reason: 'the episode is still playing its ED');
    final controller =
        tester.widget<VideoPlayer>(find.byType(VideoPlayer)).controller;
    await controller.pause();
    await tester.pump(const Duration(seconds: 12));
    expect(find.text('立即播放 (8)'), findsOneWidget);
    expect(player.creations, 1);
    await controller.play();
    await tester.pump(const Duration(seconds: 8));
    await settleIo(tester, () => player.creations == 2);
    expect(state.watchTimeOf('1')?.ended, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'cancel terminal ED then rewind resets the offer without reappearing in the same ED',
      (tester) async {
    await seedIntro(tester, at: 1331, ending: (1330, 1420));
    await open(tester);
    final offer = find.byKey(const ValueKey('next-episode-countdown'));
    await settleIo(tester, () => offer.evaluate().isNotEmpty);
    await tester.tap(find.byKey(const ValueKey('cancel-next-episode')));
    await tester.pump(const Duration(seconds: 12));
    expect(offer, findsNothing);
    expect(player.creations, 1);
    seek(tester, 1300);
    player.actual = const Duration(seconds: 1300);
    await tester.pump(const Duration(milliseconds: 500));
    player.actual = const Duration(seconds: 1331);
    await tester.pump(const Duration(milliseconds: 500));
    expect(offer, findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      '30 seconds of post-credit content suppresses early next-episode prompt',
      (tester) async {
    await seedIntro(tester, at: 1301, ending: (1300, 1390));
    await open(tester);
    await tester.pump(const Duration(seconds: 12));
    expect(find.byKey(const ValueKey('next-episode-countdown')), findsNothing);
    expect(player.creations, 1);
    await finishEpisode(tester);
    expect(
        find.byKey(const ValueKey('next-episode-countdown')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'auto-next disabled still offers terminal ED without changing episode',
      (tester) async {
    await seedIntro(tester, at: 1331, ending: (1330, 1420));
    await state.prefs.setAutoNext(false);
    await open(tester);
    final offer = find.byKey(const ValueKey('next-episode-countdown'));
    await settleIo(tester, () => offer.evaluate().isNotEmpty);
    await tester.pump(const Duration(seconds: 12));
    expect(find.text('立即播放'), findsOneWidget);
    expect(player.creations, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('intro countdown disabled never auto-seeks', (tester) async {
    await seedIntro(tester);
    await state.prefs.setOpeningSkipMode('off');
    await open(tester);
    await tester.pump(const Duration(seconds: 10));
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    expect(
        player.seeks.where((seek) => seek.inMilliseconds == 250776), isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('intro countdown accepts OP after a long cold open',
      (tester) async {
    await seedIntro(tester, at: 574, interval: (570, 660));
    await open(tester);
    await settleIo(
        tester,
        () =>
            find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty &&
            player.playing);
    player.actual += const Duration(seconds: 9);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.seeks.last.inSeconds, 660);
    player.actual = const Duration(seconds: 660);
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('intro countdown waits for native buffering to finish',
      (tester) async {
    await seedIntro(tester);
    await open(tester);
    await settleIo(
        tester,
        () =>
            find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty &&
            player.playing);
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingStart));
    await tester.pump();
    await tester.pump(const Duration(seconds: 10));
    expect(
        player.seeks.where((seek) => seek.inMilliseconds == 250776), isEmpty);
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingEnd));
    await tester.pump();
    player.actual += const Duration(seconds: 9);
    await tester.pump(const Duration(milliseconds: 350));
    player.actual = const Duration(milliseconds: 250776);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.seeks.last.inMilliseconds, 250776);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('intro countdown cancels the old episode and resets for the next',
      (tester) async {
    await seedIntro(tester);
    await open(tester);
    await settleIo(
        tester,
        () =>
            find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty &&
            player.playing);
    await tester.tap(find.byKey(const ValueKey('cancel-intro')));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(seconds: 8));
    expect(
        player.seeks.where((seek) => seek.inMilliseconds == 250776), isEmpty);
    await tester.tap(find.byKey(const ValueKey('episode-2')));
    await settleIo(
        tester,
        () =>
            player.creations == 2 &&
            find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty);
    player.actual += const Duration(seconds: 9);
    await tester.pump(const Duration(milliseconds: 350));
    player.actual = const Duration(milliseconds: 250776);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.seeks.where((seek) => seek.inMilliseconds == 250776),
        hasLength(1));
    await tester.pumpWidget(const SizedBox());
  });

  for (final phone in [false, true]) {
    testWidgets('intro countdown confirms from TV focus (phone=$phone)',
        (tester) async {
      Device.tv = true;
      addTearDown(() => Device.tv = false);
      await seedIntro(tester);
      await open(tester, size: const Size(1280, 720));
      await settleIo(
          tester,
          () =>
              find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty &&
              player.playing);
      await tester.pump();
      // 卡片不拿焦點: 確認鍵就是接受, 上面也是這樣寫的
      expect(
          tester
              .widget<TvOfferCard>(
                  find.byKey(const ValueKey('intro-countdown')))
              .armed,
          isTrue);
      expect(FocusManager.instance.primaryFocus!.debugLabel, 'player-surface');
      if (phone) {
        RemoteKeys.press(RemoteKey.ok);
      } else {
        await tester.sendKeyEvent(LogicalKeyboardKey.select);
      }
      await tester.pump();
      player.actual = const Duration(milliseconds: 250776);
      await tester.pump(const Duration(milliseconds: 350));
      expect(player.seeks.last.inMilliseconds, 250776);
      expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets(
      'intro countdown leaves the TV keys alone and stops under the side panel',
      (tester) async {
    Device.tv = true;
    addTearDown(() => Device.tv = false);
    // 從片頭中段進來: 倒退十秒還在提示的範圍裡 (片頭前六秒 ~ 片尾前五秒)
    await seedIntro(tester, at: 170);
    await open(tester, size: const Size(960, 540));
    await settleIo(
        tester,
        () =>
            find.byKey(const ValueKey('skip-intro')).evaluate().isNotEmpty &&
            player.playing);
    await tester.pump();
    TvOfferCard card() => tester
        .widget<TvOfferCard>(find.byKey(const ValueKey('intro-countdown')));
    bool onPlay() => tester
        .widget<TvActionButton>(find.byKey(const ValueKey('tv-action-play')))
        .focused;
    // 卡片跳出來的時候左右照樣是跳轉, 不會被它搶去在兩顆按鈕之間移動
    final seeks = player.seeks.length;
    RemoteKeys.press(RemoteKey.left);
    await tester.pump(const Duration(milliseconds: 150));
    expect(player.seeks, hasLength(seeks + 1));
    player.actual = player.seeks.last;
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('skip-intro')), findsOneWidget);

    // 游標移到底下那排按鈕: 確認鍵是按那顆鈕, 不是接受卡片
    RemoteKeys.press(RemoteKey.up);
    await tester.pump();
    RemoteKeys.press(RemoteKey.down);
    await tester.pump();
    expect(onPlay(), isTrue);
    expect(card().armed, isFalse);
    RemoteKeys.press(RemoteKey.ok);
    await tester.pump();
    expect(player.playing, isFalse);
    await tester.pump(const Duration(seconds: 10));
    expect(find.byKey(const ValueKey('skip-intro')), findsOneWidget);
    expect(
        player.seeks.where((seek) => seek.inMilliseconds == 250776), isEmpty);
    RemoteKeys.press(RemoteKey.playPause);
    await tester.pump();

    // 右側面板蓋住卡片的時候倒數停住
    await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu,
        platform: 'android');
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('播放設定'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    expect(
        player.seeks.where((seek) => seek.inMilliseconds == 250776), isEmpty);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('播放設定'), findsNothing);
    // 倒數是從進來那一秒 (170) 算九秒, 倒退過所以還要走二十秒才到
    player.actual += const Duration(seconds: 20);
    await tester.pump(const Duration(milliseconds: 350));
    player.actual = const Duration(milliseconds: 250776);
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.seeks.last.inMilliseconds, 250776);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('intro countdown entering with hidden controls consumes TV Back',
      (tester) async {
    Device.tv = true;
    addTearDown(() => Device.tv = false);
    await seedIntro(tester, at: 150);
    await open(tester, size: const Size(1280, 720));
    await settleIo(
        tester,
        () =>
            find.byType(IntroSkipPrompt).evaluate().isNotEmpty &&
            player.playing);
    await tester.pump(const Duration(seconds: 5));
    expect(find.byKey(const ValueKey('tv-hud')), findsNothing);
    player.actual = const Duration(seconds: 162);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(find.byKey(const ValueKey('skip-intro')), findsOneWidget);
    expect(
        tester
            .widget<PopScope>(find.byWidgetPredicate((w) => w is PopScope))
            .canPop,
        isFalse);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(seconds: 10));
    expect(find.byKey(const ValueKey('skip-intro')), findsNothing);
    expect(
        player.seeks.where((seek) => seek.inMilliseconds == 250776), isEmpty);
    expect(find.byType(WatchPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'old native positions cannot undo a pending seek; latest drag wins',
      (tester) async {
    await open(tester);
    seek(tester, 300);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 2));
    expect(tester.widget<Slider>(find.byType(Slider)).value, 300);
    expect(player.playing, true,
        reason: '先允許原生輸出, 但舊位置仍不可覆蓋等待中的目標');
    seek(tester, 420);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump(const Duration(milliseconds: 150));
    expect(tester.widget<Slider>(find.byType(Slider)).value, 420);
    expect(player.seeks.last.inSeconds, 420);
    player.actual = const Duration(seconds: 420);
    await tester.pump(const Duration(milliseconds: 150));
    expect(player.playing, true);
    expect(state.watchTimeOf('1')?.time, 420);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
  testWidgets('tablet defaults allow vertical brightness and volume gestures',
      (tester) async {
    await open(tester);
    final surface = find
        .byType(ColoredBox)
        .evaluate()
        .where((e) => (e.widget as ColoredBox).color == const Color(0xFF384054))
        .first;
    final box = surface.renderObject! as RenderBox;
    // 往下滑 = 調暗 / 調小, 而且要真的打到系統那一層去
    await tester.dragFrom(
        box.localToGlobal(Offset(box.size.width * .2, box.size.height * .4)),
        const Offset(0, 60));
    await tester.pump();
    expect(levels.brightness, lessThan(1));
    await tester.dragFrom(
        box.localToGlobal(Offset(box.size.width * .8, box.size.height * .4)),
        const Offset(0, 60));
    await tester.pump();
    expect(levels.volume, lessThan(1));
    // 播放器自己的音量一律開滿, 衰減交給系統, 免得兩層乘起來
    expect(player.volume, 1);
    await tester.tap(find.text('1.0x'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('0.25x'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('tapping the timeline never seeks in phone or tablet layouts',
      (tester) async {
    await open(tester, size: const Size(390, 844));
    for (final size in [
      const Size(390, 844),
      const Size(844, 390),
      const Size(1024, 1366),
    ]) {
      await resizeViewport(tester, size);
      await tester.pump();
      final timeline = find.byKey(const ValueKey('player-timeline'));
      final rect = tester.getRect(timeline);
      final before = tester.widget<Slider>(timeline).value;
      for (final fraction in [.25, .75]) {
        await tester
            .tapAt(Offset(rect.left + rect.width * fraction, rect.center.dy));
        await tester.pump(const Duration(milliseconds: 300));
        expect(player.seeks, isEmpty);
        expect(tester.widget<Slider>(timeline).value, closeTo(before, 1));
        expect(find.byKey(const ValueKey('seek-preview')), findsNothing);
      }
    }
    expect(player.playing, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'timeline dragging seeks once on release without jumping on touch',
      (tester) async {
    await open(tester, size: const Size(844, 390));
    final timeline = find.byKey(const ValueKey('player-timeline'));
    final rect = tester.getRect(timeline);
    final before = tester.widget<Slider>(timeline).value;
    final gesture = await tester
        .startGesture(Offset(rect.left + rect.width * .5, rect.center.dy));
    await tester.pump(const Duration(milliseconds: 150));
    expect(tester.widget<Slider>(timeline).value, closeTo(before, 1));
    expect(player.seeks, isEmpty);
    await gesture.moveBy(const Offset(80, 0));
    await tester.pump();
    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(tester.widget<Slider>(timeline).value, greaterThan(before));
    expect(player.seeks, isEmpty);
    final target = tester.widget<Slider>(timeline).value;
    await gesture.up();
    await tester.pump(const Duration(milliseconds: 300));
    expect(player.seeks, hasLength(1));
    expect(player.seeks.single.inMilliseconds / 1000, closeTo(target, .01));
    player.actual = player.seeks.single;
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('tap seeking stays off until the player settings enable it',
      (tester) async {
    await open(tester, size: const Size(844, 390));
    expect(state.prefs.playerTapSeek, isFalse);
    final timeline = find.byKey(const ValueKey('player-timeline'));
    Future<void> tapThreeQuarters() async {
      if (timeline.evaluate().isEmpty) {
        await tester.tapAt(const Offset(422, 150));
        await tester.pump(const Duration(milliseconds: 300));
      }
      final rect = tester.getRect(timeline);
      await tester
          .tapAt(Offset(rect.left + rect.width * .75, rect.center.dy));
      await tester.pump(const Duration(milliseconds: 300));
    }

    await tapThreeQuarters();
    expect(player.seeks, isEmpty);

    await tester.tap(find.byTooltip('設定'));
    await tester.pump(const Duration(milliseconds: 300));
    final setting = find.widgetWithText(SwitchListTile, '輕點進度條跳轉');
    await tester.scrollUntilVisible(setting, 200,
        scrollable: find.byType(Scrollable).last);
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<SwitchListTile>(setting).value, isFalse);
    await tester.tap(setting);
    await tester.pump();
    expect(state.prefs.playerTapSeek, isTrue);
    expect(tester.widget<SwitchListTile>(setting).value, isTrue);
    Navigator.of(tester.element(setting)).pop();
    await tester.pump(const Duration(milliseconds: 300));

    await tapThreeQuarters();
    final max = tester.widget<Slider>(timeline).max;
    expect(player.seeks, hasLength(1));
    expect(player.seeks.single.inMilliseconds / 1000,
        closeTo(max * .75, max * .1));
    player.actual = player.seeks.single;
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpWidget(const SizedBox());
  });

  Future<void> swipeLevels(WidgetTester tester) async {
    final surface = find.byType(ColoredBox).evaluate().firstWhere(
        (e) => (e.widget as ColoredBox).color == const Color(0xFF384054));
    final box = surface.renderObject! as RenderBox;
    for (final side in [.2, .8]) {
      await tester.dragFrom(
          box.localToGlobal(
              Offset(box.size.width * side, box.size.height * .4)),
          const Offset(0, 60));
      await tester.pump();
    }
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> toggleLevelGestures(WidgetTester tester) async {
    await tester.tap(find.byTooltip('設定'));
    await tester.pump(const Duration(milliseconds: 300));
    final setting = find.widgetWithText(SwitchListTile, '上下滑動調整亮度與音量');
    await tester.scrollUntilVisible(setting, 200,
        scrollable: find.byType(Scrollable).last);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(setting);
    await tester.pump();
    Navigator.of(tester.element(setting)).pop();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('phone swipes default off and player settings can enable them',
      (tester) async {
    await open(tester, size: const Size(390, 844));
    for (final size in [const Size(390, 844), const Size(844, 390)]) {
      await resizeViewport(tester, size);
      await tester.pump();
      await swipeLevels(tester);
      expect(levels.brightness, 1);
      expect(levels.volume, 1);
      expect(find.textContaining('畫面亮度 100%'), findsNothing);
    }
    await toggleLevelGestures(tester);
    expect(state.prefs.playerLevelGestures(isTablet: false), isTrue);
    expect(
        (await SharedPreferences.getInstance())
            .getBool('agp-player-level-gestures'),
        isTrue);
    await swipeLevels(tester);
    expect(levels.brightness, lessThan(1));
    expect(levels.volume, lessThan(1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('iPad swipes can be disabled and stay off in split view',
      (tester) async {
    await open(tester, size: const Size(1024, 1366));
    await toggleLevelGestures(tester);
    expect(state.prefs.playerLevelGestures(isTablet: true), isFalse);
    await swipeLevels(tester);
    expect(levels.brightness, 1);
    expect(levels.volume, 1);
    await resizeViewport(tester, const Size(390, 1366));
    tester.view.display.size = const Size(1024, 1366);
    await tester.pump();
    await swipeLevels(tester);
    expect(levels.brightness, 1);
    expect(levels.volume, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('iPad split view retains the enabled tablet default',
      (tester) async {
    await open(tester, size: const Size(1024, 1366));
    await resizeViewport(tester, const Size(390, 1366));
    tester.view.display.size = const Size(1024, 1366);
    await tester.pump();
    await swipeLevels(tester);
    expect(levels.brightness, lessThan(1));
    expect(levels.volume, lessThan(1));
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('dragging shows the selected frame without seeking until release',
      (tester) async {
    const channel = MethodChannel('plugins.justsoft.xyz/video_thumbnail');
    final times = <int>[];
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawRect(const Rect.fromLTWH(0, 0, 320, 180),
        Paint()..color = const Color(0xFF225566));
    canvas.drawCircle(
        const Offset(248, 45), 24, Paint()..color = const Color(0xFFFFC96B));
    final mountain = Path()
      ..moveTo(0, 180)
      ..lineTo(115, 38)
      ..lineTo(250, 180)
      ..close();
    canvas.drawPath(mountain, Paint()..color = const Color(0xFF67A898));
    final picture = recorder.endRecording();
    await tester.runAsync(() async {
      final raster = await picture.toImage(320, 180);
      final bytes = await raster.toByteData(format: ui.ImageByteFormat.png);
      player.frame = bytes!.buffer.asUint8List();
      raster.dispose();
    });
    picture.dispose();
    final frameFile = Platform.environment['AGP_FRAME_FILE'];
    if (frameFile != null) {
      player.frame = await tester.runAsync(() => File(frameFile).readAsBytes());
    }
    state.client.seedSeriesJson('1', {
      'animeSn': 'a1',
      'videoSn': '1',
      'title': 'BLEACH 死神 千年血戰篇',
      'content': '黑崎一護與同伴們迎向新的戰鬥。',
      'groups': [
        {
          'name': '',
          'episodes': [
            for (var i = 1; i <= 12; i++)
              {'videoSn': '$i', 'episode': '$i', 'local': true},
          ]
        }
      ],
    });
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel,
        (call) async {
      times.add(call.arguments['timeMs'] as int);
      return player.frame;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null));
    await open(tester);
    await resizeViewport(tester, const Size(390, 844));
    await tester.pump();
    final slider = tester.widget<Slider>(find.byType(Slider));
    slider.onChangeStart!(254);
    slider.onChanged!(254);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump();
    expect(times, [254000]);
    expect(player.seeks, isEmpty);
    expect(player.playing, true);
    expect(find.text('04:14'), findsOneWidget);
    expect(find.byKey(const ValueKey('seek-preview')), findsOneWidget);
    final preview = tester.getRect(find.byKey(const ValueKey('seek-preview')));
    final track = tester.getRect(find.byKey(const ValueKey('player-timeline')));
    expect(preview.bottom, lessThanOrEqualTo(track.top));
    expect(preview.left, greaterThanOrEqualTo(0));
    expect(preview.right, lessThanOrEqualTo(390));
    expect(tester.takeException(), isNull);
    if (Platform.environment['AGP_PLAYER_CAPTURE'] == '1') {
      for (final target in [
        ('player-preview-phone', const Size(390, 844)),
        ('player-preview-landscape', const Size(1000, 650)),
        ('player-preview-fullscreen', const Size(1280, 720)),
      ]) {
        if (target.$1.endsWith('fullscreen')) {
          await tester.tap(find.byTooltip('全螢幕'));
        }
        await resizeViewport(tester, target.$2);
        await tester.pump(const Duration(milliseconds: 300));
        if (target.$1.endsWith('fullscreen')) {
          final timeline = tester.widget<Slider>(find.byType(Slider));
          timeline.onChangeStart!(254);
          timeline.onChanged!(254);
          await tester.pump(const Duration(milliseconds: 200));
        }
        await settleImages(tester);
        final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(const ValueKey('capture')));
        await tester.runAsync(() async {
          final image = await boundary.toImage(pixelRatio: 2);
          final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
          await File('../.agpwork/${target.$1}.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          image.dispose();
        });
      }
    }
    player.actual = const Duration(seconds: 254);
    tester.widget<Slider>(find.byType(Slider)).onChangeEnd!(254);
    await tester.pump(const Duration(milliseconds: 300));
    expect(player.seeks.last.inSeconds, 254);
    expect(find.byKey(const ValueKey('seek-preview')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'phone and landscape controls fit and pending seek can be disposed',
      (tester) async {
    await open(tester);
    await resizeViewport(tester, const Size(390, 844));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('全螢幕'));
    await resizeViewport(tester, const Size(1000, 650));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.takeException(), isNull);
    if (Platform.environment['AGP_PLAYER_CAPTURE'] == '1') {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('capture')));
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('../.agpwork/player-controls.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }
    seek(tester, 550);
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
  });
  Offset middle(WidgetTester tester) {
    final element = find.byType(ColoredBox).evaluate().firstWhere(
        (e) => (e.widget as ColoredBox).color == const Color(0xFF384054));
    final box = element.renderObject! as RenderBox;
    return box.localToGlobal(box.size.center(Offset.zero));
  }

  testWidgets('center double tap toggles playback without seeking',
      (tester) async {
    await open(tester);
    final center = middle(tester);
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 300));
    expect(player.playing, false);
    expect(player.seeks, isEmpty);
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(center);
    await tester.pump(const Duration(milliseconds: 300));
    expect(player.playing, true);
    expect(player.seeks, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('boost label persists until release and restores original speed',
      (tester) async {
    await open(tester);
    final gesture = await tester.startGesture(middle(tester));
    await tester.pump(const Duration(milliseconds: 600));
    expect(player.speed, 2);
    expect(find.text('2x 倍速中'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('2x 倍速中'), findsOneWidget);
    await gesture.up();
    await tester.pump();
    expect(player.speed, 1);
    expect(find.text('2x 倍速中'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('background resume preserves the controller and never seeks',
      (tester) async {
    await open(tester);
    final count = player.creations;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    expect(player.playing, false);
    await tester.pump(const Duration(seconds: 20));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(player.playing, true);
    expect(player.creations, count);
    expect(player.seeks, isEmpty);
    // An intentional pause must remain paused after another background round trip.
    await tester.tapAt(middle(tester));
    await tester.pump(const Duration(milliseconds: 70));
    await tester.tapAt(middle(tester));
    await tester.pump(const Duration(milliseconds: 300));
    expect(player.playing, false);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(player.playing, false);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
      'tablet layout uses available width; fit is fullscreen only with large targets',
      (tester) async {
    await open(tester);
    await resizeViewport(tester, const Size(1280, 882));
    await tester.pump();
    if (Platform.environment['AGP_PLAYER_CAPTURE'] == '1') {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('capture')));
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('../.agpwork/player-tablet.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }
    expect(find.byTooltip('畫面比例'), findsNothing);
    final settings = find.byTooltip('設定');
    expect(tester.getSize(settings).width, greaterThanOrEqualTo(48));
    expect(tester.getSize(settings).height, greaterThanOrEqualTo(48));
    await tester.tap(find.byTooltip('全螢幕'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byTooltip('畫面比例'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('離開全螢幕'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byTooltip('畫面比例'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
      'reference player keeps controls below the picture center and synopsis collapsed',
      (tester) async {
    final frameFile = Platform.environment['AGP_FRAME_FILE'];
    if (frameFile != null) {
      player.frame = await tester.runAsync(() => File(frameFile).readAsBytes());
    }
    state.client.seedSeriesJson('1', {
      'animeSn': 'a1',
      'videoSn': '1',
      'title': 'BLEACH 死神 千年血戰篇',
      'seasonStart': '2022 / 10',
      'director': '田口智久',
      'publisher': '木棉花',
      'score': 4.9,
      'popular': '1250000',
      'tags': ['動作', '奇幻', '冒險'],
      'content': List.filled(20, '黑崎一護與同伴們迎向新的戰鬥。').join(),
      'groups': [
        {
          'name': '',
          'episodes': [
            for (var i = 1; i <= 12; i++)
              {'videoSn': '$i', 'episode': '$i', 'local': true},
          ]
        }
      ],
    });
    await open(tester, mode: Brightness.light);
    await resizeViewport(tester, const Size(1280, 882));
    await tester.pump();
    expect(find.byKey(const ValueKey('series-synopsis')), findsNothing);
    expect(tester.getSize(find.byKey(const ValueKey('series-info'))).height,
        lessThan(340));
    final timeline =
        tester.getRect(find.byKey(const ValueKey('player-timeline')));
    final play = tester.getRect(find.byTooltip('暫停'));
    expect(play.center.dx, greaterThan(timeline.center.dx));
    expect(play.bottom, lessThanOrEqualTo(timeline.top));
    expect(timeline.top - play.bottom, lessThan(20));
    expect(find.text('1.0x'), findsOneWidget);
    expect(find.byTooltip('選集'), findsOneWidget);
    expect(tester.getCenter(find.byTooltip('快轉 10 秒')).dx,
        greaterThan(tester.getCenter(find.byTooltip('倒退 10 秒')).dx));
    if (Platform.environment['AGP_PLAYER_CAPTURE'] == '1') {
      var fullscreen = false;
      for (final target in [
        ('player-reference-tablet', const Size(1280, 882)),
        ('player-reference-phone-small', const Size(320, 568)),
        ('player-reference-phone', const Size(390, 844)),
        ('player-reference-phone-large', const Size(430, 932)),
        ('player-reference-phone-landscape', const Size(844, 390)),
        ('player-reference-phone-fullscreen', const Size(844, 390)),
        ('player-reference-fullscreen', const Size(1280, 720)),
      ]) {
        final nextFullscreen = target.$1.endsWith('fullscreen');
        if (nextFullscreen != fullscreen) {
          await tester.tap(find.byTooltip(fullscreen ? '離開全螢幕' : '全螢幕'));
          fullscreen = nextFullscreen;
        }
        await resizeViewport(tester, target.$2);
        await tester.pump(const Duration(milliseconds: 300));
        await settleImages(tester);
        await tester.runAsync(() async {
          final raster = await tester
              .renderObject<RenderRepaintBoundary>(
                  find.byKey(const ValueKey('capture')))
              .toImage();
          final bytes = await raster.toByteData(format: ui.ImageByteFormat.png);
          await File('../.agpwork/${target.$1}.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          raster.dispose();
        });
      }
      await tester.tap(find.byTooltip('離開全螢幕'));
      await resizeViewport(tester, const Size(1280, 882));
      await tester.pump(const Duration(milliseconds: 350));
    }
    await tester.tap(find.text('查看更多'));
    await tester.pump();
    expect(find.byKey(const ValueKey('series-synopsis')), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
      'phone tools leave the picture clear and episode tabs preserve playback',
      (tester) async {
    state.client.seedSeriesJson('1', {
      'videoSn': '1',
      'title': '手機播放測試',
      'content': '作品的劇情簡介。',
      'groups': [
        {
          'name': '',
          'episodes': [
            for (var i = 1; i <= 12; i++)
              {'videoSn': '$i', 'episode': '$i', 'local': true},
          ],
        },
      ],
    });
    await open(tester, mode: Brightness.light);
    tester.view.padding = const FakeViewPadding(top: 44, bottom: 34);
    addTearDown(tester.view.resetPadding);
    for (final size in [
      const Size(320, 568),
      const Size(390, 844),
      const Size(430, 932),
    ]) {
      await resizeViewport(tester, size);
      await tester.pump();
      final surface =
          tester.getRect(find.byKey(const ValueKey('player-surface')));
      final tools =
          tester.getRect(find.byKey(const ValueKey('mobile-player-tools')));
      final play = tester.getRect(find.byTooltip('暫停'));
      expect(surface.width / surface.height, closeTo(16 / 9, .01));
      expect(tools.top, greaterThanOrEqualTo(surface.bottom));
      expect(play.center.dy, greaterThan(surface.top + surface.height * .6));
      expect(play.width, greaterThanOrEqualTo(48));
      expect(find.byTooltip('設定').hitTestable(), findsOneWidget);
      expect(find.byTooltip('全螢幕').hitTestable(), findsOneWidget);
      expect(find.byKey(const ValueKey('episode-2')).hitTestable(),
          findsOneWidget);
      expect(find.byKey(const ValueKey('series-info')), findsNothing);
      expect(tester.takeException(), isNull);
    }
    for (final size in [const Size(568, 320), const Size(844, 390)]) {
      await resizeViewport(tester, size);
      await tester.pump();
      final surface =
          tester.getRect(find.byKey(const ValueKey('player-surface')));
      final episode = tester.getRect(find.byKey(const ValueKey('episode-2')));
      expect(surface.width, greaterThan(size.width / 2));
      expect(episode.left, greaterThanOrEqualTo(surface.right));
      expect(episode.width, greaterThanOrEqualTo(48));
      expect(find.byKey(const ValueKey('episode-2')).hitTestable(),
          findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await resizeViewport(tester, const Size(390, 844));
    await tester.pump();
    await tester.tap(find.text('簡介'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('series-synopsis')), findsOneWidget);
    expect(find.byKey(const ValueKey('episode-2')), findsNothing);
    expect(player.creations, 1);
    expect(player.playing, isTrue);
    await tester.tap(find.byTooltip('全螢幕'));
    await resizeViewport(tester, const Size(844, 390));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('mobile-player-tools')), findsNothing);
    expect(find.byTooltip('離開全螢幕').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byTooltip('離開全螢幕'));
    await resizeViewport(tester, const Size(390, 844));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byKey(const ValueKey('series-synopsis')), findsOneWidget);
    await tester.tap(find.text('選集'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(
        find.byKey(const ValueKey('episode-2')).hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('暫停'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.playing, isFalse);
    expect(player.creations, 1);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
  for (final mode in [Brightness.light, Brightness.dark]) {
    testWidgets('small phone supports large text and menus in ${mode.name}',
        (tester) async {
      await state.prefs.setRate(1);
      addTearDown(() => state.prefs.setRate(1));
      state.client.seedSeriesJson('1', {
        'videoSn': '1',
        'title': 'BLEACH 死神 千年血戰篇',
        'groups': [
          {
            'name': '',
            'episodes': [
              for (var i = 1; i <= 12; i++)
                {'videoSn': '$i', 'episode': '$i', 'local': true},
            ],
          },
        ],
      });
      final frameFile = Platform.environment['AGP_FRAME_FILE'];
      if (frameFile != null) {
        player.frame =
            await tester.runAsync(() => File(frameFile).readAsBytes());
      }
      await open(tester, mode: mode, scale: 1.8);
      await resizeViewport(tester, const Size(320, 640));
      await tester.pump();
      expect(find.byTooltip('設定').hitTestable(), findsOneWidget);
      expect(find.byTooltip('全螢幕').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      if (Platform.environment['AGP_PLAYER_CAPTURE'] == '1') {
        await settleImages(tester);
        await tester.runAsync(() async {
          final raster = await tester
              .renderObject<RenderRepaintBoundary>(
                  find.byKey(const ValueKey('capture')))
              .toImage();
          final bytes = await raster.toByteData(format: ui.ImageByteFormat.png);
          await File('../.agpwork/player-large-text-${mode.name}.png')
              .writeAsBytes(bytes!.buffer.asUint8List());
          raster.dispose();
        });
      }
      await tester.tap(find.byTooltip('1.0x'));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.ensureVisible(find.text('1.5x'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('1.5x').hitTestable(), findsOneWidget);
      await tester.tap(find.text('1.5x'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(player.speed, 1.5);
      await tester.tap(find.byTooltip('設定'));
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('播放設定'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });
  }
  testWidgets(
      'a full season is visible below the player without scrolling on tablets',
      (tester) async {
    state.client.seedSeriesJson('1', {
      'videoSn': '1',
      'title': '平板選集',
      'groups': [
        {
          'name': '第一季',
          'episodes': [
            for (var i = 1; i <= 13; i++)
              {'videoSn': '$i', 'episode': '$i', 'local': true},
          ]
        }
      ],
    });
    await open(tester, mode: Brightness.light);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 20);
    addTearDown(tester.view.resetPadding);
    for (final size in [
      const Size(1280, 720),
      const Size(1024, 600),
      const Size(1000, 650)
    ]) {
      await resizeViewport(tester, size);
      await tester.pump();
      final last = find.byKey(const ValueKey('episode-13'));
      expect(last, findsOneWidget);
      expect(tester.getRect(last).bottom, lessThanOrEqualTo(size.height - 20));
      expect(last.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('reopening the same episode reuses the parked native player',
      (tester) async {
    // 從觀看紀錄退出去再點回同一集: 原生播放器還停在架上, 不該再 initialize
    // 一次 —— 重開一次要把檔頭整個重新要一遍, 那就是回來時空等的那幾秒.
    await open(tester);
    expect(player.creations, 1);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    await tester.pumpWidget(RepaintBoundary(
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(fontFamily: 'Roboto'),
            home: WatchPage(state: state, sn: '1'))));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(player.creations, 1);
    expect(find.byType(Slider), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets(
      'inline controls stay compact and only fullscreen pays the bottom safe area',
      (tester) async {
    await open(tester);
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 34);
    addTearDown(tester.view.resetPadding);
    await resizeViewport(tester, const Size(1280, 882));
    await tester.pump();
    Rect surface() =>
        tester.getRect(find.byKey(const ValueKey('player-surface')));
    final button = tester.getRect(find.byTooltip('全螢幕'));
    expect(surface().bottom - button.bottom, closeTo(4, 1));
    expect(button.size.height, greaterThanOrEqualTo(48));
    final timeline =
        tester.getRect(find.byKey(const ValueKey('player-timeline')));
    expect(surface().bottom - timeline.center.dy, lessThanOrEqualTo(70));
    await tester.tap(find.byTooltip('全螢幕'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(surface().bottom - tester.getRect(find.byTooltip('離開全螢幕')).bottom,
        closeTo(4 + 34 / tester.view.devicePixelRatio, 1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
      'danmaku stays on the video without a list below the episode grid',
      (tester) async {
    await tester.runAsync(() async {
      final ass = await File('../tests/fixtures/sample.ass').readAsString();
      await state.downloads.writeCachedDanmaku('1', ass);
      expect(await state.downloads.readCachedDanmaku('1'), isNotNull);
    });
    await open(tester);
    for (var i = 0;
        i < 10 && find.byType(DanmakuOverlay).evaluate().isEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.byType(DanmakuOverlay), findsOneWidget);
    expect(tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay)).comments,
        isNotEmpty);
    expect(tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay)).lowPower,
        isFalse);
    expect(find.text('彈幕'), findsNothing);
    expect(find.textContaining('這一集沒有彈幕'), findsNothing);
    await tester.tap(find.byTooltip('關閉彈幕'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(DanmakuOverlay), findsNothing);
    await tester.tap(find.byTooltip('開啟彈幕'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.byType(DanmakuOverlay), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('彈幕很多的集數: 在背景解析, 一條都不少', (tester) async {
    // 熱門的集數彈幕上萬行. 大到這個程度的檔改在背景 isolate 解析, 不在開播
    // 那一刻卡住畫面 —— 但解析出來的結果要跟原本一模一樣.
    const lines = 4000;
    final ass = StringBuffer('[Script Info]\nScriptType: v4.00+\n\n[Events]\n');
    for (var i = 0; i < lines; i++) {
      final seconds = (i * 0.3).toStringAsFixed(2).padLeft(5, '0');
      ass.writeln('Dialogue: 0,0:00:$seconds,0:00:59.00,Roll,,0,0,0,,'
          r'{\move(1920,50,-200,50)\1c&H4CFFFFFF}第 '
          '$i 條彈幕');
    }
    expect(ass.length, greaterThan(kDanmakuParseInline),
        reason: '測試資料要大到會走背景解析那一條');
    await tester.runAsync(
        () => state.downloads.writeCachedDanmaku('1', ass.toString()));

    await open(tester);
    for (var i = 0;
        i < 100 && find.byType(DanmakuOverlay).evaluate().isEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    final overlay = tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay));
    expect(overlay.comments.length, lines);
    expect(overlay.comments.first.text, '第 0 條彈幕');
    expect(overlay.comments.last.start, closeTo((lines - 1) * 0.3, 0.01));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a different episode cannot adopt the parked player',
      (tester) async {
    await open(tester);
    expect(player.creations, 1);
    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    await tester.pumpWidget(RepaintBoundary(
        child: MaterialApp(
            debugShowCheckedModeBanner: false,
            theme: ThemeData(fontFamily: 'Roboto'),
            home: WatchPage(state: state, sn: '2'))));
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(player.creations, 2);
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('fullscreen toggle keeps the rightmost slot in both modes',
      (tester) async {
    // 進出全螢幕會多一顆「畫面比例」出來. 它要是插在全螢幕鍵右邊, 整排就往
    // 左挪一格, 使用者照原來的位置按下去按到的是畫面比例 —— 動畫瘋不會這樣,
    // 這裡把「最右邊永遠是全螢幕」釘住.
    await open(tester);
    await resizeViewport(tester, const Size(1280, 882));
    await tester.pump();
    double x(String tooltip) => tester.getCenter(find.byTooltip(tooltip)).dx;
    expect(x('全螢幕'), greaterThan(x('設定')));
    await tester.tap(find.byTooltip('全螢幕'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(x('離開全螢幕'), greaterThan(x('畫面比例')));
    expect(x('畫面比例'), greaterThan(x('設定')));
    await tester.pumpWidget(const SizedBox());
  });
  testWidgets('在已下載的邊緣卡住不算整集看完', (tester) async {
    await open(tester);

    // 走到片尾再卡住. ExoPlayer 重新緩衝時 isPlaying 會變 false, 位置又停在
    // duration 上 —— 跟「播完了」長得一模一樣. 邊看邊下載的 playlist 沒有
    // ENDLIST, duration 只算到目前產出的那一段, 所以網路一慢, 看到一半就會
    // 被判定成整集看完: 進度歸零, 而且自動跳下一集.
    player.actual = const Duration(seconds: 600);
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingStart));
    player.events.add(VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(state.watchTimeOf('1')?.ended, isNot(true), reason: '還在緩衝就被當成看完了');

    // 但真的播完了還是要認得出來
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingEnd));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(state.watchTimeOf('1')?.ended, isTrue,
        reason: '緩衝完了, 位置也在片尾 —— 這次是真的看完了');

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
  // 在 120Hz 的 iPad 上, 只要有一個 ticker 在跑, 整個畫面 (連影片) 每秒就要
  // 重新合成一百二十次. 以前播放頁一打開就掛著一個永遠不停的 ticker, 暫停著
  // 一張靜止的畫面也照樣在燒電.
  testWidgets('沒有東西在動的時候, 播放頁不再每一幀重新合成', (tester) async {
    await open(tester);
    expect(player.playing, isTrue);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: '在播但沒有彈幕: 影片的畫面是原生那一層在送, 這一層不必每一幀重畫');

    await tester.tap(find.byTooltip('暫停'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(player.playing, isFalse);
    // 按鈕的水波紋動畫跑完
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: '暫停著一張靜止的畫面, 卻還在每一幀重畫');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('有彈幕的時候, 暫停下來彈幕層也跟著停', (tester) async {
    await tester.runAsync(() async {
      final ass = await File('../tests/fixtures/sample.ass').readAsString();
      await state.downloads.writeCachedDanmaku('1', ass);
    });
    await open(tester);
    for (var i = 0;
        i < 10 && find.byType(DanmakuOverlay).evaluate().isEmpty;
        i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump();
    }
    expect(find.byType(DanmakuOverlay), findsOneWidget);

    await tester.tap(find.byTooltip('暫停'));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump(const Duration(seconds: 2));
    expect(tester.binding.hasScheduledFrame, isFalse,
        reason: '暫停了, 彈幕層的 ticker 還在空轉');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('續播: 跳到上次的位置就按播放, 不先等緩衝完', (tester) async {
    // 從觀看紀錄接著看: 開起來先跳到上次的位置. 那裡還沒載過, 播放器一定在
    // 緩衝 —— 以前還要再等「緩衝完」(最多 1.2 秒) 才肯按播放, 每一次續播的
    // 開頭都白白多等那一段.
    state.noteWatchTime(
        '1', WatchTime(time: 300, duration: 600, timestamp: 1));
    player.actual = const Duration(seconds: 300);
    player.bufferOnSeek = true;
    await open(tester);
    expect(player.seeks.last.inSeconds, 300);
    expect(player.playing, isTrue, reason: '位置已經到了, 卻還在等緩衝完才按播放');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  // 「1 B/s 然後就永遠卡住, 只能把 app 關掉重開」. 原生播放器等的那條連線
  // 死了, 它自己不會放棄 —— 播放頁要替使用者做他本來會做的事.
  testWidgets('卡在緩衝出不來: 先原地重新要, 再不行就把播放器重開', (tester) async {
    await open(tester);
    expect(player.playing, isTrue);
    final creations = player.creations;
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingStart));

    await tester.pump(const Duration(seconds: 10));
    expect(player.seeks, isEmpty, reason: '才卡十秒, 還不該出手 (可能只是慢)');

    // 這一條量不到速度 (沒走本機快取), 分不出慢跟死, 所以等半分鐘
    await tester.pump(const Duration(seconds: 22));
    expect(player.seeks, isNotEmpty, reason: '卡了半分鐘還在乾等');
    expect(player.seeks.last.inSeconds, 20, reason: '要在原地重新要, 不是跳走');
    expect(player.creations, creations, reason: '第一步只是原地重新要');

    // 原地重新要也沒用 (事件裡一直沒有 bufferingEnd): 整個重開
    await tester.pump(const Duration(seconds: 30));
    expect(player.creations, creations + 1, reason: '卡了一分鐘還是沒重開播放器');
    // 重開之後從同一個位置接著播
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(player.seeks.last.inSeconds, 20);
    expect(player.playing, isTrue);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('緩衝一下就好了的話什麼都不做', (tester) async {
    await open(tester);
    final creations = player.creations;
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingStart));
    await tester.pump(const Duration(seconds: 20));
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingEnd));
    await tester.pump(const Duration(seconds: 1));
    // 之後又卡, 要重新計時, 不是接著上一次的算
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingStart));
    await tester.pump(const Duration(seconds: 20));
    expect(player.seeks, isEmpty);
    expect(player.creations, creations);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('播到一半原生播放器報錯: 從同一個位置自己重開, 一直壞才放棄',
      (tester) async {
    await open(tester);
    final creations = player.creations;

    Future<void> fail() async {
      player.latest.addError(
          PlatformException(code: 'VideoError', message: '連線中斷'));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await fail();
    expect(player.creations, creations + 1, reason: '報錯之後畫面就停在那裡');
    expect(player.seeks.last.inSeconds, 20, reason: '重開之後沒有回到原來的位置');
    expect(find.textContaining('播放中斷:'), findsNothing);

    await fail();
    expect(player.creations, creations + 2);

    // 一分鐘內第三次: 這個片源多半真的壞了, 不要無限重開下去
    await fail();
    expect(player.creations, creations + 2);
    expect(find.textContaining('播放中斷:'), findsOneWidget);
    expect(find.text('重試'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('播放中記進度不驚動整個 app, 離開時才通知', (tester) async {
    // AppState 一通知, 壓在播放頁底下的五個分頁全部要重建一次. 播放中每十秒
    // 記一次進度, 看一集就是一百多次沒人看得到的重建.
    var notified = 0;
    void count() => notified++;
    state.addListener(count);
    addTearDown(() => state.removeListener(count));

    await open(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(state.watchTimeOf('1'), isNotNull, reason: '進度還是要記下來');
    expect(notified, 0, reason: '播放中的例行進度把整個 app 叫起來重建');

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    expect(notified, greaterThan(0), reason: '離開播放頁之後, 觀看紀錄要看得到最新進度');
  });

  testWidgets('看幾秒就退出去, 這一集也要留下進度', (tester) async {
    // 「更新觀看時間感覺不容易觸發」就是這一條: 以前本機那份跟伺服器那份綁在同
    // 一個十秒閘上, 而且 dispose 只落盤、不記位置 —— 開一集看八秒退出去, 這一集
    // 等於完全沒看過, 首頁的繼續觀看當然是空的.
    await open(tester);
    await tester.pump(const Duration(milliseconds: 100));
    player.actual = const Duration(seconds: 8);
    // 讓播放器回報一次新位置, 但遠不到十秒
    player.events.add(VideoEvent(
        eventType: VideoEventType.isPlayingStateUpdate, isPlaying: true));
    await tester.pump(const Duration(milliseconds: 200));

    await tester.pumpWidget(const SizedBox());
    await tester.pump();

    final saved = state.watchTimeOf('1');
    expect(saved, isNotNull, reason: '離開時一定要留下一筆');
    expect(saved!.time, greaterThanOrEqualTo(3),
        reason: '最後那幾秒不該因為十秒閘而消失');
  });

  testWidgets('每一集自己算自己的十秒窗, 換集不會吃掉新一集的開頭', (tester) async {
    // 上一集留下的時間戳如果跟著過來, 新的一集要等舊窗口過完才會記第一筆 ——
    // 一集開頭那幾秒就是這樣不見的.
    state.client.seedSeriesJson('1', {
      'videoSn': '1',
      'title': '換集進度測試',
      'groups': [
        {
          'name': '',
          'episodes': [
            {'videoSn': '1', 'episode': '1', 'local': true},
            {'videoSn': '2', 'episode': '2', 'local': true},
          ],
        },
      ],
    });
    await open(tester);
    await tester.pump(const Duration(seconds: 1));
    expect(state.watchTimeOf('1'), isNotNull);

    await tester.tap(find.byKey(const ValueKey('episode-2')));
    await settleIo(tester, () => state.watchTimeOf('2') != null);

    // 舊行為: 上一集那個時間戳還在, 新的一集要等窗口過完才會記第一筆, 所以這裡
    // 會是 null. 這一筆存不存在就是「換集有沒有歸零」的分界.
    expect(state.watchTimeOf('2'), isNotNull, reason: '換集之後新的一集也要立刻開始記進度');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('跳轉到一半播放器壞掉: 一樣自己重開, 而且落在要去的位置', (tester) async {
    // 播放器報錯的那一刻剛好在跳轉: 當下不能處理 (跳轉還沒放手), 而壞掉的
    // 播放器不會再通知第二次 —— 跳轉那邊收尾時不接手的話, 就永遠停在那裡
    await open(tester);
    final creations = player.creations;
    seek(tester, 300); // 播放器一直回報 20 秒, 所以這個跳轉會一直掛著
    await tester.pump(const Duration(milliseconds: 150));
    player.actual = const Duration(seconds: 300);
    player.latest
        .addError(PlatformException(code: 'VideoError', message: '連線中斷'));
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(player.creations, creations + 1, reason: '跳轉中壞掉之後沒有重開');
    expect(player.seeks.last.inSeconds, 300, reason: '重開之後沒有落在要去的位置');
    expect(player.playing, isTrue, reason: '跳轉前在播, 重開之後也要接著播');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('開始播之後再緩衝就只留速度, 不再把轉圈壓在畫面中央', (tester) async {
    levels.install(tester);
    addTearDown(() => levels.remove(tester));
    await resizeViewport(tester, const Size(1000, 800));
    await tester.pumpWidget(MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: ThemeData(fontFamily: 'Roboto'),
        home: WatchPage(state: state, sn: '1')));

    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(player.playing, true, reason: '這個測試的前提是它已經播出畫面了');

    // 播到一半又卡住: 使用者眼前已經有一張停住的畫面, 別再擋掉它
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingStart));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('緩衝中…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    // 緩衝完就整個收掉
    player.events.add(VideoEvent(eventType: VideoEventType.bufferingEnd));
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('緩衝中…'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  group('子母畫面', () {
    const channel = MethodChannel('video_player_pip');
    late List<Map<Object?, Object?>> updates;
    late bool nativeInPip;
    late bool pipSupported;

    setUp(() {
      pipSupported = VideoPlayerPip.supported;
      VideoPlayerPip.supported = true;
      updates = [];
      nativeInPip = false;
    });
    tearDown(() => VideoPlayerPip.supported = pipSupported);

    void installNative(WidgetTester tester) {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'updatePip':
            updates.add(call.arguments as Map<Object?, Object?>);
            return true;
          case 'isInPipMode':
            return nativeInPip;
          case 'isPipSupported':
            return true;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    }

    /// 原生那邊送上來的事件 (進出子母畫面、視窗裡的按鈕)
    Future<void> fromNative(
        WidgetTester tester, String method, Object? arguments) async {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec()
              .encodeMethodCall(MethodCall(method, arguments)),
          (_) {});
    }

    Future<void> togglePlay(WidgetTester tester) async {
      final center = middle(tester);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 80));
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 300));
    }

    testWidgets('播放中掛上自動子母畫面, 暫停就拆掉, 離開播放頁全部收掉',
        (tester) async {
      installNative(tester);
      await open(tester);
      expect(player.playing, isTrue);
      final armed = updates.last;
      expect(armed['autoEnter'], isTrue);
      expect(armed['playing'], isTrue);
      expect(armed['playerId'], 1);
      expect(armed['width'], 1920);
      expect(armed['height'], 1080);
      expect(armed['rect'], isA<List<Object?>>(),
          reason: 'Android 要拿影片的位置做進出動畫');

      await togglePlay(tester);
      expect(player.playing, isFalse);
      expect(updates.last['autoEnter'], isFalse);
      expect(updates.last['playing'], isFalse,
          reason: '子母畫面視窗裡要改畫播放鍵');

      await tester.pumpWidget(const SizedBox());
      expect(updates.last['autoEnter'], isFalse);
      expect(updates.last['playerId'], isNull);
    });

    testWidgets('回到桌面時自動子母畫面開起來: 影片不暫停', (tester) async {
      installNative(tester);
      await open(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(player.playing, isTrue, reason: 'iOS 一暫停就不會自動開了');

      await fromNative(tester, 'pipModeChanged', {'isInPipMode': true});
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 3));
      expect(player.playing, isTrue);

      // 從子母畫面點回 App
      await fromNative(tester, 'pipModeChanged', {'isInPipMode': false});
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 1));
      expect(player.playing, isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('事件比切到背景晚到也認得: 問一次原生是不是已經在子母畫面裡',
        (tester) async {
      installNative(tester);
      await open(tester);
      nativeInPip = true;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(seconds: 2));
      expect(player.playing, isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('自動子母畫面沒開起來 (控制中心、來電): 等一下照常暫停',
        (tester) async {
      installNative(tester);
      await open(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isTrue);
      await tester.pump(const Duration(seconds: 1));
      expect(player.playing, isFalse);

      // 回來的時候照舊接著播
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('子母畫面被關掉: 停下來, 回到 App 也不自己播', (tester) async {
      installNative(tester);
      await open(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await fromNative(tester, 'pipModeChanged', {'isInPipMode': true});
      await tester.pump(const Duration(seconds: 1));
      expect(player.playing, isTrue);

      await fromNative(tester, 'pipModeChanged', {'isInPipMode': false});
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 1));
      expect(player.playing, isFalse);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(seconds: 1));
      expect(player.playing, isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('Android 子母畫面視窗裡的按鈕: 暫停、播放、倒退、快轉', (tester) async {
      installNative(tester);
      await open(tester);
      await fromNative(tester, 'pipModeChanged', {'isInPipMode': true});
      await tester.pump(const Duration(milliseconds: 100));

      await fromNative(tester, 'pipAction', {'action': 'pause'});
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isFalse);
      expect(updates.last['playing'], isFalse);

      await fromNative(tester, 'pipAction', {'action': 'play'});
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isTrue);
      expect(updates.last['playing'], isTrue);

      final before = player.seeks.length;
      await fromNative(tester, 'pipAction', {'action': 'forward'});
      await tester.pump(const Duration(milliseconds: 300));
      expect(player.seeks.length, before + 1);
      expect(player.seeks.last.inSeconds, greaterThanOrEqualTo(29));
      player.actual = player.seeks.last;
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('設定裡關掉自動子母畫面: 不掛, 切到背景馬上暫停', (tester) async {
      await state.prefs.setPipAuto(false);
      installNative(tester);
      await open(tester);
      expect(updates, isNotEmpty);
      expect(updates.every((call) => call['autoEnter'] == false), isTrue);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(player.playing, isFalse);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('電視遙控器', () {
    setUp(() => Device.tv = true);
    tearDown(() => Device.tv = false);

    // 電視不管實際解析度是多少, 邏輯尺寸幾乎都是這個
    const tvSize = Size(960, 540);
    final hud = find.byKey(const ValueKey('tv-hud'));
    final panel = find.byKey(const ValueKey('tv-panel'));
    final seekBar = find.byKey(const ValueKey('tv-seek-bar'));
    final bubble = find.byKey(const ValueKey('tv-seek-bubble'));
    Finder action(String name) => find.byKey(ValueKey('tv-action-$name'));

    bool onSeekBar(WidgetTester tester) =>
        tester.widget<TvSeekBar>(seekBar).focused;
    bool onAction(WidgetTester tester, String name) =>
        tester.widget<TvActionButton>(action(name)).focused;
    String? focusedRow(WidgetTester tester) {
      final rows = tester
          .widgetList<TvPanelRow>(find.byType(TvPanelRow))
          .where((row) => row.focused);
      return rows.isEmpty ? null : rows.single.label;
    }

    TvPanelRow row(WidgetTester tester, String label) => tester.widget(
        find.byWidgetPredicate((w) => w is TvPanelRow && w.label == label));
    String? focusedEpisode(WidgetTester tester) {
      final tiles = tester
          .widgetList<TvEpisodeTile>(find.byType(TvEpisodeTile))
          .where((tile) => tile.focused);
      return tiles.isEmpty ? null : tiles.single.label;
    }

    final remoteKeys = {
      LogicalKeyboardKey.arrowUp: RemoteKey.up,
      LogicalKeyboardKey.arrowDown: RemoteKey.down,
      LogicalKeyboardKey.arrowLeft: RemoteKey.left,
      LogicalKeyboardKey.arrowRight: RemoteKey.right,
      LogicalKeyboardKey.select: RemoteKey.ok,
    };

    /// 按一下. [phone] = 從手機遙控送進來的那條路, 兩邊要一模一樣
    Future<void> press(WidgetTester tester, LogicalKeyboardKey key,
        {bool phone = false}) async {
      if (phone) {
        expect(RemoteKeys.press(remoteKeys[key]!), isTrue);
      } else {
        await tester.sendKeyEvent(key, platform: 'android');
      }
      await tester.pump();
    }

    Future<void> back(WidgetTester tester) async {
      await tester.binding.handlePopRoute();
      await tester.pump();
    }

    /// 從進度條往下、再往右走到某一顆鍵上
    Future<void> moveTo(WidgetTester tester, String name,
        {bool phone = false}) async {
      if (onSeekBar(tester)) {
        await press(tester, LogicalKeyboardKey.arrowDown, phone: phone);
      }
      for (var i = 0; i < 8 && !onAction(tester, name); i++) {
        await press(tester, LogicalKeyboardKey.arrowRight, phone: phone);
      }
      expect(onAction(tester, name), isTrue);
    }

    void seedEpisodes() {
      state.client.seedSeriesJson('1', {
        'videoSn': '1',
        'title': '測試動畫',
        'groups': [
          {
            'name': '本篇',
            'episodes': [
              for (var i = 1; i <= 7; i++)
                {'videoSn': '$i', 'episode': '$i', 'local': true}
            ]
          },
          {
            'name': '特別篇',
            'episodes': [
              {'videoSn': '90', 'episode': 'SP', 'local': false}
            ]
          }
        ]
      });
    }

    Future<void> capture(WidgetTester tester, String name) async {
      if (Platform.environment['AGP_TV_CAPTURE'] != '1') return;
      final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(const ValueKey('capture')));
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await File('../.agpwork/tv-$name.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }

    for (final offline in [false, true]) {
      testWidgets('電視不用 PlatformView 合成影片 (offline=$offline)', (tester) async {
        expect(state.prefs.pipEnabled, isTrue,
            reason: '重現預設開啟 PiP 時舊電視走到昂貴合成路徑');
        if (offline) await seedDownload(tester, '1');
        await open(tester, size: tvSize);
        expect(player.sources, isNotEmpty);
        expect(player.sources.last.dataSource.sourceType,
            offline ? DataSourceType.file : DataSourceType.network);
        expect(player.sources.last.viewType, VideoViewType.textureView);
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('電視播放自動使用低負載彈幕', (tester) async {
      await tester.runAsync(() async {
        final ass = await File('../tests/fixtures/sample.ass').readAsString();
        await state.downloads.writeCachedDanmaku('1', ass);
      });
      await open(tester, size: tvSize);
      for (var i = 0;
          i < 10 && find.byType(DanmakuOverlay).evaluate().isEmpty;
          i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      final overlay = tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay));
      expect(overlay.comments, isNotEmpty);
      expect(overlay.lowPower, isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('電視長暫停續播先釋放解碼器, 保留原位與彈幕', (tester) async {
      await tester.runAsync(() async {
        await state.downloads.writeCachedDanmaku(
          '1',
          await File('../tests/fixtures/sample.ass').readAsString(),
        );
      });
      await open(tester, size: tvSize);
      await settleIo(
        tester,
        () => find.byType(DanmakuOverlay).evaluate().isNotEmpty,
      );
      final comments = tester
          .widget<DanmakuOverlay>(find.byType(DanmakuOverlay))
          .comments;
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaPause);
      await tester.pump();
      expect(player.playing, isFalse);
      await tester.pump(kTvPauseRefreshAfter + const Duration(seconds: 1));
      expect(player.creations, 1, reason: '暫停中不應重開或偷播');
      player.disposeBarrier = Completer<void>();
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlay);
      await tester.pump();
      expect(player.creations, 1, reason: '必須先等舊解碼器釋放');
      player.disposeBarrier!.complete();
      await settleIo(tester, () => player.creations == 2 && player.playing);
      expect(player.disposed, contains(1));
      expect(player.creations, 2);
      expect(player.playing, isTrue);
      expect(player.seeks.last, const Duration(seconds: 20));
      expect(
        tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay)).comments,
        same(comments),
      );
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('電視短暫停不重開, 長背景暫停續播會更新解碼器', (tester) async {
      await open(tester, size: tvSize);
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaPause);
      await tester.pump(const Duration(seconds: 2));
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlay);
      await tester.pump();
      expect(player.creations, 1);
      expect(player.seeks, isEmpty);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(kTvPauseRefreshAfter + const Duration(seconds: 1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await settleIo(tester, () => player.creations == 2 && player.playing);
      expect(player.creations, 2);
      expect(player.seeks.last, const Duration(seconds: 20));
      expect(player.playing, isTrue);
      // 已經自己按暫停時, 進出背景再久也不能自行續播.
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaPause);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump(kTvPauseRefreshAfter + const Duration(seconds: 1));
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(player.creations, 2);
      expect(player.playing, isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('native 接受跳轉卻留在舊位置時只重開一次, 不鎖住時鐘', (tester) async {
      await open(tester, size: tvSize);
      player.seekWaitsForPlay = true;
      player.stallFirstPlayerSeek = true;
      await tvSeek(tester, 300);
      for (var i = 0; i < 55 && player.creations == 1; i++) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(
          tvPosition(tester),
          300,
          reason: '等待和重建期間不接受舊的 20 秒回報',
        );
      }
      await settleIo(tester, () => player.creations == 2 && player.playing);
      expect(player.actual, const Duration(seconds: 300));
      player.actual = const Duration(seconds: 302);
      await tester.pump(const Duration(milliseconds: 350));
      expect(tvPosition(tester), closeTo(302, 0.5));
      expect(find.text('05:02'), findsOneWidget);
      expect(find.text('10:00'), findsOneWidget);
      expect(player.creations, 2);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('長暫停後先跳轉再播放, 重建保留新目標而非 native 舊位置',
        (tester) async {
      await open(tester, size: tvSize);
      player.seekWaitsForPlay = true;
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaPause);
      await tester.pump(kTvPauseRefreshAfter + const Duration(seconds: 1));
      await tvSeek(tester, 300);
      await tester.pump(const Duration(milliseconds: 350));
      expect(player.actual, const Duration(seconds: 20));
      expect(find.text('05:00'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlay);
      await settleIo(tester, () => player.creations == 2 && player.playing);
      expect(player.actual, const Duration(seconds: 300));
      expect(player.seeks.last, const Duration(seconds: 300));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('電視倒回十秒後彈幕重新對時, 保留留言與啟用狀態', (tester) async {
      await tester.runAsync(() async {
        await state.downloads.writeCachedDanmaku(
          '1',
          await File('../tests/fixtures/sample.ass').readAsString(),
        );
      });
      await open(tester, size: tvSize);
      await settleIo(
        tester,
        () => find.byType(DanmakuOverlay).evaluate().isNotEmpty,
      );
      final before = tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay));
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaRewind);
      player.actual = player.seeks.last;
      await tester.pump(const Duration(milliseconds: 350));
      final after = tester.widget<DanmakuOverlay>(find.byType(DanmakuOverlay));
      expect(player.seeks.last.inSeconds, inInclusiveRange(10, 11));
      expect(after.timeline, greaterThan(before.timeline));
      expect(after.comments, same(before.comments));
      expect(after.enabled, isTrue);
      expect(after.playing, isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    for (final phone in [false, true]) {
      testWidgets('左右永遠是跳轉, OK 永遠是播放 / 暫停, 不必先移到哪顆鍵上 (phone=$phone)',
          (tester) async {
        await open(tester, size: tvSize);
        expect(find.byType(Slider), findsNothing, reason: '電視不用手機那條 Slider');
        // 電視沒有「離開全螢幕」可言, 也沒有手機才有的子母畫面
        expect(find.byTooltip('全螢幕'), findsNothing);
        expect(find.byTooltip('子母畫面'), findsNothing);
        expect(hud, findsOneWidget);
        expect(onSeekBar(tester), isTrue);
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');
        expect(player.playing, true);

        await press(tester, LogicalKeyboardKey.arrowRight, phone: phone);
        await tester.pump(const Duration(milliseconds: 150));
        expect(player.seeks, hasLength(1));
        expect(player.seeks.single.inSeconds, inInclusiveRange(28, 33));
        // 原生播放器跟上了, 跳轉才算結束
        player.actual = player.seeks.single;
        await tester.pump(const Duration(milliseconds: 300));
        expect(player.playing, true);

        await press(tester, LogicalKeyboardKey.select, phone: phone);
        await tester.pump(const Duration(milliseconds: 300));
        expect(player.playing, false);
        expect(hud, findsOneWidget);
        expect(onSeekBar(tester), isTrue, reason: '暫停之後游標沒有被搬走');

        await press(tester, LogicalKeyboardKey.arrowLeft, phone: phone);
        await tester.pump(const Duration(milliseconds: 300));
        expect(player.seeks, hasLength(2), reason: '暫停著左右一樣是跳轉');
        expect(player.playing, false);

        // 遙控器上的播放鍵不管游標在哪都算
        await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlayPause,
            platform: 'android');
        await tester.pump(const Duration(milliseconds: 300));
        expect(player.playing, true);
        player.actual = player.seeks.last;
        await tester.pump(const Duration(milliseconds: 300));

        // 控制列自己收起來之後按鍵還是同一套, 只是只露出進度條
        await tester.pump(kControlsIdle + const Duration(seconds: 1));
        expect(hud, findsNothing);
        expect(seekBar, findsNothing);
        expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');
        await press(tester, LogicalKeyboardKey.arrowLeft, phone: phone);
        await tester.pump(const Duration(milliseconds: 150));
        expect(player.seeks, hasLength(3));
        expect(hud, findsNothing, reason: '收著的時候跳轉不把整排控制列叫出來');
        expect(seekBar, findsOneWidget);
        player.actual = player.seeks.last;
        await tester.pump(const Duration(seconds: 3));
        expect(seekBar, findsNothing, reason: '跳完進度條自己收掉');

        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });
    }

    testWidgets('往下到那排按鈕: 左右在按鈕之間走不會跳轉, 沒得按的跳過, 往上回進度條', (tester) async {
      final danmaku = state.prefs.danmakuOn;
      await open(tester, size: tvSize);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(onSeekBar(tester), isFalse);
      expect(onAction(tester, 'play'), isTrue);
      // 只有一集: 上一集 / 下一集 / 選集都沒得按, 游標直接跳過去
      expect(tester.widget<TvActionButton>(action('previous')).enabled, isFalse);
      expect(tester.widget<TvActionButton>(action('next')).enabled, isFalse);
      expect(tester.widget<TvActionButton>(action('episodes')).enabled, isFalse);
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(onAction(tester, 'play'), isTrue);
      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(onAction(tester, 'danmaku'), isTrue);
      await press(tester, LogicalKeyboardKey.select);
      expect(state.prefs.danmakuOn, !danmaku);
      expect(onAction(tester, 'danmaku'), isTrue);
      for (final name in ['rate', 'quality', 'settings', 'settings']) {
        await press(tester, LogicalKeyboardKey.arrowRight);
        expect(onAction(tester, name), isTrue);
      }
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(onAction(tester, 'settings'), isTrue, reason: '最底下了, 不會跑掉');
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(onSeekBar(tester), isTrue);
      expect(player.seeks, isEmpty);
      expect(player.playing, isTrue);

      // 回到按鈕列時還在剛剛那顆上; 在播放鍵上按 OK 就是暫停
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(onAction(tester, 'settings'), isTrue);
      for (var i = 0; i < 8 && !onAction(tester, 'play'); i++) {
        await press(tester, LogicalKeyboardKey.arrowLeft);
      }
      await press(tester, LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isFalse);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('按住右鍵是拖著走: 影片先不動, 放開才跳一次', (tester) async {
      await open(tester, size: tvSize);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight,
          platform: 'android');
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.seeks, hasLength(1), reason: '第一下先跳十秒');
      expect(bubble, findsNothing);
      for (var i = 0; i < 20; i++) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight,
            platform: 'android');
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(player.seeks, hasLength(1), reason: '按住的時候不叫原生播放器一格一格跳');
      expect(bubble, findsOneWidget);
      final target = tvPosition(tester);
      expect(target, greaterThan(40));
      await capture(tester, 'scrub');

      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight,
          platform: 'android');
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.seeks, hasLength(2));
      expect(player.seeks.last.inMilliseconds / 1000, closeTo(target, 0.6));
      expect(bubble, findsNothing);
      expect(player.playing, isTrue);
      player.actual = player.seeks.last;
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('有些遙控器不送「放開」: 停手一下子就當作放開了', (tester) async {
      await open(tester, size: tvSize);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowLeft,
          platform: 'android');
      for (var i = 0; i < 5; i++) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowLeft,
            platform: 'android');
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(player.seeks, hasLength(1));
      await tester.pump(const Duration(milliseconds: 800));
      expect(player.seeks, hasLength(2));
      expect(player.seeks.last.inSeconds, lessThan(10));
      expect(bubble, findsNothing);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowLeft,
          platform: 'android');
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.seeks, hasLength(2), reason: '晚到的放開不會再跳一次');
      player.actual = player.seeks.last;
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('拖到一半按返回: 取消, 不跳也不離開播放頁', (tester) async {
      await open(tester, size: tvSize);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.arrowRight,
          platform: 'android');
      for (var i = 0; i < 5; i++) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.arrowRight,
            platform: 'android');
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(bubble, findsOneWidget);
      await back(tester);
      expect(bubble, findsNothing);
      expect(find.byType(WatchPage), findsOneWidget);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.arrowRight,
          platform: 'android');
      await tester.pump(const Duration(seconds: 1));
      expect(player.seeks, hasLength(1), reason: '只有一開始點的那十秒');
      player.actual = player.seeks.last;
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    for (final phone in [false, true]) {
      testWidgets('播放設定在右側面板: 進子選單選速度, 一層一層退回來 (phone=$phone)',
          (tester) async {
        await state.prefs.setRate(1);
        await open(tester, size: tvSize);
        await moveTo(tester, 'settings', phone: phone);
        await press(tester, LogicalKeyboardKey.select, phone: phone);
        expect(panel, findsOneWidget);
        expect(find.text('播放設定'), findsOneWidget);
        expect(hud, findsNothing, reason: '面板開著時底下的控制列先收掉, 也不再跟著時鐘重畫');
        expect(find.byType(BottomSheet), findsNothing, reason: '不是手機那種底部選單');
        expect(tester.getRect(panel).left, greaterThan(tvSize.width / 2),
            reason: '左邊那一大半還看得到影片');
        expect(focusedRow(tester), '播放速度');
        expect(row(tester, '播放速度').value, '正常');

        await press(tester, LogicalKeyboardKey.select, phone: phone);
        expect(find.text('播放設定'), findsNothing);
        expect(focusedRow(tester), '正常', reason: '子選單一進來就停在現在用的那個');
        await back(tester);
        expect(focusedRow(tester), '播放速度');

        // 往右也是進下一層
        await press(tester, LogicalKeyboardKey.arrowRight, phone: phone);
        expect(focusedRow(tester), '正常');
        await press(tester, LogicalKeyboardKey.arrowDown, phone: phone);
        expect(focusedRow(tester), '1.25×');
        await press(tester, LogicalKeyboardKey.select, phone: phone);
        await tester.pump(const Duration(milliseconds: 100));
        expect(player.speed, 1.25);
        expect(focusedRow(tester), '播放速度', reason: '選完回上一層, 還在原來那一列');
        expect(row(tester, '播放速度').value, '1.25×');

        // 往左 = 回上一層; 已經是最外面那一層就是收掉
        await press(tester, LogicalKeyboardKey.arrowLeft, phone: phone);
        expect(panel, findsNothing);
        expect(hud, findsOneWidget);
        expect(onAction(tester, 'settings'), isTrue, reason: '回到打開它的那顆鍵上');
        expect(player.seeks, isEmpty);
        expect(player.playing, isTrue);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('設定每一列都捲得進畫面, 開關就地切換, 放著不動面板也不會自己收', (tester) async {
      await state.prefs.setRate(1);
      await open(tester, size: tvSize);
      await moveTo(tester, 'settings');
      await press(tester, LogicalKeyboardKey.select);
      const labels = [
        '播放速度',
        '畫質',
        '彈幕',
        '彈幕透明度',
        '彈幕顯示區域',
        '彈幕字級',
        '彈幕速度',
        '跳過片頭',
        '畫面比例',
        '自動播放下一集',
        '加入收藏',
        '重新載入這一集',
      ];
      // 手機才有的東西不該出現在電視上
      for (final gone in ['開啟子母畫面', '畫面亮度', '手勢說明', '輕點進度條跳轉']) {
        expect(find.text(gone), findsNothing);
      }
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(focusedRow(tester), labels.first, reason: '最上面了, 不會跑出面板');
      for (var i = 0; i < labels.length; i++) {
        final label = labels[i];
        expect(focusedRow(tester), label);
        final rect = tester.getRect(
            find.byWidgetPredicate((w) => w is TvPanelRow && w.focused));
        expect(rect.top, greaterThanOrEqualTo(TvLayout.safeY));
        expect(rect.bottom, lessThanOrEqualTo(tvSize.height - TvLayout.safeY),
            reason: '$label 應捲進畫面, 而且不貼著電視會裁掉的邊');
        // 清單中段的游標在面板中間: 上下都還看得到別的列
        if (i >= 4 && i <= 7) {
          expect(rect.center.dy, closeTo(tvSize.height / 2 + 12, 40),
              reason: '$label 應該在面板中間');
        }
        if (label == '彈幕' || label == '自動播放下一集') {
          final before =
              label == '彈幕' ? state.prefs.danmakuOn : state.prefs.autoNext;
          expect(row(tester, label).toggle, before);
          await press(tester, LogicalKeyboardKey.select);
          expect(label == '彈幕' ? state.prefs.danmakuOn : state.prefs.autoNext,
              !before);
          expect(row(tester, label).toggle, !before);
          expect(focusedRow(tester), label, reason: '切換開關不會把游標弄丟');
          // 往右不是「選取」: 不會不小心又切回去
          await press(tester, LogicalKeyboardKey.arrowRight);
          expect(row(tester, label).toggle, !before);
        } else if (row(tester, label).chevron) {
          await press(tester, LogicalKeyboardKey.select);
          expect(find.text(label), findsOneWidget, reason: '標題換成這一頁的名字');
          expect(row(tester, focusedRow(tester)!).checked, isTrue,
              reason: '每一層都直接停在目前的值上');
          await press(tester, LogicalKeyboardKey.select);
          await tester.pump(const Duration(milliseconds: 100));
          expect(focusedRow(tester), label, reason: '回上一層時清單還停在原來那一列');
          expect(
              tester
                  .getRect(find.byWidgetPredicate(
                      (w) => w is TvPanelRow && w.focused))
                  .center
                  .dy,
              closeTo(rect.center.dy, 0.5),
              reason: '進出子選單清單不該跳動');
        }
        await tester.pump(kControlsIdle + const Duration(seconds: 1));
        expect(panel, findsOneWidget);
        expect(focusedRow(tester), label);
        await press(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(focusedRow(tester), labels.last, reason: '最底下了, 不會跑出面板');
      await capture(tester, 'settings-end');
      for (var i = labels.length - 2; i >= 0; i--) {
        await press(tester, LogicalKeyboardKey.arrowUp);
        expect(focusedRow(tester), labels[i]);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(panel, findsNothing);
      expect(onAction(tester, 'settings'), isTrue);
      expect(player.seeks, isEmpty);
      expect(player.playing, isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('速度跟畫質各有一顆鍵, 直接開到那一頁, 選完就收', (tester) async {
      await state.prefs.setRate(1);
      await open(tester, size: tvSize);
      await moveTo(tester, 'rate');
      expect(tester.widget<TvActionButton>(action('rate')).label, '1.0×');
      await press(tester, LogicalKeyboardKey.select);
      expect(find.text('播放速度'), findsOneWidget);
      expect(focusedRow(tester), '正常');
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(focusedRow(tester), '0.75×');
      await press(tester, LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.speed, 0.75);
      expect(panel, findsNothing);
      expect(onAction(tester, 'rate'), isTrue);
      expect(tester.widget<TvActionButton>(action('rate')).label, '0.75×');

      await press(tester, LogicalKeyboardKey.arrowRight);
      expect(onAction(tester, 'quality'), isTrue);
      await press(tester, LogicalKeyboardKey.select);
      expect(find.text('畫質'), findsOneWidget);
      expect(focusedRow(tester), startsWith('1080P'));
      expect(find.text('離線中，只能播這台裝置裡的那一份'), findsOneWidget);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(focusedRow(tester), startsWith('1080P'), reason: '那一行只是說明, 游標不會停上去');
      await back(tester);
      expect(panel, findsNothing);
      expect(onAction(tester, 'quality'), isTrue);
      expect(player.creations, 1);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('遙控器的選單鍵直接開設定, 面板開著時播放鍵照樣有用', (tester) async {
      await open(tester, size: tvSize);
      await tester.pump(kControlsIdle + const Duration(seconds: 1));
      expect(hud, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.contextMenu,
          platform: 'android');
      await tester.pump();
      expect(find.text('播放設定'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlayPause,
          platform: 'android');
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isFalse);
      expect(panel, findsOneWidget);
      await back(tester);
      expect(panel, findsNothing);
      expect(hud, findsOneWidget);
      expect(find.byType(WatchPage), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    });

    for (final phone in [false, true]) {
      testWidgets('選集是一格一格的集數: 方向鍵在格子裡走, OK 換集 (phone=$phone)',
          (tester) async {
        seedEpisodes();
        await open(tester, size: tvSize);
        await moveTo(tester, 'episodes', phone: phone);
        await press(tester, LogicalKeyboardKey.select, phone: phone);
        expect(panel, findsOneWidget);
        expect(find.text('測試動畫 · 共 8 集'), findsOneWidget);
        expect(find.text('本篇'), findsOneWidget);
        expect(find.text('特別篇'), findsOneWidget);
        expect(focusedEpisode(tester), '1', reason: '一打開就停在正在播的那一集');
        expect(
            tester
                .widget<TvEpisodeTile>(
                    find.byKey(const ValueKey('tv-episode-1')))
                .current,
            isTrue);
        expect(
            tester
                .widget<TvEpisodeTile>(
                    find.byKey(const ValueKey('tv-episode-90')))
                .available,
            isFalse,
            reason: '還沒下載的畫成空心');
        if (!phone) await capture(tester, 'episodes');

        Future<void> go(LogicalKeyboardKey key, String expected) async {
          await press(tester, key, phone: phone);
          expect(focusedEpisode(tester), expected);
        }

        await go(LogicalKeyboardKey.arrowRight, '2');
        await go(LogicalKeyboardKey.arrowUp, '2');
        // 一排五格: 1-5 / 6-7, 下一組另起一排
        await go(LogicalKeyboardKey.arrowDown, '7');
        await go(LogicalKeyboardKey.arrowRight, '7');
        await go(LogicalKeyboardKey.arrowDown, 'SP');
        await go(LogicalKeyboardKey.arrowDown, 'SP');
        await go(LogicalKeyboardKey.arrowUp, '6');
        await go(LogicalKeyboardKey.arrowUp, '1');
        await go(LogicalKeyboardKey.arrowRight, '2');
        expect(player.seeks, isEmpty);
        expect(player.creations, 1);

        await press(tester, LogicalKeyboardKey.select, phone: phone);
        await settleIo(tester, () => player.creations == 2);
        expect(panel, findsNothing);
        // The page changes its internal episode; the source confirms the selection.
        expect(player.sources.last.dataSource.uri, contains('id=2'));
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('選集最左邊那一格再往左 = 收掉面板', (tester) async {
      seedEpisodes();
      await open(tester, size: tvSize);
      await moveTo(tester, 'episodes');
      await press(tester, LogicalKeyboardKey.select);
      expect(focusedEpisode(tester), '1');
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(panel, findsNothing);
      expect(onAction(tester, 'episodes'), isTrue);
      expect(player.creations, 1);
      // 上一集 / 下一集: 第一集沒有上一集
      expect(tester.widget<TvActionButton>(action('previous')).enabled, isFalse);
      expect(tester.widget<TvActionButton>(action('next')).enabled, isTrue);
      await press(tester, LogicalKeyboardKey.arrowLeft);
      expect(onAction(tester, 'next'), isTrue);
      await press(tester, LogicalKeyboardKey.select);
      await settleIo(tester, () => player.creations == 2);
      expect(player.sources.last.dataSource.uri, contains('id=2'));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('控制列收起後不訂閱時鐘, 按 OK 立即回來而且游標回到進度條', (tester) async {
      await open(tester, size: tvSize);
      expect(seekBar, findsOneWidget);
      await press(tester, LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 4900));
      expect(hud, findsOneWidget);
      await press(tester, LogicalKeyboardKey.arrowDown);
      expect(onAction(tester, 'play'), isTrue);
      await tester.pump(const Duration(milliseconds: 4900));
      expect(hud, findsOneWidget, reason: '操作後應重新算 5 秒');
      await tester.pump(const Duration(milliseconds: 150));
      expect(hud, findsNothing);
      expect(seekBar, findsNothing);
      for (var i = 0; i < 10; i++) {
        player.actual += const Duration(milliseconds: 100);
        await tester.pump(const Duration(milliseconds: 100));
        expect(tester.binding.hasScheduledFrame, isFalse,
            reason: '隱藏的播放控制列不該每次進度回報都要求幀');
      }
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(hud, findsOneWidget);
      expect(onSeekBar(tester), isTrue, reason: '收起來再叫出來, 游標從進度條開始');
      expect(player.playing, isTrue, reason: '上下只是叫出控制列');
      expect(player.seeks, isEmpty);
      await press(tester, LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isFalse);
      // 暫停著的時候控制列不會自己收
      await tester.pump(kControlsIdle + const Duration(seconds: 2));
      expect(hud, findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('下一集的提示卡: OK 就播, 左右照樣是跳轉', (tester) async {
      seedEpisodes();
      await open(tester, size: tvSize);
      await tester.pump(kControlsIdle + const Duration(seconds: 1));
      player.actual = player.duration;
      player.events.add(VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      final card = find.byKey(const ValueKey('next-episode-countdown'));
      expect(card, findsOneWidget);
      expect(find.text('第 2 集 · 測試動畫'), findsOneWidget);
      expect(tester.widget<TvOfferCard>(card).armed, isTrue);
      expect(hud, findsNothing, reason: '提示卡自己就夠了, 不必連控制列一起蓋上來');
      final rect = tester.getRect(card);
      expect(rect.right, lessThanOrEqualTo(tvSize.width - TvLayout.safeX));
      expect(rect.bottom, lessThanOrEqualTo(tvSize.height - TvLayout.safeY));
      await capture(tester, 'next');
      await press(tester, LogicalKeyboardKey.select);
      await settleIo(tester, () => player.creations == 2);
      expect(player.sources.last.dataSource.uri, contains('id=2'));
      expect(card, findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('下一集的提示卡: 返回是取消, 不是離開', (tester) async {
      seedEpisodes();
      await open(tester, size: tvSize);
      player.actual = player.duration;
      player.events.add(VideoEvent(
          eventType: VideoEventType.isPlayingStateUpdate, isPlaying: false));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      final card = find.byKey(const ValueKey('next-episode-countdown'));
      expect(card, findsOneWidget);
      await back(tester);
      expect(card, findsNothing);
      expect(find.byType(WatchPage), findsOneWidget);
      await tester.pump(const Duration(seconds: 10));
      expect(player.creations, 1, reason: '取消之後不會自己跳下一集');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('播不出來: 畫面上寫原因, OK 重試', (tester) async {
      player.failInitialisation = true;
      await open(tester, size: tvSize);
      await settleIo(tester,
          () => find.byKey(const ValueKey('tv-error')).evaluate().isNotEmpty);
      expect(find.textContaining('這台裝置'), findsOneWidget,
          reason: '電視上不該寫「手機」');
      expect(find.text('重試'), findsOneWidget);
      await capture(tester, 'error');
      final before = player.creations;
      player.failInitialisation = false;
      await press(tester, LogicalKeyboardKey.select);
      await settleIo(tester, () => player.playing);
      expect(player.creations, greaterThan(before));
      expect(find.byKey(const ValueKey('tv-error')), findsNothing);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('滑鼠 / 空中飛鼠也能用: 點按鈕、點進度條, 焦點不會被帶走', (tester) async {
      await open(tester, size: tvSize);
      await tester.tap(action('play'));
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isFalse);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');
      final bar = tester.getRect(seekBar);
      await tester.tapAt(Offset(bar.left + bar.width / 2, bar.center.dy));
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.seeks.single.inSeconds, inInclusiveRange(295, 305));
      await tester.tap(action('settings'));
      await tester.pump();
      expect(panel, findsOneWidget);
      final danmaku = state.prefs.danmakuOn;
      await tester.tap(find.text('彈幕'));
      await tester.pump();
      expect(state.prefs.danmakuOn, !danmaku);
      expect(row(tester, '彈幕').toggle, !danmaku);
      // 點面板外面 = 收掉; 之後遙控器照樣接得上
      await tester.tapAt(const Offset(200, 270));
      await tester.pump();
      expect(panel, findsNothing);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'player-surface');
      await press(tester, LogicalKeyboardKey.arrowUp);
      expect(onSeekBar(tester), isTrue);
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('畫面上的東西都離邊緣 5%: 電視會裁掉最外面那一圈', (tester) async {
      seedEpisodes();
      await open(tester, size: tvSize);
      await settleIo(tester, () => find.text('測試動畫').evaluate().isNotEmpty);
      final safe = Rect.fromLTRB(TvLayout.safeX, TvLayout.safeY,
          tvSize.width - TvLayout.safeX, tvSize.height - TvLayout.safeY);
      void inside(Finder finder, String what) {
        final rect = tester.getRect(finder);
        expect(
            rect.left >= safe.left - 0.5 &&
                rect.top >= safe.top - 0.5 &&
                rect.right <= safe.right + 0.5 &&
                rect.bottom <= safe.bottom + 0.5,
            isTrue,
            reason: '$what 超出安全範圍: $rect');
      }

      inside(find.byKey(const ValueKey('tv-title')), '片名');
      inside(seekBar, '進度條');
      for (final name in [
        'previous',
        'play',
        'next',
        'episodes',
        'danmaku',
        'rate',
        'quality',
        'settings'
      ]) {
        inside(action(name), name);
      }
      // 字夠大: 三公尺外看得到
      expect(tester.widget<Text>(find.byKey(const ValueKey('tv-title'))).style!
          .fontSize, greaterThanOrEqualTo(24));
      await capture(tester, 'hud');
      await press(tester, LogicalKeyboardKey.arrowDown);
      await capture(tester, 'hud-actions');
      await moveTo(tester, 'settings');
      await press(tester, LogicalKeyboardKey.select);
      await capture(tester, 'settings');
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('手機遙控: 播放頁把進度報給手機, 手機拖進度條叫得動', (tester) async {
      final host = RecordingHost();
      TvRemoteHost.current = host;
      addTearDown(() {
        TvRemoteHost.current = null;
        host.dispose();
      });
      await open(tester, size: tvSize);
      expect(host.player, isNotNull);
      await tester.pump(const Duration(seconds: 1));
      final now = host.published.whereType<NowPlaying>().last;
      expect(now.sn, '1');
      expect(now.playing, true);
      expect(now.duration, 600);

      host.player!.seekTo(300);
      await tester.pump(const Duration(milliseconds: 150));
      expect(player.seeks.single.inSeconds, 300);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      expect(host.player, isNull, reason: '關掉播放頁要跟遙控伺服器說一聲');
    });

    testWidgets('手機丟過來的集數從手機看到的那一秒開始', (tester) async {
      levels.install(tester);
      addTearDown(() => levels.remove(tester));
      await resizeViewport(tester, tvSize);
      await tester.pumpWidget(MaterialApp(
          theme: buildTheme(brightness: Brightness.dark, tv: true),
          home: WatchPage(state: state, sn: '1', startAt: 125)));
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(player.seeks, isNotEmpty);
      expect(player.seeks.first.inSeconds, 125);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    Future<void> pushPlayer(WidgetTester tester) async {
      levels.install(tester);
      addTearDown(() => levels.remove(tester));
      await resizeViewport(tester, tvSize);
      await tester.pumpWidget(MaterialApp(
          theme: buildTheme(brightness: Brightness.dark, tv: true),
          home: const Scaffold(body: Text('home'))));
      unawaited(tester.state<NavigatorState>(find.byType(Navigator)).push(
          MaterialPageRoute<void>(
              builder: (_) => WatchPage(state: state, sn: '1'))));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    testWidgets('返回鍵: 播放中先收控制列, 再按一次才離開', (tester) async {
      await pushPlayer(tester);
      expect(player.playing, true);
      expect(hud, findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.byType(WatchPage), findsOneWidget);
      expect(hud, findsNothing);

      await tester.binding.handlePopRoute();
      // 退場動畫跑完之後, 下一個 frame 才把整頁拿掉
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(find.byType(WatchPage), findsNothing);
      expect(find.text('home'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('返回鍵: 面板、控制列一層一層收, 暫停著的時候直接離開', (tester) async {
      await state.prefs.setRate(1);
      await pushPlayer(tester);
      await moveTo(tester, 'settings');
      await press(tester, LogicalKeyboardKey.select);
      await press(tester, LogicalKeyboardKey.select);
      expect(focusedRow(tester), '正常');
      await back(tester);
      expect(focusedRow(tester), '播放速度');
      await back(tester);
      expect(panel, findsNothing);
      expect(hud, findsOneWidget);
      await back(tester);
      expect(hud, findsNothing);
      expect(find.byType(WatchPage), findsOneWidget);

      // 暫停著: 控制列本來就不會自己收, 這時按返回是真的要走
      await press(tester, LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 100));
      expect(player.playing, isFalse);
      expect(hud, findsOneWidget);
      await tester.binding.handlePopRoute();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 250));
      }
      expect(find.byType(WatchPage), findsNothing);
      expect(find.text('home'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
