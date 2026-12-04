/// Discord 播放動態: 官方 Discord Social SDK (OAuth2 帳號連結 + Rich Presence).
///
/// - 授權: 手機與平板用 SDK 的 Client::Authorize (裝了 Discord App 就跳過去,
///   沒裝就用系統瀏覽器), PKCE 與 token 交換都由 SDK 做. Android TV 沒有瀏覽器
///   可用, 改走 Discord 官方給主機用的 OAuth2 device flow: aniGamerPlus 伺服器向
///   Discord 要代碼、代為輪詢, 電視顯示代碼與 QR 碼讓使用者在手機上授權, 拿到
///   的 token 一樣交給 SDK (UpdateToken + Connect). 範圍只有預設的 presence
///   範圍 (`openid sdk.social_layer_presence`), 不要 `activities.write`; 整個
///   流程都是 public client, 沒有任何 client secret.
/// - token: access / refresh token 存在系統安全儲存區 (Keychain /
///   Keystore), 一個伺服器帳號一份, 換帳號互不相通. 不寫進記錄、不上傳.
/// - 連線: 有在播才連, 停了 30 秒就把 SDK client 整個關掉 (原生端的回呼輪詢
///   也跟著停); 更新至少隔 5 秒, 只在狀態真的變了才送.
/// - 舊版 (Gateway + Discord 使用者 token) 留下的登入資料第一次啟動就刪掉,
///   使用者得用官方授權重新連結. 舊 token 絕不會交給 SDK.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:discord_social_sdk/discord_social_sdk.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../api/client.dart';
import '../api/models.dart';
import '../util/device.dart';
import 'cast.dart';
import 'discord_playback.dart';
import 'prefs.dart';

export 'discord_playback.dart';

/// Discord 在 token 被拒絕時關閉連線用的代碼 (Gateway 4004 / HTTP 401).
const _authCloseCodes = {4004, 401};

/// 舊版存使用者 token 的鍵: `agp-discord-<sha256(伺服器\n帳號)>`
final _legacyKey = RegExp(r'^agp-discord-[0-9a-f]{64}$');

class _Credentials {
  const _Credentials({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAt,
    this.scope = '',
    this.name = '',
  });

  final String accessToken, refreshToken, scope, name;
  final DateTime expiresAt;

  factory _Credentials.from(DiscordTokens tokens, DateTime now, String name) =>
      _Credentials(
          accessToken: tokens.accessToken,
          refreshToken: tokens.refreshToken,
          // 沒說多久就當作官方文件寫的 7 天
          expiresAt: now.add(Duration(
              seconds: tokens.expiresIn > 0 ? tokens.expiresIn : 604800)),
          scope: tokens.scope,
          name: name);

  /// 官方建議: 剩不到 24 小時就先換新的
  bool expiresSoon(DateTime now) =>
      expiresAt.difference(now) < const Duration(hours: 24);

  String encode() => jsonEncode({
        'v': 1,
        'access': accessToken,
        'refresh': refreshToken,
        'expiresAt': expiresAt.millisecondsSinceEpoch,
        'scope': scope,
        'name': name,
      });

  static _Credentials? decode(String? raw) {
    if (raw == null) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map ||
          data['v'] != 1 ||
          data['access'] is! String ||
          data['refresh'] is! String ||
          data['expiresAt'] is! int ||
          (data['access'] as String).isEmpty) {
        return null;
      }
      return _Credentials(
          accessToken: data['access'] as String,
          refreshToken: data['refresh'] as String,
          expiresAt:
              DateTime.fromMillisecondsSinceEpoch(data['expiresAt'] as int),
          scope: data['scope'] is String ? data['scope'] as String : '',
          name: data['name'] is String ? data['name'] as String : '');
    } catch (_) {
      return null;
    }
  }
}

/// Android TV 的 Discord 授權 (OAuth2 device flow) 由 aniGamerPlus 伺服器代辦:
/// 向 Discord 要代碼、照 Discord 規定的間隔輪詢. device_code 不會到電視上.
abstract class DiscordDeviceLink {
  Future<DiscordDeviceCode> start(String applicationId);
  Future<DiscordDevicePoll> poll(String id);
  Future<void> cancel(String id);
}

/// 走目前登入的伺服器 (Dashboard/discord_device.py)
class ServerDiscordDeviceLink implements DiscordDeviceLink {
  ServerDiscordDeviceLink(this.client);
  final AgpClient client;

