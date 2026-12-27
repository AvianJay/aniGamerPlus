part of 'watch_page.dart';

// 電視上蓋在影片上面的那一整層: 控制列、右側面板、提示卡、各種狀態.
//
// 手機版的做法是「每顆按鈕自己拿焦點, 方向鍵在按鈕之間走」. 原封不動搬到電視
// 上的結果是: 控制列一收起來焦點就得搬家, 選單一關要記得還回去, 進度條要先按
// 確認鍵才肯動, 選單還是手機那種從底下蓋上來的面板. 每一個都是補丁.
//
// 這裡整頁只有一個焦點節點, 遙控器的每一下都先到 [_TvChromeState._onKey], 由它
// 照「游標現在在哪」決定要做什麼. 畫面上那些按鈕、清單都只是照著游標畫出來的,
// 沒有一個會自己拿焦點 —— 所以畫面怎麼重建都不會掉焦點.
//
// 按鍵的規則只有一套:
//   左右       永遠是倒退 / 快進. 點一下 10 秒, 按住不放就拖著走, 放開才跳
//   確認       播放 / 暫停 (畫面上有「跳過片頭」「下一集」的提示時是接受它)
//   上下       叫出控制列; 控制列開著時在進度條跟底下那排按鈕之間換
//   返回       一層一層收: 面板 -> 拖到一半 -> 提示卡 -> 控制列 -> 離開
// 只有游標在底下那排按鈕或右側面板裡的時候, 左右跟確認才改成「移動 / 選取」.

/// 控制列底下那排鍵, 由左到右
enum _TvAction {
  previous,
  play,
  next,
  episodes,
  danmaku,
  rate,
  quality,
  settings
}

/// 右側面板的每一頁
enum _TvMenu {
  settings,
  rate,
  quality,
  episodes,
  danmakuOpacity,
  danmakuArea,
  danmakuScale,
  danmakuSpeed,
  intro,
  aspect
}

/// 面板清單裡的一列
class _TvRow {
  const _TvRow(
    this.label, {
    this.value = '',
    this.note = '',
    this.icon,
    this.checked = false,
    this.toggle,
    this.submenu,
    this.onPick,
    this.enabled = true,
    this.returns = false,
    this.closes = false,
  });

  final String label;
  final String value;
  final String note;
  final IconData? icon;
  final bool checked;
  final bool? toggle;

  /// 選了是進下一層
  final _TvMenu? submenu;
  final VoidCallback? onPick;

  /// false = 只是一行說明, 游標跳過它
  final bool enabled;

  /// 選了之後回上一層 (子選單裡的選項)
  final bool returns;

  /// 選了之後整個面板收掉
  final bool closes;
}

const int _kTvEpisodeColumns = 5;
const double _kTvEpisodeGap = 8;

/// 一排集數佔多高. 空隙上下各分一半: 選到的那一格會放大一點, 貼著清單的
/// 上下緣的話邊會被裁掉.
const double _kTvEpisodeRow = TvEpisodeTile.height + _kTvEpisodeGap;

/// 選集排成格子之後的一行: 不是分組的名字, 就是一排集數
class _TvEpisodeLine {
  const _TvEpisodeLine.header(String this.header)
      : start = 0,
        count = 0;
  const _TvEpisodeLine.cells(this.start, this.count) : header = null;

  final String? header;

  /// 這一排的第一格是第幾集 (整份清單裡的位置), 一共幾格
  final int start;
  final int count;

  double get extent =>
      header != null ? TvPanelHeader.extent : _kTvEpisodeRow;
}

/// 選集的格子. 游標記的是「第幾集」, 上下左右要走到哪一集由這裡算 ——
/// 分組的標題不算一行, 每組最後一排也可能不滿.
class _TvEpisodeGrid {
  _TvEpisodeGrid(List<SeriesGroup> groups) {
    for (final group in groups) {
      if (group.episodes.isEmpty) continue;
      if (group.name.isNotEmpty) lines.add(_TvEpisodeLine.header(group.name));
      final base = episodes.length;
      for (var i = 0; i < group.episodes.length; i += _kTvEpisodeColumns) {
        final count = math.min(_kTvEpisodeColumns, group.episodes.length - i);
        lines.add(_TvEpisodeLine.cells(base + i, count));
        for (var cell = 0; cell < count; cell++) {
          lineOf.add(lines.length - 1);
        }
      }
      episodes.addAll(group.episodes);
    }
  }

  final List<SeriesEpisode> episodes = [];
  final List<_TvEpisodeLine> lines = [];

  /// 第幾集在第幾行
  final List<int> lineOf = [];

  /// 從第 [cursor] 集往旁邊 ([dx]) 或上下 ([dy]) 走一格會到哪一集, 走不動回 null
  int? step(int cursor, {int dx = 0, int dy = 0}) {
    if (cursor < 0 || cursor >= episodes.length) return null;
    final line = lines[lineOf[cursor]];
    final column = cursor - line.start;
    if (dx != 0) {
      final target = column + dx;
      return target < 0 || target >= line.count ? null : line.start + target;
    }
    var at = lineOf[cursor] + dy;
    while (at >= 0 && at < lines.length && lines[at].header != null) {
      at += dy;
    }
    if (at < 0 || at >= lines.length) return null;
    final next = lines[at];
    return next.start + math.min(column, next.count - 1);
  }

  /// 清單總高、第 [cursor] 集那一行的頂端跟高度 —— 面板靠這三個數字算要捲到哪
  (double, double, double) geometry(int cursor) {
    var total = 0.0;
    var top = 0.0;
    final at = cursor >= 0 && cursor < lineOf.length ? lineOf[cursor] : 0;
    for (var i = 0; i < lines.length; i++) {
      if (i == at) top = total;
      total += lines[i].extent;
    }
    return (total, top, lines.isEmpty ? 0 : lines[at].extent);
  }
}

class _TvChrome extends StatefulWidget {
  const _TvChrome({super.key, required this.page});

