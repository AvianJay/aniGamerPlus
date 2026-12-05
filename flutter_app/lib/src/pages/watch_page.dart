/// 播放頁 —— 對應 templates/watch.html + static/js/watch.js.
///
/// 網頁版那支自製播放器 (控制列、巢狀設定選單、彈幕層、HUD) 在這裡整個重寫成
/// Flutter 的樣子, 但行為刻意跟著網頁走: 同一組播放速度、同一組彈幕透明度、
/// 同一句「還沒下載到這裡」、同一個 8 秒的下一集倒數。
///
/// 四種片源, 優先序由上往下:
///   0. 使用者當場挑的畫質 (/stream/playlist.m3u8) —— 只有挑的跟手上那份對不上
///      才會走到這裡, 見 _needsProxy
///   1. 這支手機上的離線檔 (DownloadStore) —— 沒網路照樣能看
///   2. 邊看邊下載的 HLS EVENT 播放清單 (/hls/playlist.m3u8)
///   3. 伺服器片庫的完整 mp4 (/get_video.mp4)
///
/// 子母畫面使用 video_player_pip 的原生播放器檢視。播放中回到桌面會自動縮進
/// 子母畫面 (設定裡可關), Android 的子母畫面視窗裡有倒退 / 播放 / 快轉.
///
/// 投放中退到背景, 這一頁照樣跟著電視走: 播完接下一集、記進度、等邊看邊下載
/// 的第一片. iOS 要靠 cast_keepalive 讓 App 別被暫停.
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:airplay_route/airplay_route.dart';
import 'package:cast_keepalive/cast_keepalive.dart';
import 'package:flutter/foundation.dart' show compute;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:screen_brightness/screen_brightness.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';
import 'package:video_player_pip/index.dart'
    show VideoPlayerPip, VideoPlayerPipPlatform;
import 'package:volume_controller/volume_controller.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../api/client.dart';
import '../api/models.dart';
import '../api/opening_skip.dart';
import '../danmaku/ass.dart';
import '../danmaku/danmaku_overlay.dart';
import '../state/app_state.dart';
import '../state/cast.dart';
import '../state/downloads.dart';
import '../state/prefs.dart';
import '../state/seek_preview.dart';
import '../state/intro_skip.dart';
import '../state/tv_remote_host.dart';
import '../state/tv_remote_protocol.dart';
import '../theme.dart';
import '../util/device.dart';
import '../util/format.dart';
import '../widgets/cast_sheet.dart';
import '../widgets/common.dart';
import '../widgets/intro_skip_prompt.dart';
import '../widgets/playback_countdown_card.dart';
import '../widgets/seek_preview_card.dart';
import '../widgets/tv_settings_list.dart';
import 'tv_remote_page.dart';

// --------------------------------------------------------------- 常數
// 全部照抄 static/js/watch.js, 改了就跟網頁版對不起來了

const List<double> kPlaybackRates = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
const List<int> kDanmakuOpacities = [100, 75, 50, 25];
const List<int> kBrightnessLevels = [100, 80, 60, 40, 20];

const int kSkipSeconds = 10;

/// 一次橫掃整個畫面代表幾秒
const double kGestureSeekSpan = 120;
const double kMinBrightness = 0.2;

/// 播放中連續 5 秒沒操作就收起控制列; 每次操作重新計時.
const Duration kControlsIdle = Duration(seconds: 5);
const int kNextEpisodeCountdown = 8;

/// 舊 Android TV 的解碼器長時間停住後可能只恢復音訊. 續播前從原位重建.
const Duration kTvPauseRefreshAfter = Duration(seconds: 30);

/// 彈幕檔小於這個大小 (字元) 就直接在畫面這條執行緒上解析. 大約一千多行,
/// 解析只要幾毫秒, 比開一個 isolate 還快.
const int kDanmakuParseInline = 128 * 1024;

/// 邊看邊下載: 先攢這麼多秒再自動開播
const double kStreamHeadStart = 45;
const Duration kStreamPoll = Duration(seconds: 5);
const Duration kStreamPendingGrace = Duration(seconds: 120);

/// 離開播放頁之後, 原生播放器還留著多久.
///
/// 退出去看一眼選集、翻一下觀看紀錄再回來是最常見的動作, 而重新 initialize()
/// 一次要把整個檔頭 (moov 在檔尾的話就是整條尾巴) 重新要一遍 —— 那是回來時
/// 空等的那幾秒. 留著同一個原生播放器就完全不必再要一次.
const Duration kWarmPlayerTtl = Duration(minutes: 5);

/// 停在那裡等使用者回來的那一個播放器. 同一時間最多一個.
class _WarmPlayer {
  _WarmPlayer({
    required this.sn,
    required this.key,
    required this.controller,
    required this.position,
  }) : parkedAt = DateTime.now();

  final String sn;

  /// 片源的身分 (哪一個檔 / 哪一條網址). 換了畫質或改走離線檔就對不上, 那時
  /// 手上這一個就沒用了, 得重開.
  final String key;
  final VideoPlayerController controller;
  final double position;
  final DateTime parkedAt;

  bool get stale => DateTime.now().difference(parkedAt) > kWarmPlayerTtl;

  void discard() => unawaited(controller.dispose());
}

_WarmPlayer? _warmPlayer;

/// app 被切到背景就把架上那個放掉. 過期刻意不用 Timer: 一個掛著的 Timer 會讓
/// 每一個離開播放頁的 widget test 都失敗, 而且真正該還資源的時機本來就是「使用
/// 者離開這支 app」, 不是某個固定的秒數。TTL 留著當上限, 在取用時才檢查.
class _WarmPlayerReaper extends WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      disposeWarmPlayer();
    }
  }
}

_WarmPlayerReaper? _warmReaper;

void _parkWarmPlayer(_WarmPlayer warm) {
  _warmPlayer?.discard();
  _warmPlayer = warm;
  if (_warmReaper == null) {
    final reaper = _WarmPlayerReaper();
    _warmReaper = reaper;
    WidgetsBinding.instance.addObserver(reaper);
  }
}

/// 把架上那個收掉. 平常靠上面那個 reaper, 但 widget test 之間也要清乾淨,
/// 不然下一個測試會接到上一個測試那顆已經拆掉平台的播放器.
@visibleForTesting
void disposeWarmPlayer() {
  _warmPlayer?.discard();
  _warmPlayer = null;
  final reaper = _warmReaper;
  if (reaper != null) {
    WidgetsBinding.instance.removeObserver(reaper);
    _warmReaper = null;
  }
}

/// 手上這一個就是要找的那一個嗎? 是的話交出來, 並且從架上拿掉.
_WarmPlayer? _takeWarmPlayer(String sn, String key) {
  final warm = _warmPlayer;
  if (warm == null) return null;
  // 對不上就順手收掉: 這個函式只在「反正要開一個新的播放器了」的時候被叫,
  // 留著那個沒人要的只會讓兩個原生播放器同時佔著記憶體跟解碼器.
  if (warm.stale || warm.sn != sn || warm.key != key) {
    disposeWarmPlayer();
    return null;
  }
  _warmPlayer = null;
  return warm;
}

class PlayerChoice<T> {
  const PlayerChoice(this.value, this.label);
  final T value;
  final String label;
}

const List<PlayerChoice<double>> kDanmakuAreas = [
  PlayerChoice(1.0, '全畫面'),
  PlayerChoice(0.75, '上方 3/4'),
  PlayerChoice(0.5, '上半部'),
  PlayerChoice(0.25, '頂端 1/4'),
];

const List<PlayerChoice<String>> kAspectModes = [
  PlayerChoice('contain', '原始比例'),
  PlayerChoice('cover', '裁切填滿'),
  PlayerChoice('fill', '完整填滿'),
];

const List<PlayerChoice<double>> kDanmakuScales = [
  PlayerChoice(0.8, '小'),
  PlayerChoice(1.0, '標準'),
  PlayerChoice(1.25, '大'),
  PlayerChoice(1.5, '特大'),
];

const List<PlayerChoice<double>> kDanmakuSpeeds = [
  PlayerChoice(0.75, '慢'),
  PlayerChoice(1.0, '標準'),
  PlayerChoice(1.5, '快'),
];

/// 網頁版那份鍵盤快速鍵在手機上沒有意義, 換成同樣位置的手勢說明
const List<List<String>> kGestureHelp = [
  ['輕點畫面', '顯示 / 收起控制列'],
  ['左右滑動', '快轉 / 倒退 (整個畫面 = 120 秒)'],
  ['拖曳進度條', '調整進度 (輕點跳轉需在設定開啟)'],
  ['左半邊上下滑', '畫面亮度 (需開啟上下滑動設定)'],
  ['右半邊上下滑', '音量 (需開啟上下滑動設定)'],
  ['連點兩下中央', '播放 / 暫停'],
  ['連點兩下左 / 右', '倒退 / 快進 10 秒'],
  ['長按畫面', '2 倍速播放'],
];

/// 播放器上的轉圈. 用動畫瘋的青色 —— 預設是主題色 (紅), 在一片青色的
/// 進度條、選集旁邊看起來像是出了什麼錯.
class _PlayerSpinner extends StatelessWidget {
  const _PlayerSpinner({required this.size, this.speed});

  final double size;

  /// 現在的下載速度 (bytes/秒). 量得到才顯示 —— 播離線檔時本來就沒有流量,
  /// 掛一個 0 B/s 在那裡只會讓人以為卡住了.
  final ValueNotifier<double>? speed;

  @override
  Widget build(BuildContext context) {
    final meter = speed;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // 這圈東西一秒轉六十次, 而且只在緩衝中出現 —— 也就是最沒有餘力的時候.
        // 不隔一層的話它每動一格就把整個播放區 (控制列、彈幕、徽章) 一起
        // 重新光柵化.
        RepaintBoundary(
          child: SizedBox(
            width: size,
            height: size,
            child: const CircularProgressIndicator(
              strokeWidth: 2.6,
              color: AgpColors.bahamut,
              backgroundColor: Color(0x33FFFFFF),
            ),
          ),
        ),
        if (meter != null)
          ValueListenableBuilder<double>(
            valueListenable: meter,
            builder: (context, value, _) => value <= 0
                ? const SizedBox(height: 20)
                : Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(
                      '${formatBytes(value.round())}/s',
                      style: const TextStyle(
                        fontSize: 12,
                        height: 1,
                        color: Colors.white,
                        fontWeight: FontWeight.w600,
                        fontFeatures: [FontFeature.tabularFigures()],
                        shadows: [
                          Shadow(color: Color(0xB3000000), blurRadius: 4)
                        ],
                      ),
                    ),
                  ),
          ),
      ],
    );
  }
}

class _RemoteSeek implements RemotePlayer {
  _RemoteSeek(this._onSeek);

  final void Function(double seconds) _onSeek;

  @override
  void seekTo(double seconds) => _onSeek(seconds);
}

/// 這一集交不出去給電視, 而且原因可以直接講給使用者聽
class _CastUnavailable implements Exception {
  const _CastUnavailable(this.message);

  final String message;

  @override
  String toString() => message;
}

class WatchPage extends StatefulWidget {
  const WatchPage({
    super.key,
    required this.state,
    required this.sn,
    this.streaming = false,
    this.startAt,
  });

  final AppState state;
  final String sn;

  /// 從「邊看邊下載」進來的, 要走 HLS
  final bool streaming;

  /// 從第幾秒開始. 手機丟到電視上時帶著手機看到的位置; 沒給就照觀看紀錄續播
  final double? startAt;

  @override
  State<WatchPage> createState() => _WatchPageState();
}

class _WatchPageState extends State<WatchPage> with WidgetsBindingObserver {
  // ------------------------------------------------------------- 依賴
  AppState get state => widget.state;
  AgpClient get client => state.client;
  DownloadStore get store => state.downloads;
  Prefs get prefs => state.prefs;

  // ------------------------------------------------------------- 這一集
  late String _sn;

  /// [WatchPage.startAt], 只用在第一集: 換集之後照各集自己的紀錄
  double? _startAt;
  late bool _streaming;
  VideoItem? _video;
  SeriesInfo? _series;
  File? _localFile;
  double _resumeAt = 0;

  // ------------------------------------------------------------- 播放器
  VideoPlayerController? _controller;
  bool _initialising = true;
  String _error = '';
  double _duration = 0;
  bool _playing = false;
  bool _buffering = false;
  bool _ended = false;

  /// 這一集真的放出過畫面了沒有.
  ///
  /// 還沒開始播的時候畫面上什麼都沒有, 轉圈是唯一在說「還活著」的東西; 但開始
  /// 播之後再中途緩衝, 使用者眼前已經有一張停住的畫面了, 正中央再壓一個轉圈
  /// 只是把畫面擋住. 那之後只留速度, 而且移到上方.
  bool _hasPlayed = false;

  /// 剛剛按下去要的是播還是停. 原生播放器要等它自己緩衝完才會回報狀態, 網路
  /// 慢的時候那是好幾秒 —— 按鈕在那段時間裡不能還畫著按之前的樣子, 不然看
  /// 起來就是沒反應. 等實際狀態追上來再把這個清掉.
  bool? _playIntent;

  /// 按鈕現在該畫成什麼. 有跳轉在進行中的話, 跟著跳轉完要不要續播走.
  bool get _showsPlaying =>
      _pendingSeek != null ? _resumeAfterSeek : (_playIntent ?? _playing);

  /// 給時間、進度條看的位置. 跟著播放器的回報走 (大約一秒十次) —— 刻意不是
  /// 每一幀: 以前這裡每一幀都改一次, 時間跟進度條就每一幀重建一次, 連控制列
  /// 收起來看不到的時候也是.
  final ValueNotifier<double> _clock = ValueNotifier<double>(0);

  /// 現在的下載速度 (bytes/秒), 給轉圈底下那一行用
  final ValueNotifier<double> _netSpeed = ValueNotifier<double>(0);

  /// 取樣速度、盯著有沒有卡死的那一個. 一秒兩次, 不是每一幀.
  Timer? _monitor;
  static const Duration _kMonitorEvery = Duration(milliseconds: 500);

  /// 卡在緩衝、而且完全沒有資料進來, 已經連續幾次 (每次 [_kMonitorEvery])
  int _stallQuietTicks = 0;

  /// 這一次卡住已經出手幾次了: 0 = 還沒, 1 = 原地重新要過, 2 以上 = 重開過播放器
  int _stallStage = 0;

  /// 播到一半原生播放器報錯之後, 自己重開過幾次. 隔一分鐘沒再出錯就歸零.
  int _errorRetries = 0;
  int _lastErrorAt = 0;
  bool _recovering = false;

  /// 最後一次對時: 播放器說它在 [_anchor] 秒的那一刻是 [_anchorAt].
  /// 中間的位置照播放速度自己往前推, 見 [_positionNow].
  double _anchor = 0;
  int _anchorAt = 0;

  /// 時間軸正在走嗎 (在播, 而且沒卡在緩衝)
  bool _clockRunning = false;

  // ------------------------------------------------------------- 彈幕
  List<DanmakuComment> _danmaku = const [];
  IntroSkip? _aniskipIntro;
  IntroSkip? _danmakuIntro;
  String _skipRequestKey = '';
  Timer? _skipRetryTimer;
  bool _skipDismissed = false;
  int _introTimeline = 0;
  final _introPromptKey = GlobalKey<IntroSkipPromptState>();
  bool _introBackVisible = false;
  StreamSubscription<bool>? _pipSubscription;
  StreamSubscription<String>? _pipActionSubscription;
  bool _pipActive = false;
  bool _pipRequested = false;

  /// 原生那邊確認掛上了「回到桌面時自動進子母畫面」
  bool _autoPipArmed = false;

  /// 剛切到背景, 正在等自動子母畫面開起來. 這段時間不暫停 —— iOS 要影片正在
  /// 播才會自動開.
  bool _autoPipPending = false;
  int _autoPipCheck = 0;

  /// 最後一次送給原生的子母畫面設定, 一樣就不再送
  String _pipSent = '';
  bool _pipSyncScheduled = false;

  /// 送過子母畫面設定給原生 (離開時要拆掉)
  bool _pipTouched = false;

  /// 影片畫面本身 (FittedBox 裡那一塊). 子母畫面進出動畫要知道它在哪裡.
  final GlobalKey _videoKey = GlobalKey(debugLabel: 'video');

  // ------------------------------------------------------------- 投放
  CastController get cast => state.cast;

  /// 電視上沒有投放這回事 (它自己就是螢幕), 桌面版也沒有 Cast SDK
  bool get _castSupported => CastController.supported && !Device.tv;

  /// 這一頁現在是 Chromecast 的遙控器: 本機沒有播放器, 播放鍵、時間軸、換集
  /// 都改去叫電視. 停止投放時從電視停下的位置在手機上接回來.
  bool _chromecasting = false;

  /// AirPlay 是 iOS 自己把 AVPlayer 的畫面送過去的, 控制照舊走本機播放器;
  /// 我們只負責換一條 Apple TV 自己連得到的網址, 見 [_openSource].
  AirPlayRoute _airplay = AirPlayRoute.none;
  StreamSubscription<AirPlayRoute>? _airplaySubscription;

  /// 手上這個播放器開的是不是給 AirPlay 的那條網址
  bool _airplaySource = false;

  /// 投放中在背景自己接下一集, 正在換
  bool _advancing = false;

  /// 正在用 cast_keepalive 讓 App 留在背景
  bool _keepingAlive = false;

  IntroSkip? get _effectiveIntro => switch (prefs.openingSkipMode) {
        'off' => null,
        'aniskip-only' => _aniskipIntro?.source == 'AniSkip' ? _aniskipIntro : null,
        'danmaku-only' => _danmakuIntro,
        'danmaku-first' => _danmakuIntro ?? _aniskipIntro,
        _ => _aniskipIntro ?? _danmakuIntro,
      };

  // ------------------------------------------------------------- 設定
  double _rate = 1;
  double _volume = 1;
  double _brightness = 1;
  bool _danmakuOn = true;
  int _danmakuOpacity = 100;
  double _danmakuArea = 1;
  double _danmakuScale = 1;
  double _danmakuSpeed = 1;
  String _aspect = 'contain';
  bool _autoNext = true;

  // ------------------------------------------------------------- 畫質
  /// 想看幾 P. 跟手上那份 (離線檔 / 下載中 / 伺服器片庫) 一樣時什麼都不會發生;
  /// 對不上才會走 /stream/*, 讓伺服器現去動畫瘋要那個畫質
  int _quality = 1080;

  /// 是不是在這個播放頁裡當場挑過. 分得出「設定裡留著的偏好」跟「他現在就要換」
  bool _qualityPicked = false;

  /// 這一集還有哪些畫質可以挑. 開設定選單時才去問, 由高到低
  final ValueNotifier<List<int>> _qualities =
      ValueNotifier<List<int>>(const []);
  bool _qualitiesLoading = false;

  // ------------------------------------------------------------- 介面狀態
  bool _controlsVisible = true;
  Timer? _idleTimer;
  bool _fullscreen = false;
  bool _infoExpanded = false;
  bool _mobileInfoSelected = false;
  String _flash = '';
  Timer? _flashTimer;
  String _hud = '';
  double? _pendingSeek;
  bool _seekWorkerRunning = false;
  bool _resumeAfterSeek = false;
  int _danmakuTimeline = 0;
  Timer? _pauseRefreshTimer;
  bool _refreshOnResume = false;
  int _sourceGeneration = 0;
  bool _scrubbing = false;
  double _scrubValue = 0;
  double _timelineDragStart = 0;
  bool _timelineDragging = false;
  final SeekPreview _preview = SeekPreview();
  bool _background = false;
  bool _resumeAfterBackground = false;
  Future<void> _lifecycleWork = Future<void>.value();
  Offset? _doubleTapPosition;
  bool _boosting = false;
  double _boostFrom = 1;

  // ------------------------------------------------------------- 遙控器
  /// 整個播放區. 控制列收起來的時候焦點停在這裡, 方向鍵拿來倒退 / 快轉.
  final FocusNode _playerFocus = FocusNode(debugLabel: 'player-surface');

  /// 播放鍵. 叫出控制列時焦點從這一顆開始.
  final FocusNode _playFocus = FocusNode(debugLabel: 'player-play');

  final FocusNode _timelineFocus = FocusNode(debugLabel: 'player-timeline');
  final FocusNode _qualityFocus = FocusNode(debugLabel: 'player-quality');
  final FocusNode _episodesFocus = FocusNode(debugLabel: 'player-episodes');
  final FocusNode _rateFocus = FocusNode(debugLabel: 'player-rate');
  final FocusNode _backFocus = FocusNode(debugLabel: 'player-back');
  bool _timelineEditing = false;
  bool _settingsOpen = false;

  /// 電視上: 手機遙控拖進度條時叫這個
  _RemoteSeek? _remoteSeek;

  // ------------------------------------------------------------- 手勢
  double _dragFrom = 0;
  double _dragAccum = 0;
  String _dragSide = '';

  // ------------------------------------------------------------- 邊看邊下載
  Timer? _streamTimer;
  String _streamMode = '';
  double _streamReady = 0;
  double _streamTotal = 0;
  String _streamPlaylistId = '';
  int _streamResolution = 0;
  int _streamNoneSince = 0;
  bool _streamAttached = false;
  bool _streamAutoplayed = false;
  String _downloading = '';
  int _lastStallFlash = 0;

  // ------------------------------------------------------------- 下一集
  SeriesEpisode? _nextOffer;
  int _nextCountdown = 0;
  Timer? _nextTimer;
  EndingSkipResult? _endingSkip;
  String _endingRequestKey = '';
  bool _endingDismissed = false;
  bool _nextFromEnding = false;
  String _opPrefetchKey = '';
  bool _opPrefetchBusy = false;
  bool _opPrefetchDone = false;
  int _opPrefetchSerial = 0;
  int _opPrefetchRetryAt = 0;