  @override
  Future<DiscordDeviceCode> start(String applicationId) =>
      client.discordDeviceStart(applicationId);
  @override
  Future<DiscordDevicePoll> poll(String id) => client.discordDevicePoll(id);
  @override
  Future<void> cancel(String id) => client.discordDeviceCancel(id);
}

class DiscordPresence extends ChangeNotifier with WidgetsBindingObserver {
  DiscordPresence(
    this.prefs, {
    FlutterSecureStorage? storage,
    DiscordSdkApi? sdk,
    DiscordDeviceLink? deviceLink,
    bool? platformSupported,
    bool? television,
    DateTime Function()? clock,
    Future<void> Function()? clearLegacyWebData,
    this.updateInterval = const Duration(seconds: 5),
    this.idleDisconnect = const Duration(seconds: 30),
    this.retryDelay = const Duration(seconds: 5),
    this.devicePollUnit = const Duration(seconds: 1),
  })  : _storage = storage ??
            const FlutterSecureStorage(
                iOptions: IOSOptions(
                    accessibility:
                        KeychainAccessibility.first_unlock_this_device)),
        sdk = sdk ?? DiscordSocialSdk(),
        _deviceLink = deviceLink,
        _platformSupported = platformSupported ??
            (!kIsWeb && (Platform.isAndroid || Platform.isIOS)),
        _television = television,
        _clock = clock ?? DateTime.now,
        _clearLegacyWebData = clearLegacyWebData ?? _deleteLegacyWebViewData;

  final Prefs prefs;
  final DiscordSdkApi sdk;
  final FlutterSecureStorage _storage;
  final DiscordDeviceLink? _deviceLink;
  final bool _platformSupported;
  final bool? _television;
  final DateTime Function() _clock;
  final Future<void> Function() _clearLegacyWebData;

  /// 兩次送出之間至少隔多久 (Discord 的動態更新有頻率限制)
  final Duration updateInterval;

  /// 停止播放多久之後斷開 SDK 連線
  final Duration idleDisconnect;

  /// 連不上時第一次重試的間隔, 之後加倍
  final Duration retryDelay;

  /// device flow 的時間單位: Discord 給的間隔與期限都是秒 (測試會調小)
  final Duration devicePollUnit;

  String _scope = '';
  bool _scopeLoaded = false;
  int _generation = 0;
  bool _disposed = false;
  bool _observing = false;
  _Credentials? _credentials;

  DiscordSdkAvailability? _availability;
  bool _sdkReady = false;
  Future<bool>? _sdkStarting;
  Future<void>? _sdkStopping;
  StreamSubscription<DiscordSdkEvent>? _events;

  DiscordClientStatus _clientStatus = DiscordClientStatus.disconnected;
  bool _ready = false, _connecting = false;
  Future<_Credentials?>? _refreshing;
  int _failures = 0;
  String _problem = '';

  /// 正在等使用者在 Discord / 瀏覽器裡按下授權
  bool authorizing = false;

  /// Android TV: 正在顯示的代碼 (給使用者在手機上輸入或掃描)
  DiscordDeviceCode? deviceCode;
  Completer<void>? _deviceCancel;

  DiscordPlayback? _playback, _sent;
  bool _sentOnce = false, _sending = false;
  DateTime _sentAt = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _lastWrite = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime _rateLimitedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _flush, _idle, _retry;
  CastController? _cast;

  // ------------------------------------------------------------------- 狀態

  bool get enabled => prefs.discordPresence;
  bool get linked => _credentials != null;
  String get name => _credentials?.name ?? '';
  DiscordClientStatus get clientStatus => _clientStatus;

  /// Android TV: 授權改走 device flow (由伺服器代辦)
  bool get television =>
      _television ?? (!kIsWeb && Platform.isAndroid && Device.tv);

  /// 這台裝置能不能用 (Android / iOS; Android TV 要透過伺服器授權)
  bool get supported =>
      _platformSupported &&
      (!television || _deviceLink != null) &&
      (_availability?.supported ?? true);

  /// 舊版登入已經刪掉, 還沒用官方授權重新連結
  bool get needsRelink => prefs.discordLegacyNotice && !linked;

  String get unsupportedReason {
    if (!_platformSupported) return 'Discord 播放動態僅支援 Android 與 iOS。';
    if (television && _deviceLink == null) {
      return '這個版本無法在電視上連結 Discord。';
    }
    switch (_availability?.reason) {
      case 'no_application_id':
        return '這個版本沒有設定 Discord 應用程式 ID，無法使用播放動態。';
      default:
        return '這個版本缺少 Discord Social SDK，無法使用播放動態。';
    }
  }

