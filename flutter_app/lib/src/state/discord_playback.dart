/// 播放狀態 → Discord Rich Presence 的對應.
///
/// 跟送出去的方式 (Discord Social SDK) 分開, 純函式, 方便測.
library;

import 'dart:math';

import 'package:discord_social_sdk/discord_social_sdk.dart';

/// 動態的名字. 照樣送出, 但 discordpp.h 註明 Client::UpdateRichPresence 會用
/// Developer Portal 上的 Application 名稱蓋掉它: 實際顯示的是 Application 名稱,
/// 所以那邊要取名為 aniGamerPlus (見 docs/discord-social-sdk.md).
const discordActivityName = 'aniGamerPlus';

/// 暫停時第三行的後綴
const discordPausedSuffix = ' · 已暫停';

/// 正在看的那一集.
class DiscordPlayback {
  const DiscordPlayback({
    required this.sn,
    required this.title,
    required this.episode,
    required this.position,
    required this.duration,
    required this.playing,
    this.rate = 1,
    this.cover = '',
  });

  final String sn, title, episode;

  /// 封面網址. 只有公開的 https 網址會交給 Discord (外部圖片).
  final String cover;

  /// 秒
  final double position, duration;
  final double rate;
  final bool playing;

  double get _speed => rate.isFinite && rate > 0 ? rate : 1.0;
  double get _position => position.isFinite ? max(0.0, position) : 0.0;
  double get _duration => duration.isFinite ? max(0.0, duration) : 0.0;

  /// Discord 的動態. 開始 / 結束時間照播放速度換算, 暫停時不帶時間 (Discord 會
  /// 一直往前數, 暫停了還在跑反而不對).
  DiscordActivity toActivity(DateTime now) {
    final pos = _position, length = _duration, speed = _speed;
    final timed = playing && length > pos;
    final ms = now.millisecondsSinceEpoch;
    final image = discordImageUrl(cover);
    return DiscordActivity(
      type: DiscordActivityType.watching,
      name: discordActivityName,
      details: discordText(title, fallback: '動畫'),
      state: discordText(playing ? episode : '$episode$discordPausedSuffix',
          fallback: playing ? '播放中' : '已暫停'),
      startMs: timed ? ms - (pos / speed * 1000).round() : null,
      endMs: timed ? ms + ((length - pos) / speed * 1000).round() : null,
      largeImage: image,
      largeText: image.isEmpty ? '' : discordText(title, fallback: ''),
    );
  }

  /// 跟上次送出去的比, 值不值得再送一次. 播放中的位置會自己往前走, 所以拿
  /// 「照上次的速度推算現在應該在哪」來比, 差超過兩秒才算是跳轉.
  bool differsFrom(DiscordPlayback? last, Duration sinceSent) {
    if (last == null) return true;
    final expected = last._position +
        (last.playing ? sinceSent.inMilliseconds / 1000 * last._speed : 0);
    return sn != last.sn ||
        title != last.title ||
        episode != last.episode ||
        cover != last.cover ||
        playing != last.playing ||
        _speed != last._speed ||
        (_duration - last._duration).abs() > 1 ||
        (_position - expected).abs() > 2;
  }
}

/// Discord 的 details / state 要 2 到 128 個字. 依 UTF-16 長度截, 不切開代理對.
String discordText(String value, {required String fallback, int maxLength = 128}) {
  var text = value.trim();
  if (text.length < 2) text = fallback;
  if (text.isEmpty) return '';
  if (text.length < 2) text = '$text ';
  if (text.length <= maxLength) return text;
  var end = maxLength;
  final unit = text.codeUnitAt(end - 1);
  if (unit >= 0xD800 && unit <= 0xDBFF) end -= 1;
  return text.substring(0, end);
}

/// 只把公開的 https 圖片交給 Discord: 區網伺服器的位址 Discord 抓不到,
/// 帶帳密的網址更不該外流. 長度上限 300 字.
String discordImageUrl(String url) {
  final uri = Uri.tryParse(url.trim());
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      _privateHost(uri.host)) {
    return '';
  }
  final text = uri.toString();
  return text.length <= 300 ? text : '';
}

bool _privateHost(String host) {
  final lower = host.toLowerCase();
  if (lower == 'localhost' || lower.endsWith('.local') || !lower.contains('.')) {
    return true;
  }
  final parts = lower.split('.');
  if (parts.length != 4 || parts.any((p) => int.tryParse(p) == null)) {
    return false;
  }
  final a = int.parse(parts[0]), b = int.parse(parts[1]);
  return a == 10 ||
      a == 127 ||
      (a == 169 && b == 254) ||
      (a == 172 && b >= 16 && b <= 31) ||
      (a == 192 && b == 168) ||
      (a == 100 && b >= 64 && b <= 127);
}
