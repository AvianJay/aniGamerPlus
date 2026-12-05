/// 本機偏好設定. 網頁版用 localStorage, 這裡是 SharedPreferences,
/// 鍵名刻意沿用同一組 (agp-*), 兩邊的行為才對得起來.
library;

import 'dart:convert';
import 'dart:math';

import 'package:shared_preferences/shared_preferences.dart';

import 'tv_remote_protocol.dart';

class Favourite {
  final String name;
  final String alias;
  final String sn;
  final int res;
  final String cover;
  final int added;

  Favourite({
    required this.name,
    this.alias = '',
    this.sn = '',
    this.res = 0,
    this.cover = '',
    int? added,
  }) : added = added ?? DateTime.now().millisecondsSinceEpoch;

  factory Favourite.fromJson(Map<String, dynamic> json) => Favourite(
        name: (json['name'] ?? '').toString(),
        alias: (json['alias'] ?? '').toString(),
        sn: (json['sn'] ?? '').toString(),
        res: json['res'] is int
            ? json['res'] as int
            : int.tryParse('${json['res']}') ?? 0,
        cover: (json['cover'] ?? '').toString(),
        added: json['added'] is int
            ? json['added'] as int
            : int.tryParse('${json['added']}') ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'alias': alias,
        'sn': sn,
        'res': res,
        'cover': cover,
        'added': added,
      };

  /// agp-shell.js 的 favSame(): 片庫名或站上名對到一個就算同一部
  bool matches(String? a, String? b) {
    final candidates = <String>{
      if (a != null && a.isNotEmpty) a,
      if (b != null && b.isNotEmpty) b,
    };
    return candidates.contains(name) ||
        (alias.isNotEmpty && candidates.contains(alias));
  }
}

class Prefs {
  Prefs._(this._sp);

  final SharedPreferences _sp;
  static Prefs? _instance;

  static Prefs get instance {
    final value = _instance;
    if (value == null) {
      throw StateError('Prefs.load() 還沒跑完');
    }
    return value;
  }

  static Future<Prefs> load() async {
    _instance ??= Prefs._(await SharedPreferences.getInstance());
    return _instance!;
  }

  // ------------------------------------------------------------------ 伺服器

  static const _kServer = 'agp-server';
  static const _kToken = 'agp-token';
  static const _kServerHistory = 'agp-server-history';

  String get server => _sp.getString(_kServer) ?? '';
  Future<void> setServer(String value) async {
    await _sp.setString(_kServer, value);
    final history = serverHistory.toList()..remove(value);
    history.insert(0, value);
    await _sp.setStringList(_kServerHistory, history.take(8).toList());
  }

  List<String> get serverHistory =>
      _sp.getStringList(_kServerHistory) ?? const [];

  String get token => _sp.getString(_kToken) ?? '';
  Future<void> setToken(String value) => _sp.setString(_kToken, value);
  Future<void> clearToken() => _sp.remove(_kToken);

  // -------------------------------------------------------------- 播放器偏好

  double get volume => _sp.getDouble('agp-volume') ?? 1.0;
  Future<void> setVolume(double value) => _sp.setDouble('agp-volume', value);

  double get brightness => _sp.getDouble('agp-brightness') ?? 1.0;
  Future<void> setBrightness(double value) =>
      _sp.setDouble('agp-brightness', value);

  /// An explicit choice takes precedence over the phone/tablet default.
  bool playerLevelGestures({required bool isTablet}) =>
      _sp.getBool('agp-player-level-gestures') ?? isTablet;
  Future<void> setPlayerLevelGestures(bool value) =>
      _sp.setBool('agp-player-level-gestures', value);

  /// 輕點進度條就跳到點的位置 (播放頁跟遙控電視頁都是). 太容易誤觸, 預設關,
  /// 只能拖曳. 這是新的鍵, 舊版升上來的人沒存過它, 一樣從關的開始.
  bool get playerTapSeek => _sp.getBool('agp-player-tap-seek') ?? false;
  Future<void> setPlayerTapSeek(bool value) =>
      _sp.setBool('agp-player-tap-seek', value);

  double get rate => _sp.getDouble('agp-rate') ?? 1.0;
  Future<void> setRate(double value) => _sp.setDouble('agp-rate', value);

  bool get discordPresence => _sp.getBool('agp-discord-presence') ?? false;
  String get discordAccount => _sp.getString('agp-discord-account') ?? '';
  Future<void> setDiscordAccount(String value) =>
      _sp.setString('agp-discord-account', value);
  Future<void> setDiscordPresence(bool value) =>
      _sp.setBool('agp-discord-presence', value);

  /// 舊版 (Gateway + 使用者 token) 留在裝置上的 Discord 登入資料清過了沒
  bool get discordLegacyPurged =>
      _sp.getBool('agp-discord-legacy-purged-v1') ?? false;
  Future<void> setDiscordLegacyPurged(bool value) =>
      _sp.setBool('agp-discord-legacy-purged-v1', value);