  String get status {
    if (!supported) return unsupportedReason;
    if (authorizing) {
      if (!television) return '等待 Discord 授權…';
      return deviceCode == null ? '正在取得 Discord 連結代碼…' : '請在手機上完成 Discord 授權';
    }
    if (_problem.isNotEmpty) return _problem;
    if (!linked) {
      return needsRelink
          ? '播放動態已改用 Discord 官方授權，舊的登入已移除，請重新連結。'
          : '尚未連結 Discord';
    }
    if (!enabled) return '已連結，動態已關閉';
    switch (_clientStatus) {
      case DiscordClientStatus.ready:
        return _effective != null ? '正在顯示播放動態' : '已連線';
      case DiscordClientStatus.connecting:
      case DiscordClientStatus.connected:
      case DiscordClientStatus.httpWait:
        return '連線中';
      case DiscordClientStatus.reconnecting:
        return '等待重新連線';
      default:
        return _retry != null ? '等待重新連線' : '待播放';
    }
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  DiscordPlayback? get _effective =>
      enabled && linked && supported ? _playback : null;

  String get _storageKey =>
      'agp-discord-oauth-v1-${sha256.convert(utf8.encode(_scope))}';

  /// 設定頁打開時問一次 SDK 在不在 (例如這個版本沒有設定應用程式 ID).
  Future<void> prepare() async {
    if (!_platformSupported || _availability != null) return;
    try {
      _availability = await sdk.availability();
    } catch (_) {/* 留到真的要用時再問 */}
    _changed();
  }

  // ------------------------------------------------------------------- 帳號

  /// 換伺服器 / 換帳號 / 登出. 動態先清掉, SDK 裡的 token 也一起丟掉 ——
  /// 每個帳號只會讀到自己那一份.
  Future<void> useAccount(String server, String username) async {
    final account = username.toLowerCase();
    final scope = '$server\n$account';
    if (_scope == scope && _scopeLoaded) return;
    _abortDeviceFlow();
    final generation = ++_generation;
    _observe();
    _scope = scope;
    _scopeLoaded = false;
    _credentials = null;
    _problem = '';
    _stopFollowingCast();
    _playback = null;
    _cancelTimers();
    _changed();
    await _resetClient();
    await prefs.setDiscordAccount(account);
    await _purgeLegacy();
    if (generation != _generation || _disposed) return;
    _Credentials? stored;
    try {
      stored = _Credentials.decode(await _storage.read(key: _storageKey));
    } catch (_) {
      /* 安全儲存區暫時打不開 (例如還沒解鎖): 當作沒連結. */
    }
    if (generation != _generation || _disposed) return;
    _credentials = stored;
    _scopeLoaded = true;
    _changed();
  }

  /// 用 Discord 官方授權連結帳號.
  Future<void> authorize() async {
    if (!_platformSupported || (television && _deviceLink == null)) {
      throw ApiException(400, unsupportedReason);
    }
    if (authorizing) return;
    final generation = _generation;
    final key = _storageKey;
    authorizing = true;
    _problem = '';
    // 電視: 從這一刻起就能取消 (SDK 還在啟動、代碼還在要的時候也算)
    final cancel = television ? (_deviceCancel = Completer<void>()) : null;
    _changed();
    try {
      if (!await _ensureSdk()) throw ApiException(503, unsupportedReason);
      final tokens = cancel != null
          ? await _authorizeWithCode(generation, cancel)
          : await sdk.authorize();
      var display = '';
      try {
        display = (await sdk.fetchCurrentUser(tokens.accessToken)).name;
      } on DiscordSdkException {
        /* 名字只是顯示用 */
      }
      final next = _Credentials.from(
          tokens, _clock(), String.fromCharCodes(display.runes.take(100)));
      await _storage.write(key: key, value: next.encode());
      if (generation != _generation || _disposed) {
        throw ApiException(409, '帳號已變更，請重新連結');
      }
      final relinked = _credentials != null;
      _credentials = next;
      await prefs.setDiscordLegacyNotice(false);
      _failures = 0;
      if (relinked) {
        // 重新授權 (可能換了 Discord 帳號): 舊連線上的動態清掉, client 整個重建,
        // 不在同一條連線上直接換 token
        _cancelTimers();
        await _resetClient();
      }
      if (_effective != null) _ensureConnected();
    } on DiscordSdkException catch (error) {
      throw ApiException(
          error.httpStatus > 0 ? error.httpStatus : 400, _describe(error));
    } finally {
      if (cancel != null && identical(_deviceCancel, cancel)) {
        _deviceCancel = null;
      }
      authorizing = false;
      // 授權完 (或失敗) 沒在播: client 跟沒播放時一樣閒置一陣子就關掉,
      // 不要因為連結過一次就一直留著回呼輪詢
      if (!_disposed && _effective == null) _armIdle();
      _changed();
    }
  }

  /// Android TV: Discord 官方給主機用的 device flow. 伺服器向 Discord 要代碼,
  /// 電視顯示代碼與 QR 碼, 使用者在手機上授權; 這裡照 Discord 給的間隔問
  /// 伺服器 (伺服器再去問 Discord), 直到授權、拒絕、過期或使用者取消.
  Future<DiscordTokens> _authorizeWithCode(
      int generation, Completer<void> cancel) async {
    final link = _deviceLink!;
    bool stale() => cancel.isCompleted || generation != _generation || _disposed;
    DiscordDeviceCode? code;
    var approved = false;
    try {
      if (stale()) throw ApiException(400, _cancelled);
      final starting =
          link.start(_availability?.applicationId ?? '').timeout(_requestTimeout);
      final DiscordDeviceCode active;
      try {
        code = active = await _unlessCancelled(starting, cancel);
      } on ApiException {
        if (cancel.isCompleted) {
          // 取消時代碼還在路上: 等它回來再請伺服器丟掉
          unawaited(starting
              .then((orphan) => link.cancel(orphan.id))
              .catchError((Object _) {}));
        }
        rethrow;
      }
      if (stale()) throw ApiException(400, _cancelled);
      deviceCode = active;
      _changed();
      final elapsed = Stopwatch()..start();
      final limit = devicePollUnit * (active.expiresIn + 30);
      var interval = active.interval;
      while (true) {
        await _wait(devicePollUnit * interval, cancel);
        if (stale()) throw ApiException(400, _cancelled);
        if (elapsed.elapsed > limit) throw ApiException(408, _codeExpired);
        final DiscordDevicePoll result;
        try {
          result = await _unlessCancelled(
              link.poll(active.id).timeout(_requestTimeout), cancel);
        } on ApiException catch (error) {
          // 伺服器或中間的代理暫時出錯 (5xx): 繼續等, 直到代碼過期
          if (!stale() && error.statusCode >= 500) continue;
          rethrow;
        } on Exception {
          if (stale()) throw ApiException(400, _cancelled);
          continue; // 暫時連不上伺服器或逾時: 等到代碼過期為止
        }
        // 使用者已經按了取消: 就算剛好授權成功也不連結
        if (stale()) throw ApiException(400, _cancelled);
        switch (result.status) {
          case 'approved' when result.approved:
            approved = true;
            return DiscordTokens(
                accessToken: result.accessToken,
                refreshToken: result.refreshToken,
                expiresIn: result.expiresIn,
                scope: result.scope);
          case 'pending':
            if (result.interval > 0) interval = result.interval;
          case 'expired':
            throw ApiException(408, _codeExpired);
          case 'denied':
            throw ApiException(403, '已在 Discord 拒絕這次授權');
          case 'failed':
            throw ApiException(502, 'Discord 拒絕了這次連結，請重新連結。');
          default:
            throw ApiException(502, 'Discord 授權失敗，請稍後再試');
        }
      }
    } finally {
      if (identical(deviceCode, code)) deviceCode = null;
      // 沒拿到 token 就結束 (取消、過期、出錯): 伺服器上那一份也收掉
      if (code != null && !approved) {
        unawaited(link.cancel(code.id).catchError((Object _) {}));
      }
    }
  }

  static const _cancelled = '已取消 Discord 授權';
  static const _codeExpired = 'Discord 連結代碼已過期，請重新連結。';

  /// 跟伺服器的單一次往返最多等這麼久 (斷線時 TCP 可能很久才放棄)
  static const _requestTimeout = Duration(seconds: 30);

  /// 取消時不必等手上的請求回來
  static Future<T> _unlessCancelled<T>(Future<T> work, Completer<void> cancel) =>
      Future.any<T>([
        work,
        cancel.future.then<T>((_) => throw ApiException(400, _cancelled)),
      ]);

  static Future<void> _wait(Duration delay, Completer<void> cancel) {
    final done = Completer<void>();
    final timer = Timer(delay, () {
      if (!done.isCompleted) done.complete();
    });
    unawaited(cancel.future.then((_) {
      timer.cancel();
      if (!done.isCompleted) done.complete();
    }));
    return done.future;
  }

  void _abortDeviceFlow() {
    final cancel = _deviceCancel;
    if (cancel != null && !cancel.isCompleted) cancel.complete();
  }

  /// 授權視窗還開著 (或電視上的代碼還在等) 的時候放棄
  Future<void> cancelAuthorize() async {
    if (!authorizing) return;
    if (_deviceCancel != null) {
      _abortDeviceFlow();
      return;
    }
    if (!_sdkReady) return;
    try {
      await sdk.abortAuthorize();
    } on DiscordSdkException {
      /* 已經結束了 */
    }
  }

  /// 中斷連結: 撤銷 Discord 上的授權 (盡力), 刪掉這個帳號存的 token.
  Future<void> unlink() async {
    final credentials = _credentials;
    final key = _storageKey;
    ++_generation;
    _stopFollowingCast();
    _playback = null;
    _credentials = null;
    _problem = '';
    _cancelTimers();
    _changed();
    if (credentials != null) {
      try {
        if (await _ensureSdk()) {
          await sdk.revokeToken(credentials.refreshToken.isNotEmpty
              ? credentials.refreshToken
              : credentials.accessToken);
        }
      } on DiscordSdkException {
        /* 離線時撤銷不了: 本機照樣刪, 使用者也能在 Discord 的「已授權的應用程式」移除 */
      }
    }
    await _resetClient();
    try {
      await _storage.delete(key: key);
    } catch (_) {/* 下次開啟時讀不到合法格式也會當作沒連結 */}
    _changed();
  }

  Future<void> setEnabled(bool value) async {
    await prefs.setDiscordPresence(value);
    if (value) {
      if (_effective != null) {
        _idle?.cancel();
        _idle = null;
        _ensureConnected();
      }
    } else {
      _armIdle();
    }
    _queue();
    _changed();
  }

  // ------------------------------------------------------------------- 播放

  /// 播放頁每半秒報一次. 真的有變才會送出去.
  void update(
      {required String sn,
      required String title,
      required String episode,
      required double position,
      required double duration,
      required bool playing,
      double rate = 1,
      String cover = ''}) {
    _stopFollowingCast();
    _publish(DiscordPlayback(
        sn: sn,
        title: title,
        episode: episode,
        position: position,
        duration: duration,
        playing: playing,
        rate: rate,
        cover: cover));
  }

  void _publish(DiscordPlayback value) {
    _playback = value;
    if (_effective == null) return;
    _idle?.cancel();
    _idle = null;
    _ensureConnected();
    _queue();
  }

  /// 沒在播了: 清掉動態, 過一陣子斷線.
  void stopPlayback() {
    _stopFollowingCast();
    if (_playback == null) return;
    _playback = null;
    // 沒開過 SDK 就沒有連線要收, 也不留計時器
    if (!_sdkReady) return;
    _queue();
    _armIdle();
    _changed();
  }

  /// 離開播放頁. 還在投放 (Chromecast) 的話改跟著電視, 直到投放結束才清掉.
  void leavePlayback({CastController? cast}) {
    if (_effective != null &&
        cast != null &&
        cast.connected &&
        cast.media != null) {
      _followCast(cast);
      return;
    }
    stopPlayback();
  }

  void _followCast(CastController cast) {
    _stopFollowingCast();
    _cast = cast;
    cast.addListener(_onCast);
    cast.position.addListener(_onCast);
    _onCast();
  }

  void _stopFollowingCast() {
    final cast = _cast;
    if (cast == null) return;
    _cast = null;
    cast.removeListener(_onCast);
    cast.position.removeListener(_onCast);
  }

  void _onCast() {
    final cast = _cast;
    if (cast == null) return;
    final media = cast.media;
    const over = {CastPlayback.idle, CastPlayback.ended, CastPlayback.failed};
    if (!cast.connected || media == null || over.contains(cast.playback)) {
      stopPlayback();
      return;
    }
    final last = _playback;
    _publish(DiscordPlayback(
        sn: media.sn,
        title: media.title,
        episode: media.subtitle,
        position: cast.position.value,
        duration: cast.duration > 0 ? cast.duration : (media.duration ?? 0),
        playing: cast.playback != CastPlayback.paused,
        rate: last != null && last.sn == media.sn ? last.rate : 1,
        cover: media.poster?.toString() ?? ''));
  }

  /// 停止播放一陣子之後把 SDK client 關掉: 不只斷線, 原生端每 100 ms 的回呼
  /// 輪詢也一起停, 背景裡 (投放 / 下載撐著行程時) 不會一直喚醒主執行緒.
  void _armIdle() {
    _idle?.cancel();
    _idle = null;
    if (!_sdkReady) return;
    _idle = Timer(idleDisconnect, () {
      _idle = null;
      if (_effective != null) return;
      if (_sending || authorizing) {
        _armIdle();
        return;
      }
      unawaited(_resetClient().whenComplete(_changed));
    });
  }

  // ------------------------------------------------------------------- 連線

  void _observe() {
    if (_observing) return;
    try {
      WidgetsBinding.instance.addObserver(this);
      _observing = true;
    } catch (_) {/* 沒有 binding (純 Dart 測試) */}
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.detached:
        // App 要結束了: 能清就先清, 來不及的由 Discord 在連線斷掉時收掉
        _stopFollowingCast();
        _playback = null;
        if (_sdkReady) {
          unawaited(sdk.clearRichPresence().catchError((Object _) {}));
          _disconnect();
        }
      case AppLifecycleState.resumed:
        // 網路或背景期間斷過線, 回來時若還在播就接回去
        if (_effective != null && !_ready) {
          _retry?.cancel();
          _retry = null;
          _ensureConnected();
        }
      default:
        break;
    }
  }