  final _WatchPageState page;

  @override
  State<_TvChrome> createState() => _TvChromeState();
}

class _TvChromeState extends State<_TvChrome> {
  _WatchPageState get page => widget.page;

  // ------------------------------------------------------------- 游標
  /// 控制列開著時游標在哪: false = 進度條, true = 底下那排按鈕
  bool _onActions = false;
  _TvAction _action = _TvAction.play;

  // ------------------------------------------------------------- 面板
  /// 開著的面板, 一層一層疊 (設定 -> 播放速度). 空的 = 面板沒開
  final List<_TvMenu> _menus = [];

  /// 每一層的游標. 清單是第幾列, 選集是第幾集
  final List<int> _cursors = [];

  /// 畫面上那一份清單的捲軸. 換一頁就換一個新的 —— 新的一建起來就停在游標
  /// 那一行, 不會先從最上面閃一格.
  ScrollController? _scroll;

  /// 面板清單那一塊有多高, 量到才知道要捲多少
  double _viewport = 0;

  /// 畫質選單裡游標停在幾 P. 清單是開了才去問的, 問回來之後列數會變,
  /// 游標要留在同一個畫質上.
  int? _qualityAt;

  // ------------------------------------------------------------- 拖曳
  /// 按住左右不放時要跳去的位置. null = 沒在拖
  final ValueNotifier<double?> _scrub = ValueNotifier<double?>(null);

  /// 開始拖的那一刻影片在哪
  double _scrubFrom = 0;
  double _tapFrom = 0;
  final Stopwatch _hold = Stopwatch();
  double _holdLast = 0;
  Timer? _scrubTimer;

  /// 放開鍵的事件沒有來 (有些遙控器不送) 的話, 隔這麼久就當作放開了
  static const Duration _kScrubRelease = Duration(milliseconds: 700);

  // ------------------------------------------------------------- 其他
  /// 控制列收著的時候按了左右: 只把進度條露出來一下子
  bool _peek = false;
  Timer? _peekTimer;

  /// 右上角的現在時間
  Timer? _wallTimer;
  String _wall = '';

  @override
  void initState() {
    super.initState();
    page._qualities.addListener(_onQualities);
    _syncWall();
  }

  @override
  void didUpdateWidget(covariant _TvChrome oldWidget) {
    super.didUpdateWidget(oldWidget);
    // 控制列是播放頁自己數到五秒收掉的, 下次叫出來要從進度條開始
    if (!page._controlsVisible && _menus.isEmpty) _onActions = false;
    _syncWall();
  }

  @override
  void dispose() {
    page._qualities.removeListener(_onQualities);
    _scrubTimer?.cancel();
    _peekTimer?.cancel();
    _wallTimer?.cancel();
    _scrub.dispose();
    _scroll?.dispose();
    super.dispose();
  }

  void _syncWall() {
    if (!page._controlsVisible || _menus.isNotEmpty) {
      _wallTimer?.cancel();
      _wallTimer = null;
      return;
    }
    _wall = clockOf(DateTime.now());
    _wallTimer ??= Timer.periodic(const Duration(seconds: 20), (_) {
      final now = clockOf(DateTime.now());
      if (mounted && now != _wall) setState(() => _wall = now);
    });
  }

  // =============================================================== 按鍵

  static int _seekDirection(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.mediaFastForward) {
      return 1;
    }
    if (key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.mediaRewind) {
      return -1;
    }
    return 0;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    if (event is KeyUpEvent) {
      // 放開左右 = 拖完了, 現在才真的跳
      if (_scrub.value != null && _seekDirection(key) != 0) {
        _endScrub(commit: true);
      }
      return KeyEventResult.ignored;
    }
    final repeat = event is KeyRepeatEvent;

    // 鍵盤的 Esc 當返回鍵用. 遙控器的返回鍵不經過這裡, 系統會直接來問 PopScope
    if (key == LogicalKeyboardKey.escape) {
      if (!repeat) unawaited(Navigator.of(context).maybePop());
      return KeyEventResult.handled;
    }

    // 遙控器上專用的媒體鍵: 游標在哪、面板有沒有開都一樣
    if (key == LogicalKeyboardKey.mediaPlayPause ||
        key == LogicalKeyboardKey.mediaPlay ||
        key == LogicalKeyboardKey.mediaPause) {
      final want = key == LogicalKeyboardKey.mediaPlayPause
          ? !page._showsPlaying
          : key == LogicalKeyboardKey.mediaPlay;
      if (!repeat && want != page._showsPlaying) unawaited(page._togglePlay());
      if (_menus.isEmpty) page._showControls();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.mediaTrackNext ||
        key == LogicalKeyboardKey.mediaTrackPrevious ||
        key == LogicalKeyboardKey.channelUp ||
        key == LogicalKeyboardKey.channelDown) {
      if (!repeat) {
        final forward = key == LogicalKeyboardKey.mediaTrackNext ||
            key == LogicalKeyboardKey.channelUp;
        _closeMenus(restoreCursor: false);
        page._goRelative(forward ? 1 : -1);
      }
      return KeyEventResult.handled;
    }

    if (_menus.isNotEmpty) return _onPanelKey(key, repeat);

    if (key == LogicalKeyboardKey.mediaFastForward ||
        key == LogicalKeyboardKey.mediaRewind) {
      _seekKey(_seekDirection(key), repeat: repeat);
      return KeyEventResult.handled;
    }
    // 遙控器上的選單鍵: 直接開設定
    if (key == LogicalKeyboardKey.contextMenu) {
      if (!repeat) {
        _action = _TvAction.settings;
        _openMenu(_TvMenu.settings);
      }
      return KeyEventResult.handled;
    }

    final horizontal = key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight;
    final vertical = key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown;
    final confirm = _WatchPageState._isConfirmKey(key);
    if (!horizontal && !vertical && !confirm) return KeyEventResult.ignored;

    // 每按一下, 控制列收起來的倒數重新算
    page._armIdle();