  // =============================================================== 生命週期

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _clock.addListener(_onIntroClock);
    _sn = widget.sn;
    _startAt = widget.startAt;
    _rate = prefs.rate;
    // 音量跟亮度是裝置的狀態, 不是這個 app 的偏好 —— 存起來下次套用回去只會
    // 覆蓋掉使用者在別的地方調過的值. 開頁時問一次現在是多少.
    unawaited(_syncDeviceLevels());
    _danmakuOn = prefs.danmakuOn;
    _danmakuOpacity = prefs.danmakuOpacity;
    _danmakuArea = prefs.danmakuArea;
    _danmakuScale = prefs.danmakuScale;
    _danmakuSpeed = prefs.danmakuSpeed;
    _aspect = prefs.aspect;
    _autoNext = prefs.autoNext;
    _quality = prefs.playbackResolution;
    _streaming = widget.streaming;
    // 電視沒有「直的、上面影片下面選集」那一種版面可言, 一進來就是全螢幕.
    // 系統列跟方向都不必動: 電視本來就是橫的, 也沒有狀態列
    if (Device.tv) _fullscreen = true;
    _pipSubscription =
        VideoPlayerPip.instance.onPipModeChanged.listen((active) {
      if (!mounted) return;
      setState(() {
        _pipActive = active;
        _pipRequested = active;
        if (active) _autoPipPending = false;
      });
      if (!active) {
        // Restoring PiP briefly passes through inactive. Give the app time to
        // resume before treating a closed PiP window as background playback.
        unawaited(Future<void>.delayed(const Duration(milliseconds: 500), () {
          if (!mounted ||
              _pipActive ||
              _background ||
              WidgetsBinding.instance.lifecycleState ==
                  AppLifecycleState.resumed) {
            return;
          }
          // 子母畫面被關掉了: 他不想看了, 回到 App 時也別自己播起來
          _goBackground(resume: false);
        }));
      }
    });
    _pipActionSubscription =
        VideoPlayerPip.instance.onPipAction.listen(_onPipAction);
    if (_castSupported) {
      cast.addListener(_onChromecastChanged);
      cast.position.addListener(_onChromecastPosition);
      // 播放頁開著就順便找: 附近真的有 Chromecast 才把投放鈕擺出來
      cast.startDiscovery();
    }
    _airplaySubscription = AirPlay.routes().listen(_onAirPlayRoute);
    _monitor = Timer.periodic(_kMonitorEvery, (_) {
      _sampleSpeed();
      _watchStall();
      _publishToPhones();
      _maybePrefetchOpening();
    });
    final remote = TvRemoteHost.current;
    if (remote != null) {
      final seek = _RemoteSeek(_seekFromPhone);
      _remoteSeek = seek;
      remote.attachPlayer(seek);
    }
    unawaited(_boot());
  }

  @override
  void dispose() {
    _cancelOpeningPrefetch();
    _pauseRefreshTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    // 投放還在進行的話, Discord 動態改跟著電視, 投放結束才清掉
    state.discord
        .leavePlayback(cast: _castSupported && _chromecasting ? cast : null);
    _clock.removeListener(_onIntroClock);
    _idleTimer?.cancel();
    _flashTimer?.cancel();
    _nextTimer?.cancel();
    _streamTimer?.cancel();
    _skipRetryTimer?.cancel();
    _monitor?.cancel();
    unawaited(_pipSubscription?.cancel());
    unawaited(_pipActionSubscription?.cancel());
    unawaited(_airplaySubscription?.cancel());
    // 離開播放頁: 回到桌面不該再自動縮進子母畫面, 也不必再撐著背景
    if (_pipTouched) {
      unawaited(VideoPlayerPip.updatePip(autoEnter: false, playing: false));
    }
    if (_keepingAlive) unawaited(CastKeepAlive.hold(false));
    if (_castSupported) {
      // 投放不斷: 離開播放頁電視照樣播, 回到同一集時 _openOnChromecast 會接手
      cast.removeListener(_onChromecastChanged);
      cast.position.removeListener(_onChromecastPosition);
      cast.stopDiscovery();
    }
    final seek = _remoteSeek;
    if (seek != null) TvRemoteHost.current?.detachPlayer(seek);
    if (_pipActive) unawaited(VideoPlayerPip.exitPipMode());
    _sourceGeneration++;
    _preview.dispose();
    _pendingSeek = null;
    // 最後一筆進度要在把 _clock 收掉之前記. _syncTime() 的前半段是同步的,
    // noteWatchTime() 當場就跑完, 所以下面的 flush 與通知都看得到它.
    _noteFinalPosition();
    _timelineEditing = false;
    final deleteCompleted =
        prefs.downloadAutoDeleteWatched && _ended && store.isDownloaded(_sn);
    final controller = _controller;
    _controller = null;
    controller?.removeListener(_onPlayerUpdate);
    if (!deleteCompleted &&
        controller != null &&
        controller.value.isInitialized &&
        !controller.value.hasError) {
      // 不丟掉, 停在架上等他回來 —— 從觀看紀錄退出去再點回同一集是最常做的
      // 動作, 而重開一次播放器要重新要一遍檔頭. 先暫停, 免得離開頁面之後
      // 聲音還在響 (背景播放是開著的).
      unawaited(controller.pause());
      _parkWarmPlayer(_WarmPlayer(
        sn: _sn,
        key: _sourceKey,
        controller: controller,
        position: _clock.value,
      ));
    } else {
      unawaited(_disposeEpisodePlayer(controller, _sn));
    }
    _clock.dispose();
    _netSpeed.dispose();
    _qualities.dispose();
    _playerFocus.dispose();
    _playFocus.dispose();
    _qualityFocus.dispose();
    _episodesFocus.dispose();
    _rateFocus.dispose();
    _backFocus.dispose();
    _timelineFocus.dispose();
    // 離開播放頁就把進度落盤, 不要留著那一秒的 debounce 在後面等 —— 使用者
    // 退出去之後馬上把 app 滑掉的話, 那一秒就是進度不見的那一秒.
    unawaited(state.flushWatchTimesToDisk());
    // 播放中那幾筆進度是悄悄記的, 回到的那一頁 (繼續觀看、觀看紀錄) 這時候
    // 才要看到最新的. 不能在 dispose 裡當場通知 —— 這時候整棵樹是鎖著的.
    scheduleMicrotask(state.watchTimesChanged);
    unawaited(WakelockPlus.disable());
    unawaited(_releaseBrightness());
    if (_fullscreen) {
      unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
      unawaited(
          SystemChrome.setPreferredOrientations(DeviceOrientation.values));
    }
    super.dispose();
  }

  /// 切到背景之後等自動子母畫面多久. 系統是跟著這一次切換開的, 通常不到半秒.
  static const Duration kAutoPipGrace = Duration(milliseconds: 900);

  @override
  void didChangeAppLifecycleState(AppLifecycleState lifecycle) {
    if (lifecycle == AppLifecycleState.resumed) {
      _autoPipPending = false;
      _autoPipCheck++;
      if (_pipActive || _pipRequested) {
        _background = false;
        return;
      }
      if (!_background) return;
      _background = false;
      _syncKeepAlive();
      _lifecycleWork = _lifecycleWork.then((_) async {
        final controller = _controller;
        if (!mounted || _background) return;
        if (controller == null) {
          // 投放中手機上本來就沒有播放器; 邊看邊下載的進度還是要接著問
          if (_chromecasting && _streaming) _startPoll();
          return;
        }
        // 回到前景時播放器已經壞掉的話, 多半是本機快取那台在背景被系統收走了,
        // 連不上. 從剛剛的位置重開一次 —— 磁碟上的快取還在, 所以這一趟很快.
        if (controller.value.hasError) {
          await _openSource(
              seekTo: _clock.value, autoplay: _resumeAfterBackground);
          return;
        }
        // 短暫切回前景保留緩衝; TV 長暫停則由 _resumeLocalPlayer 更新解碼器.
        final position = await controller.position;
        if (!mounted || _background || controller != _controller) return;
        if (_pendingSeek == null && position != null) {
          _setAnchor(position.inMilliseconds / 1000);
          _clock.value = _anchor;
        }
        if (_resumeAfterBackground && _pendingSeek == null) {
          await _resumeLocalPlayer(controller);
        }
        if (!mounted || _background) return;
        if (_streaming) _startPoll();
        _armIdle();
      }).catchError((Object _) {
        if (mounted && !_background) _flashMessage('恢復播放失敗，請再按播放');
      });
      return;
    }
    if (_pipActive || _pipRequested || _autoPipPending) return;
    if (_background) return;
    if (_autoPipArmed && _showsPlaying) {
      // 系統的自動子母畫面就是跟著這一次切換開的. 先別暫停 (iOS 一暫停就不開
      // 了), 等一下看它有沒有開起來; 沒有的話 (控制中心、來電、使用者在系統
      // 設定裡關掉了) 才照平常的樣子停下來.
      _autoPipPending = true;
      final check = ++_autoPipCheck;
      unawaited(Future<void>.delayed(kAutoPipGrace, () async {
        if (!mounted || check != _autoPipCheck || !_autoPipPending) return;
        var inPip = _pipActive;
        if (!inPip) {
          try {
            inPip = await VideoPlayerPip.isInPipMode();
          } catch (_) {}
        }
        if (!mounted || check != _autoPipCheck || !_autoPipPending) return;
        _autoPipPending = false;
        if (inPip) {
          // 事件還沒到, 但它確實開了
          setState(() {
            _pipActive = true;
            _pipRequested = true;
          });
          return;
        }
        if (WidgetsBinding.instance.lifecycleState ==
            AppLifecycleState.resumed) {
          return;
        }
        _goBackground();
      }));
      return;
    }
    _goBackground();
  }

  /// 切到背景 (而且沒有在子母畫面裡): 本機播放停下來, 進度落地.
  ///
  /// 投放中不一樣: 手機上本來就沒有播放器, 而這一頁還要繼續跟著電視走 ——
  /// 邊看邊下載的進度照樣問, 播完照樣接下一集 (見 [_dormant]).
  void _goBackground({bool? resume}) {
    if (_background) return;
    _cancelOpeningPrefetch();
    _background = true;
    final controller = _controller;
    _resumeAfterBackground = resume ??
        (_pendingSeek != null
            ? _resumeAfterSeek
            : (controller?.value.isPlaying ?? false));
    _onLongPressEnd();
    _idleTimer?.cancel();
    if (!_chromecasting) _streamTimer?.cancel();
    _syncKeepAlive();
    _lifecycleWork = _lifecycleWork.then((_) async {
      if (controller == null || controller != _controller) return;
      await controller.pause();
      if (!mounted) return;
      await _syncTime(force: true);
      await WakelockPlus.disable();
    }).catchError((Object _) {});
  }

  /// 在背景而且沒事可做. 投放中不算: 電視還在播, 這一頁得跟著它.
  bool get _dormant => _background && !_chromecasting;

  // =============================================================== 開場

  Future<void> _boot() async {
    setState(() {
      _initialising = true;
      _error = '';
      _ended = false;
      _hasPlayed = false;
      _nextOffer = null;
      _endingSkip = null;
      _endingRequestKey = '';
      _endingDismissed = false;
      _nextFromEnding = false;
      // 換一集就重來: 上一集挑的畫質不該讓這一集直接放棄手機裡那份離線檔
      _qualityPicked = false;
      _streamResolution = 0;
      _aniskipIntro = null;
      _danmakuIntro = null;
      _skipRequestKey = '';
      _skipRetryTimer?.cancel();
      _skipDismissed = false;
    });
    _qualities.value = const [];

    _video = state.videoOf(_sn);
    final entry = store.entryFor(_sn);
    if (_video == null && entry != null) {
      _video = VideoItem(
        sn: entry.sn,
        title: entry.title,
        animeName: entry.animeName,
        episode: entry.episode,
        resolution: entry.resolution,
        danmu: entry.hasDanmaku,
      );
    }
    _localFile = store.localVideo(_sn);
    if (_localFile == null) {
      final video = _video;
      if (video != null && (video.streaming || video.pending)) {
        _streaming = true;
      }
    } else {
      // 本機已經有完整檔了, 沒必要再去追下載進度
      _streaming = false;
    }

    // 進度先用本機那份: app 一開機就同步過一輪 /watch/time, 手上這份幾乎一定
    // 是對的. 為了它擋住整個開播流程不划算 —— 那是一次完整的來回, 而且伺服器
    // 在區網外的時候, 使用者等的就是這一段. 對答案改成開播之後在背景做.
    _resumeAt = _startAt ?? _localResume();
    _startAt = null;
    unawaited(_refreshResume());

    // 播放器還沒 initialize 完的那幾秒, 時間軸本來寫著 0:00/0:00, 看起來像
    // 一集空的. 觀看紀錄裡連片長都存著, 先拿來把時間軸畫成它待會該有的樣子.
    final known = state.watchTimeOf(_sn);
    if (known != null && known.duration > 0) {
      _duration = known.duration.toDouble();
    }
    _clock.value = _resumeAt;

    // 畫質清單刻意不在這裡問: /stream/sources.json 會讓伺服器真的去動畫瘋解析
    // 播放位址 (登入、解鎖、去廣告), 一次十幾秒. 每開一集就打一次會把開播卡在
    // 那裡, 而絕大多數人根本不會動畫質 —— 開設定選單時才問, 見 _loadQualities.
    unawaited(_loadSeries());
    unawaited(_loadDanmaku());

    if (_localFile == null && _streaming) {
      setState(() {
        _initialising = false;
        _downloading = '正在準備下載…';
      });
      _startPoll();
      return;
    }
    await _openSource();
  }

  static double _positionOf(WatchTime? saved) {
    if (saved == null || saved.ended) return 0;
    return saved.time.toDouble();
  }

  double _localResume() => _positionOf(state.watchTimeOf(_sn));

  /// 開播之後才跟伺服器對一次進度.
  ///
  /// 會有落差的只有一種情況: 上次是在別的裝置上看的, 而這支手機自從那之後沒有
  /// 重新整理過片庫. 那時候才把播放位置搬過去, 而且只在使用者還沒自己動過的
  /// 前提下 —— 不然畫面會在他剛拉完進度條之後自己跳走.
  Future<void> _refreshResume() async {
    if (state.offline) return;
    final generation = _sourceGeneration;
    WatchTime fresh;
    try {
      fresh = await client.watchTime(_sn);
    } catch (_) {
      return; // 讀不到就算了, 本機那份已經在用了
    }
    if (fresh.timestamp <= 0 && fresh.time <= 0) return;
    if (!mounted) return;
    // 本機還有一筆沒送出去的進度時, 伺服器手上那份才是舊的 —— 別拿它蓋回去,
    // 不然離線看的那一段會在重新連線的那一刻消失
    final mine = state.watchTimeOf(_sn);
    if (state.isWatchTimePending(_sn) &&
        mine != null &&
        mine.timestamp >= fresh.timestamp) {
      return;
    }
    state.noteWatchTime(_sn, fresh);

    final target = _positionOf(fresh);
    if ((target - _resumeAt).abs() < 5) return;
    _resumeAt = target;
    // 換過集數 / 換過畫質 / 已經自己拉過進度條了就不要插手
    if (generation != _sourceGeneration) return;
    if (_scrubbing || _pendingSeek != null) return;
    if ((_clock.value - _positionOf(state.watchTimeOf(_sn))).abs() < 5) return;
    if (_clock.value > 5) return;
    if (target > 1) unawaited(_seekTo(target, resume: _playing));
  }

  /// 這一輪不要走快取 (它剛剛害這一集打不開)
  bool _bypassCache = false;

  /// 換畫質那條路的版本 (HLS 清單, 一片一片存)
  Future<Uri> _cachedHlsUrl(Uri direct, String key) async {
    if (_bypassCache || state.offline || !prefs.videoCache) return direct;
    try {
      final cache = await state.ensureVideoCache();
      if (cache == null) return direct;
      return cache.wrapHls(
          playlist: direct, headers: client.authHeaders, key: key);
    } catch (_) {
      return direct;
    }
  }

  /// 把伺服器上的位址換成本機快取的. 換不成就原樣回去.
  Future<Uri> _cachedUrl(Uri direct, String key) async {
    if (_bypassCache || state.offline || !prefs.videoCache) return direct;
    try {
      final cache = await state.ensureVideoCache();
      if (cache == null) return direct;
      return cache.wrap(
          upstream: direct, headers: client.authHeaders, key: key);
    } catch (_) {
      return direct;
    }
  }

  /// 這一次要播的到底是哪一份. 拿來認暖機播放器 —— 換了畫質、改走離線檔或者
  /// 從下載中變成完成檔, 這個字串就不一樣, 手上那個就不能用了.
  String get _sourceKey {
    // AirPlay 用的是另一條網址 (帶投放票、不走快取), 跟平常那個不能混用
    final airplay = _airplay.active ? '+airplay' : '';
    if (_needsProxy) return 'proxy:$_quality$airplay';
    final local = _localFile;
    if (local != null) return 'file:${local.path}';
    if (_streaming) return 'hls$airplay';
    return 'mp4:${_video?.resolution ?? 0}$airplay';
  }

  /// 建立 / 換掉 VideoPlayerController
  Future<void> _openSource(
      {double? seekTo, bool autoplay = true, bool releaseDecoder = false}) async {
    _cancelOpeningPrefetch();
    if (_castSupported && cast.connected) {
      await _openOnChromecast(seekTo: seekTo, autoplay: autoplay);
      return;
    }
    final generation = ++_sourceGeneration;
    _pauseRefreshTimer?.cancel();
    _refreshOnResume = false;
    _danmakuTimeline++;
    _scrubbing = false;
    _preview.cancel();
    _pendingSeek = null;
    _playIntent = null;
    final previous = _controller;
    if (mounted) setState(() => _initialising = true);
    if (previous != null) {
      previous.removeListener(_onPlayerUpdate);
      _controller = null;
      final release = previous.dispose();
      if (releaseDecoder) {
        // 電視可能只有一組硬體解碼器; 舊的放掉後才建立新的.
        await release;
        if (!mounted || generation != _sourceGeneration) return;
      } else {
        unawaited(release);
      }
    }

    // 剛剛才離開這一集的話, 原生播放器還停在架上. 它已經 initialize 過, 緩衝
    // 也還在 —— 直接接手, 省掉重新要一次檔頭的那幾秒.
    final warm = _takeWarmPlayer(_sn, _sourceKey);
    if (warm != null) {
      if (!mounted || generation != _sourceGeneration) {
        warm.discard();
        return;
      }
      final adopted = warm.controller;
      // 停在架上這段時間裡它可能被系統回收掉了, 那就當作沒這回事
      if (adopted.value.isInitialized && !adopted.value.hasError) {
        await _adoptWarm(warm, generation,
            target: seekTo ?? _resumeAt, autoplay: autoplay);
        return;
      }
      warm.discard();
    }

    final local = _localFile;
    // AirPlay 到 Apple TV 時片子是電視自己去抓的: 它拿不到 Cookie 標頭, 也連不到
    // 手機上 127.0.0.1 那台快取. 改走帶投放票、直連伺服器的網址. 離線檔不必 ——
    // 本機檔案是 iOS 自己轉送過去的.
    final airplay = _airplay.active && (_needsProxy || local == null);
    final ticket = airplay ? await _airplayTicket() : null;
    // Android 9 的 PlatformView hybrid composition 會把 Flutter 的每一幀
    // 複製到主記憶體再送回 GPU; 一條在移動的彈幕就足以讓舊電視掉幀.
    // 電視不啟用 PiP, 不該因為手機的預設 PiP 設定而走這條昂貴的路.
    final viewType = !Device.tv && prefs.pipEnabled
        ? VideoViewType.platformView
        : VideoViewType.textureView;
    late VideoPlayerController controller;
    var usedCache = false;
    if (_needsProxy) {
      // 挑的畫質手上沒有, 只能請伺服器現去動畫瘋代抓. 放在最前面是因為這是使用者
      // 剛剛明確要求的, 比任何一份現成的檔都優先.
      //
      // 這條路以前完全沒有快取 —— 換過畫質之後看的每一集, 關掉 app 再回來都
      // 要整個重抓. 那份清單裡的分片是相對路徑, 所以只要清單本身從本機快取
      // 那台發出去, 播放器要分片時就會回頭問我們, 一片一片存得下來.
      final direct =
          client.streamPlaylistUrl(_sn, _quality, castTicket: ticket);
      final cached =
          airplay ? direct : await _cachedHlsUrl(direct, 's$_sn-$_quality');
      usedCache = cached != direct;
      controller = VideoPlayerController.networkUrl(
        cached,
        httpHeaders: client.authHeaders,
        videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
        viewType: viewType,
      );
    } else if (local != null) {
      controller = VideoPlayerController.file(local,
          videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
          viewType: viewType);
    } else if (_streaming) {
      final direct = client.hlsPlaylistUrl(_sn, castTicket: ticket);
      final cached = airplay ? direct
          : await _cachedHlsUrl(direct, 'h$_sn-$_streamPlaylistId');
      usedCache = cached != direct;
      controller = VideoPlayerController.networkUrl(
        cached,
        httpHeaders: client.authHeaders,
        videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
        viewType: viewType,
      );
    } else {
      final res = _video?.resolution ?? 0;
      final direct = client.videoUrl(_sn,
          resolution: res > 0 ? res : null, castTicket: ticket);
      // 片庫裡的完整 mp4 走本機快取: 檔頭 (moov 在檔尾的話還包含檔尾那一塊)
      // 留在磁碟上, app 關掉再開也算數. HLS 不走 —— 那份 playlist 裡的分片
      // 是相對路徑, 換了 host 就解析到本機來了.
      final cached = airplay ? direct : await _cachedUrl(direct, 'v$_sn-$res');
      usedCache = cached != direct;
      controller = VideoPlayerController.networkUrl(
        cached,
        httpHeaders: client.authHeaders,
        videoPlayerOptions: VideoPlayerOptions(allowBackgroundPlayback: true),
        viewType: viewType,
      );
    }

    try {
      await controller.initialize();
    } catch (error) {
      unawaited(controller.dispose());
      if (!mounted || generation != _sourceGeneration) return;
      if (usedCache) {
        // 快取那一層是加速用的, 不該變成播不出來的理由. 關掉它重試一次,
        // 這一輪剩下的時間都直連.
        _bypassCache = true;
        await _openSource(seekTo: seekTo, autoplay: autoplay);
        return;
      }
      setState(() {
        _initialising = false;
        _error = state.offline ? '離線中，而且這一集沒有下載到手機。' : '播放失敗: $error';
      });
      return;
    }
    if (!mounted || generation != _sourceGeneration) {
      unawaited(controller.dispose());
      return;
    }

    controller.addListener(_onPlayerUpdate);
    // 播放器自己一律開滿: 音量由系統那一層決定, 兩邊都衰減會變成乘起來
    await controller.setVolume(1);
    await controller.setPlaybackSpeed(_rate);
    await controller.setLooping(false);

    final duration = controller.value.duration.inMilliseconds / 1000.0;
    final target = seekTo ?? _resumeAt;

    if (!mounted || generation != _sourceGeneration) {
      unawaited(controller.dispose());
      return;
    }
    setState(() {
      _controller = controller;
      _airplaySource = airplay;
      _initialising = false;
      _error = '';
      _duration = duration > 0 ? duration : _duration;
      _clockRunning = false;
      _setAnchor(target > 1 ? target : 0);
    });
    _clock.value = _anchor;
    unawaited(_loadOpeningSkip());

    if (autoplay && _background) _resumeAfterBackground = true;
    if (target > 1) {
      unawaited(_seekTo(target, resume: autoplay));
    } else if (autoplay && !_background) {
      await controller.play();
      unawaited(WakelockPlus.enable());
    }
    _armIdle();
  }

  // =============================================================== AirPlay

  /// AirPlay 用的投放票. 拿不到 (舊版伺服器、斷線) 就不帶票 —— 片庫不必登入的
  /// 話照樣播得了, 而且手機自己播的時候還有 Cookie 標頭可以用.
  Future<String?> _airplayTicket() async {
    try {
      return await client.castTicket(_sn);
    } catch (_) {
      return null;
    }
  }

  void _onAirPlayRoute(AirPlayRoute route) {
    if (!mounted || route == _airplay) return;
    final started = route.active && !_airplay.active;
    setState(() => _airplay = route);
    // 剛切到 AirPlay, 手上這條網址 Apple TV 連不到: 從現在的位置換一條連得到的.
    // 切回手機就不必換回來 —— 帶票的網址手機自己播也一樣能用.
    if (!started || _chromecasting || _airplaySource) return;
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (!_needsProxy && _localFile != null) return;
    unawaited(_openSource(
        seekTo: _pendingSeek ?? _clock.value, autoplay: _showsPlaying));
  }

  // =============================================================== Chromecast

  /// 投放中: 手機上不開播放器, 改把這一集交給電視.
  Future<void> _openOnChromecast({double? seekTo, bool autoplay = true}) async {
    final generation = ++_sourceGeneration;
    _scrubbing = false;
    _preview.cancel();
    _pendingSeek = null;
    _playIntent = null;
    _releaseLocalPlayer();
    final target = seekTo ?? _resumeAt;
    final source = _chromecastSource;
    setState(() {
      _chromecasting = true;
      _initialising = true;
      _error = '';
      _boosting = false;
      _clockRunning = false;
      _setAnchor(target > 1 ? target : 0);
    });
    _clock.value = _anchor;
    _showControls();

    // 電視上已經是這一份 (投放中退出去又回來): 直接接手, 不要從頭再載一次
    final current = cast.media;
    if (current != null &&
        current.sn == _sn &&
        current.source == source &&
        cast.playback != CastPlayback.ended &&
        cast.playback != CastPlayback.failed) {
      setState(() => _initialising = false);
      _syncFromChromecast();
      _onChromecastPosition();
      unawaited(_loadOpeningSkip());
      return;
    }

    CastMedia media;
    try {
      media = await _chromecastMedia(source);
    } on _CastUnavailable catch (error) {
      if (!mounted || generation != _sourceGeneration) return;
      setState(() {
        _initialising = false;
        _error = error.message;
      });
      return;
    } catch (error) {
      if (!mounted || generation != _sourceGeneration) return;
      setState(() {
        _initialising = false;
        _error = '投放失敗: $error';
      });
      return;
    }
    if (!mounted || generation != _sourceGeneration || !cast.connected) return;
    try {
      await cast.load(media,
          startAt: target > 1 ? target : 0, autoplay: autoplay, rate: _rate);
    } catch (error) {
      if (!mounted || generation != _sourceGeneration) return;
      setState(() {
        _initialising = false;
        _error = '電視沒辦法播這一集: $error';
      });
      return;
    }
    if (!mounted || generation != _sourceGeneration) return;
    setState(() {
      _initialising = false;
      if (autoplay) _playIntent = true;
    });
    unawaited(_loadOpeningSkip());
  }

  /// 改由電視播: 手機上那個播放器停下來放回架上. 停止投放時 [_openSource]
  /// 認得它, 不必重新要一次檔頭.
  void _releaseLocalPlayer() {
    final controller = _controller;
    if (controller == null) return;
    controller.removeListener(_onPlayerUpdate);
    _controller = null;
    if (controller.value.isInitialized && !controller.value.hasError) {
      unawaited(controller.pause());
      _parkWarmPlayer(_WarmPlayer(
        sn: _sn,
        key: _sourceKey,
        controller: controller,
        position: _clock.value,
      ));
    } else {
      unawaited(controller.dispose());
    }
    unawaited(WakelockPlus.disable());
  }

  /// 交給電視的是哪一份. 跟 [_sourceKey] 同一個意思, 只是離線檔不算 (電視讀
  /// 不到手機裡的檔案, 永遠是從伺服器拿).
  String get _chromecastSource {
    if (_needsProxy) return 'proxy:$_quality';
    if (_streaming) return 'hls';
    return 'mp4:${_video?.resolution ?? 0}';
  }

  Future<CastMedia> _chromecastMedia(String source) async {
    if (state.offline) {
      throw const _CastUnavailable('離線中，電視連不到伺服器。停止投放就能在手機上看。');
    }
    String? ticket;
    try {
      ticket = await client.castTicket(_sn);
    } on ApiException catch (error) {
      if (error.needsLogin) {
        throw const _CastUnavailable('要先登入才能投放。');
      }
      rethrow;
    }
    final Uri url;
    final String type;
    if (_needsProxy) {
      url = client.streamPlaylistUrl(_sn, _quality, castTicket: ticket);
      type = 'application/x-mpegURL';
    } else if (_streaming) {
      url = client.hlsPlaylistUrl(_sn, castTicket: ticket);
      type = 'application/x-mpegURL';
    } else if (state.videoOf(_sn) != null) {
      final res = _video?.resolution ?? 0;
      url = client.videoUrl(_sn,
          resolution: res > 0 ? res : null, castTicket: ticket);
      type = 'video/mp4';
    } else {
      throw const _CastUnavailable(
          '這一集只存在這支手機上，伺服器的片庫裡沒有，電視抓不到。停止投放就能在手機上看。');
    }
    final cover = _series?.cover ?? '';
    final duration = _playableDuration;
    return CastMedia(
      sn: _sn,
      source: source,
      url: url,
      contentType: type,
      title: _seriesName,
      subtitle: _hereLabel,
      poster: cover.startsWith('http') ? Uri.tryParse(cover) : null,
      duration: duration > 0 ? duration : null,
    );
  }

  void _onChromecastChanged() {
    if (!mounted) return;
    if (cast.connected && !_chromecasting) {
      // 邊看邊下載還沒有第一片: 交出去也只會讓電視拿到 404. 等 _pollStream
      // 看到有東西了自己叫 _openSource, 那時候就會走到電視上
      if (_streaming && !_streamAttached && _controller == null) return;
      // 剛連上 (或是連著的時候點進這一集): 從手機上現在的位置交給電視
      final at = _pendingSeek ?? _clock.value;
      final play = _controller == null || _showsPlaying;
      unawaited(_openSource(seekTo: at, autoplay: play));
      return;
    }
    if (!cast.connected && _chromecasting) {
      // 停止投放 (自己按的, 或是電視那頭關掉了): 從電視停下的地方, 在手機上
      // 暫停著接回來 —— 人多半還坐在電視前, 不該突然從手機喇叭出聲
      final at = _clock.value;
      setState(() {
        _chromecasting = false;
        _playing = false;
        _buffering = false;
        _playIntent = null;
        _error = '';
      });
      _syncKeepAlive();
      // 在背景時斷的: 邊看邊下載的輪詢跟著停, 回到前景再接
      if (_background) _streamTimer?.cancel();
      unawaited(_openSource(seekTo: at, autoplay: false));
      return;
    }
    if (_chromecasting) _syncFromChromecast();
  }

  /// 電視回報的狀態 → 這一頁的播放鍵、轉圈、片長、播完了沒
  void _syncFromChromecast() {
    final media = cast.media;
    if (media == null || media.sn != _sn) return;
    final playback = cast.playback;
    final playing = playback == CastPlayback.playing ||
        playback == CastPlayback.buffering;
    final buffering = playback == CastPlayback.buffering ||
        playback == CastPlayback.loading;
    final stopped = playback == CastPlayback.idle ||
        playback == CastPlayback.ended ||
        playback == CastPlayback.failed;
    setState(() {
      _playing = playing;
      _buffering = buffering;
      if (playback == CastPlayback.playing) _hasPlayed = true;
      // 按下去要的那個狀態到了, 或是停在一個不會自己再動的狀態, 樂觀顯示就收掉
      if (_playIntent == playing || stopped) _playIntent = null;
      if (cast.duration > 0) {
        _duration = math.max(cast.duration, _streaming ? _streamTotal : 0);
      }
      if (playback == CastPlayback.failed && _error.isEmpty) {
        _error = '電視播不了這一集。可以重試，或停止投放改在手機上看。';
      }
    });
    _clockRunning = playback == CastPlayback.playing;
    if (playback == CastPlayback.ended && !_ended) _onEnded();
    _syncKeepAlive();
  }

  /// iOS: 投放中退到背景時讓 App 留著 (見 cast_keepalive). 只在這一頁還有事
  /// 要做的時候 —— 電視在播 / 暫停著 (之後還會播完)、正在換下一集、或在等
  /// 下一集邊看邊下載的第一片. 電視停了、連線斷了就放手, 讓系統照常暫停 App.
  void _syncKeepAlive() {
    if (!_chromecasting && !_keepingAlive) return;
    final busy = switch (cast.playback) {
      CastPlayback.playing ||
      CastPlayback.paused ||
      CastPlayback.buffering ||
      CastPlayback.loading =>
        true,
      _ => false,
    };
    final waitingForStream =
        _streaming && !_streamAttached && (_streamTimer?.isActive ?? false);
    final want = mounted &&
        _background &&
        _chromecasting &&
        !cast.reconnecting &&
        (busy || _advancing || waitingForStream);
    if (want == _keepingAlive) return;
    _keepingAlive = want;
    unawaited(CastKeepAlive.hold(want));
  }

  void _onChromecastPosition() {
    if (!mounted || !_chromecasting || _scrubbing) return;
    final media = cast.media;
    if (media == null || media.sn != _sn) return;
    final seconds = cast.position.value;
    _setAnchor(seconds);
    _clock.value = seconds;
    // 進度照樣記: 本機那份給「繼續觀看」, 伺服器那份給別的裝置接著看
    if (_playing) unawaited(_syncTime());
  }

  Future<void> _openCastSheet() async {
    _idleTimer?.cancel();
    await showCastSheet(context, cast: cast);
    if (mounted) _armIdle();
  }

  /// 接手停在架上的那個播放器.
  ///
  /// 跟開一個新的差別只在中間沒有 initialize() 跟那一串 HTTP —— 音量、速度
  /// 這些還是要重設 (使用者可能在別的地方改過), 位置對得上就不跳轉。
  Future<void> _adoptWarm(_WarmPlayer warm, int generation,
      {required double target, bool autoplay = true}) async {
    final controller = warm.controller;
    try {
      await controller.setVolume(1);
      await controller.setPlaybackSpeed(_rate);
    } catch (_) {
      warm.discard();
      // 這一個叫不動了, 老老實實開一個新的
      if (mounted && generation == _sourceGeneration) {
        await _openSource(
            seekTo: target > 1 ? target : null, autoplay: autoplay);
      }
      return;
    }
    if (!mounted || generation != _sourceGeneration) {
      warm.discard();
      return;
    }

    controller.addListener(_onPlayerUpdate);
    final duration = controller.value.duration.inMilliseconds / 1000.0;
    // 架上那個停在哪裡就從哪裡接: 只有離要回去的位置差得夠遠才值得跳轉
    final resting = warm.position;
    final needsSeek = target > 1 && (target - resting).abs() > 2;

    setState(() {
      _controller = controller;
      // 架上那個是照 _sourceKey 認的, 而 _sourceKey 裡帶著 AirPlay 的狀態
      _airplaySource =
          _airplay.active && (_needsProxy || _localFile == null);
      _initialising = false;
      _error = '';
      _duration = duration > 0 ? duration : _duration;
      _clockRunning = false;
      _setAnchor(needsSeek ? target : resting);
      _playing = controller.value.isPlaying;
      _buffering = controller.value.isBuffering;
    });
    _clock.value = _anchor;
    unawaited(_loadOpeningSkip());

    if (autoplay && _background) _resumeAfterBackground = true;
    if (needsSeek) {
      unawaited(_seekTo(target, resume: autoplay));
    } else if (autoplay && !_background) {
      setState(() => _playIntent = true);
      await controller.play();
      unawaited(WakelockPlus.enable());
    }
    _armIdle();
  }

  // =============================================================== 片單 / 彈幕

  Future<void> _loadSeries() async {
    // 上次存下來的那份先畫出來: 選集跟作品資訊不必等網路回來才有東西看
    final cached = state.cachedSeries(_sn);
    if (cached != null && mounted) {
      setState(() => _series = cached);
      unawaited(_loadOpeningSkip());
      // 名字先記下來 —— 這一份就足以讓「繼續觀看」認出這一集是誰
      _rememberNames(cached);
    }
    if (state.offline) return;
    try {
      final info = await state.loadSeries(_sn);
      if (!mounted) return;
      setState(() => _series = info);
      unawaited(_loadOpeningSkip());
      _rememberNames(info);
    } catch (_) {
      // 舊版伺服器沒有 /watch/series.json, 下面會退回本機片庫湊選集
    }
  }

  /// 把這一部作品的名字交給 AppState 保管.
  ///
  /// 片庫裡沒有的集數, 進度表裡只是一個 sn; 沒有這一步, 首頁的「繼續觀看」跟
  /// 所有動畫的卡片就永遠認不出看過的是哪一部.
  void _rememberNames(SeriesInfo info) {
    state.rememberSeriesNames(
      info,
      fallbackSn: _sn,
      fallbackEpisode: _video?.episode,
    );
  }

  Future<void> _loadDanmaku() async {
    setState(() {
      _danmaku = const [];
    });
    String? text;
    final local = store.localDanmaku(_sn);
    if (local != null) {
      try {
        text = await local.readAsString();
      } catch (_) {
        text = null;
      }
    }
    // 沒下載到手機的集數, 上次線上看時抓的那份還新的話就直接用
    text ??= await store.readCachedDanmaku(_sn);
    if ((text == null || text.isEmpty) && !state.offline) {
      try {
        text = await client.danmakuAss(_sn);
        // 伺服器把 danmu 關掉時回的是「Danmu is not enabled」這句 HTML, 而且
        // 是 HTTP 200 —— 只看「不是空的」會把它當彈幕存起來, 之後就再也不會重抓
        if (looksLikeAss(text)) {
          // 這一集有下載但還沒存到彈幕的話, 順手補一份給離線用
          unawaited(store.cacheDanmaku(_sn, text));
          unawaited(store.writeCachedDanmaku(_sn, text));
        } else {
          text = null;
        }
      } catch (_) {
        text = null;
      }
    }
    if (!mounted) return;
    final parsed = await _parseDanmaku(text);
    if (!mounted) return;
    setState(() {
      _danmaku = parsed;
      _danmakuIntro = danmakuIntro(parsed, _playableDuration);
    });
  }

  /// 熱門的集數彈幕動輒上萬行, 在畫面那條執行緒上解析就是開播那一刻卡一下
  /// —— 剛好是第一幀要出來的時候. 大的丟到背景 isolate, 小的直接做
  /// (開一個 isolate 本身也要時間).
  static Future<List<DanmakuComment>> _parseDanmaku(String? text) async {
    if (text == null || text.trim().isEmpty) return const <DanmakuComment>[];
    if (text.length < kDanmakuParseInline) return parseAss(text);
    try {
      return await compute(parseAss, text, debugLabel: 'parse danmaku');
    } catch (_) {
      // 開不了 isolate (極少見) 就還是在這裡做, 至少要有彈幕
      return parseAss(text);
    }
  }

  Future<void> _loadOpeningSkip() async {
    final duration = _playableDuration;
    if (duration < 600 || !mounted) return;
    unawaited(_loadEndingSkip());
    if (_danmaku.isNotEmpty) {
      final suggestion = danmakuIntro(_danmaku, duration);
      if (suggestion != _danmakuIntro) {
        setState(() => _danmakuIntro = suggestion);
      }
    }
    if (prefs.openingSkipMode == 'off' ||
        prefs.openingSkipMode == 'danmaku-only') {
      return;
    }
    final title = _series?.title.isNotEmpty == true
        ? _series!.title
        : (_video?.animeName ?? '');
    final seasonStart = _series?.seasonStart ?? '';
    final episode = _currentEpisode?.episode ?? _video?.episode ?? '';
    if (title.isEmpty || episode.isEmpty) return;
    final animeSkipFallback = prefs.openingSkipMode != 'aniskip-only';
    final key =
        '$_sn:${duration.round()}:$title:$seasonStart:$episode:$animeSkipFallback';
    if (_skipRequestKey == key) return;
    _skipRequestKey = key;
    if (_aniskipIntro != null) {
      setState(() => _aniskipIntro = null);
    }
    final sn = _sn;
    try {
      final interval = await client.openingSkip(
          title: title,
          seasonStart: seasonStart,
          episode: episode,
          duration: duration,
          animeSkipFallback: animeSkipFallback);
      if (!mounted || _sn != sn || _skipRequestKey != key || interval == null) {
        return;
      }
      final start = interval.start;
      final end = interval.end;
      if (start >= 0 &&
          end > start + 40 &&
          end < duration - 300) {
        setState(() => _aniskipIntro = IntroSkip(start, end, interval.source));
      }
    } catch (_) {
      if (mounted && _sn == sn && _skipRequestKey == key) {
        _skipRequestKey = ''; // transient API failures may be retried
        _skipRetryTimer?.cancel();
        _skipRetryTimer = Timer(const Duration(seconds: 30), () {
          if (mounted && _sn == sn && _skipRequestKey.isEmpty) {
            unawaited(_loadOpeningSkip());
          }
        });
      }
      // No AniSkip match or no network: the conservative danmaku vote still
      // works with the downloaded ASS file.
    }
  }

  Future<void> _loadEndingSkip() async {
    final duration = _playableDuration;
    final title = _series?.title.isNotEmpty == true
        ? _series!.title
        : (_video?.animeName ?? '');
    final episode = _currentEpisode?.episode ?? _video?.episode ?? '';
    if (duration < 600 ||
        title.isEmpty ||
        episode.isEmpty ||
        _neighbour(1) == null) {
      return;
    }
    final key = '$_sn:${duration.round()}:$title:$episode';
    if (_endingRequestKey == key) return;
    _endingRequestKey = key;
    _endingSkip = null;
    final sn = _sn;
    try {
      final result = await client.endingSkip(
          title: title,
          seasonStart: _series?.seasonStart ?? '',
          episode: episode,
          duration: duration);
      if (!mounted || sn != _sn || _endingRequestKey != key) return;
      _endingSkip = result;
      _maybeOfferEnding();
    } catch (_) {
      if (mounted && sn == _sn && _endingRequestKey == key) {
        _endingRequestKey = '';
      }
    }
  }

  void _cancelOpeningPrefetch() {
    if (_opPrefetchBusy) state.videoCache?.cancelPrefetch();
    _opPrefetchSerial++;
    _opPrefetchKey = '';
    _opPrefetchBusy = _opPrefetchDone = false;
    _opPrefetchRetryAt = 0;
  }

  void _maybePrefetchOpening() {
    final intro = _effectiveIntro;
    final controller = _controller;
    final cache = state.videoCache;
    if (!mounted ||
        intro == null ||
        controller == null ||
        cache == null ||
        cache.closed ||
        _airplay.active ||
        _chromecasting) {
      return;
    }
    if (_background || _buffering || !_showsPlaying || _pendingSeek != null) {
      if (_opPrefetchBusy) {
        _cancelOpeningPrefetch();
        _opPrefetchRetryAt = DateTime.now().millisecondsSinceEpoch + 5000;
      }
      return;
    }
    final position = _clock.value;
    if (position >= intro.end - 5 ||
        DateTime.now().millisecondsSinceEpoch < _opPrefetchRetryAt) {
      return;
    }
    // Keep enough foreground buffer before spending bandwidth on the OP end.
    if (!controller.value.buffered.any((range) =>
        range.start.inMilliseconds / 1000 <= position + .5 &&
        range.end.inMilliseconds / 1000 >= position + 8)) {
      if (_opPrefetchBusy) {
        _cancelOpeningPrefetch();
        _opPrefetchRetryAt = DateTime.now().millisecondsSinceEpoch + 5000;
      }
      return;
    }
    final key = '${controller.dataSource}:${intro.end}';
    if (key == _opPrefetchKey && (_opPrefetchDone || _opPrefetchBusy)) return;
    final source = Uri.tryParse(controller.dataSource);
    if (source == null ||
        source.host != '127.0.0.1' ||
        source.port != cache.port) {
      return;
    }
    _opPrefetchKey = key;
    _opPrefetchBusy = true;
    final serial = ++_opPrefetchSerial;
    unawaited(cache.prefetch(source, intro.end).then((success) {
      if (!mounted || serial != _opPrefetchSerial) return;
      _opPrefetchBusy = false;
      _opPrefetchDone = success;
      if (!success) {
        _opPrefetchRetryAt = DateTime.now().millisecondsSinceEpoch + 15000;
      }
    }));
  }

  void _maybeOfferEnding() {
    final ending = _endingSkip;
    if (_nextFromEnding &&
        (_clock.value < (ending?.start ?? double.infinity))) {
      _nextTimer?.cancel();
      setState(() {
        _nextOffer = null;
        _nextFromEnding = false;
        _endingDismissed = false;
      });
    }
    if (ending == null ||
        !ending.coversEnd(_playableDuration) ||
        _endingDismissed ||
        _ended ||
        _nextOffer != null ||
        !_showsPlaying ||
        _buffering ||
        _pendingSeek != null ||
        _scrubbing ||
        _background ||
        _settingsOpen ||
        !_routeIsCurrent ||
        _clock.value < ending.start ||
        _clock.value >= _playableDuration) {
      return;
    }
    final next = _neighbour(1);
    if (next != null) _offerNext(next, fromEnding: true);
  }

  /// 這一頁現在在最上面 (沒有被別的頁面、選單、面板蓋住). 在 build 裡記下來.
  bool _routeIsCurrent = true;

  /// 回到桌面時要不要自動縮進子母畫面: 只在真的在看片的時候.
  bool get _autoPipWanted {
    final controller = _controller;
    return prefs.pipEnabled &&
        prefs.pipAuto &&
        !Device.tv &&
        !_chromecasting &&
        // AirPlay 時影片在 Apple TV 上, 手機縮成小視窗沒有意義
        !_airplay.active &&
        !_ended &&
        _routeIsCurrent &&
        controller != null &&
        controller.value.isInitialized &&
        _showsPlaying;
  }

  /// 每畫一幀之後對一次子母畫面的設定. 狀態一變 (開始 / 暫停、換集、全螢幕、
  /// 被別的頁面蓋住) 這一頁一定會重畫, 所以掛在這裡就不會漏.
  void _schedulePipSync() {
    if (_pipSyncScheduled || !VideoPlayerPip.supported || Device.tv) return;
    _pipSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pipSyncScheduled = false;
      if (mounted) unawaited(_syncPip());
    });
  }

  int _pipRetries = 0;

  Future<void> _syncPip() async {
    final controller = _controller;
    final ready = prefs.pipEnabled &&
        !_chromecasting &&
        controller != null &&
        controller.value.isInitialized;
    final auto = ready && _autoPipWanted;
    final playing = _showsPlaying;
    final size = ready ? controller.value.size : Size.zero;
    final rect = ready ? _pipRect() : null;
    // video_player_pip 只需要原生播放器的 ID, 見 _enterPip
    // ignore: invalid_use_of_visible_for_testing_member
    final id = ready ? controller.playerId : null;
    final edges = rect == null
        ? ''
        : [rect.left, rect.top, rect.right, rect.bottom]
            .map((v) => v.round())
            .join(',');
    final key = '$id|$auto|$playing|${size.width.round()}x'
        '${size.height.round()}|$edges';
    if (key == _pipSent) return;
    if (id == null && !_pipTouched) return; // 從來沒掛過, 不必拆
    final previous = _pipSent;
    _pipSent = key;
    _pipTouched = true;
    if (key.split('|').first != previous.split('|').first) _pipRetries = 0;
    final ok = await VideoPlayerPip.updatePip(
      playerId: id,
      autoEnter: auto,
      playing: playing,
      width: size.width > 0 ? size.width.round() : null,
      height: size.height > 0 ? size.height.round() : null,
      sourceRect: rect,
    );
    if (!mounted || key != _pipSent) return;
    _autoPipArmed = auto && ok;
    // iOS 要在畫面上找到這個播放器的 AVPlayerLayer, 剛換播放器的那一幀可能
    // 還沒掛上去. 過一下再試, 試幾次就算了 (這台裝置不支援子母畫面).
    if (!ok && id != null && _pipRetries < 3) {
      _pipRetries++;
      _pipSent = '';
      unawaited(Future<void>.delayed(const Duration(milliseconds: 500), () {
        if (mounted) _schedulePipSync();
      }));
    }
  }

  /// 影片畫面在視窗裡的位置 (實體像素). Android 拿它當進出子母畫面的動畫起點.
  Rect? _pipRect() {
    final box = _videoKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) return null;
    final view = View.maybeOf(context);
    if (view == null) return null;
    final ratio = view.devicePixelRatio;
    final screen = Offset.zero & (view.physicalSize / ratio);
    final shown = MatrixUtils.transformRect(
            box.getTransformTo(null), Offset.zero & box.size)
        .intersect(screen);
    if (shown.isEmpty) return null;
    return Rect.fromLTRB(shown.left * ratio, shown.top * ratio,
        shown.right * ratio, shown.bottom * ratio);
  }

  /// Android 子母畫面視窗裡的按鈕
  void _onPipAction(String action) {
    if (!mounted || _chromecasting) return;
    switch (action) {
      case 'play':
        if (!_showsPlaying) unawaited(_togglePlay());
      case 'pause':
        if (_showsPlaying) unawaited(_togglePlay());
      case 'rewind':
        unawaited(_seekBy(-kSkipSeconds.toDouble()));
      case 'forward':
        unawaited(_seekBy(kSkipSeconds.toDouble()));
    }
  }

  Future<void> _enterPip() async {
    final controller = _controller;
    if (!prefs.pipEnabled ||
        controller == null ||
        !controller.value.isInitialized ||
        _pipActive ||
        _pipRequested) {
      return;
    }
    try {
      if (!await VideoPlayerPip.isPipSupported()) {
        _flashMessage('這台裝置不支援子母畫面');
        return;
      }
      _pipRequested = true;
      if (_fullscreen) await _setFullscreen(false);
      if (!controller.value.isPlaying) await controller.play();
      final size = controller.value.size;
      final ratio = size.height > 0 ? size.width / size.height : 16 / 9;
      final ok = await VideoPlayerPipPlatform.instance.enterPipMode(
          // video_player_pip bundles an obsolete copy of video_player. Its native
          // channel only needs the ID from our current controller.
          // ignore: invalid_use_of_visible_for_testing_member
          controller.playerId,
          width: 320,
          height: (320 / ratio).round().clamp(140, 320));
      if (!mounted) return;
      if (!ok) {
        _pipRequested = false;
        _flashMessage('子母畫面無法開啟');
      } else {
        unawaited(Future<void>.delayed(const Duration(seconds: 3), () async {
          if (!mounted || _pipActive || !_pipRequested) return;
          try {
            if (await VideoPlayerPip.isInPipMode()) return;
          } catch (_) {}
          _pipRequested = false;
          if (mounted) _flashMessage('子母畫面未能啟動');
        }));
      }
    } catch (_) {
      _pipRequested = false;
      if (mounted) _flashMessage('子母畫面無法開啟');
    }
  }

  // =============================================================== 畫質

  /// 手上這一份是幾 P. 0 表示不知道 —— 舊資料沒帶 resolution, 那就當成怎樣都算數
  int get _onHandResolution {
    if (_localFile != null) return store.entryFor(_sn)?.resolution ?? 0;
    if (_streaming) return _streamResolution;
    return _video?.resolution ?? 0;
  }

  /// 要不要走 /stream/* 代理.
  ///
  /// 片庫一集只留一種畫質, 所以「換畫質」實際上就是「這一份不合用, 回頭跟動畫瘋
  /// 要別的」. 兩個地方刻意不換:
  ///  - 離線時. 手上只有那一份, 沒得挑, 更不該去撞一個連不上的伺服器.
  ///  - 手機裡有離線檔, 而且使用者這次沒有當場挑過. 那份是他自己特地下載的,
  ///    不該因為設定裡留著一個偏好值就繞過去重新連線抓.
  bool get _needsProxy {
    if (state.offline || _quality <= 0) return false;
    final have = _onHandResolution;
    if (have <= 0 || have == _quality) return false;
    if (_localFile != null && !_qualityPicked) return false;
    return true;
  }

  /// 選單上現在該顯示哪一個
  int get _currentQuality {
    if (_needsProxy) return _quality;
    final have = _onHandResolution;
    return have > 0 ? have : _quality;
  }

  Future<void> _loadQualities() async {
    if (state.offline || _qualitiesLoading || _qualities.value.isNotEmpty) {
      return;
    }
    _qualitiesLoading = true;
    // 開設定選單時才問, 不放在開頁流程裡: 伺服器那一支會真的去動畫瘋解析播放位址,
    // 每開一集就打一次太重了, 而且絕大多數人根本不會動畫質
    final sn = _sn;
    final list = await client.streamSources(sn);
    _qualitiesLoading = false;
    if (!mounted || sn != _sn) return;
    _qualities.value = list;
  }

  List<PlayerChoice<int>> _qualityChoices(List<int> options) {
    final have = _onHandResolution;
    final values = <int>{
      ...options,
      if (have > 0) have,
      if (_quality > 0) _quality
    }.toList()
      ..sort((a, b) => b - a);
    return [
      for (final res in values)
        PlayerChoice(res, '${res}P${_qualitySuffix(res)}'),
    ];
  }

  /// 標一下哪個是現成的, 哪個要重新跟動畫瘋要
  String _qualitySuffix(int res) {
    if (res != _onHandResolution) return '';
    if (_localFile != null) return ' · 已下載';
    if (_streaming) return ' · 下載中';
    return ' · 伺服器片庫';
  }

  Future<void> _switchQuality(int res) async {
    if (res <= 0 || res == _currentQuality) return;
    final previousQuality = _quality;
    final previousPicked = _qualityPicked;
    final at = _pendingSeek ?? _clock.value;
    final resume = _showsPlaying;
    setState(() {
      _quality = res;
      _qualityPicked = true;
    });
    unawaited(state.savePref(() => prefs.setPlaybackResolution(res)));

    await _openSource(seekTo: at, autoplay: resume);
    if (!mounted) return;
    if (_error.isEmpty) {
      _flashMessage('已切換到 ${res}P');
      return;
    }
    // 換過去打不開就原路換回來: 挑錯畫質的代價不該是整個播放頁掛在那裡
    setState(() {
      _quality = previousQuality;
      _qualityPicked = previousPicked;
    });
    await _openSource(seekTo: at, autoplay: resume);
    if (mounted) _flashMessage('切換到 ${res}P 失敗，已還原');
  }

  // =============================================================== 邊看邊下載

  void _startPoll() {
    if (_dormant) return;
    _streamTimer?.cancel();
    _streamTimer = Timer.periodic(kStreamPoll, (_) => unawaited(_pollStream()));
    unawaited(_pollStream());
  }

  void _stopPoll() {
    _streamTimer?.cancel();
    _streamTimer = null;
    _syncKeepAlive();
  }

  Future<void> _pollStream() async {
    if (!mounted || _dormant || !_streaming) return;
    HlsStatus status;
    try {
      status = await client.hlsStatus(_sn);
    } catch (_) {
      return;
    }
    if (!mounted || _dormant || !_streaming) return;

    if (status.mode == 'file') {
      await _finishStream();
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    if (status.mode == 'none') {
      if (_streamNoneSince == 0) _streamNoneSince = now;
      if (now - _streamNoneSince > kStreamPendingGrace.inMilliseconds) {
        _stopPoll();
        setState(() => _downloading = '下載已停止');
      }
      return;
    }
    _streamNoneSince = 0;

    if (status.playlistId.isNotEmpty) {
      final changed = _streamPlaylistId.isNotEmpty &&
          status.playlistId != _streamPlaylistId;
      _streamPlaylistId = status.playlistId;
      // 正在看代理串流的話手上那份 HLS 早就不在畫面上了, 重建只是白跑一趟
      if (changed && !_needsProxy) {
        // 伺服器重開了一份清單 (例如換畫質重抓), 手上這份已經失效
        await _rebuildStream();
        if (!mounted) return;
      }
    }

    final previousDuration = _playableDuration;
    setState(() {
      _streamMode = status.mode;
      _streamReady = status.readyDuration;
      _streamTotal = status.totalDuration;
      _streamResolution = status.resolution;
      if (status.totalDuration > _duration) _duration = status.totalDuration;
      _downloading = _downloadingLabel(status);
    });
    // EVENT playlist 開場的片長可能只有幾十秒. 整集片長稍後才到, 不能
    // 只在 initialize 那一刻查一次, 否則這一集一直沒有片頭按鈕.
    if (previousDuration != _playableDuration) unawaited(_loadOpeningSkip());

    if (!_streamAttached && status.ready > 0) {
      _streamAttached = true;
      await _openSource(autoplay: false);
      if (!mounted) return;
    }
    if (_pendingSeek == null) _maybeAutoplay();
  }

  String _downloadingLabel(HlsStatus status) {
    if (status.mode == 'finalising') return '下載完成，正在合併…';
    if (status.ready <= 0) {
      return status.status == 'parsing' ? '正在解析…' : '正在準備下載…';
    }
    final parts = <String>[];
    if (status.rate > 0) parts.add('${status.rate.round()}%');
    if (status.resolution > 0) parts.add('${status.resolution}P');
    if (parts.isEmpty) return '邊看邊下載';
    return '邊看邊下載 ${parts.join(' · ')}';
  }

  /// 攢夠 45 秒 (或已經在合併) 才開播, 免得開頭就卡住
  void _maybeAutoplay() {
    if (_dormant) return;
    if (_streamAutoplayed) return;
    final controller = _controller;
    final ready = _chromecasting
        ? cast.media?.sn == _sn
        : controller != null && controller.value.isInitialized;
    if (!ready) return;
    // 代理串流是整集一次給完的 VOD, 不必陪下載器等頭
    if (!_needsProxy &&
        _streamReady < kStreamHeadStart &&
        _streamMode != 'finalising') {
      return;
    }
    _streamAutoplayed = true;
    if (_chromecasting) {
      unawaited(cast.play());
      return;
    }
    unawaited(controller!.play());
    unawaited(WakelockPlus.enable());
  }

  Future<void> _rebuildStream() async {
    final at = _pendingSeek ?? _clock.value;
    _streamAttached = false;
    _streamAutoplayed = false;
    await _openSource(seekTo: at, autoplay: false);
  }

  /// 下載完成: 換成完整 mp4, 位置留在原地, 彈幕重讀一次
  Future<void> _finishStream() async {
    _stopPoll();
    final at = _pendingSeek ?? _clock.value;
    final resume = _pendingSeek != null ? _resumeAfterSeek : _playing;
    setState(() {
      _streaming = false;
      _streamAttached = false;
      _streamAutoplayed = false;
      _downloading = '';
    });
    unawaited(state.refreshLibrary().then((_) {
      if (!mounted) return;
      setState(() => _video = state.videoOf(_sn) ?? _video);
    }));
    if (_needsProxy) {
      // 他正在看自己挑的畫質, 而下載的是另一種. 換過去等於把人從選好的東西上拽走
      unawaited(_loadDanmaku());
      return;
    }
    await _openSource(seekTo: at, autoplay: resume);
    if (!mounted) return;
    unawaited(_loadDanmaku());
    _flashMessage('下載完成，已切換到完整影片');
  }

  void _noteStall() {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastStallFlash < 20000) return;
    _lastStallFlash = now;
    _flashMessage('下載速度跟不上播放，正在等待');
  }

  // =============================================================== 時鐘

  void _setAnchor(double position) {
    _anchor = position;
    _anchorAt = DateTime.now().millisecondsSinceEpoch;
  }

  /// 此刻播到哪裡.
  ///
  /// 播放器大約 100ms 才回報一次位置, 彈幕卻每一幀都要一個 —— 所以這是算出來
  /// 的: 最後一次對時的位置, 加上從那之後過了多久乘上播放速度. 誰要誰來問,
  /// 不必每一幀去改一個 notifier (那會把每一個聽著它的 widget 都拖著重建).
  double _positionNow() {
    // 跳轉 / 拖時間軸的時候, 畫面上要的是目標位置, 不是播放器還停在哪裡
    if (_pendingSeek != null || _scrubbing) return _clock.value;
    var position = _anchor;
    if (_clockRunning) {
      final elapsed =
          (DateTime.now().millisecondsSinceEpoch - _anchorAt) / 1000;
      position += elapsed * (_boosting ? 2 : _rate);
    }
    final limit = _playableDuration;
    if (limit > 0 && position > limit) position = limit;
    return position < 0 ? 0 : position;
  }

  void _onPlayerUpdate() {
    final controller = _controller;
    if (controller == null) return;
    final value = controller.value;
    // 要在 isInitialized 之前看: video_player 一出錯就把整個值換成
    // VideoPlayerValue.erroneous, 那裡面 isInitialized 是 false
    if (value.hasError) {
      _recoverFromError(value);
      return;
    }
    if (!value.isInitialized) return;

    final position = value.position.inMilliseconds / 1000.0;
    if (value.isPlaying) {
      _pauseRefreshTimer?.cancel();
      _refreshOnResume = false;
    } else if (Device.tv && _playing && _pendingSeek == null) {
      _pauseRefreshTimer?.cancel();
      _pauseRefreshTimer = Timer(kTvPauseRefreshAfter, () {
        if (mounted && controller == _controller && !controller.value.isPlaying) {
          _refreshOnResume = true;
        }
      });
    }
    if (_pendingSeek == null && !_scrubbing) {
      final running = value.isPlaying && !value.isBuffering;
      // 播放器每一次回報都重新對時的話, 內插出來的時間軸會跟著它回報的
      // 那幾十毫秒誤差一格一格抖. 只在開始 / 停下, 或是真的對不上的時候才對.
      if (running != _clockRunning ||
          !running ||
          (position - _positionNow()).abs() > 0.15) {
        _clockRunning = running;
        _setAnchor(position);
      }
      final shown = _positionNow();
      if ((shown - _clock.value).abs() > 0.008) _clock.value = shown;
    }
    final duration = value.duration.inMilliseconds / 1000.0;

    if (value.isPlaying) unawaited(_syncTime());
    if (_streaming && value.isBuffering && _streamReady - position < 6) {
      _noteStall();
    }

    // 「播完了」跟「在已下載的邊緣卡住了」長得一模一樣: 兩邊 isPlaying 都是
    // false, 位置也都停在 duration 上. 邊看邊下載的 playlist 是
    // EXT-X-PLAYLIST-TYPE:EVENT 而且沒有 ENDLIST, duration 只算到「目前產出的
    // 那一段」—— 所以網路一慢, 看到第 3 分鐘就會被判定成整集看完: 進度歸零
    // (ended: true) 而且 8 秒後自動跳下一集.
    //
    // 兩道閘: 還在緩衝就不算數 (上面那幾行自己就認得這個狀態), 而且要用整集
    // 的長度, 不是目前下載到哪裡.
    final total = _playableDuration;
    if (_pendingSeek == null &&
        !_scrubbing &&
        !_ended &&
        !value.isBuffering &&
        total > 1 &&
        !value.isPlaying &&
        position >= total - 0.4) {
      _onEnded();
    }

    // 實際狀態追上剛剛按的那一下了, 樂觀顯示就功成身退
    final intentSettled = _playIntent != null && value.isPlaying == _playIntent;

    // 真的在推進畫面了才算「開始播」—— isPlaying 在還在緩衝的時候就會是 true
    final started = value.isPlaying && !value.isBuffering;
    final durationChanged = duration > 0 && (duration - _duration).abs() > 0.5;

    if (value.isPlaying != _playing ||
        value.isBuffering != _buffering ||
        (started && !_hasPlayed) ||
        intentSettled ||
        durationChanged) {
      if (!mounted) return;
      setState(() {
        _playing = value.isPlaying;
        _buffering = value.isBuffering;
        if (started) _hasPlayed = true;
        if (intentSettled) _playIntent = null;
        if (duration > 0) {
          _duration = math.max(duration, _streaming ? _streamTotal : 0);
        }
      });
      if (durationChanged) unawaited(_loadOpeningSkip());
      if (value.isPlaying) {
        unawaited(WakelockPlus.enable());
      } else {
        unawaited(WakelockPlus.disable());
      }
    }
    _maybeOfferEnding();
  }

  // =============================================================== 進度同步

  /// 進度有兩種節奏, 刻意分開:
  ///
  ///  - **本機**那份 [kLocalSyncEvery]: 畫面上的「繼續觀看」、觀看紀錄、所有動畫
  ///    卡片讀的都是它, 寫下去只是一個 Map 加一次 debounce 落盤, 很便宜.
  ///  - **伺服器**那份 [kRemoteSyncEvery]: 每一筆都是一個 POST, 以前跟本機綁在
  ///    同一個十秒節奏上.
  ///
  /// 以前兩者是同一個閘, 而且那十秒是以「上一次送出去」為準 —— 開一集看八秒就
  /// 退出去, 這一集等於完全沒看過; 開頭那十秒也是空的. 這也是「更新觀看時間感覺
  /// 不容易觸發」的原因. 現在本機那份三秒就記一次, 而且離開播放頁一定補一筆.
  static const Duration kLocalSyncEvery = Duration(seconds: 3);
  static const Duration kRemoteSyncEvery = Duration(seconds: 10);

  int _lastNote = 0;
  int _lastSync = 0;

  /// 離開 / 換集時要立刻寫一筆, 不要等那三秒
  bool _forceNote = false;

  Future<void> _syncTime(
      {bool? ended, bool force = false, bool? notify}) async {
    if (_pendingSeek != null || _scrubbing) {
      // 跳轉中的位置是中間狀態, 記下來只會把人帶回一個他沒有要停的地方.
      // 但「一定要記」的那幾次不能就這樣放掉 —— 掛著等跳轉結束再補.
      if (force) _forceNote = true;
      return;
    }
    final now = DateTime.now().millisecondsSinceEpoch;
    final sn = _sn;
    // 退出、換集或切到背景時仍然保留已看完的狀態，重播才會清掉 _ended。
    final completed = ended ?? _ended;
    // 要送伺服器的那一次一定要先寫本機: 兩邊的位置與 timestamp 才會對得上, 不然
    // 下次合併時伺服器那份會被當成更新的
    final remoteDue = force ||
        completed ||
        now - _lastSync >= kRemoteSyncEvery.inMilliseconds;
    final localDue = remoteDue ||
        _forceNote ||
        now - _lastNote >= kLocalSyncEvery.inMilliseconds;
    if (!localDue) return;

    final seconds = completed ? 0 : _clock.value.round();
    final duration = _duration.round();

    _lastNote = now;
    _forceNote = false;
    // 離線就先記成「還欠伺服器」, 回到線上時 flushPendingWatchTimes() 會補送.
    // 以前這裡是直接 return, 所以飛航模式下看的進度既沒落盤也沒上傳.
    state.noteWatchTime(
      sn,
      WatchTime(
        time: seconds,
        ended: completed,
        duration: duration,
        timestamp: now ~/ 1000,
      ),
      // 只有真的欠著伺服器才記欠帳. 伺服器根本沒在存進度的話這筆債永遠還不掉,
      // 只會一直堆在磁碟上
      pending: state.offline && state.watchTimesAreServerBacked,
      // 播放中每幾秒那一筆不必叫整個 app 重建 —— 離開這一頁時會補一次通知.
      // 暫停、跳轉、播完這些 (force) 照樣通知.
      notify: notify ?? (force || completed),
    );
    if (force) {
      // 切到背景 / 關掉播放器時走這條, 等不了那一秒的 debounce
      await state.flushWatchTimesToDisk();
      await state.flushWatchNames();
    }

    if (!remoteDue) return;
    _lastSync = now;
    // 沒登入 / 伺服器沒開帳號系統的話, 本機那份就是唯一的一份, 不必再送出去
    if (!state.canSyncWatchTimes) return;
    try {
      await client.setWatchTime(sn, seconds,
          ended: completed, duration: duration > 0 ? duration : null);
      // 這一筆通了, 順手把之前欠的也送掉
      if (state.hasPendingWatchTimes) {
        unawaited(state.flushPendingWatchTimes());
      }
    } catch (_) {
      // 斷線了, 這一筆要記著, 等下次連上補送
      state.markWatchTimePending(sn);
    }
  }

  /// 離開播放頁前的最後一筆.
  ///
  /// 以前 dispose 只落盤、不記位置, 所以「看九分鐘, 在第十秒前退出」會少掉最後
  /// 這一段. 這裡同步做完 noteWatchTime (整個 app 都看得到新位置), 後面那幾個
  /// await 交給事件圈.
  void _noteFinalPosition() {
    if (_clock.value <= 0 && !_ended) return;
    // 拖時間軸拖到一半就退出去: 畫面上那個位置就是他挑的, 當成停在那裡.
    // 不放掉 _scrubbing 的話 _syncTime() 會直接跳過這一筆, 最後那一段就沒了.
    _scrubbing = false;
    // notify 明說不要: 這一頁正在被拆掉, AppState 一通知就會去戳到它, 通知交給
    // dispose 尾巴那個 microtask.
    unawaited(_syncTime(force: true, notify: false));
  }

  // =============================================================== 播放控制

  double get _playableDuration =>
      _streaming && _streamTotal > 0 ? _streamTotal : _duration;

  double get _seekableDuration {
    if (!_streaming || _needsProxy) return _duration;
    if (_streamReady > 0) return _streamReady;
    return 0;
  }

  double _clampSeek(double value) {
    final playable = _playableDuration;
    var target = value;
    if (target < 0) target = 0;
    if (playable > 0 && target > playable) target = playable;
    return target;
  }

  Future<void> _seekTo(double seconds, {bool? resume}) async {
    if (_chromecasting) {
      await _seekOnChromecast(seconds);
      return;
    }
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (_pendingSeek == null && !_seekWorkerRunning) {
      _resumeAfterSeek = resume ?? _showsPlaying;
    } else if (resume != null) {
      _resumeAfterSeek = resume;
    }
    final target = _clampSeek(seconds);
    setState(() {
      _pendingSeek = target;
      _ended = false;
      _danmakuTimeline++;
      _introTimeline++;
      if (_effectiveIntro?.visibleAt(target) == true) _skipDismissed = false;
    });
    _clock.value = target;
    if (_seekWorkerRunning) return;
    _seekWorkerRunning = true;
    var workingGeneration = _sourceGeneration;
    double? recoveryTarget;
    var recoveries = 0;
    try {
      while (mounted && _pendingSeek != null) {
        if (_background) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        final active = _controller;
        final generation = _sourceGeneration;
        workingGeneration = generation;
        final wanted = _pendingSeek!;
        if (recoveryTarget != wanted) {
          recoveryTarget = wanted;
          recoveries = 0;
        }
        if (active == null) break;
        await active.pause();
        if (!mounted ||
            generation != _sourceGeneration ||
            _pendingSeek != wanted) {
          continue;
        }
        // EVENT playlists cannot seek into segments the server has not produced.
        // Keep the requested position visible until both server and player know it.
        final known = active.value.duration.inMilliseconds / 1000;
        if (_streaming && !_needsProxy && wanted > _streamReady - 1) {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        if (_streaming && !_needsProxy && wanted > known) {
          // Some native backends only publish EVENT duration on initialization.
          // Refresh their playlist once the server has the requested segments.
          await _openSource(seekTo: wanted, autoplay: _resumeAfterSeek);
          await Future<void>.delayed(const Duration(seconds: 2));
          continue;
        }
        await active.seekTo(Duration(milliseconds: (wanted * 1000).round()));
        if (!mounted ||
            generation != _sourceGeneration ||
            _pendingSeek != wanted) {
          continue;
        }
        // 有些 Android 解碼器要開始輸出後才回報新位置. 不能先 pause、等
        // getPosition 到目標才 play: 那會把時鐘、彈幕和片頭按鈕一起鎖死.
        // 繼續用 pendingSeek 擋掉舊位置, 但讓原生播放器先恢復輸出.
        if (_resumeAfterSeek && !_background) await active.play();
        final startedAt = DateTime.now();
        var checks = 0;
        var reopen = false;
        while (mounted &&
            generation == _sourceGeneration &&
            _pendingSeek == wanted) {
          // 暫停時 seek 指令完成就能放手, 沒有必要等解碼器開始輸出.
          if (!_resumeAfterSeek || _background) break;
          Duration? actual;
          try {
            actual = await active.position.timeout(const Duration(seconds: 2));
          } on TimeoutException {
            reopen = true;
            break;
          }
          final elapsed =
              DateTime.now().difference(startedAt).inMilliseconds / 1000;
          final advanced = active.value.isPlaying
              ? elapsed * (_boosting ? 2 : _rate)
              : 0.0;
          final atTarget =
              actual != null &&
              actual.inMilliseconds / 1000 >= wanted - 1.5 &&
              actual.inMilliseconds / 1000 <= wanted + advanced + 1.5;
          // 壞掉的播放器也可能回報「到了」—— 那不算, 要走下面的失敗收尾,
          // 那裡才知道要去哪裡、跳完要不要播
          if (atTarget && !active.value.hasError) break;
          if (active.value.hasError) {
            throw StateError('跳轉逾時，請重試或檢查網路');
          }
          if (++checks >= 50 || elapsed >= 5) {
            reopen = true;
            break;
          }
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        if (!mounted) return;
        if (generation != _sourceGeneration || _pendingSeek != wanted) continue;
        if (reopen) {
          if (recoveries++ > 0) throw StateError('跳轉失敗');
          // 即使 native 沒報錯也可能卡在舊位置. 不讓整頁的時鐘永遠等它;
          // 原位重開一次, 最後一次的播放 / 暫停意圖一起帶過去.
          await _openSource(
            seekTo: wanted,
            autoplay: _resumeAfterSeek,
            releaseDecoder: Device.tv,
          );
          continue;
        }
        setState(() {
          _pendingSeek = null;
          _danmakuTimeline++;
        });
        _clockRunning = active.value.isPlaying && !active.value.isBuffering;
        _setAnchor(wanted);
        _clock.value = wanted;
        // 等待期間的播放 / 暫停操作仍以使用者最後一次選擇為準.
        if (_resumeAfterSeek && !_background) {
          if (!active.value.isPlaying) await active.play();
        } else if (active.value.isPlaying) {
          await active.pause();
        }
        unawaited(_syncTime(force: true));
      }
    } catch (_) {
      if (mounted && workingGeneration == _sourceGeneration) {
        final target = _pendingSeek ?? _clock.value;
        setState(() => _pendingSeek = null);
        final value = _controller?.value;
        if (value != null && value.hasError) {
          // 跳到一半播放器壞掉了. 它報錯的那一刻正在跳轉, 所以當時沒處理 ——
          // 而壞掉的播放器不會再通知第二次, 這裡不接手的話就永遠停在那裡
          _recoverFromError(value, at: target, resume: _resumeAfterSeek);
        } else {
          _flashMessage('跳轉失敗，請重試或檢查網路');
        }
      }
    } finally {
      _seekWorkerRunning = false;
      if (mounted && _pendingSeek != null) unawaited(_seekTo(_pendingSeek!));
    }
  }

  /// 投放中的跳轉: 交給電視就好, 等它自己緩衝. 位置先畫在目標上, 電視回報
  /// 的位置跟上來之後自然對齊.
  Future<void> _seekOnChromecast(double seconds) async {
    if (cast.media?.sn != _sn) return;
    var target = _clampSeek(seconds);
    // 邊看邊下載: 電視一樣只能跳到伺服器已經有的那一段
    if (_streaming && !_needsProxy && _streamReady > 0) {
      target = math.min(target, math.max(0.0, _streamReady - 1));
    }
    setState(() => _ended = false);
    _setAnchor(target);
    _clock.value = target;
    await cast.seek(target);
    unawaited(_syncTime(force: true));
  }

  Future<void> _seekBy(double delta) => _seekTo(_clock.value + delta);

  Future<void> _resumeLocalPlayer(VideoPlayerController controller) async {
    if (Device.tv && _refreshOnResume) {
      if (!mounted || _background || controller != _controller) return;
      // 暫停時剛 seek 過, native position 也可能仍停在舊位置. 播放頁的
      // 時鐘保留的是使用者選定的位置, 重建不能把它倒回舊的 native 值.
      await _openSource(
        seekTo: _positionNow(),
        releaseDecoder: true,
      );
    } else {
      await controller.play();
    }
  }

  Future<void> _togglePlay() async {
    if (_chromecasting) {
      await _togglePlayOnChromecast();
      return;
    }
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return;
    if (_pendingSeek != null) {
      setState(() => _resumeAfterSeek = !_resumeAfterSeek);
      return;
    }
    // 先把按鈕改掉再去叫原生播放器: 底下那一步要等緩衝, 圖示不該陪著等
    final wantPlaying = !_showsPlaying;
    setState(() => _playIntent = wantPlaying);
    try {
      if (!wantPlaying) {
        await controller.pause();
        unawaited(_syncTime(force: true));
        unawaited(WakelockPlus.disable());
      } else {
        if (_ended) {
          _ended = false;
          await _seekTo(0);
        }
        _streamAutoplayed = true;
        await _resumeLocalPlayer(controller);
        unawaited(WakelockPlus.enable());
      }
    } catch (_) {
      // 叫不動就把按鈕改回去, 不要留一個永遠對不上的樣子
      if (mounted) setState(() => _playIntent = null);
      _flashMessage('播放操作失敗，請重試');
    }
    _armIdle();
  }

  Future<void> _togglePlayOnChromecast() async {
    if (cast.media?.sn != _sn) return;
    final playback = cast.playback;
    // 播完 / 出錯之後電視上已經沒有東西可以「繼續」了, 得重新交一次
    if (_ended ||
        playback == CastPlayback.ended ||
        playback == CastPlayback.failed) {
      final from = _ended ? 0.0 : _clock.value;
      setState(() {
        _ended = false;
        _error = '';
      });
      await _openSource(seekTo: from, autoplay: true);
      return;
    }
    final wantPlaying = !_showsPlaying;
    setState(() => _playIntent = wantPlaying);
    if (wantPlaying) {
      _streamAutoplayed = true;
      await cast.play();
    } else {
      await cast.pause();
      unawaited(_syncTime(force: true));
    }
  }

  Future<void> _setRate(double rate) async {
    // 先照舊的速度把位置結清, 再換速度 —— 反過來的話, 從上次對時到現在的
    // 那一段會被用新的速度重算一次, 時間軸就跳一下
    final at = _positionNow();
    setState(() => _rate = rate);
    _setAnchor(at);
    await _controller?.setPlaybackSpeed(rate);
    if (_chromecasting) await cast.setRate(rate);
    await state.savePref(() => prefs.setRate(rate));
    _flashMessage('播放速度 ${rate == 1 ? '正常' : '$rate×'}');
  }

  /// 右半邊上下滑 = 系統音量.
  ///
  /// 本來改的是 controller.setVolume() —— 那只是播放器自己的衰減, 系統音量
  /// 沒有動, 所以音量鍵、控制中心看到的都還是原來那個數字, 而且它預設就是
  /// 100%, 往上滑根本沒有東西可調. 現在直接改系統的.
  Future<void> _setVolume(double value) async {
    final volume = value.clamp(0.0, 1.0);
    setState(() => _volume = volume);
    try {
      // 我們自己畫了 HUD, 不要再疊一個系統的音量條上來
      VolumeController.instance.showSystemUI = false;
      await VolumeController.instance.setVolume(volume);
    } catch (_) {
      // 平台不支援 / 測試環境沒有這個 plugin: 手勢照樣有回饋, 只是沒作用
    }
  }

  /// 進播放頁時把兩個滑桿對到裝置現在的實際值, 不然第一下會從一個假的
  /// 起點跳過去.
  Future<void> _syncDeviceLevels() async {
    double? volume;
    double? brightness;
    try {
      volume = await VolumeController.instance.getVolume();
    } catch (_) {
      volume = null;
    }
    try {
      brightness = await ScreenBrightness().application;
    } catch (_) {
      brightness = null;
    }
    if (!mounted) return;
    setState(() {
      if (volume != null) _volume = volume.clamp(0.0, 1.0);
      if (brightness != null) _brightness = brightness.clamp(0.0, 1.0);
    });
  }

  /// 左半邊上下滑 = 螢幕亮度.
  ///
  /// 本來是在畫面上疊一層半透明的黑 —— 看起來像變暗, 但背光沒動, 省不到電,
  /// 而且往上滑不會比原本更亮. 改成真的去調背光。
  ///
  /// 用 application 而不是 system: 只在這個 app 在前景時生效, 離開就回到使用者
  /// 原本的設定, Android 上也不必要 WRITE_SETTINGS 權限.
  Future<void> _setBrightness(double value) async {
    final brightness = value.clamp(kMinBrightness, 1.0);
    setState(() => _brightness = brightness);
    try {
      await ScreenBrightness().setApplicationScreenBrightness(brightness);
    } catch (_) {
      // 平台不支援就算了, 不值得為了亮度在播放頁上彈錯誤
    }
  }

  /// 離開播放頁就把亮度還給系統
  static Future<void> _releaseBrightness() async {
    try {
      await ScreenBrightness().resetApplicationScreenBrightness();
    } catch (_) {
      // 沒設過就沒得還
    }
  }

  Future<void> _setDanmaku(bool on) async {
    setState(() => _danmakuOn = on);
    await state.savePref(() => prefs.setDanmakuOn(on));
    _flashMessage(on ? '彈幕開啟' : '彈幕關閉');
  }

  Future<void> _setAspect(String mode) async {
    setState(() => _aspect = mode);
    await state.savePref(() => prefs.setAspect(mode));
    final label = kAspectModes
        .firstWhere((m) => m.value == mode, orElse: () => kAspectModes.first)
        .label;
    _flashMessage(label);
  }

  Future<void> _setFullscreen(bool on) async {
    setState(() => _fullscreen = on);
    if (on) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      await SystemChrome.setPreferredOrientations([
        DeviceOrientation.landscapeLeft,
        DeviceOrientation.landscapeRight,
      ]);
    } else {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      await SystemChrome.setPreferredOrientations(DeviceOrientation.values);
    }
    _armIdle();
  }

  // =============================================================== HUD

  void _flashMessage(String message) {
    if (!mounted) return;
    setState(() => _flash = message);
    _flashTimer?.cancel();
    _flashTimer = Timer(const Duration(milliseconds: 1600), () {
      if (!mounted) return;
      setState(() => _flash = '');
    });
  }

  void _armIdle() {
    _idleTimer?.cancel();
    if (!_controlsVisible || _settingsOpen) return;
    _idleTimer = Timer(kControlsIdle, () {
      if (!mounted) return;
      if (!(_controller?.value.isPlaying ?? false)) return;
      if (_scrubbing || _dragSide.isNotEmpty || _pendingSeek != null) {
        _armIdle();
        return;
      }
      setState(() => _controlsVisible = false);
      _reclaimFocus();
    });
  }

  /// 控制列收起來了, 焦點不能還留在看不見的按鈕上 —— 不然下一次按左右是在
  /// 看不見的按鈕之間移動, 而不是倒退 / 快進.
  void _reclaimFocus() {
    if (_introPromptKey.currentState?.hasFocus ?? false) return;
    if (_playerFocus.hasFocus && !_playerFocus.hasPrimaryFocus) {
      _playerFocus.requestFocus();
    }
  }

  void _showControls() {
    if (!_controlsVisible) setState(() => _controlsVisible = true);
    _armIdle();
  }

  void _focusPlay() {
    _showControls();
    // 電視收起控制列時會卸下按鈕, 要等重建後才有可接收焦點的節點.
    if (_playFocus.context != null) {
      _playFocus.requestFocus();
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _controlsVisible && _playerFocus.hasFocus) {
          _playFocus.requestFocus();
        }
      });
    }
  }

  void _finishTimelineEdit({bool commit = false, bool focusPlay = true}) {
    if (!mounted || !_timelineEditing) return;
    final target = _scrubValue;
    setState(() {
      _timelineEditing = false;
      _scrubbing = false;
    });
    if (commit) unawaited(_seekTo(target));
    _armIdle();
    if (focusPlay) _focusPlay();
  }

  KeyEventResult _onTimelineKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final horizontal = key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight;
    final vertical = key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown;
    if (_isConfirmKey(key)) {
      if (event is KeyRepeatEvent) return KeyEventResult.handled;
      if (_timelineEditing) {
        _finishTimelineEdit(commit: true);
      } else if (_canSeek && _playableDuration > 0) {
        _idleTimer?.cancel();
        setState(() {
          _timelineEditing = true;
          _scrubbing = true;
          _scrubValue = _clampSeek(_positionNow());
        });
      }
      return KeyEventResult.handled;
    }
    if (_timelineEditing && horizontal) {
      final direction = key == LogicalKeyboardKey.arrowRight ? 1 : -1;
      setState(() =>
          _scrubValue = _clampSeek(_scrubValue + direction * kSkipSeconds));
      return KeyEventResult.handled;
    }
    if (vertical || horizontal) {
      _finishTimelineEdit(focusPlay: false);
      _armIdle();
      if (key == LogicalKeyboardKey.arrowDown) {
        node.focusInDirection(TraversalDirection.down);
      } else {
        _focusPlay();
      }
      return KeyEventResult.handled;
    }
    if (_timelineEditing &&
        (key == LogicalKeyboardKey.escape ||
            key == LogicalKeyboardKey.goBack)) {
      _finishTimelineEdit();
      return KeyEventResult.handled;
    }
    // 媒體快進/暫停仍由播放區處理; 先取消尚未確認的進度.
    if (_timelineEditing && key.keyLabel.startsWith('Media')) {
      _finishTimelineEdit();
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _onFooterKey(FocusNode node, KeyEvent event) {
    if (Device.tv &&
        event is! KeyUpEvent &&
        event.logicalKey == LogicalKeyboardKey.arrowUp) {
      _focusPlay();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _onTopToolsKey(FocusNode node, KeyEvent event) {
    if (!Device.tv || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      _focusPlay();
    } else if (key == LogicalKeyboardKey.arrowUp) {
      _armIdle(); // stay on this row at the top edge
    } else if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      final row = [_backFocus, _rateFocus, _qualityFocus, _episodesFocus];
      final at = row.indexWhere((focus) => focus.hasFocus);
      if (at < 0) return KeyEventResult.ignored;
      final target = (at + (key == LogicalKeyboardKey.arrowRight ? 1 : -1))
          .clamp(0, row.length - 1);
      row[target].requestFocus();
      _armIdle();
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (!_controlsVisible) _reclaimFocus();
    _armIdle();
  }

  // =============================================================== 遙控器 / 鍵盤

  /// 按鍵先送到拿著焦點的那一個, 沒人處理才一路往上交. 這個 Focus 包著整個
  /// 播放區, 所以控制列上的按鈕沒用到的鍵也都會經過這裡.
  ///
  /// 焦點在播放區本身 (控制列收著, 或剛進來) 的時候: 左右 = 倒退 / 快進,
  /// 確認 = 暫停 / 播放, 上下 = 叫出控制列. 焦點在控制列的按鈕上時, 方向鍵
  /// 照常在按鈕之間移動.
  KeyEventResult _onPlayerKey(FocusNode node, KeyEvent event) {
    if (_settingsOpen) return KeyEventResult.ignored;
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final repeat = event is KeyRepeatEvent;

    // 遙控器上專用的媒體鍵: 焦點在哪都一樣
    if (key == LogicalKeyboardKey.mediaPlayPause ||
        key == LogicalKeyboardKey.mediaPlay ||
        key == LogicalKeyboardKey.mediaPause) {
      final want = key == LogicalKeyboardKey.mediaPlayPause
          ? !_showsPlaying
          : key == LogicalKeyboardKey.mediaPlay;
      if (!repeat && want != _showsPlaying) unawaited(_togglePlay());
      _showControls();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaFastForward ||
        key == LogicalKeyboardKey.mediaRewind) {
      _keySeek(key == LogicalKeyboardKey.mediaFastForward ? 1 : -1);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaTrackNext ||
        key == LogicalKeyboardKey.mediaTrackPrevious) {
      if (!repeat) {
        _goRelative(key == LogicalKeyboardKey.mediaTrackNext ? 1 : -1);
      }
      return KeyEventResult.handled;
    }

    // 控制列開著、焦點在按鈕上: 交給預設的方向鍵移動跟確認鍵, 只把收起來的
    // 倒數重新算過
    if (_controlsVisible && !_playerFocus.hasPrimaryFocus) {
      _armIdle();
      return KeyEventResult.ignored;
    }
    final arrow = key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown;
    if (!arrow && !_isConfirmKey(key)) return KeyEventResult.ignored;
    // 控制列收起來了焦點卻還在某一顆上 (例如剛從設定選單回來): 拿回來
    _reclaimFocus();

    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight) {
      _keySeek(key == LogicalKeyboardKey.arrowRight ? 1 : -1);
    } else if (arrow) {
      _focusPlay();
    } else if (!repeat) {
      _confirmOnSurface();
    }
    return KeyEventResult.handled;
  }

  static bool _isConfirmKey(LogicalKeyboardKey key) =>
      key == LogicalKeyboardKey.select ||
      key == LogicalKeyboardKey.enter ||
      key == LogicalKeyboardKey.numpadEnter ||
      key == LogicalKeyboardKey.space ||
      key == LogicalKeyboardKey.gameButtonA;

  void _keySeek(int direction) {
    if (!(_controller?.value.isInitialized ?? false)) return;
    unawaited(_seekBy(direction * kSkipSeconds.toDouble()));
    _flashMessage(direction > 0 ? '快進 $kSkipSeconds 秒' : '倒退 $kSkipSeconds 秒');
  }

  /// 播放區上按確認鍵. 畫面上有在等人回答的東西就先回答它 —— 那些按鈕散在
  /// 畫面各處, 用方向鍵一顆一顆移過去太遠了.
  void _confirmOnSurface() {
    if (_error.isNotEmpty) {
      unawaited(_boot());
      return;
    }
    final next = _nextOffer;
    if (next != null) {
      _playNextOffer(next);
      return;
    }
    final intro = _effectiveIntro;
    if (!_skipDismissed && intro != null && intro.visibleAt(_clock.value)) {
      _skipOpening(intro);
      return;
    }
    unawaited(_togglePlay());
    _focusPlay();
  }

  void _skipOpening(IntroSkip intro) {
    if (_skipDismissed) return;
    _dismissOpening();
    unawaited(_seekTo(intro.end));
  }

  bool get _introVisible =>
      !_skipDismissed && (_effectiveIntro?.visibleAt(_clock.value) ?? false);

  void _onIntroClock() {
    if (!mounted) return;
    _maybeOfferEnding();
    if (!Device.tv) return;
    final visible = _introVisible;
    if (visible != _introBackVisible) {
      // PopScope must update when the OP enters/exits even with controls hidden.
      setState(() => _introBackVisible = visible);
    }
  }

  void _dismissOpening() {
    setState(() => _skipDismissed = true);
    if (Device.tv && !_settingsOpen) _playerFocus.requestFocus();
  }

  /// 電視上的返回鍵: 下一集的倒數、開著的控制列先收掉, 都沒有才離開.
  bool get _tvBackConsumes =>
      _timelineEditing ||
      _nextOffer != null ||
      _introVisible ||
      (_controlsVisible && _showsPlaying);

  void _tvBack() {
    if (_timelineEditing) {
      _finishTimelineEdit();
      return;
    }
    if (_nextOffer != null) {
      _cancelNext();
      return;
    }
    if (_introVisible) {
      _dismissOpening();
      return;
    }
    _idleTimer?.cancel();
    setState(() => _controlsVisible = false);
    _reclaimFocus();
  }

  // =============================================================== 手機遙控

  /// 電視上: 手機的遙控器要畫進度條. 一秒兩次, 沒有手機連著就什麼都不做
  void _publishToPhones() {
    if (!_initialising && !_ended && _error.isEmpty && !_dormant) {
      state.discord.update(
          sn: _sn,
          title: _seriesName,
          episode: _hereLabel,
          position: _pendingSeek ?? _clock.value,
          duration: _playableDuration,
          playing: _showsPlaying,
          rate: _rate,
          cover: _series?.cover ?? '');
    } else {
      state.discord.stopPlayback();
    }
    final remote = TvRemoteHost.current;
    if (remote == null || _remoteSeek == null || !remote.hasClients) return;
    remote.publish(NowPlaying(
      sn: _sn,
      title: _seriesName,
      episode: _hereLabel,
      position: _pendingSeek ?? _clock.value,
      duration: _playableDuration,
      playing: _showsPlaying,
    ));
  }

  void _seekFromPhone(double seconds) {
    if (!mounted || !(_controller?.value.isInitialized ?? false)) return;
    _showControls();
    unawaited(_seekTo(seconds));
  }

  /// 手機上: 這一集連同看到的位置丟到電視上接著播
  Future<void> _castToTv() async {
    final at = _pendingSeek ?? _clock.value;
    // 暫停也順便把進度送上伺服器, 電視那邊對到的紀錄才是這一秒
    if (_showsPlaying) await _togglePlay();
    // 遙控器那一頁是直的: 全螢幕鎖著橫向的話先放開
    if (_fullscreen) await _setFullscreen(false);
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => TvRemotePage(
        state: state,
        cast: TvCast(sn: _sn, at: at, streaming: _streaming),
      ),
    ));
  }

  // =============================================================== 手勢

  void _onDoubleTap(Size size) {
    final x = _doubleTapPosition?.dx ?? size.width / 2;
    if (x >= size.width / 3 && x <= size.width * 2 / 3) {
      unawaited(_togglePlay());
      _showControls();
      return;
    }
    final left = x < size.width / 3;
    unawaited(
        _seekBy(left ? -kSkipSeconds.toDouble() : kSkipSeconds.toDouble()));
    _flashMessage(left ? '倒退 $kSkipSeconds 秒' : '快進 $kSkipSeconds 秒');
  }

  void _onLongPressStart() {
    final controller = _controller;
    if (controller == null || !controller.value.isPlaying) return;
    _boostFrom = _rate;
    final at = _positionNow();
    setState(() => _boosting = true);
    _setAnchor(at);
    unawaited(controller.setPlaybackSpeed(2));
  }

  void _onLongPressEnd() {
    if (!_boosting) return;
    final at = _positionNow();
    setState(() => _boosting = false);
    _setAnchor(at);
    unawaited(_controller?.setPlaybackSpeed(_boostFrom));
  }

  /// 時間軸拖得動嗎: 手機上的播放器開好了, 或是正在投放 (那時手機上沒有播放器)
  bool get _canSeek =>
      _chromecasting || (_controller?.value.isInitialized ?? false);

  void _onHorizontalStart(DragStartDetails details) {
    if (!_canSeek) return;
    _dragFrom = _clock.value;
    _dragAccum = 0;
    _showControls();
  }

  void _onHorizontalUpdate(DragUpdateDetails details, Size size) {
    if (size.width <= 0 || !_canSeek) return;
    _dragAccum += details.delta.dx / size.width * kGestureSeekSpan;
    final target = (_dragFrom + _dragAccum)
        .clamp(0.0, math.max(0.0, _playableDuration))
        .toDouble();
    _scrubbing = true;
    _scrubValue = target;
    _requestPreview(target);
    final delta = target - _dragFrom;
    final sign = delta >= 0 ? '+' : '-';
    setState(() => _hud =
        '${formatClock(target)} / ${formatClock(_playableDuration)}  $sign${formatClock(delta.abs())}');
  }

  void _onHorizontalEnd(DragEndDetails details) {
    if (!_scrubbing) return;
    _scrubbing = false;
    _preview.cancel();
    setState(() => _hud = '');
    unawaited(_seekTo(_dragFrom + _dragAccum));
  }

  void _requestPreview(double seconds) {
    final controller = _controller;
    if (controller == null) return;
    _preview.setSource(controller.dataSource, controller.httpHeaders);
    if (_streaming && !_needsProxy && seconds >= _streamReady) {
      _preview.cancel();
      return;
    }
    _preview.request(seconds.clamp(0.0, math.max(0, _playableDuration - 0.1)));
  }

  void _onVerticalStart(DragStartDetails details, Size size) {
    _dragSide =
        details.localPosition.dx < size.width / 2 ? 'brightness' : 'volume';
    _showControls();
  }

  void _onVerticalUpdate(DragUpdateDetails details, Size size) {
    if (size.height <= 0) return;
    final step = -details.delta.dy / size.height;
    if (_dragSide == 'brightness') {
      unawaited(_setBrightness(_brightness + step));
      setState(() => _hud = '畫面亮度 ${(_brightness * 100).round()}%');
    } else {
      unawaited(_setVolume(_volume + step));
      setState(
          () => _hud = _volume <= 0 ? '靜音' : '音量 ${(_volume * 100).round()}%');
    }
  }

  void _onVerticalEnd(DragEndDetails details) {
    _dragSide = '';
    setState(() => _hud = '');
  }

  // =============================================================== 選集

  List<SeriesEpisode> _orderedEpisodes() {
    final info = _series;
    if (info != null && info.allEpisodes.isNotEmpty) return info.allEpisodes;
    final name = _video?.displayName ?? '';
    if (name.isEmpty) return const [];
    return [
      for (final video in state.episodesOf(name))
        SeriesEpisode(
          videoSn: video.sn,
          episode: video.episode,
          local: true,
          resolution: video.resolution,
        ),
    ];
  }

  SeriesEpisode? _neighbour(int step) {
    final list = _orderedEpisodes();
    final index = list.indexWhere((e) => e.videoSn == _sn);
    if (index < 0) return null;
    final target = index + step;
    if (target < 0 || target >= list.length) return null;
    return list[target];
  }

  void _goRelative(int step) {
    final next = _neighbour(step);
    if (next == null) {
      _flashMessage(step > 0 ? '已是最後一集' : '已是第一集');
      return;
    }
    unawaited(_switchTo(next));
  }

  /// 換了一集就把進度的節奏歸零.
  ///
  /// 那兩個時間戳是「上一次記下來」的意思, 跟著上一集走的話, 新的一集要等舊的
  /// 那個窗口過完才會記第一筆 —— 一集開頭那幾秒就是這樣不見的.
  void _resetSyncClock() {
    _lastNote = 0;
    _lastSync = 0;
    _forceNote = false;
  }

  /// 播放器放開檔案後再刪除，避免檔案仍被原生播放器占用。
  Future<void> _disposeEpisodePlayer(
      VideoPlayerController? controller, String sn) async {
    final completed = _ended;
    await controller?.dispose();
    if (completed &&
        prefs.downloadAutoDeleteWatched &&
        state.watchTimeOf(sn)?.ended == true &&
        store.isDownloaded(sn)) {
      await store.remove(sn);
    }
  }

  Future<void> _switchTo(SeriesEpisode episode) async {
    if (episode.videoSn == _sn) return;
    final downloaded = store.isDownloaded(episode.videoSn);
    if (!episode.local && !downloaded) {
      await _streamEpisode(episode);
      return;
    }
    await _syncTime(force: true);
    _cancelOpeningPrefetch();
    _sourceGeneration++;
    _pendingSeek = null;
    _stopPoll();
    _nextTimer?.cancel();
    _flashTimer?.cancel();
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      controller.removeListener(_onPlayerUpdate);
    }
    unawaited(_disposeEpisodePlayer(controller, _sn));
    if (!mounted) return;
    setState(() {
      _sn = episode.videoSn;
      _streaming = false;
      _streamAttached = false;
      _streamAutoplayed = false;
      _streamMode = '';
      _streamReady = 0;
      _streamTotal = 0;
      _streamPlaylistId = '';
      _streamNoneSince = 0;
      _downloading = '';
      _duration = 0;
      _ended = false;
      _nextOffer = null;
      _flash = '';
      _controlsVisible = true;
    });
    _clock.value = 0;
    _clockRunning = false;
    _setAnchor(0);
    _resetSyncClock();
    await _boot();
  }

  /// 選集裡點到還沒下載的那一格: 丟一個單集任務下去, 然後改走邊看邊下載
  Future<void> _streamEpisode(SeriesEpisode episode) async {
    if (!state.queued.contains(episode.videoSn)) {
      try {
        await state.startServerDownload(
          episode.videoSn,
          resolution: prefs.downloadResolution,
          mode: 'single',
          thread: 1,
          classify: true,
          danmu: true,
        );
        state.queued.add(episode.videoSn);
      } on ApiException catch (error) {
        if (!mounted) return;
        toast(context, error.needsLogin ? '需要管理員權限才能下載。' : '加入下載失敗。');
        return;
      } catch (_) {
        if (!mounted) return;
        toast(context, '加入下載失敗。');
        return;
      }
    }
    if (!mounted) return;
    await _syncTime(force: true);
    _cancelOpeningPrefetch();
    _sourceGeneration++;
    _pendingSeek = null;
    _stopPoll();
    _nextTimer?.cancel();
    final controller = _controller;
    _controller = null;
    if (controller != null) {
      controller.removeListener(_onPlayerUpdate);
    }
    unawaited(_disposeEpisodePlayer(controller, _sn));
    if (!mounted) return;
    setState(() {
      _sn = episode.videoSn;
      _streaming = true;
      _streamAttached = false;
      _streamAutoplayed = false;
      _streamMode = '';
      _streamReady = 0;
      _streamTotal = 0;
      _streamPlaylistId = '';
      _streamNoneSince = 0;
      _downloading = '正在準備下載…';
      _duration = 0;
      _ended = false;
      _nextOffer = null;
      _controlsVisible = true;
    });
    _clock.value = 0;
    _clockRunning = false;
    _setAnchor(0);
    _resetSyncClock();
    await _boot();
  }

  // =============================================================== 下一集

  void _onEnded() {
    if (_ended) return;
    _ended = true;
    unawaited(_syncTime(ended: true, force: true));
    unawaited(WakelockPlus.disable());
    final next = _neighbour(1);
    if (next == null) return;
    if (!mounted) return;
    // 投放中而且手機在背景: 沒有人看得到倒數, 也沒有人能按取消 —— 直接接下一集,
    // 電視上不必空等. 這段空檔裡 Android 投放的媒體通知 (前景服務) 會收掉,
    // 拖久了 App 可能被系統凍住.
    if (_chromecasting && _background && _autoNext) {
      unawaited(_advanceInBackground(next));
      return;
    }
    if (_nextOffer != null || (_endingDismissed && _nextFromEnding)) return;
    _offerNext(next);
  }

  void _offerNext(SeriesEpisode next, {bool fromEnding = false}) {
    setState(() {
      _nextOffer = next;
      _nextCountdown = kNextEpisodeCountdown;
      _nextFromEnding = fromEnding;
      _controlsVisible = true;
    });
    if (!_autoNext) return;
    _nextTimer?.cancel();
    _nextTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_dormant) return;
      if (fromEnding &&
          ((!_showsPlaying && !_ended) ||
              _buffering ||
              _pendingSeek != null ||
              _scrubbing ||
              _settingsOpen ||
              !_routeIsCurrent)) {
        return;
      }
      setState(() => _nextCountdown -= 1);
      if (_nextCountdown <= 0) {
        timer.cancel();
        final target = _nextOffer;
        if (target != null) _playNextOffer(target);
      }
    });
  }

  Future<void> _advanceInBackground(SeriesEpisode next) async {
    _advancing = true;
    _syncKeepAlive();
    try {
      await _switchTo(next);
    } finally {
      _advancing = false;
      if (mounted) _syncKeepAlive();
    }
  }

  void _cancelNext() {
    _nextTimer?.cancel();
    setState(() {
      _nextOffer = null;
      if (_nextFromEnding) _endingDismissed = true;
    });
    if (Device.tv && !_settingsOpen) _focusPlay();
  }

  void _playNextOffer(SeriesEpisode next) {
    _nextTimer?.cancel();
    if (_nextFromEnding &&
        (_endingSkip?.coversEnd(_playableDuration) ?? false)) {
      _ended = true; // the user accepted skipping only the terminal credits
    }
    setState(() => _nextOffer = null);
    unawaited(_switchTo(next));
  }

  // =============================================================== 標題等雜項

  String get _seriesName {
    final info = _series;
    if (info != null && info.title.isNotEmpty) return info.title;
    final video = _video;
    if (video != null && video.displayName.isNotEmpty) return video.displayName;
    return 'sn $_sn';
  }

  String get _hereLabel =>
      episodeLabel(_video?.episode ?? _currentEpisode?.episode);

  SeriesEpisode? get _currentEpisode {
    for (final episode in _orderedEpisodes()) {
      if (episode.videoSn == _sn) return episode;
    }
    return null;
  }

  Favourite get _favouriteEntry => Favourite(
        name: _seriesName,
        alias: _video?.animeName ?? '',
        sn: _sn,
        res: _video?.resolution ?? 0,
        cover: _series?.cover ?? '',
      );

  Future<void> _toggleFavourite() async {
    final added = await state.toggleFavourite(_favouriteEntry);
    if (!mounted) return;
    // 自己重畫那顆愛心 —— 以前是靠 AppState 一通知整個 app 跟著重建才順便
    // 換掉的, 那個代價是播放中每十秒整頁重建一次
    setState(() {});
    toast(context, added ? '已加入收藏。' : '已取消收藏。');
  }

  Future<void> _saveToPhone() async {
    final video = _video ??
        VideoItem(
          sn: _sn,
          animeName: _seriesName,
          title: _seriesName,
          episode: _currentEpisode?.episode ?? '',
          resolution: _currentEpisode?.resolution ?? 0,
          danmu: true,
        );
    await store.enqueue(video, withDanmaku: prefs.downloadDanmaku);
    if (!mounted) return;
    toast(context, '已加入手機下載佇列。');
  }

  Future<void> _openOnBahamut() async {
    final url = Uri.parse('https://ani.gamer.com.tw/animeVideo.php?sn=$_sn');
    try {
      await launchUrl(url, mode: LaunchMode.externalApplication);
    } catch (_) {
      if (!mounted) return;
      toast(context, '開不了動畫瘋, 手動搜尋 sn=$_sn 吧');
    }
  }

  Future<void> _forgetProgress() async {
    await state.forgetWatchTime(_sn);
    if (!mounted) return;
    toast(context, '已刪除這一集的觀看紀錄。');
  }

  // =============================================================== 畫面

  @override
  Widget build(BuildContext context) {
    _routeIsCurrent = ModalRoute.of(context)?.isCurrent ?? true;
    _schedulePipSync();
    return PopScope(
      canPop: Device.tv ? !_tvBackConsumes : !_fullscreen,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (Device.tv) {
          _tvBack();
          return;
        }
        unawaited(_setFullscreen(false));
      },
      child: Scaffold(
        backgroundColor: _fullscreen ? Colors.black : null,
        body: _pipActive
            ? _playerSurface()
            : _fullscreen
                ? _playerSurface()
                : SafeArea(
                    bottom: false,
                    child: Column(children: [
                      _titleBar(),
                      Expanded(child: LayoutBuilder(
                        builder: (context, constraints) {
                          if (constraints.maxWidth >= 560 &&
                              constraints.maxHeight < 420) {
                            final panelWidth = (constraints.maxWidth * .32)
                                .clamp(240.0, 300.0);
                            return Row(children: [
                              Expanded(
                                child: Column(children: [
                                  Expanded(
                                      child:
                                          _playerSurface(mobileInline: true)),
                                  _mobilePlayerTools(),
                                ]),
                              ),
                              SizedBox(
                                  width: panelWidth, child: _mobilePageBody()),
                            ]);
                          }
                          if (constraints.maxWidth < 600) {
                            return Column(children: [
                              AspectRatio(
                                aspectRatio: 16 / 9,
                                child: _playerSurface(mobileInline: true),
                              ),
                              _mobilePlayerTools(),
                              Expanded(child: _mobilePageBody()),
                            ]);
                          }
                          // 平板橫著拿的時候, 整片 16:9 會把螢幕吃光, 底下的作品資訊
                          // 跟選集一格都露不出來. 播放器最多只能佔這麼高, 超過就
                          // 連寬度一起縮, 維持 16:9 置中, 兩側留黑.
                          final height = _inlinePlayerHeight(
                              constraints.maxWidth, constraints.maxHeight);
                          final width = math.min(
                            constraints.maxWidth,
                            height * 16 / 9,
                          );
                          if (constraints.maxWidth >= 1000 &&
                              constraints.maxHeight >= 480) {
                            // 動畫瘋的右欄是一整條貼齊螢幕邊的面板, 不是一張留了
                            // 邊界又有圓角的卡片. 影片那一側也一路貼到左邊.
                            final panelWidth = (constraints.maxWidth * .27)
                                .clamp(300.0, 360.0);
                            final videoWidth =
                                constraints.maxWidth - panelWidth;
                            return Row(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Expanded(
                                    child: Column(children: [
                                  SizedBox(
                                      height: _inlinePlayerHeight(
                                          videoWidth, constraints.maxHeight),
                                      width: videoWidth,
                                      child: _playerSurface()),
                                  Expanded(
                                      child: _pageBody(includeInfo: false)),
                                ])),
                                SizedBox(
                                  width: panelWidth,
                                  child: ColoredBox(
                                    // 跟著主題走: 這個 app 有淺色模式, 寫死深色
                                    // 的話那邊會變成一條黑柱
                                    color: Theme.of(context)
                                        .colorScheme
                                        .surfaceContainerLow,
                                    child: SingleChildScrollView(
                                        child: _infoCard(flush: true)),
                                  ),
                                ),
                              ],
                            );
                          }
                          return Column(
                            children: [
                              SizedBox(
                                height: height,
                                width: constraints.maxWidth,
                                child: ColoredBox(
                                  color: Colors.black,
                                  child: Center(
                                    child: SizedBox(
                                      width: width,
                                      height: height,
                                      child: _playerSurface(),
                                    ),
                                  ),
                                ),
                              ),
                              Expanded(child: _pageBody()),
                            ],
                          );
                        },
                      )),
                    ]),
                  ),
      ),
    );
  }

  /// Reserve the episode grid before sizing the video, including the safe area
  /// and larger system text. Long series still scroll, ordinary seasons fit.
  double _inlinePlayerHeight(double width, double availableHeight) {
    final groups = _series?.groups;
    final columns = ((width - 28) / 82).round().clamp(5, 10);
    final scaler = MediaQuery.textScalerOf(context);
    final rowHeight = math.max(44.0, scaler.scale(14) * 1.2 + 16);
    var rows = 0;
    var groupHeaders = 0;
    if (groups != null && groups.isNotEmpty) {
      for (final group in groups) {
        rows += (group.episodes.length / columns).ceil();
        if (group.name.isNotEmpty) groupHeaders++;
      }
    } else {
      rows = (_orderedEpisodes().length / columns).ceil();
    }
    final visibleRows = rows.clamp(2, 4);
    final reserved = 24 +
        scaler.scale(14) * 1.4 +
        visibleRows * (rowHeight + 8) +
        groupHeaders.clamp(0, 2) * (scaler.scale(12.5) * 1.4 + 8) +
        12 +
        MediaQuery.paddingOf(context).bottom;
    return math.min(width * 9 / 16,
        math.max(availableHeight * .42, availableHeight - reserved));
  }

  // ------------------------------------------------------------- 標題列

  Widget _titleBar() {
    final favourite = state.isFavourite(_seriesName, _video?.animeName);
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 4, 4, 6),
      child: Row(
        children: [
          IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            tooltip: '返回',
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  _seriesName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 15, fontWeight: FontWeight.w800),
                ),
                Text(
                  '$_hereLabel${_video != null && _video!.resolution > 0 ? ' · ${_video!.resolution}P' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 11.5,
                      color: Theme.of(context).colorScheme.onSurfaceVariant),
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: favourite ? '已收藏' : '收藏',
            icon: Icon(
              favourite
                  ? Icons.favorite_rounded
                  : Icons.favorite_border_rounded,
              color: favourite ? AgpColors.accent : null,
            ),
            onPressed: _toggleFavourite,
          ),
          PopupMenuButton<String>(
            tooltip: '更多',
            icon: const Icon(Icons.more_vert_rounded),
            onSelected: (value) {
              if (value == 'phone') {
                unawaited(_saveToPhone());
              } else if (value == 'server') {
                unawaited(_queueOnServer());
              } else if (value == 'bahamut') {
                unawaited(_openOnBahamut());
              } else if (value == 'forget') {
                unawaited(_forgetProgress());
              } else if (value == 'reload') {
                unawaited(_boot());
              } else if (value == 'pip') {
                unawaited(_enterPip());
              } else if (value == 'tv') {
                unawaited(_castToTv());
              }
            },
            itemBuilder: (context) => [
              const PopupMenuItem(
                value: 'tv',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.connected_tv_rounded, size: 20),
                  title: Text('在電視上播放'),
                ),
              ),
              if (prefs.pipEnabled && !_chromecasting)
                const PopupMenuItem(
                  value: 'pip',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading:
                        Icon(Icons.picture_in_picture_alt_rounded, size: 20),
                    title: Text('子母畫面'),
                  ),
                ),
              const PopupMenuItem(
                value: 'phone',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.download_for_offline_outlined, size: 20),
                  title: Text('下載到手機'),
                ),
              ),
              if (state.isAdmin)
                const PopupMenuItem(
                  value: 'server',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.cloud_download_outlined, size: 20),
                    title: Text('加入伺服器下載'),
                  ),
                ),
              const PopupMenuItem(
                value: 'bahamut',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.open_in_new_rounded, size: 20),
                  title: Text('在動畫瘋開啟'),
                ),
              ),
              const PopupMenuItem(
                value: 'forget',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.history_toggle_off_rounded, size: 20),
                  title: Text('刪除觀看紀錄'),
                ),
              ),
              const PopupMenuItem(
                value: 'reload',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.refresh_rounded, size: 20),
                  title: Text('重新載入'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _queueOnServer() async {
    try {
      await state.startServerDownload(
        _sn,
        resolution: prefs.downloadResolution,
        danmu: prefs.downloadDanmaku,
      );
      state.queued.add(_sn);
      if (!mounted) return;
      toast(context, '已送進伺服器的下載佇列。');
    } on ApiException catch (error) {
      if (!mounted) return;
      toast(context, error.needsLogin ? '需要管理員權限才能下載。' : '加入下載失敗。');
    } catch (_) {
      if (!mounted) return;
      toast(context, '加入下載失敗。');
    }
  }

  // ------------------------------------------------------------- 播放區

  Widget _playerSurface({bool mobileInline = false}) {
    return LayoutBuilder(
      key: const ValueKey('player-surface'),
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        final controller = _controller;
        final ready = controller != null && controller.value.isInitialized;
        final intro = _effectiveIntro;
        final introEpisode = _sn;

        if (_pipActive) {
          return ColoredBox(
              color: Colors.black,
              child: ready ? _fitted(controller) : const SizedBox.shrink());
        }

        return Focus(
            focusNode: _playerFocus,
            // 電視一進來就要能用方向鍵; 手機只有接了鍵盤、按到這裡才會拿到
            autofocus: Device.tv,
            onKeyEvent: _onPlayerKey,
            child: ColoredBox(
              color: Colors.black,
              child: _gestureLayer(size,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      if (_chromecasting)
                        _chromecastPanel(mobileInline: mobileInline)
                      else if (ready)
                        _fitted(controller)
                      else
                        _poster(),
                      // 投放中彈幕不畫: 手機上看不到影片, 電視那頭又畫不了 ASS
                      if (_danmakuOn && _danmaku.isNotEmpty && !_chromecasting)
                        Positioned.fill(
                          // 時鐘直接交給彈幕層, 不要在這裡包 ValueListenableBuilder
                          // —— 那等於每一幀重建一次整個彈幕層
                          child: DanmakuOverlay(
                            comments: _danmaku,
                            position: _positionNow,
                            timeline: _danmakuTimeline,
                            rate: _boosting ? 2 : _rate,
                            playing: _playing &&
                                !_scrubbing &&
                                _pendingSeek == null &&
                                !_buffering,
                            buffering: _buffering &&
                                !_scrubbing &&
                                _pendingSeek == null,
                            enabled: _danmakuOn,
                            opacity: _danmakuOpacity / 100,
                            area: _danmakuArea,
                            scale: _danmakuScale,
                            speed: _danmakuSpeed,
                            lowPower: Device.tv,
                          ),
                        ),
                      if ((_initialising || (!ready && !_chromecasting)) &&
                          _error.isEmpty)
                        Center(
                            child: _PlayerSpinner(size: 36, speed: _netSpeed)),
                      if (_error.isNotEmpty) _errorOverlay(),
                      if (ready && (_buffering || _pendingSeek != null))
                        // 開始播之後就不要再把轉圈壓在畫面正中央 —— 底下那一幀
                        // 還在, 使用者要的只是「還在跑嗎、跑多快」
                        if (_hasPlayed)
                          _bufferSpeedBadge()
                        else
                          Center(
                              child:
                                  _PlayerSpinner(size: 32, speed: _netSpeed)),
                      if (_downloading.isNotEmpty) _downloadBadge(),
                      if (_airplay.active && !_chromecasting) _airplayBadge(),
                      AnimatedOpacity(
                        key: const ValueKey('player-controls'),
                        opacity: _controlsVisible ? 1 : 0,
                        duration: Device.tv
                            ? Duration.zero
                            : const Duration(milliseconds: 180),
                        child: IgnorePointer(
                          ignoring: !_controlsVisible,
                          // 時間跟進度條一秒動十次. 收起來的時候 AnimatedOpacity
                          // 不再是重畫的邊界, 沒有這一層的話那十次會一路往上把
                          // 整個頁面拖去重畫.
                          child: Device.tv && (!_controlsVisible || _settingsOpen)
                              ? const SizedBox.shrink()
                              : RepaintBoundary(
                                  child: _controls(mobileInline: mobileInline)),
                        ),
                      ),
                      if (!_skipDismissed && intro != null)
                        Positioned(
                          right: 16,
                          top: mobileInline ? 12 : null,
                          bottom: mobileInline
                              ? null
                              : math.min(
                                  math.max(176.0, size.height * .24) +
                                      (_fullscreen
                                          ? MediaQuery.paddingOf(context).bottom
                                          : 0),
                                  size.height - 140),
                          child: IntroSkipPrompt(
                            key: _introPromptKey,
                            clock: _clock,
                            intro: intro,
                            episodeKey: '$_sn:$_introTimeline',
                            tv: Device.tv,
                            compact: mobileInline,
                            canCount: () =>
                                _sn == introEpisode &&
                                _effectiveIntro == intro &&
                                !_skipDismissed &&
                                _showsPlaying &&
                                !_buffering &&
                                !_ended &&
                                !_scrubbing &&
                                _pendingSeek == null &&
                                !_background &&
                                !_settingsOpen &&
                                _routeIsCurrent,
                            canFocus: () =>
                                !_settingsOpen &&
                                !_background &&
                                _routeIsCurrent &&
                                !_timelineEditing,
                            onSkip: () {
                              if (_sn == introEpisode && _effectiveIntro == intro) {
                                _skipOpening(intro);
                              }
                            },
                            onCancel: _dismissOpening,
                            onNavigateControls: _focusPlay,
                            onFocusReleased: () {
                              if (Device.tv &&
                                  mounted &&
                                  !_settingsOpen &&
                                  _routeIsCurrent) {
                                _playerFocus.requestFocus();
                              }
                            },
                          ),
                        ),
                      if (!_scrubbing && (_flash.isNotEmpty || _hud.isNotEmpty))
                        _hudChip(),
                      if (_boosting)
                        Positioned(
                            top: 62,
                            left: 0,
                            right: 0,
                            child: IgnorePointer(
                                child: Center(
                                    child: Container(
                              padding: const EdgeInsets.symmetric(
                                  horizontal: 18, vertical: 9),
                              decoration: BoxDecoration(
                                  color: const Color(0xB3000000),
                                  borderRadius: BorderRadius.circular(24)),
                              child: const Text('2x 倍速中',
                                  style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 16,
                                      fontWeight: FontWeight.w700)),
                            )))),
                      if (_nextOffer != null) _nextCard(),
                    ],
                  )),
            ));
      },
    );
  }

  Widget _fitted(VideoPlayerController controller) {
    final size = controller.value.size;
    final width = size.width > 0 ? size.width : 16.0;
    final height = size.height > 0 ? size.height : 9.0;
    final fit = switch (_fullscreen ? _aspect : 'contain') {
      'cover' => BoxFit.cover,
      'fill' => BoxFit.fill,
      _ => BoxFit.contain,
    };
    return ClipRect(
      child: FittedBox(
        fit: fit,
        child: SizedBox(
          key: _videoKey,
          width: width,
          height: height,
          child: VideoPlayer(controller),
        ),
      ),
    );
  }

  /// 播放器還沒有畫面時墊在底下的那張劇照.
  ///
  /// 底是純黑而不是片名漸層 —— 那塊彩色方塊配上中央的轉圈, 看起來像出錯而不是
  /// 在載入. 比例也不鎖 16:9: 播放區不一定是那個比例, 鎖了兩邊會露出底色。
  Widget _poster() {
    final thumb = store.localThumb(_sn);
    return ColoredBox(
      color: Colors.black,
      child: Opacity(
        opacity: 0.55,
        child: CoverImage(
          name: _seriesName,
          file: thumb,
          cache: thumb == null ? state.thumbnails : null,
          sn: _sn,
          headers: client.authHeaders,
          aspectRatio: null,
          art: false,
          radius: 0,
          fit: BoxFit.cover,
        ),
      ),
    );
  }

  /// 投放中: 影片在電視上, 這裡只寫「在哪裡播」. 控制列照常疊在上面, 是電視
  /// 的遙控器.
  Widget _chromecastPanel({bool mobileInline = false}) {
    return ColoredBox(
      key: const ValueKey('chromecast-panel'),
      color: const Color(0xFF0D0E11),
      child: Padding(
        // 讓開上下兩條控制列, 字才不會被播放鍵蓋住
        padding: EdgeInsets.fromLTRB(
            24, mobileInline ? 8 : 56, 24, mobileInline ? 92 : 140),
        child: Center(
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.cast_connected_rounded,
                    size: 34, color: AgpColors.bahamut),
                const SizedBox(height: 8),
                ListenableBuilder(
                  listenable: cast,
                  builder: (context, _) => Text(
                    cast.reconnecting
                        ? '正在重新連線到「${cast.deviceName ?? '電視'}」…'
                        : '正在「${cast.deviceName ?? '電視'}」上播放',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 14,
                        fontWeight: FontWeight.w700),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '$_seriesName · $_hereLabel',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: AgpColors.fgDim, fontSize: 12),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// AirPlay 中. 影片送到 Apple TV 時手機這邊是黑的, 送到喇叭時畫面照舊 ——
  /// 分不出是哪一種, 所以只掛一個小徽章, 不蓋住畫面.
  Widget _airplayBadge() {
    final name = _airplay.name;
    return Positioned(
      top: _fullscreen ? 62 : 10,
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: Center(
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
            decoration: BoxDecoration(
              color: Colors.black.withValues(alpha: 0.62),
              borderRadius: BorderRadius.circular(999),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.airplay_rounded,
                    size: 14, color: AgpColors.bahamut),
                const SizedBox(width: 6),
                Text(
                  name.isEmpty ? 'AirPlay' : 'AirPlay · $name',
                  style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w600),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// 投放的兩顆鍵: AirPlay (iOS, 一直都在) 跟 Chromecast (附近找得到裝置、
  /// 或是正連著的時候才出現 —— Google 的投放按鈕規範也是這樣).
  List<Widget> _castButtons({Color? foregroundColor}) {
    if (Device.tv) return const [];
    return [
      if (AirPlay.supported)
        Tooltip(
          message: 'AirPlay',
          child: SizedBox.square(
            dimension: kBarSlot,
            child: Center(
              child: AirPlayButton(
                size: 36,
                color: foregroundColor ?? Colors.white,
                activeColor: AgpColors.accent,
              ),
            ),
          ),
        ),
      if (_castSupported)
        ListenableBuilder(
          listenable: cast,
          builder: (context, _) {
            if (!cast.available ||
                (!cast.connected && cast.devices.isEmpty)) {
              return const SizedBox.shrink();
            }
            return _barButton(
              cast.connected
                  ? Icons.cast_connected_rounded
                  : Icons.cast_rounded,
              cast.connected ? '投放中：${cast.deviceName}' : '投放到電視',
              () => unawaited(_openCastSheet()),
              active: cast.connected,
              foregroundColor: foregroundColor,
            );
          },
        ),
    ];
  }

  Widget _errorOverlay() {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(22),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.error_outline, size: 30, color: AgpColors.accent),
            const SizedBox(height: 10),
            Text(
              _error,
              textAlign: TextAlign.center,
              style: const TextStyle(fontSize: 13, color: Colors.white),
            ),
            const SizedBox(height: 12),
            FilledButton.tonal(
              onPressed: () => unawaited(_boot()),
              child: const Text('重試'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _downloadBadge() {
    return Positioned(
      left: 12,
      top: 10,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.62),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // 靜態的圖示, 不是轉圈: 這個徽章邊看邊下載的時候整集都掛著, 一個
            // 一直在轉的東西等於整集每一個 vsync 都要把畫面重新合成一次
            const Icon(Icons.downloading_rounded,
                size: 13, color: Colors.white),
            const SizedBox(width: 6),
            Text(
              _downloading,
              style: const TextStyle(fontSize: 11.5, color: Colors.white),
            ),
          ],
        ),
      ),
    );
  }

  /// 已經開始播之後才中途緩衝時, 掛在畫面上方的速度.
  ///
  /// 這裡刻意沒有轉圈: 底下已經有一幀停住的畫面, 正中央再壓一個轉圈只是把它
  /// 擋掉. 量不到速度的時候 (離線檔、或剛卡住還沒收到位元組) 至少要說一句話,
  /// 畫面停住又什麼提示都沒有的話看起來就是當掉了.
  Widget _bufferSpeedBadge() {
    return Positioned(
      top: 62,
      left: 0,
      right: 0,
      child: IgnorePointer(
        child: Center(
          // 這個數字一秒跳好幾次, 不隔一層就會把整個播放區一起重新光柵化
          child: RepaintBoundary(
            child: ValueListenableBuilder<double>(
              valueListenable: _netSpeed,
              builder: (context, value, _) => Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.62),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  value > 0 ? '${formatBytes(value.round())}/s' : '緩衝中…',
                  style: const TextStyle(
                    fontSize: 12,
                    height: 1.2,
                    color: Colors.white,
                    fontWeight: FontWeight.w600,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _hudChip() {
    return Center(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(kRadiusSmall),
        ),
        child: Text(
          _hud.isNotEmpty ? _hud : _flash,
          style: const TextStyle(
            fontSize: 13.5,
            color: Colors.white,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }

  Widget _nextCard() {
    final next = _nextOffer!;
    final label = episodeLabel(next.episode);
    return Positioned(
      right: 14,
      bottom: 70,
      child: PlaybackCountdownCard(
        key: const ValueKey('next-episode-countdown'),
        actionKey: const ValueKey('play-next-episode'),
        cancelKey: const ValueKey('cancel-next-episode'),
        title: '即將播放下一集',
        detail: '$label · $_seriesName',
        action:
            _autoNext && _nextCountdown > 0 ? '立即播放 ($_nextCountdown)' : '立即播放',
        onAction: () => _playNextOffer(next),
        onCancel: _cancelNext,
      ),
    );
  }

  // ------------------------------------------------------------- 手勢層

  Widget _gestureLayer(Size size, {Widget? child}) {
    final levelGestures = !Device.tv &&
        prefs.playerLevelGestures(isTablet: Device.isTablet(context));
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggleControls,
      onDoubleTapDown: (details) => _doubleTapPosition = details.localPosition,
      onDoubleTap: () => _onDoubleTap(size),
      onLongPressStart: (_) => _onLongPressStart(),
      onLongPressEnd: (_) => _onLongPressEnd(),
      onLongPressCancel: _onLongPressEnd,
      onHorizontalDragStart: _onHorizontalStart,
      onHorizontalDragUpdate: (details) => _onHorizontalUpdate(details, size),
      onHorizontalDragEnd: _onHorizontalEnd,
      onVerticalDragStart:
          levelGestures ? (details) => _onVerticalStart(details, size) : null,
      onVerticalDragUpdate:
          levelGestures ? (details) => _onVerticalUpdate(details, size) : null,
      onVerticalDragEnd: levelGestures ? _onVerticalEnd : null,
      onVerticalDragCancel: !levelGestures
          ? null
          : () {
              _dragSide = '';
              setState(() => _hud = '');
            },
      onHorizontalDragCancel: () {
        // Losing the gesture to the timeline must not cancel its preview.
        if (_timelineDragging) return;
        _preview.cancel();
        setState(() {
          _scrubbing = false;
          _hud = '';
        });
      },
      child: child,
    );
  }

  // ------------------------------------------------------------- 控制列

  Widget _controls({bool mobileInline = false}) {
    return LayoutBuilder(
        builder: (context, constraints) => Stack(
              fit: StackFit.expand,
              children: [
                const IgnorePointer(
                    child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Color(0x99000000),
                        Color(0x00000000),
                        Color(0x00000000),
                        Color(0xB3000000),
                      ],
                      stops: [0, 0.28, 0.62, 1],
                    ),
                  ),
                )),
                if (!mobileInline &&
                    !_scrubbing &&
                    (_fullscreen || constraints.maxHeight >= 260))
                  Positioned(
                    left: 6,
                    right: 6,
                    top: 6,
                    child: SafeArea(
                      bottom: false,
                      child: Focus(
                          canRequestFocus: false,
                          skipTraversal: true,
                          onKeyEvent: _onTopToolsKey,
                          child: Row(
                            children: [
                              if (_fullscreen)
                                IconButton(
                                  focusNode: _backFocus,
                                  icon: const Icon(Icons.arrow_back_rounded,
                                      color: Colors.white),
                                  tooltip: '返回',
                                  // 箭頭就是「回上一頁」. 只離開全螢幕的話右下角
                                  // 那顆本來就在做這件事, 這裡再放一顆一樣的,
                                  // 從觀看紀錄點進來的人要按兩次才回得去.
                                  // 先收掉全螢幕再 pop, 免得上一頁閃一下橫的.
                                  onPressed: () async {
                                    // 電視一直都是全螢幕, 返回鍵又會先收控制列 ——
                                    // 這一顆是「真的要走」
                                    if (Device.tv) {
                                      Navigator.of(context).pop();
                                      return;
                                    }
                                    if (_fullscreen) {
                                      await _setFullscreen(false);
                                    }
                                    if (!mounted) return;
                                    await Navigator.of(context).maybePop();
                                  },
                                ),
                              Expanded(
                                child: Text(
                                  _fullscreen
                                      ? '$_seriesName · $_hereLabel'
                                      : '',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 14,
                                    color: Colors.white,
                                    fontWeight: FontWeight.w700,
                                  ),
                                ),
                              ),
                              ..._castButtons(),
                              _rateMenu(),
                              _qualityMenu(),
                              // 連過電視的人才擺出來, 沒有電視的人不必多一顆看不懂的鍵.
                              // 圖示不用投放的那一個: 那是 Chromecast 的
                              if (!Device.tv &&
                                  (state.tvRemote.connected ||
                                      state.tvRemote.saved.isNotEmpty))
                                _barButton(Icons.connected_tv_rounded, '在電視上播放',
                                    () => unawaited(_castToTv())),
                              _barButton(Icons.video_library_outlined, '選集',
                                  _openEpisodeSheet,
                                  focusNode: _episodesFocus),
                            ],
                          )),
                    ),
                  ),
                Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: _bottomBar(
                      mobileInline: mobileInline,
                      compact: constraints.maxWidth < 600 ||
                          (_fullscreen && constraints.maxHeight < 400),
                    )),
                if (_scrubbing && !_timelineEditing)
                  _previewOverlay(constraints, mobileInline: mobileInline),
              ],
            ));
  }

  Widget _rateMenu({bool onSurface = false}) => _topMenu<double>(
        label:
            '${_rate.toStringAsFixed(_rate == _rate.roundToDouble() ? 1 : 2)}x',
        current: _rate,
        choices: [for (final r in kPlaybackRates) PlayerChoice(r, '${r}x')],
        onPick: (r) => unawaited(_setRate(r)),
        focusNode: _rateFocus,
        menuTitle: '播放速度',
        onSurface: onSurface,
      );

  Widget _qualityMenu({bool onSurface = false}) =>
      ValueListenableBuilder<List<int>>(
        valueListenable: _qualities,
        builder: (context, options, _) => _topMenu<int>(
          label: '${_currentQuality}p',
          current: _currentQuality,
          choices: _qualityChoices(options).reversed.toList(),
          onOpen: _loadQualities,
          onPick: (r) => unawaited(_switchQuality(r)),
          focusNode: _qualityFocus,
          menuTitle: '畫質',
          refreshedChoices: () =>
              _qualityChoices(_qualities.value).reversed.toList(),
          onSurface: onSurface,
        ),
      );

  Widget _mobilePlayerTools() {
    final colors = Theme.of(context).colorScheme;
    return Material(
      key: const ValueKey('mobile-player-tools'),
      color: colors.surfaceContainerLow,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: Row(children: [
          Expanded(
              child: Row(children: [
            _rateMenu(onSurface: true),
            Flexible(child: _qualityMenu(onSurface: true)),
          ])),
          ..._castButtons(foregroundColor: colors.onSurfaceVariant),
          _barButton(
              _danmakuOn
                  ? Icons.chat_bubble_outline_rounded
                  : Icons.comments_disabled_outlined,
              _danmakuOn ? '關閉彈幕' : '開啟彈幕',
              () => unawaited(_setDanmaku(!_danmakuOn)),
              active: _danmakuOn,
              foregroundColor: colors.onSurfaceVariant),
          _barButton(Icons.settings_outlined, '設定', _openSettingsSheet,
              foregroundColor: colors.onSurfaceVariant),
          _barButton(Icons.fullscreen_rounded, '全螢幕',
              () => unawaited(_setFullscreen(true)),
              foregroundColor: colors.onSurface),
        ]),
      ),
    );
  }

  Widget _topMenu<T>(
      {required String label,
      required T current,
      required List<PlayerChoice<T>> choices,
      required ValueChanged<T> onPick,
      required FocusNode focusNode,
      required String menuTitle,
      List<PlayerChoice<T>> Function()? refreshedChoices,
      bool onSurface = false,
      Future<void> Function()? onOpen}) {
    if (Device.tv) {
      return AnimatedBuilder(
        animation: focusNode,
        builder: (context, _) => Material(
          color:
              focusNode.hasFocus ? const Color(0x5539C5BB) : Colors.transparent,
          shape: RoundedRectangleBorder(
              side: BorderSide(
                  width: 3,
                  color: focusNode.hasFocus
                      ? AgpColors.focusRing
                      : Colors.transparent)),
          child: InkWell(
            focusNode: focusNode,
            onTap: () => unawaited(_openTopMenu(
                menuTitle, current, choices, onPick, focusNode,
                onOpen: onOpen, refreshedChoices: refreshedChoices)),
            child: Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
                child: Text(label,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w800))),
          ),
        ),
      );
    }
    return PopupMenuButton<T>(
      tooltip: label,
      onOpened: () {
        _idleTimer?.cancel();
        unawaited(onOpen?.call());
      },
      onCanceled: _armIdle,
      onSelected: (value) {
        onPick(value);
        _armIdle();
      },
      initialValue: current,
      color: onSurface ? null : const Color(0xE6191919),
      position: PopupMenuPosition.under,
      itemBuilder: (_) => [
        for (final choice in choices)
          PopupMenuItem<T>(
              value: choice.value,
              child: Row(children: [
                Icon(Icons.circle,
                    size: 9,
                    color: choice.value == current
                        ? AgpColors.bahamut
                        : Colors.transparent),
                const SizedBox(width: 12),
                Text(choice.label,
                    style: TextStyle(color: onSurface ? null : Colors.white)),
              ])),
      ],
      child: Container(
          constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
          padding: EdgeInsets.symmetric(
              horizontal: onSurface ? 8 : 12, vertical: 14),
          child: Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: onSurface
                      ? Theme.of(context).colorScheme.onSurface
                      : Colors.white,
                  fontWeight: onSurface ? FontWeight.w600 : FontWeight.w800,
                  fontSize: onSurface ? 13 : 16))),
    );
  }

  Future<void> _openTopMenu<T>(String title, T current,
      List<PlayerChoice<T>> choices, ValueChanged<T> onPick, FocusNode focus,
      {Future<void> Function()? onOpen,
      List<PlayerChoice<T>> Function()? refreshedChoices}) async {
    _idleTimer?.cancel();
    setState(() => _settingsOpen = true);
    unawaited(onOpen?.call());
    final picked = await _choosePlayerOption(title, choices, current,
        refreshedChoices: refreshedChoices);
    if (!mounted) return;
    setState(() => _settingsOpen = false);
    if (picked != null) onPick(picked);
    _showControls();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _controlsVisible && !_settingsOpen) focus.requestFocus();
    });
  }

  Widget _playbackButtons({bool compact = false}) {
    return Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (node, event) {
          if (Device.tv &&
              event is! KeyUpEvent &&
              event.logicalKey == LogicalKeyboardKey.arrowUp) {
            _qualityFocus.requestFocus();
            _armIdle();
            return KeyEventResult.handled;
          }
          if (Device.tv &&
              event is! KeyUpEvent &&
              event.logicalKey == LogicalKeyboardKey.arrowDown) {
            _showControls();
            _timelineFocus.requestFocus();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _roundButton(
              Icons.replay_10_rounded,
              () => unawaited(_seekBy(-kSkipSeconds.toDouble())),
              tooltip: '倒退 10 秒',
              size: compact ? 38 : 48,
              hitSize: compact ? 56 : 72,
            ),
            _roundButton(
              Icons.forward_10_rounded,
              () => unawaited(_seekBy(kSkipSeconds.toDouble())),
              tooltip: '快轉 10 秒',
              size: compact ? 38 : 48,
              hitSize: compact ? 56 : 72,
            ),
            _roundButton(
              _showsPlaying
                  ? Icons.pause_circle_filled
                  : Icons.play_circle_fill,
              () => unawaited(_togglePlay()),
              tooltip: _showsPlaying ? '暫停' : '播放',
              size: compact ? 48 : 60,
              hitSize: compact ? 56 : 72,
              focusNode: _playFocus,
            ),
          ],
        ));
  }

  Widget _roundButton(IconData icon, VoidCallback onTap,
      {required String tooltip,
      double size = 26,
      double hitSize = 60,
      FocusNode? focusNode}) {
    return Tooltip(
        message: tooltip,
        child: Material(
          color: Colors.transparent,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            focusNode: focusNode,
            onTap: () {
              _showControls();
              onTap();
            },
            child: SizedBox(
                width: hitSize,
                height: hitSize,
                child: Icon(icon, size: size, color: Colors.white)),
          ),
        ));
  }

  Widget _previewOverlay(BoxConstraints constraints,
      {bool mobileInline = false}) {
    final inset = MediaQuery.paddingOf(context);
    final bottom =
        (mobileInline ? 36.0 : 84.0) + (_fullscreen ? inset.bottom : 0);
    final available = math.max(40.0, constraints.maxHeight - bottom - 36);
    final width = math.min(
        160.0, math.min(available * 16 / 9, constraints.maxWidth - 24));
    final ratio = _playableDuration > 0
        ? (_scrubValue / _playableDuration).clamp(0.0, 1.0)
        : 0.0;
    final left = (inset.left +
            24 +
            (constraints.maxWidth - inset.horizontal - 48) * ratio -
            width / 2)
        .clamp(12.0, math.max(12.0, constraints.maxWidth - width - 12));
    return Positioned(
      left: left.toDouble(),
      bottom: bottom,
      child: SeekPreviewCard(
        key: const ValueKey('seek-preview'),
        preview: _preview,
        seconds: _scrubValue,
        width: width,
        unavailable: _streaming && !_needsProxy && _scrubValue >= _streamReady,
      ),
    );
  }

  Widget _bottomBar({bool mobileInline = false, bool compact = false}) {
    return SafeArea(
      top: false,
      // An inline player never reaches the home indicator. Applying the
      // screen's bottom inset here leaves a second empty band under the icons.
      bottom: _fullscreen,
      left: _fullscreen,
      right: _fullscreen,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 0, 10, 4),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          IgnorePointer(
              ignoring: _scrubbing && !_timelineEditing,
              child: Opacity(
                  opacity: _scrubbing && !_timelineEditing ? 0 : 1,
                  child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Expanded(
                          child: ValueListenableBuilder<double>(
                            valueListenable: _clock,
                            builder: (context, position, _) => Padding(
                              padding:
                                  const EdgeInsets.only(left: 14, bottom: 8),
                              child: Text(
                                '${formatPlayerClock(_scrubbing ? _scrubValue : position)} / '
                                '${formatPlayerClock(_playableDuration)}',
                                maxLines: mobileInline ? 2 : 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                    fontSize: 12,
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600,
                                    fontFeatures: [
                                      FontFeature.tabularFigures()
                                    ]),
                              ),
                            ),
                          ),
                        ),
                        _playbackButtons(compact: compact),
                      ]))),
          _timeline(),
          if (!mobileInline)
            Focus(
                canRequestFocus: false,
                skipTraversal: true,
                onKeyEvent: _onFooterKey,
                child: Row(children: [
                  _barButton(Icons.skip_next_rounded, '下一集',
                      _neighbour(1) == null ? null : () => _goRelative(1)),
                  Expanded(
                      child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(_hereLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style:
                            const TextStyle(color: Colors.white, fontSize: 12)),
                  )),
                  _barButton(
                      _danmakuOn
                          ? Icons.chat_bubble_outline_rounded
                          : Icons.comments_disabled_outlined,
                      _danmakuOn ? '關閉彈幕' : '開啟彈幕',
                      () => unawaited(_setDanmaku(!_danmakuOn)),
                      active: _danmakuOn),
                  _barButton(Icons.settings_outlined, '設定', _openSettingsSheet),
                  if (prefs.pipEnabled && !_chromecasting)
                    _barButton(Icons.picture_in_picture_alt_rounded, '子母畫面',
                        () => unawaited(_enterPip())),
                  if (_fullscreen)
                    _barButton(Icons.fit_screen_outlined, '畫面比例', () {
                      final index =
                          kAspectModes.indexWhere((m) => m.value == _aspect);
                      unawaited(_setAspect(
                          kAspectModes[(index + 1) % kAspectModes.length]
                              .value));
                    }),
                  // 電視沒有不是全螢幕的版面
                  if (!Device.tv)
                    _barButton(
                        _fullscreen
                            ? Icons.fullscreen_exit_rounded
                            : Icons.fullscreen_rounded,
                        _fullscreen ? '離開全螢幕' : '全螢幕',
                        () => unawaited(_setFullscreen(!_fullscreen))),
                ])),
        ]),
      ),
    );
  }

  Widget _timeline() {
    final timeline = ValueListenableBuilder<double>(
      valueListenable: _clock,
      builder: (context, position, _) {
        final shown = _scrubbing ? _scrubValue : position;
        final playable = _playableDuration;
        final max = playable > 0 ? playable : 1.0;
        final secondary = _streaming && !_needsProxy
            ? _seekableDuration.clamp(0.0, max)
            : _bufferedSeconds().clamp(0.0, max);
        final enabled = playable > 0 && _canSeek;
        return SizedBox(
          height: 32,
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
              overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
              activeTrackColor: AgpColors.bahamut,
              inactiveTrackColor: const Color(0x4DFFFFFF),
              secondaryActiveTrackColor: const Color(0x80FFFFFF),
              thumbColor: AgpColors.bahamut,
              showValueIndicator: ShowValueIndicator.never,
            ),
            child: Slider(
              key: const ValueKey('player-timeline'),
              // 預設只能拖: 點一下不動. 設定裡開了「輕點進度條跳轉」才點哪跳哪.
              allowedInteraction: prefs.playerTapSeek
                  ? SliderInteraction.tapAndSlide
                  : SliderInteraction.slideOnly,
              value: shown.clamp(0.0, max),
              max: max,
              secondaryTrackValue: secondary,
              semanticFormatterCallback: formatPlayerClock,
              onChangeStart: !enabled
                  ? null
                  : (value) {
                      _showControls();
                      _timelineDragStart = shown.clamp(0.0, max);
                      _timelineDragging = true;
                      setState(() {
                        _scrubbing = true;
                        _scrubValue = value;
                      });
                      _requestPreview(value);
                    },
              onChanged: !enabled
                  ? null
                  : (value) {
                      setState(() => _scrubValue = value);
                      _requestPreview(value);
                    },
              onChangeEnd: !enabled
                  ? null
                  : (value) {
                      _timelineDragging = false;
                      setState(() => _scrubbing = false);
                      _preview.cancel();
                      // slideOnly still reports a tap at the current value.
                      // Avoid restarting playback when no dragging occurred.
                      // Slider 回報的值經過一次比例換算, 可能跟起點差一點浮點
                      // 誤差, 所以用容差比, 不用 !=.
                      if ((value - _timelineDragStart).abs() > 1e-6) {
                        unawaited(_seekTo(value));
                      }
                      _armIdle();
                    },
            ),
          ),
        );
      },
    );
    if (!Device.tv) return timeline;
    // Material Slider 的預設快捷鍵會把「上」當加進度. 電視另設導覽節點,
    // 只有按 OK 進入調整後才接受左右, 也不在每次按鍵時抽取影片縮圖.
    return Focus(
      focusNode: _timelineFocus,
      onKeyEvent: _onTimelineKey,
      onFocusChange: (focused) {
        if (!focused) _finishTimelineEdit(focusPlay: false);
      },
      child: ListenableBuilder(
        listenable: _timelineFocus,
        child: ExcludeFocus(child: timeline),
        builder: (context, child) => Semantics(
          label: '播放進度',
          hint: _timelineEditing ? '左右調整, OK 確認, 返回取消' : '按 OK 調整進度',
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(6),
                border: Border.all(
                  color: _timelineFocus.hasFocus
                      ? AgpColors.accent
                      : Colors.transparent,
                  width: 2,
                ),
              ),
              child: child,
            ),
            if (_timelineFocus.hasFocus)
              Text(_timelineEditing ? '左右調整 · OK 確認 · 返回取消' : '按 OK 調整進度',
                  style: const TextStyle(fontSize: 12, color: Colors.white)),
          ]),
        ),
      ),
    );
  }

  /// 控制列一顆鍵佔多寬. 動畫瘋的圖示看起來大約 24, 一格 48 —— 圖示照抄,
  /// 但格子不再往下縮: 48 是點得到的下限, 再小就開始按錯隔壁那顆.
  static const double kBarIcon = 24;
  static const double kBarSlot = 48;

  Widget _barButton(IconData icon, String tooltip, VoidCallback? onTap,
      {bool active = false, Color? foregroundColor, FocusNode? focusNode}) {
    return IconButton(
      focusNode: focusNode,
      tooltip: tooltip,
      iconSize: kBarIcon,
      constraints:
          const BoxConstraints.tightFor(width: kBarSlot, height: kBarSlot),
      padding: const EdgeInsets.all(12),
      visualDensity: VisualDensity.standard,
      color: active ? AgpColors.accent : foregroundColor ?? Colors.white,
      icon: icon == Icons.comments_disabled_outlined
          ? const Stack(alignment: Alignment.center, children: [
              Icon(Icons.chat_bubble_outline_rounded),
              Padding(
                  padding: EdgeInsets.only(bottom: 3),
                  child: Icon(Icons.close_rounded, size: 13)),
            ])
          : Icon(icon),
      onPressed: onTap == null
          ? null
          : () {
              _showControls();
              onTap();
            },
    );
  }

  /// 現在跟伺服器之間有多快. 只有走本機快取那條路才量得到 —— 那時候每個
  /// byte 都是我們自己轉手的. 離線檔跟 HLS 一律回 0, 畫面上就不顯示.
  void _sampleSpeed() {
    final cache = state.videoCache;
    final raw = cache == null ? 0.0 : cache.bytesPerSecond;
    // 一秒不到 1 KB 就是沒在動 —— 顯示「緩衝中…」, 不要掛一個「1 B/s」
    final speed = raw < 1024 ? 0.0 : raw;
    final shown = _netSpeed.value;
    // 差得夠多才更新, 不然數字看起來在抖. 但掉到零一定要跟上: 以前要差
    // 16 KB/s 才換, 斷流的時候畫面就一直掛著斷流前最後那個數字.
    if (speed == 0 ? shown != 0 : (speed - shown).abs() > shown * 0.08) {
      _netSpeed.value = speed;
    }
  }

  /// 這一條是不是經過本機快取 —— 是的話, 有沒有資料在流是量得到的.
  bool get _speedMeasured =>
      _controller?.dataSource.startsWith('http://127.0.0.1:') ?? false;

  /// 卡在緩衝出不來的時候自己救.
  ///
  /// 「1 B/s 然後就永遠卡住, 只能把 app 關掉重開」: 那是原生播放器等的那條
  /// 連線已經死了, 它自己不會放棄. 這裡照著使用者當時會做的事做 —— 先原地
  /// 重新要一次 (跳到同一個位置, 播放器會丟掉手上那條連線), 還不行就把播放器
  /// 整個重開 (磁碟上的快取還在, 所以很快).
  ///
  /// 只有「完全沒有資料進來」才算卡: 線路慢但一直有東西在流的時候, 出手只會
  /// 把已經在路上的那一段丟掉, 更慢.
  void _watchStall() {
    final controller = _controller;
    // 沒在等緩衝 (播得動、或是使用者自己按了暫停): 這一回合結束
    if (!_showsPlaying ||
        (controller != null &&
            controller.value.isInitialized &&
            controller.value.isPlaying &&
            !controller.value.isBuffering)) {
      _stallQuietTicks = 0;
      _stallStage = 0;
      return;
    }
    // 正在跳轉 / 換片源 / 在背景: 先不算, 也不歸零 —— 自己出手的那一次跳轉
    // 就會走到這裡, 歸零的話永遠等不到下一步
    if (controller == null ||
        !controller.value.isInitialized ||
        !_buffering ||
        _pendingSeek != null ||
        _scrubbing ||
        _background) {
      return;
    }
    // 邊看邊下載追到了下載的邊緣: 那是在等伺服器, 不是卡住
    if (_streaming && !_needsProxy && _streamReady - _clock.value < 6) {
      _stallQuietTicks = 0;
      return;
    }
    final measured = _speedMeasured;
    if (measured && _netSpeed.value > 0) {
      _stallQuietTicks = 0;
      return;
    }
    _stallQuietTicks++;
    // 量不到速度的那幾條 (直連、邊看邊下載) 分不出「慢」跟「死」, 多等一點
    final quiet = _stallQuietTicks * _kMonitorEvery.inMilliseconds;
    final nudgeAfter = measured ? 10000 : 30000;
    final reopenAfter = measured ? 25000 : 60000;
    if (_stallStage == 0 && quiet >= nudgeAfter) {
      _stallStage = 1;
      _flashMessage('連線卡住了，正在重新連線…');
      unawaited(_seekTo(_positionNow(), resume: true));
    } else if (_stallStage >= 1 &&
        _stallStage <= 3 &&
        quiet >= reopenAfter + (_stallStage - 1) * 60000) {
      _stallStage++;
      _flashMessage('播放器卡住了，正在重新開啟…');
      unawaited(_openSource(seekTo: _positionNow(), autoplay: true));
    }
  }

  /// 播到一半原生播放器自己報錯 (連線斷了、本機快取那台被系統收掉了):
  /// 從同一個位置重開. 以前這時候畫面就停在最後一幀, 什麼提示都沒有.
  void _recoverFromError(VideoPlayerValue value, {double? at, bool? resume}) {
    // 在背景時出的錯, 回到前景那一步 (didChangeAppLifecycleState) 會處理;
    // 跳轉中出的錯, 跳轉那邊失敗收尾時會帶著目標位置再叫一次
    if (_recovering ||
        _background ||
        _pendingSeek != null ||
        _error.isNotEmpty) {
      return;
    }
    final position = at ?? _positionNow();
    final play = resume ?? _showsPlaying;
    final now = DateTime.now().millisecondsSinceEpoch;
    // 一開就壞的片源不能無限重開: 一分鐘內第三次就停下來, 讓使用者看到原因
    if (now - _lastErrorAt > 60000) _errorRetries = 0;
    _lastErrorAt = now;
    if (_errorRetries >= 2) {
      setState(() => _error = '播放中斷: ${value.errorDescription ?? '未知錯誤'}');
      return;
    }
    _errorRetries++;
    _recovering = true;
    _flashMessage('播放中斷，正在重新連線…');
    unawaited(_openSource(seekTo: position, autoplay: play)
        .whenComplete(() => _recovering = false));
  }

  double _bufferedSeconds() {
    final controller = _controller;
    if (controller == null || !controller.value.isInitialized) return 0;
    final ranges = controller.value.buffered;
    if (ranges.isEmpty) return 0;
    return ranges.last.end.inMilliseconds / 1000.0;
  }

  // ------------------------------------------------------------- 頁面內容

  Widget _mobilePageBody() {
    final colors = Theme.of(context).colorScheme;
    final total = _orderedEpisodes().length;
    return Material(
      color: colors.surfaceContainerLow,
      child: DefaultTabController(
        length: 2,
        initialIndex: _mobileInfoSelected ? 1 : 0,
        child: Column(children: [
          DecoratedBox(
            decoration: BoxDecoration(
                border:
                    Border(bottom: BorderSide(color: colors.outlineVariant))),
            child: Row(children: [
              Expanded(
                child: TabBar(
                  isScrollable: true,
                  tabAlignment: TabAlignment.start,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  labelPadding: const EdgeInsets.symmetric(horizontal: 16),
                  indicatorSize: TabBarIndicatorSize.label,
                  indicatorWeight: 3,
                  dividerColor: Colors.transparent,
                  labelColor: AgpColors.bahamut,
                  unselectedLabelColor: colors.onSurfaceVariant,
                  labelStyle: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w700),
                  onTap: (index) =>
                      setState(() => _mobileInfoSelected = index == 1),
                  tabs: const [Tab(text: '選集'), Tab(text: '簡介')],
                ),
              ),
              if (total > 0)
                Text('$total 集',
                    style: TextStyle(
                        fontSize: 12, color: colors.onSurfaceVariant)),
              IconButton(
                tooltip: '下一集',
                icon: const Icon(Icons.skip_next_rounded),
                onPressed: _neighbour(1) == null ? null : () => _goRelative(1),
              ),
            ]),
          ),
          Expanded(
            child: ListView(
              key: ValueKey(
                  _mobileInfoSelected ? 'mobile-info' : 'mobile-episodes'),
              padding: EdgeInsets.only(
                  top: _mobileInfoSelected ? 0 : 12,
                  bottom: 24 + MediaQuery.paddingOf(context).bottom),
              children: [
                if (_mobileInfoSelected)
                  _infoCard(flush: true, expanded: true)
                else
                  _episodeSection(showHeading: false),
              ],
            ),
          ),
        ]),
      ),
    );
  }

  Widget _pageBody({bool includeInfo = true}) {
    return ListView(
      padding: const EdgeInsets.only(bottom: 30),
      children: [
        _episodeSection(),
        if (includeInfo) _infoCard(),
      ],
    );
  }

  Widget _episodeSection({bool showHeading = true}) {
    final info = _series;
    final groups = info != null && info.groups.isNotEmpty
        ? info.groups
        : [SeriesGroup(name: '', episodes: _orderedEpisodes())];
    final total = groups.fold<int>(0, (sum, g) => sum + g.episodes.length);
    if (total == 0) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (showHeading)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
            child: Row(children: [
              const Text('選集',
                  style: TextStyle(
                      fontSize: 14, height: 1.4, fontWeight: FontWeight.w700)),
              const SizedBox(width: 8),
              Text('$total 集',
                  style: TextStyle(
                      fontSize: 12,
                      color: Theme.of(context).colorScheme.onSurfaceVariant)),
            ]),
          ),
        for (final group in groups) ...[
          if (group.name.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 2),
              child: Text(
                group.name,
                style: TextStyle(
                  fontSize: 12.5,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
          _episodeGrid(group.episodes),
        ],
      ],
    );
  }

  /// 選集. 動畫瘋是一格一格等寬的方塊, 不是隨字寬長短不一的膠囊 —— 每一格
  /// 一樣大, 眼睛掃得快, 手指也按得準. 每列幾格跟著寬度走: 手機五格, 平板
  /// 到九格, 跟站上一樣.
  Widget _episodeGrid(List<SeriesEpisode> episodes,
      {VoidCallback Function(SeriesEpisode)? onTap,
      EdgeInsets padding = const EdgeInsets.fromLTRB(14, 4, 14, 8)}) {
    return Padding(
      padding: padding,
      child: LayoutBuilder(builder: (context, constraints) {
        const gap = 8.0;
        // 動畫瘋一格大約 72-76pt 寬, 平板上剛好排九格. 150 那個除數排出來
        // 只有五六格, 每一格寬得像按鈕而不是集數.
        final preferred = (constraints.maxWidth / 82).round().clamp(5, 10);
        final maxFit =
            ((constraints.maxWidth + gap) / (48 + gap)).floor().clamp(1, 10);
        final columns = math.min(preferred, maxFit);
        final cell = (constraints.maxWidth - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (final episode in episodes)
              SizedBox(
                width: cell,
                child: _episodeChip(episode, onTap: onTap?.call(episode)),
              ),
          ],
        );
      }),
    );
  }

  Widget _episodeChip(SeriesEpisode episode, {VoidCallback? onTap}) {
    final colors = Theme.of(context).colorScheme;
    final here = episode.videoSn == _sn;
    final downloaded = store.isDownloaded(episode.videoSn);
    final remote = !episode.local && !downloaded;
    final label =
        episode.episode.trim().isEmpty ? '單集' : episode.episode.trim();

    // 集數維持置中 —— 動畫瘋的格子裡只有數字. 有沒有離線檔、在不在伺服器上
    // 改用右上角一顆小點表示, 資訊還在, 但不會把數字擠歪.
    final marker = here
        ? null
        : (downloaded
            ? AgpColors.bahamut
            : (remote ? null : colors.onSurfaceVariant));

    return Tooltip(
      key: ValueKey('episode-${episode.videoSn}'),
      message:
          remote ? '尚未下載，點一下邊看邊下載' : (downloaded ? '已下載到這支手機' : '從伺服器片庫播放'),
      child: Material(
        // 動畫瘋那排是實心色塊, 沒有框線. 只有「還沒下載」那些描一圈, 用來
        // 跟手上就有的分開 —— 站上不必分是因為它每一集都在.
        color: here
            ? AgpColors.bahamut
            : (remote ? Colors.transparent : colors.surfaceContainerHighest),
        borderRadius: BorderRadius.circular(4),
        child: InkWell(
          borderRadius: BorderRadius.circular(4),
          onTap: here ? null : (onTap ?? () => unawaited(_switchTo(episode))),
          child: Container(
            // 44 是點得準的下限, 跟動畫瘋那排方塊差不多高
            constraints: const BoxConstraints(minWidth: 48, minHeight: 44),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              border: remote
                  ? Border.all(color: Theme.of(context).dividerColor)
                  : null,
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.2,
                    fontWeight: here ? FontWeight.w800 : FontWeight.w600,
                    color: here
                        ? Colors.white
                        : (remote ? colors.onSurfaceVariant : colors.onSurface),
                  ),
                ),
                if (marker != null)
                  Positioned(
                    top: 0,
                    right: 0,
                    child: Icon(Icons.circle, size: 5, color: marker),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// [flush] = 平板右欄那一版: 沒有外邊界、沒有圓角、沒有框線, 直接鋪滿整條.
  Widget _infoCard({bool flush = false, bool expanded = false}) {
    final info = _series;
    final video = _video;
    final rows = <MapEntry<String, String>>[];

    void add(String key, String value) {
      if (value.trim().isEmpty) return;
      rows.add(MapEntry(key, value.trim()));
    }

    if (info != null) {
      add('首播', info.seasonStart);
      add('導演', info.director);
      add('代理商', info.publisher);
      if (info.score > 0) add('評分', info.score.toString());
      add('人氣', formatCount(info.popular));
      if (info.totalEpisode.isNotEmpty) {
        add('集數', '${info.totalEpisode} 集，目前為 $_hereLabel');
      }
    }
    if (video != null) {
      if (video.resolution > 0) add('畫質', '${video.resolution}P');
      add('彈幕', video.danmu ? '支援' : '此集無彈幕檔');
      final added = video.addedAt;
      if (added != null) {
        add('最後更新', '${dayLabel(added)} ${clockOf(added)}');
      }
      add('來源', video.source.isNotEmpty ? video.source : '本機片庫');
      if (video.path.isNotEmpty) {
        add('檔案', video.path.split(RegExp(r'[\\/]')).last);
      }
    }
    final entry = store.entryFor(_sn);
    if (entry != null && entry.status == DownloadStatus.done) {
      add('離線', '已下載到這支手機');
    }

    final synopsis = info?.content.trim() ?? '';
    final tags = info?.tags ?? const <String>[];
    final colors = Theme.of(context).colorScheme;

    return Padding(
      padding:
          flush ? EdgeInsets.zero : const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Container(
        key: const ValueKey('series-info'),
        padding: flush
            ? const EdgeInsets.fromLTRB(16, 16, 16, 24)
            : const EdgeInsets.fromLTRB(14, 13, 14, 13),
        decoration: flush
            ? null
            : BoxDecoration(
                color: Theme.of(context).cardTheme.color,
                borderRadius: BorderRadius.circular(kRadius),
                border: Border.all(color: Theme.of(context).dividerColor),
              ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text('作品資料',
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
            if (rows.isNotEmpty) ...[
              const SizedBox(height: 18),
              for (final row in expanded || _infoExpanded ? rows : rows.take(4))
                Padding(
                  padding: const EdgeInsets.only(bottom: 10),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: 74,
                        child: Text(
                          row.key,
                          style: TextStyle(
                              fontSize: 12.3,
                              color: Theme.of(context)
                                  .colorScheme
                                  .onSurfaceVariant),
                        ),
                      ),
                      Expanded(
                        child: Text(
                          row.value,
                          style: const TextStyle(fontSize: 13),
                        ),
                      ),
                    ],
                  ),
                ),
            ],
            if (tags.isNotEmpty) ...[
              const Divider(),
              const SizedBox(height: 12),
              Wrap(spacing: 6, runSpacing: 6, children: [
                for (final tag in tags)
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                    decoration: BoxDecoration(
                        color: colors.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(3)),
                    child: Text(tag,
                        style: TextStyle(
                            fontSize: 12, color: colors.onSurfaceVariant)),
                  ),
              ]),
            ],
            if ((expanded || _infoExpanded) && synopsis.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(synopsis,
                  key: const ValueKey('series-synopsis'),
                  style: TextStyle(
                      fontSize: 13,
                      height: 1.65,
                      color: colors.onSurfaceVariant)),
            ],
            if (!expanded && (rows.length > 4 || synopsis.isNotEmpty)) ...[
              const SizedBox(height: 14),
              SizedBox(
                  width: double.infinity,
                  child: TextButton(
                    onPressed: () =>
                        setState(() => _infoExpanded = !_infoExpanded),
                    style: TextButton.styleFrom(
                      backgroundColor: colors.surfaceContainerHighest,
                      foregroundColor: colors.onSurfaceVariant,
                      minimumSize: const Size(48, 44),
                      shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(4)),
                    ),
                    child: Text(_infoExpanded ? '收合資訊' : '查看更多'),
                  )),
            ],
          ],
        ),
      ),
    );
  }

  // ------------------------------------------------------------- 各種 sheet

  void _openEpisodeSheet() {
    final info = _series;
    final groups = info != null && info.groups.isNotEmpty
        ? info.groups
        : [SeriesGroup(name: '', episodes: _orderedEpisodes())];
    if (Device.tv) {
      final choices = [
        for (final group in groups)
          for (final episode in group.episodes)
            PlayerChoice(
                episode,
                '${group.name.isEmpty ? '' : '${group.name} · '}'
                '${episodeLabel(episode.episode)}')
      ];
      if (choices.isEmpty) return;
      unawaited(_openTopMenu('選集', _currentEpisode ?? choices.first.value,
          choices, (episode) => unawaited(_switchTo(episode)), _episodesFocus));
      return;
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      sheetAnimationStyle: Device.tv ? AnimationStyle.noAnimation : null,
      builder: (sheetContext) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.55,
        maxChildSize: 0.9,
        builder: (context, scrollController) => Column(
          children: [
            const _SheetTitle('選集'),
            Expanded(
              child: ListView(
                controller: scrollController,
                padding: const EdgeInsets.fromLTRB(14, 0, 14, 22),
                children: [
                  for (final group in groups) ...[
                    if (group.name.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(2, 8, 2, 6),
                        child: Text(
                          group.name,
                          style: TextStyle(
                            fontSize: 12.5,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    _episodeGrid(
                      group.episodes,
                      // ListView 已經留過左右, 這裡只補上下
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      onTap: (episode) => () {
                        Navigator.of(sheetContext).pop();
                        unawaited(_switchTo(episode));
                      },
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _openSettingsSheet() {
    _finishTimelineEdit(focusPlay: false);
    _idleTimer?.cancel();
    if (Device.tv) setState(() => _settingsOpen = true);
    unawaited(_loadQualities());
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      requestFocus: true,
      sheetAnimationStyle: Device.tv ? AnimationStyle.noAnimation : null,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) {
          void refresh(VoidCallback action) {
            action();
            setSheetState(() {});
          }

          return TvSettingsList(
              child: SafeArea(
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const _SheetTitle('播放設定'),
                  _pickerTile<double>(
                    '播放速度',
                    _rate == 1 ? '正常' : '$_rate×',
                    kPlaybackRates
                        .map((r) => PlayerChoice(r, r == 1 ? '正常' : '$r×'))
                        .toList(),
                    _rate,
                    (value) => refresh(() => unawaited(_setRate(value))),
                    autofocus: true,
                  ),
                  // 清單是開這張選單時才去問的, 用 ValueNotifier 而不是頁面的
                  // setState —— StatefulBuilder 在另一棵樹上, 頁面重建帶不動它
                  ValueListenableBuilder<List<int>>(
                    valueListenable: _qualities,
                    builder: (context, options, _) => _pickerTile<int>(
                      '畫質',
                      _currentQuality > 0 ? '${_currentQuality}P' : '自動',
                      _qualityChoices(options),
                      _currentQuality,
                      (value) =>
                          refresh(() => unawaited(_switchQuality(value))),
                      note: state.offline
                          ? '離線中，只能播手機裡的那一份。'
                          : (options.isEmpty ? '正在問伺服器這一集還有哪些畫質…' : ''),
                    ),
                  ),
                  _settingsSwitch(
                    title: '彈幕',
                    subtitle: _danmaku.isEmpty
                        ? const Text('這一集沒有彈幕檔，開啟後畫面不會有變化。',
                            style: TextStyle(fontSize: 11.5))
                        : null,
                    value: _danmakuOn,
                    onChanged: (value) =>
                        refresh(() => unawaited(_setDanmaku(value))),
                  ),
                  _pickerTile<String>(
                    '跳過片頭',
                    switch (prefs.openingSkipMode) {
                      'danmaku-first' => '彈幕優先',
                      'aniskip-only' => '只用 AniSkip',
                      'danmaku-only' => '只用彈幕',
                      'off' => '關閉',
                      _ => '片頭資料庫優先',
                    },
                    const [
                      PlayerChoice('aniskip-first', '片頭資料庫優先'),
                      PlayerChoice('danmaku-first', '彈幕優先'),
                      PlayerChoice('aniskip-only', '只用 AniSkip'),
                      PlayerChoice('danmaku-only', '只用彈幕'),
                      PlayerChoice('off', '關閉'),
                    ],
                    prefs.openingSkipMode,
                    (value) => refresh(() {
                      unawaited(state
                          .savePref(() => prefs.setOpeningSkipMode(value))
                          .then((_) => _loadOpeningSkip()));
                    }),
                  ),
                  if (prefs.pipEnabled)
                    _settingsTile(
                      leading: const Icon(Icons.picture_in_picture_alt_rounded),
                      title: '開啟子母畫面',
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        unawaited(_enterPip());
                      },
                    ),
                  _pickerTile<int>(
                    '彈幕透明度',
                    '$_danmakuOpacity%',
                    kDanmakuOpacities
                        .map((o) => PlayerChoice(o, '$o%'))
                        .toList(),
                    _danmakuOpacity,
                    (value) => refresh(() {
                      setState(() => _danmakuOpacity = value);
                      unawaited(
                          state.savePref(() => prefs.setDanmakuOpacity(value)));
                    }),
                  ),
                  _pickerTile<double>(
                    '彈幕顯示區域',
                    kDanmakuAreas
                        .firstWhere((a) => a.value == _danmakuArea,
                            orElse: () => kDanmakuAreas.first)
                        .label,
                    kDanmakuAreas,
                    _danmakuArea,
                    (value) => refresh(() {
                      setState(() => _danmakuArea = value);
                      unawaited(
                          state.savePref(() => prefs.setDanmakuArea(value)));
                    }),
                  ),
                  _pickerTile<double>(
                    '彈幕字級',
                    kDanmakuScales
                        .firstWhere((s) => s.value == _danmakuScale,
                            orElse: () => kDanmakuScales[1])
                        .label,
                    kDanmakuScales,
                    _danmakuScale,
                    (value) => refresh(() {
                      setState(() => _danmakuScale = value);
                      unawaited(
                          state.savePref(() => prefs.setDanmakuScale(value)));
                    }),
                  ),
                  _pickerTile<double>(
                    '彈幕速度',
                    kDanmakuSpeeds
                        .firstWhere((s) => s.value == _danmakuSpeed,
                            orElse: () => kDanmakuSpeeds[1])
                        .label,
                    kDanmakuSpeeds,
                    _danmakuSpeed,
                    (value) => refresh(() {
                      setState(() => _danmakuSpeed = value);
                      unawaited(
                          state.savePref(() => prefs.setDanmakuSpeed(value)));
                    }),
                  ),
                  if (_fullscreen)
                    _pickerTile<String>(
                      '畫面比例',
                      kAspectModes
                          .firstWhere((m) => m.value == _aspect,
                              orElse: () => kAspectModes.first)
                          .label,
                      kAspectModes,
                      _aspect,
                      (value) => refresh(() => unawaited(_setAspect(value))),
                    ),
                  _pickerTile<int>(
                    '畫面亮度',
                    '${(_brightness * 100).round()}%',
                    kBrightnessLevels
                        .map((b) => PlayerChoice(b, '$b%'))
                        .toList(),
                    (_brightness * 100).round(),
                    (value) =>
                        refresh(() => unawaited(_setBrightness(value / 100))),
                    note: '調整這次播放的螢幕亮度，離開播放器後恢復系統設定。',
                  ),
                  _settingsSwitch(
                    title: '自動播放下一集',
                    value: _autoNext,
                    onChanged: (value) => refresh(() {
                      setState(() => _autoNext = value);
                      _nextTimer?.cancel();
                      final next = _nextOffer;
                      if (value && next != null) {
                        _offerNext(next, fromEnding: _nextFromEnding);
                      }
                      unawaited(state.savePref(() => prefs.setAutoNext(value)));
                    }),
                  ),
                  if (!Device.tv)
                    _settingsSwitch(
                      title: '上下滑動調整亮度與音量',
                      subtitle: const Text('左側調整亮度，右側調整音量。手機預設關閉，平板預設開啟。'),
                      value: prefs.playerLevelGestures(
                          isTablet: Device.isTablet(context)),
                      onChanged: (value) => refresh(() {
                        setState(() {
                          _dragSide = '';
                          _hud = '';
                        });
                        unawaited(state.savePref(
                            () => prefs.setPlayerLevelGestures(value)));
                      }),
                    ),
                  if (!Device.tv)
                    _settingsSwitch(
                      title: '輕點進度條跳轉',
                      subtitle: const Text('開啟後點進度條上的位置會直接跳過去。預設關閉，只能拖曳調整。'),
                      value: prefs.playerTapSeek,
                      onChanged: (value) => refresh(() {
                        setState(() {});
                        unawaited(state
                            .savePref(() => prefs.setPlayerTapSeek(value)));
                      }),
                    ),
                  _settingsTile(
                    title: '手勢說明',
                    trailing: const Icon(Icons.chevron_right_rounded, size: 20),
                    onTap: () {
                      Navigator.of(sheetContext).pop();
                      _openGestureSheet();
                    },
                  ),
                  const SizedBox(height: 10),
                ],
              ),
            ),
          ));
        },
      ),
    ).whenComplete(() {
      if (!mounted) return;
      if (_settingsOpen) {
        setState(() => _settingsOpen = false);
        if (ModalRoute.of(context)?.isCurrent ?? false) _focusPlay();
      } else {
        _armIdle();
      }
    });
  }

  Widget _pickerTile<T>(
    String title,
    String value,
    List<PlayerChoice<T>> choices,
    T current,
    void Function(T value) onPick, {
    String note = '',
    bool autofocus = false,
  }) {
    return _settingsTile(
      title: title,
      autofocus: autofocus,
      subtitle: note.isEmpty ? value : '$value · $note',
      trailing: const Icon(Icons.chevron_right_rounded, size: 20),
      onTap: () async {
        final picked = await _choosePlayerOption(title, choices, current);
        if (picked != null && mounted) onPick(picked);
      },
    );
  }

  Future<T?> _choosePlayerOption<T>(
          String title, List<PlayerChoice<T>> choices, T current,
          {List<PlayerChoice<T>> Function()? refreshedChoices}) =>
      showModalBottomSheet<T>(
        context: context,
        requestFocus: true,
        sheetAnimationStyle: Device.tv ? AnimationStyle.noAnimation : null,
        builder: (sheetContext) {
          Widget options(List<PlayerChoice<T>> choices) => TvSettingsList(
                child: SafeArea(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        _SheetTitle(title),
                        for (final choice in choices)
                          _settingsTile(
                            focusLabel:
                                '$title-${choice.value is SeriesEpisode ? (choice.value as SeriesEpisode).videoSn : choice.value}',
                            autofocus: choice.value == current ||
                                (!choices.any((c) => c.value == current) &&
                                    choice == choices.first),
                            title: choice.label,
                            trailing: choice.value == current
                                ? const Icon(Icons.check_rounded,
                                    size: 18, color: AgpColors.accent)
                                : null,
                            onTap: () =>
                                Navigator.of(sheetContext).pop(choice.value),
                          ),
                        const SizedBox(height: 8),
                      ],
                    ),
                  ),
                ),
              );
          return refreshedChoices == null
              ? options(choices)
              : ValueListenableBuilder<List<int>>(
                  valueListenable: _qualities,
                  builder: (context, value, child) =>
                      options(refreshedChoices()));
        },
      );

  Widget _settingsTile({
    required String title,
    required VoidCallback onTap,
    String? subtitle,
    String? focusLabel,
    Widget? leading,
    Widget? trailing,
    bool autofocus = false,
  }) =>
      TvSettingsTile(
        key: ValueKey(focusLabel ?? title),
        label: focusLabel ?? title,
        autofocus: autofocus,
        onActivate: onTap,
        child: ListTile(
          dense: true,
          title: Text(title),
          subtitle: subtitle == null ? null : Text(subtitle),
          leading: leading,
          trailing: trailing,
          onTap: onTap,
        ),
      );

  Widget _settingsSwitch({
    required String title,
    required bool value,
    required ValueChanged<bool> onChanged,
    Widget? subtitle,
  }) =>
      TvSettingsTile(
        key: ValueKey(title),
        label: title,
        onActivate: () => onChanged(!value),
        child: SwitchListTile(
          dense: true,
          title: Text(title),
          subtitle: subtitle,
          value: value,
          onChanged: onChanged,
        ),
      );

  void _openGestureSheet() {
    showModalBottomSheet<void>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const _SheetTitle('手勢說明'),
            for (final row in kGestureHelp)
              Padding(
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 7),
                child: Row(
                  children: [
                    SizedBox(
                      width: 110,
                      child: Text(
                        row[0],
                        style: const TextStyle(
                            fontSize: 12.5, fontWeight: FontWeight.w700),
                      ),
                    ),
                    Expanded(
                      child: Text(
                        row[1],
                        style: TextStyle(
                            fontSize: 12.5,
                            color:
                                Theme.of(context).colorScheme.onSurfaceVariant),
                      ),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }
}

class _SheetTitle extends StatelessWidget {
  const _SheetTitle(this.title);

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
      child: Align(
        alignment: Alignment.centerLeft,
        child: Text(
          title,
          style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800),
        ),
      ),
    );
  }
}