  Future<bool> _ensureSdk() {
    if (_sdkReady) return Future.value(true);
    return _sdkStarting ??= _startSdk().whenComplete(() => _sdkStarting = null);
  }

  Future<bool> _startSdk() async {
    if (!_platformSupported) return false;
    // 上一個 client 還在關: 等它關完再建, 免得 initialize 先到、shutdown 後到
    await _sdkStopping;
    final availability = _availability ??= await sdk.availability();
    if (!availability.supported) {
      _changed();
      return false;
    }
    _events ??= sdk.events.listen(_onEvent, onError: (Object _) {});
    await sdk.initialize();
    _sdkReady = true;
    return true;
  }

  /// SDK 自己的 client 整個丟掉 (連同裡面的 token), 下次用到再建新的.
  Future<void> _resetClient() async {
    _ready = false;
    _connecting = false;
    _sent = null;
    _sentOnce = false;
    _clientStatus = DiscordClientStatus.disconnected;
    if (!_sdkReady) return _sdkStopping ?? Future.value();
    _sdkReady = false;
    final stopping = _stopClient();
    _sdkStopping = stopping;
    try {
      await stopping;
    } finally {
      if (identical(_sdkStopping, stopping)) _sdkStopping = null;
    }
  }

  Future<void> _stopClient() async {
    try {
      await sdk.clearRichPresence();
    } on DiscordSdkException {/* 沒連著就沒有要清的 */}
    try {
      await sdk.shutdown();
    } on DiscordSdkException {/* 已經關了 */}
  }