    if (!page._controlsVisible) {
      if (horizontal) {
        _seekKey(_seekDirection(key), repeat: repeat);
      } else if (vertical) {
        if (!repeat) _reveal();
      } else if (!repeat) {
        _confirm();
      }
      return KeyEventResult.handled;
    }

    if (!_onActions) {
      // 游標在進度條上: 跟控制列收著的時候同一套, 只是看得到
      if (horizontal) {
        _seekKey(_seekDirection(key), repeat: repeat);
      } else if (key == LogicalKeyboardKey.arrowDown) {
        _endScrub(commit: true);
        setState(() => _onActions = true);
      } else if (confirm && !repeat) {
        _confirm();
      }
      return KeyEventResult.handled;
    }

    // 游標在底下那排按鈕上
    if (horizontal) {
      _moveAction(key == LogicalKeyboardKey.arrowRight ? 1 : -1);
    } else if (key == LogicalKeyboardKey.arrowUp) {
      setState(() => _onActions = false);
    } else if (confirm && !repeat) {
      _activate(_action);
    }
    return KeyEventResult.handled;
  }

  /// 叫出控制列, 游標從進度條開始
  void _reveal() {
    if (_onActions) setState(() => _onActions = false);
    page._showControls();
  }

  /// 在播放區 / 進度條上按確認鍵. 畫面上有在等人回答的東西就先回答它.
  void _confirm() {
    if (page._error.isNotEmpty) {
      unawaited(page._boot());
      return;
    }
    if (_scrub.value != null) {
      _endScrub(commit: true);
      return;
    }
    final next = page._nextOffer;
    if (next != null) {
      page._playNextOffer(next);
      return;
    }
    final intro = page._effectiveIntro;
    if (intro != null && page._introVisible) {
      page._skipOpening(intro);
      return;
    }
    unawaited(page._togglePlay());
    _reveal();
  }

  /// 現在按確認鍵會不會接受畫面上那張提示卡
  bool get _offerArmed => !page._controlsVisible || !_onActions;

  // =============================================================== 跳轉

  /// 按住的時候一秒走幾秒的片子. 剛按下去慢 (好對準), 按越久越快 (好跨過整集):
  /// 二十幾分鐘的一集從頭拖到尾大約六秒.
  static double _holdSpeed(double held) {
    if (held < 0.6) return 40;
    if (held < 1.6) return 100;
    if (held < 3.5) return 200;
    return 320;
  }

  void _seekKey(int direction, {required bool repeat}) {
    if (direction == 0 || !page._canSeek || page._playableDuration <= 0) return;
    if (!page._controlsVisible) _showPeek();
    if (!repeat && _scrub.value == null) {
      // 點一下: 馬上跳. 連點幾下的話播放頁會自己把還沒做的那幾次併成一次
      _tapFrom = page._clock.value;
      unawaited(page._seekBy(direction * kSkipSeconds.toDouble()));
      return;
    }
    if (_scrub.value == null) {
      // 按住不放: 從這裡開始只移動目標, 影片先不動, 放開才跳 —— 不然每一格
      // 都叫原生播放器跳一次, 舊電視的解碼器撐不住
      _scrubFrom = _tapFrom;
      _hold
        ..reset()
        ..start();
      _holdLast = 0;
      _scrub.value = page._clock.value;
      page._rebuild(() {
        page._scrubbing = true;
        page._scrubValue = page._clock.value;
      });
    }
    double step = kSkipSeconds.toDouble();
    if (repeat) {
      final held = _hold.elapsedMicroseconds / 1e6;
      // 每台裝置送重複鍵的頻率不一樣 (HDMI-CEC 的遙控器尤其慢), 照實際經過
      // 的時間算才會每一台都一樣快
      final elapsed = (held - _holdLast).clamp(0.02, 0.25);
      _holdLast = held;
      step = _holdSpeed(held) * elapsed;
    }
    final target = page._clampSeek(_scrub.value! + direction * step);
    page._scrubValue = target;
    _scrub.value = target;
    _scrubTimer?.cancel();
    _scrubTimer = Timer(_kScrubRelease, () => _endScrub(commit: true));
  }

  void _endScrub({required bool commit}) {
    _scrubTimer?.cancel();
    _scrubTimer = null;
    _hold.stop();
    final target = _scrub.value;
    if (target == null) return;
    _scrub.value = null;
    page._rebuild(() => page._scrubbing = false);
    if (commit) unawaited(page._seekTo(target));
    page._armIdle();
    if (_peek) _showPeek();
  }

  void _showPeek() {
    _peekTimer?.cancel();
    _peekTimer = Timer(const Duration(milliseconds: 1600), () {
      if (!mounted) return;
      // 還在拖、或是跳轉還沒落地: 進度條先留著
      if (_scrub.value != null || page._pendingSeek != null) {
        _showPeek();
        return;
      }
      setState(() => _peek = false);
    });
    if (!_peek) setState(() => _peek = true);
  }

  // =============================================================== 底下那排鍵

  bool _enabled(_TvAction action) => switch (action) {
        _TvAction.previous => page._neighbour(-1) != null,
        _TvAction.next => page._neighbour(1) != null,
        _TvAction.episodes => page._orderedEpisodes().length > 1,
        _ => true,
      };

  void _moveAction(int direction) {
    const all = _TvAction.values;
    var at = all.indexOf(_action) + direction;
    while (at >= 0 && at < all.length && !_enabled(all[at])) {
      at += direction;
    }
    if (at < 0 || at >= all.length) return;
    setState(() => _action = all[at]);
  }

  void _activate(_TvAction action) {
    switch (action) {
      case _TvAction.previous:
        page._goRelative(-1);
      case _TvAction.play:
        unawaited(page._togglePlay());
      case _TvAction.next:
        page._goRelative(1);
      case _TvAction.episodes:
        _openMenu(_TvMenu.episodes);
      case _TvAction.danmaku:
        unawaited(page._setDanmaku(!page._danmakuOn));
      case _TvAction.rate:
        _openMenu(_TvMenu.rate);
      case _TvAction.quality:
        _openMenu(_TvMenu.quality);
      case _TvAction.settings:
        _openMenu(_TvMenu.settings);
    }
  }

  // =============================================================== 返回鍵

  /// 收掉最上面那一層. 回傳 false = 已經沒有東西可以收, 該離開播放頁了.
  bool handleBack() {
    if (_menus.isNotEmpty) {
      _popMenu();
      return true;
    }
    if (_scrub.value != null) {
      _endScrub(commit: false);
      return true;
    }
    if (page._nextOffer != null) {
      page._cancelNext();
      return true;
    }
    if (page._introVisible) {
      page._dismissOpening();
      return true;
    }
    // 暫停著的時候控制列本來就不會自己收, 這時按返回是真的要走
    if (page._controlsVisible && page._showsPlaying) {
      page._hideControls();
      return true;
    }
    return false;
  }

  // =============================================================== 面板

  static String _menuTitle(_TvMenu menu) => switch (menu) {
        _TvMenu.settings => '播放設定',
        _TvMenu.rate => '播放速度',
        _TvMenu.quality => '畫質',
        _TvMenu.episodes => '選集',
        _TvMenu.danmakuOpacity => '彈幕透明度',
        _TvMenu.danmakuArea => '彈幕顯示區域',
        _TvMenu.danmakuScale => '彈幕字級',
        _TvMenu.danmakuSpeed => '彈幕速度',
        _TvMenu.intro => '跳過片頭',
        _TvMenu.aspect => '畫面比例',
      };

  static String _rateLabel(double rate) => rate == 1 ? '正常' : '$rate×';

  static String _labelOf<T>(List<PlayerChoice<T>> choices, T value,
      {int fallback = 0}) {
    for (final choice in choices) {
      if (choice.value == value) return choice.label;
    }
    return choices[fallback].label;
  }

  List<_TvRow> _options<T>(
          Iterable<PlayerChoice<T>> choices, T current, ValueChanged<T> pick) =>
      [
        for (final choice in choices)
          _TvRow(choice.label,
              checked: choice.value == current,
              returns: true,
              onPick: () => pick(choice.value)),
      ];

  List<_TvRow> _rows(_TvMenu menu) {
    switch (menu) {
      case _TvMenu.settings:
        final favourite =
            page.state.isFavourite(page._seriesName, page._video?.animeName);
        final quality = page._currentQuality;
        return [
          _TvRow('播放速度',
              value: _rateLabel(page._rate), submenu: _TvMenu.rate),
          _TvRow('畫質',
              value: quality > 0 ? '${quality}P' : '自動',
              submenu: _TvMenu.quality),
          _TvRow('彈幕',
              toggle: page._danmakuOn,
              note: page._danmaku.isEmpty ? '這一集沒有彈幕' : '',
              onPick: () => unawaited(page._setDanmaku(!page._danmakuOn))),
          _TvRow('彈幕透明度',
              value: '${page._danmakuOpacity}%',
              submenu: _TvMenu.danmakuOpacity),
          _TvRow('彈幕顯示區域',
              value: _labelOf(kDanmakuAreas, page._danmakuArea),
              submenu: _TvMenu.danmakuArea),
          _TvRow('彈幕字級',
              value: _labelOf(kDanmakuScales, page._danmakuScale, fallback: 1),
              submenu: _TvMenu.danmakuScale),
          _TvRow('彈幕速度',
              value: _labelOf(kDanmakuSpeeds, page._danmakuSpeed, fallback: 1),
              submenu: _TvMenu.danmakuSpeed),
          _TvRow('跳過片頭',
              value: _labelOf(kOpeningSkipModes, page.prefs.openingSkipMode),
              submenu: _TvMenu.intro),
          _TvRow('畫面比例',
              value: _labelOf(kAspectModes, page._aspect),
              submenu: _TvMenu.aspect),
          _TvRow('自動播放下一集',
              toggle: page._autoNext,
              onPick: () => page._setAutoNext(!page._autoNext)),
          _TvRow(favourite ? '取消收藏' : '加入收藏',
              icon: favourite
                  ? Icons.favorite_rounded
                  : Icons.favorite_border_rounded,
              onPick: () => unawaited(page._toggleFavourite())),
          _TvRow('重新載入這一集',
              icon: Icons.refresh_rounded,
              closes: true,
              onPick: () => unawaited(page._boot())),
        ];
      case _TvMenu.rate:
        return _options<double>(
            [for (final r in kPlaybackRates) PlayerChoice(r, _rateLabel(r))],
            page._rate,
            (value) => unawaited(page._setRate(value)));
      case _TvMenu.quality:
        final options = page._qualities.value;
        return [
          ..._options<int>(page._qualityChoices(options), page._currentQuality,
              (value) => unawaited(page._switchQuality(value))),
          if (page.state.offline)
            const _TvRow('離線中，只能播這台裝置裡的那一份', enabled: false)
          else if (options.isEmpty)
            const _TvRow('正在問伺服器這一集還有哪些畫質…', enabled: false),
        ];
      case _TvMenu.danmakuOpacity:
        return _options<int>(
            [for (final o in kDanmakuOpacities) PlayerChoice(o, '$o%')],
            page._danmakuOpacity,
            page._setDanmakuOpacity);
      case _TvMenu.danmakuArea:
        return _options<double>(
            kDanmakuAreas, page._danmakuArea, page._setDanmakuArea);
      case _TvMenu.danmakuScale:
        return _options<double>(
            kDanmakuScales, page._danmakuScale, page._setDanmakuScale);
      case _TvMenu.danmakuSpeed:
        return _options<double>(
            kDanmakuSpeeds, page._danmakuSpeed, page._setDanmakuSpeed);
      case _TvMenu.intro:
        return _options<String>(kOpeningSkipModes, page.prefs.openingSkipMode,
            page._setOpeningSkipMode);
      case _TvMenu.aspect:
        return _options<String>(kAspectModes, page._aspect,
            (value) => unawaited(page._setAspect(value)));
      case _TvMenu.episodes:
        return const [];
    }
  }

  _TvEpisodeGrid _episodeGrid() => _TvEpisodeGrid(page._episodeGroups());

  int _startCursor(_TvMenu menu) {
    if (menu == _TvMenu.episodes) {
      final at = _episodeGrid()
          .episodes
          .indexWhere((episode) => episode.videoSn == page._sn);
      return at < 0 ? 0 : at;
    }
    final at = _rows(menu).indexWhere((row) => row.checked);
    return at < 0 ? 0 : at;
  }

  /// 游標落在清單的範圍裡, 而且不是停在一行說明上
  int _rowCursor(List<_TvRow> rows) {
    if (rows.isEmpty) return 0;
    var at = _cursors.last.clamp(0, rows.length - 1);
    if (!rows[at].enabled) {
      final usable = rows.indexWhere((row) => row.enabled);
      if (usable >= 0) at = usable;
    }
    _cursors[_cursors.length - 1] = at;
    return at;
  }

  void _openMenu(_TvMenu menu) {
    _endScrub(commit: false);
    _loadFor(menu);
    _retireScroll();
    _menus
      ..clear()
      ..add(menu);
    _cursors
      ..clear()
      ..add(_startCursor(menu));
    _rememberQuality();
    page._idleTimer?.cancel();
    page._rebuild(() => page._settingsOpen = true);
  }

  void _pushMenu(_TvMenu menu) {
    _loadFor(menu);
    _retireScroll();
    setState(() {
      _menus.add(menu);
      _cursors.add(_startCursor(menu));
    });
    _rememberQuality();
  }

  void _loadFor(_TvMenu menu) {
    // 畫質清單是開選單時才去問的, 見 _WatchPageState._loadQualities
    if (menu == _TvMenu.quality || menu == _TvMenu.settings) {
      unawaited(page._loadQualities());
    }
  }

  /// 回上一層; 已經是最外面那一層就整個收掉
  void _popMenu() {
    if (_menus.length <= 1) {
      _closeMenus();
      return;
    }
    _retireScroll();
    setState(() {
      _menus.removeLast();
      _cursors.removeLast();
    });
  }

  /// [restoreCursor] = 收掉之後控制列留著, 游標回到打開面板的那顆鍵上
  void _closeMenus({bool restoreCursor = true}) {
    if (_menus.isEmpty) return;
    _menus.clear();
    _cursors.clear();
    _retireScroll();
    _qualityAt = null;
    _onActions = restoreCursor;
    page._rebuild(() => page._settingsOpen = false);
    if (restoreCursor) page._showControls();
  }

  /// 面板要換一頁了: 手上這個捲軸不再用. 它還掛在舊的那份清單上, 等那份清單
  /// 拆掉 (下一幀) 之後才能收.
  void _retireScroll() {
    final old = _scroll;
    if (old == null) return;
    _scroll = null;
    WidgetsBinding.instance.addPostFrameCallback((_) => old.dispose());
  }

  void _rememberQuality() {
    if (_menus.isEmpty || _menus.last != _TvMenu.quality) return;
    final choices = page._qualityChoices(page._qualities.value);
    final at = _cursors.last;
    _qualityAt = at >= 0 && at < choices.length ? choices[at].value : null;
  }

  void _onQualities() {
    if (!mounted || _menus.isEmpty) return;
    if (_menus.last == _TvMenu.quality) {
      final choices = page._qualityChoices(page._qualities.value);
      final wanted = _qualityAt ?? page._currentQuality;
      final at = choices.indexWhere((choice) => choice.value == wanted);
      if (at >= 0) _cursors[_cursors.length - 1] = at;
    }
    setState(() {});
  }

  /// 把游標那一行捲到面板中間. 游標永遠在中間的話, 上下各看得到好幾列, 不會
  /// 按到底才知道還有沒有.
  double _offsetFor(double total, double top, double extent) {
    if (_viewport <= 0) return 0;
    final limit = math.max(0.0, total - _viewport);
    return (top + extent / 2 - _viewport / 2).clamp(0.0, limit);
  }

  (double, double, double) _geometry() {
    final menu = _menus.last;
    if (menu == _TvMenu.episodes) return _episodeGrid().geometry(_cursors.last);
    final count = _rows(menu).length;
    return (
      count * TvPanelRow.extent,
      _cursors.last * TvPanelRow.extent,
      TvPanelRow.extent
    );
  }

  /// 游標動了: 清單跟著捲, 跟反白同一幀到位
  void _setCursor(int at) {
    _cursors[_cursors.length - 1] = at;
    _rememberQuality();
    final scroll = _scroll;
    if (scroll != null && scroll.hasClients) {
      final (total, top, extent) = _geometry();
      scroll.jumpTo(_offsetFor(total, top, extent));
    }
    setState(() {});
  }

  ScrollController _scrollFor() {
    final (total, top, extent) = _geometry();
    final wanted = _offsetFor(total, top, extent);
    final existing = _scroll;
    if (existing == null) {
      return _scroll = ScrollController(
          initialScrollOffset: wanted, keepScrollOffset: false);
    }
    if (existing.hasClients && (existing.offset - wanted).abs() > 0.5) {
      // 面板開著的時候清單自己變了 (畫質問回來了、集數表載好了): 下一幀對回去
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && existing.hasClients) existing.jumpTo(wanted);
      });
    }
    return existing;
  }

  KeyEventResult _onPanelKey(LogicalKeyboardKey key, bool repeat) {
    final up = key == LogicalKeyboardKey.arrowUp;
    final down = key == LogicalKeyboardKey.arrowDown;
    final left = key == LogicalKeyboardKey.arrowLeft;
    final right = key == LogicalKeyboardKey.arrowRight;
    final confirm = _WatchPageState._isConfirmKey(key);
    if (!up && !down && !left && !right && !confirm) {
      return KeyEventResult.ignored;
    }

    if (_menus.last == _TvMenu.episodes) {
      final grid = _episodeGrid();
      if (grid.episodes.isEmpty) {
        if (!repeat && (left || confirm)) _popMenu();
        return KeyEventResult.handled;
      }
      final cursor = _cursors.last.clamp(0, grid.episodes.length - 1);
      if (confirm) {
        if (!repeat) _pickEpisode(grid.episodes[cursor]);
        return KeyEventResult.handled;
      }
      final target = left || right
          ? grid.step(cursor, dx: right ? 1 : -1)
          : grid.step(cursor, dy: down ? 1 : -1);
      if (target != null) {
        _setCursor(target);
      } else if (left && !repeat) {
        // 已經在最左邊那一格還往左: 面板在右邊, 往左就是回影片那邊
        _popMenu();
      }
      return KeyEventResult.handled;
    }

    final rows = _rows(_menus.last);
    if (rows.isEmpty) return KeyEventResult.handled;
    final cursor = _rowCursor(rows);
    if (up || down) {
      final step = down ? 1 : -1;
      var at = cursor + step;
      while (at >= 0 && at < rows.length && !rows[at].enabled) {
        at += step;
      }
      if (at >= 0 && at < rows.length) _setCursor(at);
    } else if (left) {
      if (!repeat) _popMenu();
    } else if (right) {
      // 往右只用來「進下一層」, 不會不小心改到設定
      if (!repeat && rows[cursor].submenu != null) _pickRow(rows[cursor]);
    } else if (!repeat) {
      _pickRow(rows[cursor]);
    }
    return KeyEventResult.handled;
  }

  void _pickRow(_TvRow row) {
    if (!row.enabled) return;
    final submenu = row.submenu;
    if (submenu != null) {
      _pushMenu(submenu);
      return;
    }
    if (row.closes) _closeMenus(restoreCursor: false);
    row.onPick?.call();
    if (row.returns) _popMenu();
  }

  void _pickEpisode(SeriesEpisode episode) {
    _closeMenus(restoreCursor: false);
    if (episode.videoSn == page._sn) {
      page._showControls();
      return;
    }
    unawaited(page._switchTo(episode));
  }

  // =============================================================== 畫面

  static const TextStyle _kTitle = TextStyle(
    fontSize: 27,
    height: 1.2,
    fontWeight: FontWeight.w800,
    color: Colors.white,
    shadows: [Shadow(color: Color(0xB3000000), blurRadius: 8)],
  );

  static const TextStyle _kDetail = TextStyle(
    fontSize: 17,
    height: 1.25,
    fontWeight: FontWeight.w600,
    color: TvLayout.dim,
    fontFeatures: [FontFeature.tabularFigures()],
    shadows: [Shadow(color: Color(0xB3000000), blurRadius: 6)],
  );

  /// 控制列底下那一塊 (進度條 + 一排按鈕) 有多高
  static const double _kDeck = TvSeekBar.height + 14 + 58;

  @override
  Widget build(BuildContext context) {
    final panel = _menus.isNotEmpty;
    final failed = page._error.isNotEmpty;
    // 播不出來的時候控制列上沒有一顆鍵是有用的: 只留片名跟那張說明
    final hud = page._controlsVisible && !panel && !failed;
    final seekOnly = !hud && !panel && !failed && _peek;
    final controller = page._controller;
    final ready = controller != null && controller.value.isInitialized;
    final stalled = ready && (page._buffering || page._pendingSeek != null);
    // 還沒放出過畫面: 轉圈是唯一在說「還活著」的東西. 開始播之後再緩衝就只
    // 在上方掛一顆小的, 見 _status
    final loading = !failed &&
        (page._initialising || !ready || (stalled && !page._hasPlayed));
    final intro = page._effectiveIntro;
    final next = page._nextOffer;
    final offerBottom = TvLayout.safeY +
        (hud ? _kDeck + 18 : (seekOnly ? TvSeekBar.height + 22 : 9));

    // 別的頁面 (配對碼對話框之類的) 蓋上來又收掉之後, 焦點要回到這裡 ——
    // 這一頁唯一會接按鍵的就是這個節點
    if (page._routeIsCurrent && !page._playerFocus.hasFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && page._routeIsCurrent && !page._playerFocus.hasFocus) {
          page._playerFocus.requestFocus();
        }
      });
    }

    return Focus(
      focusNode: page._playerFocus,
      autofocus: true,
      onKeyEvent: _onKey,
      // 底下沒有任何東西可以拿焦點: 滑鼠點一下按鈕也不會把焦點帶走
      child: ExcludeFocus(
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.3,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: panel ? _closeMenus : page._toggleControls,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (hud || seekOnly) TvScrim(top: hud),
                if (loading)
                  Center(
                      child: _PlayerSpinner(size: 46, speed: page._netSpeed)),
                if (failed && !panel) ...[
                  const TvScrim(),
                  Positioned(
                    left: TvLayout.safeX,
                    right: TvLayout.safeX,
                    top: TvLayout.safeY,
                    child: _titleBlock(),
                  ),
                  _errorCard(),
                ],
                if (!failed)
                  Positioned(
                    top: TvLayout.safeY + (hud ? 78 : 0),
                    left: TvLayout.safeX,
                    right: TvLayout.safeX,
                    child: IgnorePointer(child: _status(stalled, hud)),
                  ),
                if (hud)
                  KeyedSubtree(
                    key: const ValueKey('tv-hud'),
                    child: Stack(fit: StackFit.expand, children: [
                      Positioned(
                        left: TvLayout.safeX,
                        right: TvLayout.safeX,
                        top: TvLayout.safeY,
                        child: _titleBlock(),
                      ),
                      Positioned(
                        left: TvLayout.safeX,
                        right: TvLayout.safeX,
                        bottom: TvLayout.safeY,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _seekRow(focused: !_onActions),
                            const SizedBox(height: 14),
                            _actionRow(),
                          ],
                        ),
                      ),
                    ]),
                  ),
                if (seekOnly)
                  Positioned(
                    left: TvLayout.safeX,
                    right: TvLayout.safeX,
                    bottom: TvLayout.safeY,
                    child: _seekRow(focused: true),
                  ),
                if (intro != null && !page._skipDismissed)
                  Positioned(
                    right: TvLayout.safeX,
                    bottom: offerBottom,
                    // 面板蓋住它的時候不拆掉: 倒數剩幾秒是它自己記著的
                    child: Offstage(
                      offstage: panel || next != null,
                      child: page._introPrompt(
                        intro,
                        builder: (context, remaining, skip, cancel) =>
                            TvOfferCard(
                          key: const ValueKey('intro-countdown'),
                          actionKey: const ValueKey('skip-intro'),
                          cancelKey: const ValueKey('cancel-intro'),
                          title: '即將跳過片頭',
                          detail: '跳過片頭 · ${intro.source}',
                          action: '立即跳過 ($remaining)',
                          armed: _offerArmed,
                          onAction: skip,
                          onCancel: cancel,
                        ),
                      ),
                    ),
                  ),
                if (next != null && !panel)
                  Positioned(
                    right: TvLayout.safeX,
                    bottom: offerBottom,
                    child: TvOfferCard(
                      key: const ValueKey('next-episode-countdown'),
                      actionKey: const ValueKey('play-next-episode'),
                      cancelKey: const ValueKey('cancel-next-episode'),
                      title: '即將播放下一集',
                      detail:
                          '${episodeLabel(next.episode)} · ${page._seriesName}',
                      action: page._autoNext && page._nextCountdown > 0
                          ? '立即播放 (${page._nextCountdown})'
                          : '立即播放',
                      armed: _offerArmed,
                      onAction: () => page._playNextOffer(next),
                      onCancel: page._cancelNext,
                    ),
                  ),
                if (panel) _panelView(),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _titleBlock() {
    final quality = page._currentQuality;
    final details = [
      page._hereLabel,
      if (quality > 0) '${quality}P',
      if (page._rate != 1) '${page._rate}×',
    ].join(' · ');
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(page._seriesName,
                  key: const ValueKey('tv-title'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _kTitle),
              const SizedBox(height: 4),
              Text(details,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _kDetail),
            ],
          ),
        ),
        const SizedBox(width: 24),
        Text(_wall,
            style: _kDetail.copyWith(fontSize: 19, color: Colors.white)),
      ],
    );
  }

  /// 畫面上方那幾顆小狀態: 邊看邊下載的進度、緩衝、剛剛做了什麼
  Widget _status(bool stalled, bool hud) {
    final flash = page._flash;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (page._downloading.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            // 靜態的圖示, 不是轉圈: 邊看邊下載的時候這顆整集都掛著
            child: TvStatusChip(
                icon: Icons.downloading_rounded, text: page._downloading),
          ),
        // 開始播之後才中途緩衝: 底下還有一幀停住的畫面, 不再把轉圈壓在正中央
        if (stalled && page._hasPlayed)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: RepaintBoundary(
              child: ValueListenableBuilder<double>(
                valueListenable: page._netSpeed,
                builder: (context, speed, _) => TvStatusChip(
                    icon: Icons.hourglass_top_rounded,
                    text: speed > 0
                        ? '緩衝中 · ${formatBytes(speed.round())}/s'
                        : '緩衝中…'),
              ),
            ),
          ),
        if (flash.isNotEmpty)
          TvStatusChip(key: const ValueKey('tv-flash'), text: flash),
      ],
    );
  }

  Widget _errorCard() {
    return Center(
      child: GestureDetector(
        onTap: () => unawaited(page._boot()),
        child: Container(
          key: const ValueKey('tv-error'),
          width: 520,
          padding: const EdgeInsets.fromLTRB(28, 24, 28, 22),
          decoration: BoxDecoration(
            color: const Color(0xE0101216),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: AgpColors.lineStrong),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline_rounded,
                  size: 40, color: AgpColors.accent),
              const SizedBox(height: 12),
              Text(page._error,
                  textAlign: TextAlign.center,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 18,
                      height: 1.4,
                      fontWeight: FontWeight.w600,
                      color: Colors.white)),
              const SizedBox(height: 18),
              const Row(mainAxisSize: MainAxisSize.min, children: [
                TvKeyCap('OK'),
                SizedBox(width: 8),
                Text('重試',
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: Colors.white)),
                SizedBox(width: 26),
                TvKeyCap('返回'),
                SizedBox(width: 8),
                Text('離開',
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: Colors.white)),
              ]),
            ],
          ),
        ),
      ),
    );
  }

  Widget _seekRow({required bool focused}) {
    final intro = page._effectiveIntro;
    final ending = page._endingSkip;
    final marks = <(double, double)>[
      if (intro != null) (intro.start, intro.end),
      if (ending != null) (ending.start, ending.end),
    ];
    // 時間跟進度條一秒動十次, 拖曳時更快: 自己一層, 不把整個控制列拖著重畫
    return RepaintBoundary(
      child: ValueListenableBuilder<double?>(
        valueListenable: _scrub,
        builder: (context, scrub, _) => ValueListenableBuilder<double>(
          valueListenable: page._clock,
          builder: (context, position, _) {
            final playable = page._playableDuration;
            final limit = playable > 0 ? playable : 0.0;
            final partial = page._streaming && !page._needsProxy;
            final loaded =
                partial ? page._seekableDuration : page._bufferedSeconds();
            return TvSeekRow(
              position: (scrub ?? position).clamp(0.0, limit),
              duration: playable,
              buffered: loaded.clamp(0.0, limit),
              focused: focused,
              scrubFrom: scrub == null ? null : _scrubFrom.clamp(0.0, limit),
              note: scrub != null && partial && scrub >= page._streamReady
                  ? '尚未下載到這裡'
                  : '',
              marks: marks,
              onSeek: page._canSeek && playable > 0
                  ? (seconds) {
                      page._showControls();
                      unawaited(page._seekTo(seconds));
                    }
                  : null,
            );
          },
        ),
      ),
    );
  }

  Widget _actionRow() {
    Widget button(_TvAction action, IconData icon, String tooltip,
            {String? label, bool active = false, bool large = false}) =>
        TvActionButton(
          key: ValueKey('tv-action-${action.name}'),
          icon: icon,
          tooltip: tooltip,
          label: label,
          active: active,
          large: large,
          enabled: _enabled(action),
          focused: _onActions && _action == action,
          onTap: () {
            setState(() {
              _onActions = true;
              _action = action;
            });
            page._armIdle();
            _activate(action);
          },
        );

    final playing = page._showsPlaying;
    final quality = page._currentQuality;
    return SizedBox(
      height: 58,
      child: Row(
        children: [
          button(_TvAction.previous, Icons.skip_previous_rounded, '上一集'),
          const SizedBox(width: 14),
          button(
              _TvAction.play,
              page._ended
                  ? Icons.replay_rounded
                  : (playing ? Icons.pause_rounded : Icons.play_arrow_rounded),
              page._ended ? '重播' : (playing ? '暫停' : '播放'),
              large: true),
          const SizedBox(width: 14),
          button(_TvAction.next, Icons.skip_next_rounded, '下一集'),
          const Spacer(),
          button(_TvAction.episodes, Icons.video_library_outlined, '選集',
              label: '選集'),
          const SizedBox(width: 10),
          button(
              _TvAction.danmaku,
              page._danmakuOn
                  ? Icons.chat_bubble_outline_rounded
                  : Icons.comments_disabled_outlined,
              page._danmakuOn ? '關閉彈幕' : '開啟彈幕',
              label: page._danmakuOn ? '彈幕 開' : '彈幕 關',
              active: page._danmakuOn),
          const SizedBox(width: 10),
          button(_TvAction.rate, Icons.speed_rounded, '播放速度',
              label: '${page._rate}×'),
          const SizedBox(width: 10),
          button(_TvAction.quality, Icons.high_quality_outlined, '畫質',
              label: quality > 0 ? '${quality}P' : '畫質'),
          const SizedBox(width: 10),
          button(_TvAction.settings, Icons.settings_outlined, '設定',
              label: '設定'),
        ],
      ),
    );
  }

  Widget _panelView() {
    final menu = _menus.last;
    final depth = _menus.length - 1;
    final back = depth > 0 ? '返回鍵　回上一層' : '返回鍵　關閉';

    if (menu == _TvMenu.episodes) {
      final grid = _episodeGrid();
      final cursor = grid.episodes.isEmpty
          ? 0
          : _cursors.last.clamp(0, grid.episodes.length - 1);
      final remote = grid.episodes.any((episode) =>
          !episode.local && !page.store.isDownloaded(episode.videoSn));
      return TvPanel(
        title: '選集',
        subtitle: '${page._seriesName} · 共 ${grid.episodes.length} 集',
        hint: remote ? '空心的集數還沒下載，選了會邊看邊下載' : back,
        width: 420,
        child: LayoutBuilder(builder: (context, box) {
          _viewport = box.maxHeight;
          return ListView.builder(
            key: const ValueKey('tv-menu-episodes'),
            controller: _scrollFor(),
            // 左右各留一點: 字跟標題對齊, 放大的那一格也不會被清單的邊裁掉
            padding: const EdgeInsets.symmetric(horizontal: TvPanel.inset),
            itemCount: grid.lines.length,
            itemExtentBuilder: (index, _) =>
                index < grid.lines.length ? grid.lines[index].extent : null,
            itemBuilder: (context, index) {
              final line = grid.lines[index];
              final header = line.header;
              if (header != null) return TvPanelHeader(header);
              return Padding(
                padding:
                    const EdgeInsets.symmetric(vertical: _kTvEpisodeGap / 2),
                child: Row(children: [
                  for (var cell = 0; cell < _kTvEpisodeColumns; cell++) ...[
                    if (cell > 0) const SizedBox(width: _kTvEpisodeGap),
                    Expanded(
                      child: cell < line.count
                          ? _episodeTile(grid.episodes[line.start + cell],
                              focused: line.start + cell == cursor)
                          : const SizedBox.shrink(),
                    ),
                  ],
                ]),
              );
            },
          );
        }),
      );
    }

    final rows = _rows(menu);
    final cursor = _rowCursor(rows);
    return TvPanel(
      title: _menuTitle(menu),
      hint: back,
      child: LayoutBuilder(builder: (context, box) {
        _viewport = box.maxHeight;
        return ListView.builder(
          key: ValueKey('tv-menu-${menu.name}'),
          controller: _scrollFor(),
          padding: EdgeInsets.zero,
          itemExtent: TvPanelRow.extent,
          itemCount: rows.length,
          itemBuilder: (context, index) {
            final row = rows[index];
            return TvPanelRow(
              label: row.label,
              value: row.value,
              note: row.note,
              icon: row.icon,
              checked: row.checked,
              toggle: row.toggle,
              chevron: row.submenu != null,
              enabled: row.enabled,
              focused: index == cursor,
              onTap: () {
                _cursors[_cursors.length - 1] = index;
                _pickRow(row);
              },
            );
          },
        );
      }),
    );
  }

  Widget _episodeTile(SeriesEpisode episode, {required bool focused}) {
    final downloaded = page.store.isDownloaded(episode.videoSn);
    final label = episode.episode.trim();
    return TvEpisodeTile(
      key: ValueKey('tv-episode-${episode.videoSn}'),
      label: label.isEmpty ? '單集' : label,
      focused: focused,
      current: episode.videoSn == page._sn,
      available: episode.local || downloaded,
      downloaded: downloaded,
      onTap: () => _pickEpisode(episode),
    );
  }
}