  /// 清掉舊版登入之後, 設定頁要提醒一次「請用官方授權重新連結」
  bool get discordLegacyNotice =>
      _sp.getBool('agp-discord-legacy-notice') ?? false;
  Future<void> setDiscordLegacyNotice(bool value) =>
      _sp.setBool('agp-discord-legacy-notice', value);

  bool get danmakuOn => _sp.getBool('agp-danmaku') ?? true;
  Future<void> setDanmakuOn(bool value) => _sp.setBool('agp-danmaku', value);

  /// aniskip-first / danmaku-first / aniskip-only / danmaku-only / off
  String get openingSkipMode =>
      _sp.getString('agp-opening-skip') ?? 'aniskip-first';
  Future<void> setOpeningSkipMode(String value) =>
      _sp.setString('agp-opening-skip', value);

  bool get pipEnabled => _sp.getBool('agp-pip-enabled') ?? true;
  Future<void> setPipEnabled(bool value) =>
      _sp.setBool('agp-pip-enabled', value);

  /// 播放中回到桌面 / 切到別的 App 時自動縮進子母畫面
  bool get pipAuto => _sp.getBool('agp-pip-auto') ?? true;
  Future<void> setPipAuto(bool value) => _sp.setBool('agp-pip-auto', value);

  /// 100 / 75 / 50 / 25
  int get danmakuOpacity => _sp.getInt('agp-danmaku-opacity') ?? 100;
  Future<void> setDanmakuOpacity(int value) =>
      _sp.setInt('agp-danmaku-opacity', value);

  /// 1 = 全畫面, 0.75 / 0.5 / 0.25
  double get danmakuArea => _sp.getDouble('agp-danmaku-area') ?? 1.0;
  Future<void> setDanmakuArea(double value) =>
      _sp.setDouble('agp-danmaku-area', value);

  double get danmakuScale => _sp.getDouble('agp-danmaku-scale') ?? 1.0;
  Future<void> setDanmakuScale(double value) =>
      _sp.setDouble('agp-danmaku-scale', value);

  double get danmakuSpeed => _sp.getDouble('agp-danmaku-speed') ?? 1.0;
  Future<void> setDanmakuSpeed(double value) =>
      _sp.setDouble('agp-danmaku-speed', value);

  /// contain / cover / fill
  String get aspect => _sp.getString('agp-aspect') ?? 'contain';
  Future<void> setAspect(String value) => _sp.setString('agp-aspect', value);

  bool get autoNext => _sp.getBool('agp-auto-next') ?? true;
  Future<void> setAutoNext(bool value) => _sp.setBool('agp-auto-next', value);

  /// 線上播放預設用幾 P. 跟 downloadResolution 分開存 —— 一個是「我在這支手機上
  /// 想看多清楚」, 另一個是「我要存多大一份到手機裡」, 常常不是同一個答案
  int get playbackResolution => _sp.getInt('agp-play-res') ?? 1080;
  Future<void> setPlaybackResolution(int value) =>
      _sp.setInt('agp-play-res', value);

  // ------------------------------------------------------------------ 下載器

  /// 手機端要下幾 P
  String get downloadResolution => _sp.getString('agp-dl-res') ?? '1080';
  Future<void> setDownloadResolution(String value) =>
      _sp.setString('agp-dl-res', value);

  bool get downloadDanmaku => _sp.getBool('agp-dl-danmu') ?? true;
  Future<void> setDownloadDanmaku(bool value) =>
      _sp.setBool('agp-dl-danmu', value);

  bool get downloadAutoDeleteWatched =>
      _sp.getBool('agp-dl-auto-delete-watched') ?? false;
  Future<void> setDownloadAutoDeleteWatched(bool value) =>
      _sp.setBool('agp-dl-auto-delete-watched', value);

  bool get downloadWifiOnly => _sp.getBool('agp-dl-wifi') ?? false;
  Future<void> setDownloadWifiOnly(bool value) =>
      _sp.setBool('agp-dl-wifi', value);

  int get downloadConcurrency => _sp.getInt('agp-dl-jobs') ?? 1;
  Future<void> setDownloadConcurrency(int value) =>
      _sp.setInt('agp-dl-jobs', value);

  /// 線上播放要不要走本機的影片快取 (把檔頭留在手機上, 下次開快一點).
  ///
  /// 有開關是因為它擋在播放器跟伺服器中間: 萬一在某個網路環境下反而更糟,
  /// 關掉就直連, 不必等新版.
  bool get videoCache => _sp.getBool('agp-video-cache') ?? true;
  Future<void> setVideoCache(bool value) =>
      _sp.setBool('agp-video-cache', value);

  // -------------------------------------------------------------------- 外觀

  /// system / dark / light
  String get themeMode => _sp.getString('agp-theme') ?? 'system';
  Future<void> setThemeMode(String value) => _sp.setString('agp-theme', value);

  // -------------------------------------------------------------------- 更新