  /// 原生端說 client 不在了 (例如 Activity 重建時被關掉): 下次用到時重建
  void _lostClient(DiscordSdkException error) {
    if (error.code == 'not_initialized' || error.code == 'destroyed') {
      _sdkReady = false;
      _ready = false;
      _clientStatus = DiscordClientStatus.disconnected;
    }
  }

  void _disconnect() {
    _retry?.cancel();
    _retry = null;
    _ready = false;
    _sent = null;
    _sentOnce = false;
    if (_sdkReady) unawaited(sdk.disconnect().catchError((Object _) {}));
    _changed();
  }

  void _ensureConnected() {
    if (_effective == null || _ready || _connecting || _retry != null) return;
    if (_clientStatus == DiscordClientStatus.connecting ||
        _clientStatus == DiscordClientStatus.connected ||
        _clientStatus == DiscordClientStatus.reconnecting) {
      return;
    }
    _connecting = true;
    final generation = _generation;
    unawaited(_connect(generation).whenComplete(() {
      if (generation == _generation) _connecting = false;
    }));
  }

  Future<void> _connect(int generation) async {
    try {
      if (!await _ensureSdk()) return;
      var credentials = _credentials;
      if (credentials == null || generation != _generation) return;
      if (credentials.expiresSoon(_clock())) {
        credentials = await _refresh();
        if (credentials == null || generation != _generation) return;
      }
      await sdk.connect(credentials.accessToken);
    } on DiscordSdkException catch (error) {
      if (generation != _generation) return;
      if (error.invalidGrant) {
        await _revoked();
      } else {
        _lostClient(error);
        _scheduleRetry();
      }
    }
  }

  void _scheduleRetry() {
    if (_retry != null || _effective == null || _disposed) return;
    final delay = retryDelay * (1 << min(_failures++, 5));
    _retry = Timer(delay, () {
      _retry = null;
      _ensureConnected();
    });
    _changed();
  }

  void _onEvent(DiscordSdkEvent event) {
    if (_disposed) return;
    switch (event) {
      case DiscordStatusEvent():
        _clientStatus = event.status;
        final ready = event.status == DiscordClientStatus.ready;
        if (ready && !_ready) {
          // 新的連線上什麼動態都沒有: 重新送一次
          _sent = null;
          _sentOnce = false;
          _failures = 0;
          _problem = '';
        }
        _ready = ready;
        if (event.status == DiscordClientStatus.disconnected) {
          if (event.error == DiscordClientError.unexpectedClose &&
              _authCloseCodes.contains(event.detail)) {
            unawaited(_recoverAuthorization());
          } else if (event.error != DiscordClientError.none) {
            _scheduleRetry();
          }
        }
        _queue();
        _changed();
      case DiscordTokenExpiringEvent():
        unawaited(_renew());
    }
  }

  // ---------------------------------------------------------------- token

  /// 同一時間只換一次. 換到的新 token 先存再用: 舊的那一組此時已經失效.
  Future<_Credentials?> _refresh() =>
      _refreshing ??= _doRefresh().whenComplete(() => _refreshing = null);