  /// stable / nightly
  String get updateChannel => _sp.getString('agp-update-channel') ?? 'stable';
  Future<void> setUpdateChannel(String value) =>
      _sp.setString('agp-update-channel', value);

  bool get updateAutoCheck => _sp.getBool('agp-update-auto-check') ?? true;
  Future<void> setUpdateAutoCheck(bool value) =>
      _sp.setBool('agp-update-auto-check', value);

  /// auto / trollstore / sidestore / altstore
  String get iosInstaller => _sp.getString('agp-ios-installer') ?? 'auto';
  Future<void> setIosInstaller(String value) =>
      _sp.setString('agp-ios-installer', value);

  /// 開 App 時自動檢查到的這個 build 被按了「略過這版」, 就不再自己跳出來
  int get skippedUpdateBuild => _sp.getInt('agp-update-skip') ?? 0;
  Future<void> setSkippedUpdateBuild(int value) =>
      _sp.setInt('agp-update-skip', value);

  // ---------------------------------------------------------------- 手機遙控

  /// 這台裝置自己的隨機 id: 電視靠它認得配對過的手機, 手機靠它認得電視
  String get deviceId {
    var value = _sp.getString('agp-device-id') ?? '';
    if (value.isEmpty) {
      final random = Random.secure();
      value =
          List<String>.generate(16, (_) => random.nextInt(16).toRadixString(16))
              .join();
      _sp.setString('agp-device-id', value);
    }
    return value;
  }

  /// 電視: 讓手機連進來遙控
  bool get remoteEnabled => _sp.getBool('agp-remote-enabled') ?? true;
  Future<void> setRemoteEnabled(bool value) =>
      _sp.setBool('agp-remote-enabled', value);

  /// 電視: 配對過的手機
  List<PairedPhone> get pairedPhones => [
        for (final item in _readList('agp-remote-phones'))
          PairedPhone.fromJson(item)
      ];
  Future<void> setPairedPhones(List<PairedPhone> phones) => _sp.setString(
      'agp-remote-phones', jsonEncode([for (final p in phones) p.toJson()]));

  /// 手機: 連過的電視
  List<TvDevice> get remoteTvs =>
      [for (final item in _readList('agp-remote-tvs')) TvDevice.fromJson(item)];
  Future<void> setRemoteTvs(List<TvDevice> tvs) => _sp.setString(
      'agp-remote-tvs', jsonEncode([for (final tv in tvs) tv.toJson()]));

  List<Map<String, dynamic>> _readList(String key) {
    final raw = _sp.getString(key);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return const [];
      return [
        for (final item in list)
          if (item is Map) item.cast<String, dynamic>()
      ];
    } catch (_) {
      return const [];
    }
  }

  // -------------------------------------------------------------------- 收藏

  List<String> get searchHistory =>
      _sp.getStringList('agp-search-history') ?? const [];

  Future<void> rememberSearch(String raw) async {
    final query = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (query.isEmpty) return;
    final history =
        searchHistory.where((e) => e.toLowerCase() != query.toLowerCase());
    await _sp.setStringList(
        'agp-search-history', [query, ...history].take(12).toList());
  }

  Future<void> removeSearch(String query) async => _sp.setStringList(
      'agp-search-history', searchHistory.where((e) => e != query).toList());

  Future<void> clearSearchHistory() async => _sp.remove('agp-search-history');

  static const _kFavs = 'agp-favs';

  List<Favourite> get favourites {
    final raw = _sp.getString(_kFavs);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw);
      if (list is! List) return [];
      return list
          .whereType<Map>()
          .map((e) => Favourite.fromJson(e.cast<String, dynamic>()))
          .toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> saveFavourites(List<Favourite> favourites) => _sp.setString(
      _kFavs, jsonEncode(favourites.map((f) => f.toJson()).toList()));

  bool isFavourite(String? name, [String? alias]) =>
      favourites.any((f) => f.matches(name, alias));

  Future<bool> toggleFavourite(Favourite entry) async {
    final list = favourites;
    final index = list.indexWhere((f) => f.matches(entry.name, entry.alias));
    if (index >= 0) {
      list.removeAt(index);
      await saveFavourites(list);
      return false;
    }
    list.insert(0, entry);
    await saveFavourites(list);
    return true;
  }

  // ------------------------------------------------- 離線時給首頁用的快取

  Future<void> cacheJson(String key, Object value) =>
      _sp.setString('agp-cache-$key', jsonEncode(value));

  dynamic readCachedJson(String key) {
    final raw = _sp.getString('agp-cache-$key');
    if (raw == null || raw.isEmpty) return null;
    try {
      return jsonDecode(raw);
    } catch (_) {
      return null;
    }
  }

  /// 只丟掉離線副本, 帳號、偏好與已下載的影片都不動
  Future<void> clearCache() async {
    final keys =
        _sp.getKeys().where((key) => key.startsWith('agp-cache-')).toList();
    for (final key in keys) {
      await _sp.remove(key);
    }
  }
}