  Future<_Credentials?> _doRefresh() async {
    final current = _credentials;
    final generation = _generation;
    final key = _storageKey;
    if (current == null) return null;
    try {
      final tokens = await sdk.refreshToken(current.refreshToken);
      final next = _Credentials.from(tokens, _clock(), current.name);
      try {
        await _storage.write(key: key, value: next.encode());
      } catch (_) {/* 存不進去也先用著, 下次啟動會再要授權 */}
      if (generation != _generation || _disposed) return null;
      _credentials = next;
      return next;
    } on DiscordSdkException catch (error) {
      if (generation != _generation) return null;
      if (error.invalidGrant) {
        await _revoked();
        return null;
      }
      rethrow;
    }
  }

  /// SDK 說 token 快過期了: 換新的, 連著的話直接換上去.
  Future<void> _renew() async {
    try {
      final next = await _refresh();
      if (next != null && _sdkReady) await sdk.connect(next.accessToken);
    } on DiscordSdkException {
      _scheduleRetry();
    }
  }

  /// 連線因為 token 被拒而斷: 換一次 token 再試, 換不到就是被撤銷了.
  Future<void> _recoverAuthorization() async {
    final generation = _generation;
    try {
      final next = await _refresh();
      if (next == null || generation != _generation) return;
      if (_effective != null) await sdk.connect(next.accessToken);
    } on DiscordSdkException {
      if (generation == _generation) _scheduleRetry();
    }
  }

  /// 使用者在 Discord 撤銷了授權、帳號被停用, 或 token 已經不能用.
  Future<void> _revoked() async {
    final key = _storageKey;
    _credentials = null;
    _problem = 'Discord 授權已失效或已被撤銷，請重新連結。';
    _cancelTimers();
    await _resetClient();
    try {
      await _storage.delete(key: key);
    } catch (_) {}
    _changed();
  }

  // ------------------------------------------------------------------- 送出

  bool _needsSend(DateTime now) {
    final target = _effective;
    if (!_sentOnce) return target != null;
    if (target == null) return _sent != null;
    return target.differsFrom(_sent, now.difference(_sentAt));
  }

  void _queue() {
    if (_flush != null || _sending || !_ready || _disposed) return;
    final now = _clock();
    if (!_needsSend(now)) return;
    var at = _lastWrite.add(updateInterval);
    if (_rateLimitedUntil.isAfter(at)) at = _rateLimitedUntil;
    final wait = at.difference(now);
    _flush = Timer(wait.isNegative ? Duration.zero : wait, () {
      _flush = null;
      unawaited(_send());
    });
  }

  Future<void> _send() async {
    final now = _clock();
    if (!_ready || !_needsSend(now)) return;
    final target = _effective;
    final generation = _generation;
    _sending = true;
    _lastWrite = now;
    try {
      if (target == null) {
        await sdk.clearRichPresence();
      } else {
        await sdk.updateRichPresence(target.toActivity(now));
      }
      if (generation != _generation) return;
      _sent = target;
      _sentOnce = true;
      _sentAt = now;
    } on DiscordSdkException catch (error) {
      if (generation != _generation) return;
      _lostClient(error);
      if (!_sdkReady) {
        _ensureConnected();
      } else if (error.retryAfter > 0) {
        _rateLimitedUntil =
            now.add(Duration(milliseconds: (error.retryAfter * 1000).ceil()));
      } else if (error.invalidGrant) {
        unawaited(_recoverAuthorization());
      } else if (!error.transient) {
        // 格式之類的錯誤重送也一樣: 記成送過, 等狀態變了再試
        _sent = target;
        _sentOnce = true;
        _sentAt = now;
      }
    } finally {
      _sending = false;
      _queue();
      _changed();
    }
  }

  void _cancelTimers() {
    _flush?.cancel();
    _idle?.cancel();
    _retry?.cancel();
    _flush = null;
    _idle = null;
    _retry = null;
    _failures = 0;
    _rateLimitedUntil = DateTime.fromMillisecondsSinceEpoch(0);
  }

  // ------------------------------------------------------------- 舊版資料

  /// 舊版把 Discord 使用者 token 存在安全儲存區 (每個伺服器帳號一份), 登入頁的
  /// WebView 也可能留著 discord.com 的資料. 第一次啟動時全部刪掉 —— 只刪,
  /// 不讀出來用.
  Future<void> _purgeLegacy() async {
    if (prefs.discordLegacyPurged) return;
    try {
      final keys = (await _storage.readAll()).keys.where(_legacyKey.hasMatch);
      var removed = false;
      for (final key in keys.toList()) {
        await _storage.delete(key: key);
        removed = true;
      }
      try {
        await _clearLegacyWebData();
      } catch (_) {/* WebView 資料清不掉不影響 token 已經刪掉 */}
      if (removed) await prefs.setDiscordLegacyNotice(true);
      await prefs.setDiscordLegacyPurged(true);
    } catch (_) {
      /* 安全儲存區打不開: 下次啟動再試 */
    }
  }

  static String _describe(DiscordSdkException error) {
    switch (error.code) {
      case 'aborted':
        return '已取消 Discord 授權';
      case 'network':
        return '無法連上 Discord，請檢查網路後再試';
      case 'busy':
        return 'Discord 授權正在進行中';
      case 'unavailable':
      case 'not_initialized':
      case 'destroyed':
        return 'Discord 播放動態目前無法使用，請稍後再試';
      case 'http':
        return error.httpStatus == 429
            ? 'Discord 要求稍後再試'
            : 'Discord 拒絕了這次授權，請再試一次';
      default:
        return 'Discord 授權失敗，請稍後再試';
    }
  }

  /// Discord 的 License-Notices.txt (SDK 內含的開源元件授權), 給授權頁用.
  Future<String?> licenseNotices() async {
    if (!_platformSupported) return null;
    return sdk.licenseNotices();
  }

  @override
  void dispose() {
    _disposed = true;
    _abortDeviceFlow();
    ++_generation;
    _stopFollowingCast();
    _cancelTimers();
    if (_observing) WidgetsBinding.instance.removeObserver(this);
    unawaited(_events?.cancel());
    if (_sdkReady) unawaited(sdk.shutdown().catchError((Object _) {}));
    _credentials = null;
    super.dispose();
  }
}

/// 舊版的 Discord 登入頁是這個 App 唯一用到 WebView 的地方; 它的資料夾整個刪掉.
Future<void> _deleteLegacyWebViewData() async {
  if (kIsWeb) return;
  final Directory dir;
  if (Platform.isAndroid) {
    // <dataDir>/files 的上一層才是 app_webview 所在的地方
    dir = Directory(
        '${(await getApplicationSupportDirectory()).parent.path}/app_webview');
  } else if (Platform.isIOS) {
    dir = Directory('${(await getLibraryDirectory()).path}/WebKit');
  } else {
    return;
  }
  if (await dir.exists()) await dir.delete(recursive: true);
}
