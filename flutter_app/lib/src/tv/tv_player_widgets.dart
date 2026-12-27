/// 電視播放器的零件: 進度條、按鈕、右側面板、提示卡.
///
/// 這裡沒有任何一個東西自己拿焦點. 電視播放器整頁只有一個焦點節點 (見
/// pages/watch_page_tv.dart), 「現在停在哪一格」是它算出來、再用 [focused]
/// 傳下來的 —— 畫面怎麼重建都不會掉焦點, 實體遙控器跟手機遙控走的也是同一條路.
///
/// 尺寸一律照電視的觀看距離抓: 字不小於 14, 能選的東西不矮於 44, 選到的那一格
/// 整塊反白 (三公尺外一圈細框幾乎看不出來).
library;

import 'package:flutter/material.dart';

import '../theme.dart';
import '../util/format.dart';

/// 電視畫面的邊界跟共用顏色.
///
/// 很多電視會把畫面四周裁掉一圈 (overscan), 所以所有東西都離邊緣 5% —— 以電視
/// 慣用的 960×540 邏輯尺寸來說就是 48 / 27.
class TvLayout {
  TvLayout._();

  static const double safeX = 48;
  static const double safeY = 27;

  /// 反白那一格上面的字
  static const Color ink = Color(0xFF0E1013);

  /// 沒選到的按鈕的底
  static const Color glass = Color(0x29FFFFFF);
  static const Color panel = Color(0xF4101216);
  static const Color dim = Color(0xB3FFFFFF);
}

const List<Shadow> _kTextShadow = [
  Shadow(color: Color(0xB3000000), blurRadius: 6),
];

// ----------------------------------------------------------------- 進度條

/// 進度條本身. 不處理按鍵 —— 左右要跳多遠是播放頁決定的.
class TvSeekBar extends StatelessWidget {
  const TvSeekBar({
    super.key,
    required this.position,
    required this.duration,
    this.buffered = 0,
    this.focused = false,
    this.scrubFrom,
    this.marks = const [],
    this.onSeek,
  });

  /// 畫出來的位置 (秒). 拖曳中是要跳去的地方
  final double position;
  final double duration;

  /// 已經載好 / 已經下載到哪裡 (秒)
  final double buffered;
  final bool focused;

  /// 拖曳中: 影片實際還在哪裡. 留一個記號, 看得出往哪邊拖了多遠
  final double? scrubFrom;

  /// 片頭 / 片尾的範圍 (秒), 在軌道上標出來
  final List<(double, double)> marks;

  /// 用滑鼠 / 觸控點在軌道上
  final ValueChanged<double>? onSeek;

  static const double height = 28;

  /// 兩端留給圓點的寬度
  static const double inset = 10;

  /// 第 [seconds] 秒在寬度 [width] 的進度條上是哪個 x
  static double xOf(double seconds, double duration, double width) {
    final usable = width - inset * 2;
    if (duration <= 0 || usable <= 0) return inset;
    return inset + (seconds / duration).clamp(0.0, 1.0) * usable;
  }

  @override
  Widget build(BuildContext context) {
    final bar = CustomPaint(
      size: const Size(double.infinity, height),
      painter: _SeekPainter(
        position: position,
        duration: duration,
        buffered: buffered,
        focused: focused,
        scrubFrom: scrubFrom,
        marks: marks,
      ),
    );
    final seek = onSeek;
    return Semantics(
      label: '播放進度',
      value: '${formatPlayerClock(position)} / ${formatPlayerClock(duration)}',
      child: seek == null
          ? bar
          : LayoutBuilder(
              builder: (context, constraints) => GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (details) {
                  final usable = constraints.maxWidth - inset * 2;
                  if (usable <= 0 || duration <= 0) return;
                  final ratio =
                      ((details.localPosition.dx - inset) / usable).clamp(0, 1);
                  seek(ratio * duration);
                },
                child: bar,
              ),
            ),
    );
  }
}

class _SeekPainter extends CustomPainter {
  _SeekPainter({
    required this.position,
    required this.duration,
    required this.buffered,
    required this.focused,
    required this.scrubFrom,
    required this.marks,
  });

  final double position;
  final double duration;
  final double buffered;
  final bool focused;
  final double? scrubFrom;
  final List<(double, double)> marks;

  @override
  void paint(Canvas canvas, Size size) {
    final thickness = focused ? 8.0 : 5.0;
    final top = (size.height - thickness) / 2;
    final radius = Radius.circular(thickness / 2);
    double x(double seconds) => TvSeekBar.xOf(seconds, duration, size.width);
    RRect span(double from, double to) =>
        RRect.fromLTRBR(from, top, to, top + thickness, radius);

    const left = TvSeekBar.inset;
    final right = size.width - TvSeekBar.inset;
    if (right <= left) return;

    canvas.drawRRect(span(left, right), Paint()..color = const Color(0x47FFFFFF));
    if (buffered > 0) {
      canvas.drawRRect(
          span(left, x(buffered)), Paint()..color = const Color(0x73FFFFFF));
    }
    final played = x(position);
    canvas.drawRRect(span(left, played), Paint()..color = AgpColors.bahamut);

    // 片頭 / 片尾: 疊一條淡淡的暖色, 在青色跟白色上都看得出來
    final mark = Paint()..color = const Color(0xCCFFC857);
    for (final (from, to) in marks) {
      if (duration <= 0 || to <= from) continue;
      canvas.drawRect(
          Rect.fromLTRB(x(from), top + thickness - 2, x(to), top + thickness),
          mark);
    }

    final origin = scrubFrom;
    if (origin != null) {
      canvas.drawRect(
          Rect.fromCenter(
              center: Offset(x(origin), size.height / 2),
              width: 3,
              height: thickness + 8),
          Paint()..color = Colors.white);
    }

    if (focused) {
      final centre = Offset(played, size.height / 2);
      canvas.drawCircle(centre, 12, Paint()..color = const Color(0x4D00B5D4));
      canvas.drawCircle(centre, TvSeekBar.inset - 1, Paint()..color = Colors.white);
    }
  }

  @override
  bool shouldRepaint(_SeekPainter old) =>
      old.position != position ||
      old.duration != duration ||
      old.buffered != buffered ||
      old.focused != focused ||
      old.scrubFrom != scrubFrom ||
      old.marks != marks;
}

/// 時間 + 進度條 + 片長那一整列, 拖曳中在圓點上方多一個「要跳去哪」的泡泡.
class TvSeekRow extends StatelessWidget {
  const TvSeekRow({
    super.key,
    required this.position,
    required this.duration,
    this.buffered = 0,
    this.focused = false,
    this.scrubFrom,
    this.note = '',
    this.marks = const [],
    this.onSeek,
  });

  final double position;
  final double duration;
  final double buffered;
  final bool focused;

  /// 不是 null = 正在拖曳, 值是影片實際還在的位置
  final double? scrubFrom;

  /// 泡泡裡的第二行 (例如「尚未下載到這裡」)
  final String note;
  final List<(double, double)> marks;
  final ValueChanged<double>? onSeek;

  static const double _bubbleWidth = 148;

  @override
  Widget build(BuildContext context) {
    final origin = scrubFrom;
    final time = TextStyle(
      fontSize: 18,
      height: 1,
      fontWeight: FontWeight.w700,
      color: origin != null ? AgpColors.bahamut : Colors.white,
      fontFeatures: const [FontFeature.tabularFigures()],
      shadows: _kTextShadow,
    );
    return Row(
      children: [
        Text(formatPlayerClock(position), style: time),
        const SizedBox(width: 6),
        Expanded(
          child: LayoutBuilder(builder: (context, constraints) {
            final width = constraints.maxWidth;
            return Stack(
              clipBehavior: Clip.none,
              children: [
                TvSeekBar(
                  key: const ValueKey('tv-seek-bar'),
                  position: position,
                  duration: duration,
                  buffered: buffered,
                  focused: focused,
                  scrubFrom: origin,
                  marks: marks,
                  onSeek: onSeek,
                ),
                if (origin != null)
                  Positioned(
                    left: (TvSeekBar.xOf(position, duration, width) -
                            _bubbleWidth / 2)
                        .clamp(0.0, (width - _bubbleWidth).clamp(0.0, width)),
                    bottom: TvSeekBar.height + 4,
                    width: _bubbleWidth,
                    child: _SeekBubble(
                      target: position,
                      delta: position - origin,
                      note: note,
                    ),
                  ),
              ],
            );
          }),
        ),
        const SizedBox(width: 6),
        Text(formatPlayerClock(duration),
            style: time.copyWith(color: TvLayout.dim)),
      ],
    );
  }
}

class _SeekBubble extends StatelessWidget {
  const _SeekBubble(
      {required this.target, required this.delta, required this.note});

  final double target;
  final double delta;
  final String note;

  @override
  Widget build(BuildContext context) {
    final sign = delta >= 0 ? '+' : '−';
    return Container(
      key: const ValueKey('tv-seek-bubble'),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xEB101216),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: AgpColors.lineStrong),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(formatPlayerClock(target),
              style: const TextStyle(
                  fontSize: 24,
                  height: 1.1,
                  fontWeight: FontWeight.w800,
                  color: Colors.white,
                  fontFeatures: [FontFeature.tabularFigures()])),
          const SizedBox(height: 2),
          Text(note.isNotEmpty ? note : '$sign${formatClock(delta.abs())}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: 14,
                  height: 1.2,
                  fontWeight: FontWeight.w700,
                  color: note.isNotEmpty ? TvLayout.dim : AgpColors.bahamut,
                  fontFeatures: const [FontFeature.tabularFigures()])),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------------ 按鈕

/// 控制列上的一顆鍵. 沒給 [label] 是圓的 (播放 / 上一集 / 下一集), 給了是膠囊.
class TvActionButton extends StatelessWidget {
  const TvActionButton({
    super.key,
    required this.icon,
    required this.tooltip,
    this.label,
    this.focused = false,
    this.enabled = true,
    this.active = false,
    this.large = false,
    this.onTap,
  });

  final IconData icon;

  /// 給螢幕報讀用的名字 (圓的那幾顆畫面上沒有字)
  final String tooltip;
  final String? label;
  final bool focused;
  final bool enabled;

  /// 開著的開關 (彈幕): 沒選到時圖示換成青色
  final bool active;
  final bool large;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final foreground = !enabled
        ? const Color(0x52FFFFFF)
        : focused
            ? TvLayout.ink
            : (active ? AgpColors.bahamut : Colors.white);
    final size = large ? 58.0 : 46.0;
    final text = label;
    final content = text == null
        ? SizedBox(
            width: size,
            child: Icon(icon, size: large ? 34 : 25, color: foreground))
        : Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, size: 21, color: foreground),
              const SizedBox(width: 8),
              Text(text,
                  maxLines: 1,
                  style: TextStyle(
                      fontSize: 15.5,
                      height: 1.1,
                      fontWeight: FontWeight.w700,
                      color: foreground,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ]),
          );
    return Semantics(
      button: true,
      enabled: enabled,
      focusable: enabled,
      focused: focused,
      label: tooltip,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: Transform.scale(
          scale: focused ? 1.1 : 1,
          child: Container(
            height: size,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: focused
                  ? Colors.white
                  : (enabled ? TvLayout.glass : const Color(0x12FFFFFF)),
              borderRadius: BorderRadius.circular(size / 2),
              boxShadow: focused
                  ? const [BoxShadow(color: Color(0x66000000), blurRadius: 14)]
                  : null,
            ),
            child: content,
          ),
        ),
      ),
    );
  }
}

/// 遙控器上那顆鍵長什麼樣 (「OK」「返回」), 放在提示文字前面.
class TvKeyCap extends StatelessWidget {
  const TvKeyCap(this.label, {super.key, this.dark = false});

  final String label;

  /// 放在白底上
  final bool dark;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: dark ? TvLayout.ink : const Color(0x33FFFFFF),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label,
          style: const TextStyle(
              fontSize: 12.5,
              height: 1.15,
              fontWeight: FontWeight.w800,
              color: Colors.white)),
    );
  }
}

/// 畫面上的小狀態 (緩衝中、下載進度、剛剛做了什麼).
class TvStatusChip extends StatelessWidget {
  const TvStatusChip({super.key, required this.text, this.icon});

  final String text;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
      decoration: BoxDecoration(
        color: const Color(0xB8000000),
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (icon != null) ...[
          Icon(icon, size: 18, color: Colors.white),
          const SizedBox(width: 8),
        ],
        Flexible(
          child: Text(text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 15.5,
                  height: 1.2,
                  fontWeight: FontWeight.w700,
                  color: Colors.white,
                  fontFeatures: [FontFeature.tabularFigures()])),
        ),
      ]),
    );
  }
}

// ------------------------------------------------------------------ 提示卡

/// 「即將跳過片頭」「即將播放下一集」那張卡.
///
/// 上面沒有可以移來移去的按鈕: 確認鍵就是接受, 返回鍵就是取消, 卡片只是把這
/// 兩件事寫出來. 這樣它跳出來的時候左右鍵照樣是快轉倒退, 不會被它搶走.
class TvOfferCard extends StatelessWidget {
  const TvOfferCard({
    super.key,
    required this.title,
    required this.action,
    required this.onAction,
    required this.onCancel,
    this.detail = '',
    this.armed = true,
    this.actionKey,
    this.cancelKey,
  });

  final String title;
  final String detail;
  final String action;
  final VoidCallback onAction;
  final VoidCallback onCancel;

  /// 現在按確認鍵會不會接受. 游標在底下那排按鈕上時不會 (確認鍵要按那顆鈕),
  /// 這時候主按鈕畫成空心的.
  final bool armed;
  final Key? actionKey;
  final Key? cancelKey;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 330,
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
      decoration: BoxDecoration(
        color: const Color(0xE0101216),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: AgpColors.lineStrong),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(title,
              style: const TextStyle(
                  fontSize: 14,
                  height: 1.2,
                  color: TvLayout.dim,
                  fontWeight: FontWeight.w700)),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(detail,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 17,
                    height: 1.25,
                    color: Colors.white,
                    fontWeight: FontWeight.w700)),
          ],
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
              child: GestureDetector(
                key: actionKey,
                behavior: HitTestBehavior.opaque,
                onTap: onAction,
                child: Container(
                  height: 46,
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    color: armed ? Colors.white : Colors.transparent,
                    borderRadius: BorderRadius.circular(23),
                    border: armed ? null : Border.all(color: Colors.white70),
                  ),
                  child: Row(children: [
                    if (armed) ...[
                      const TvKeyCap('OK', dark: true),
                      const SizedBox(width: 8),
                    ],
                    Expanded(
                      child: Text(action,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          textAlign: armed ? TextAlign.start : TextAlign.center,
                          style: TextStyle(
                              fontSize: 16,
                              height: 1.1,
                              fontWeight: FontWeight.w800,
                              color: armed ? TvLayout.ink : Colors.white,
                              fontFeatures: const [
                                FontFeature.tabularFigures()
                              ])),
                    ),
                  ]),
                ),
              ),
            ),
            const SizedBox(width: 14),
            GestureDetector(
              key: cancelKey,
              behavior: HitTestBehavior.opaque,
              onTap: onCancel,
              child: const SizedBox(
                height: 46,
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  TvKeyCap('返回'),
                  SizedBox(width: 7),
                  Text('取消',
                      style: TextStyle(
                          fontSize: 15.5,
                          color: Colors.white,
                          fontWeight: FontWeight.w700)),
                ]),
              ),
            ),
          ]),
        ],
      ),
    );
  }
}

// ------------------------------------------------------------------ 右側面板

/// 從右邊蓋上來的面板 (設定、選集). 左邊那一大半還看得到影片.
class TvPanel extends StatelessWidget {
  const TvPanel({
    super.key,
    required this.title,
    required this.child,
    this.subtitle = '',
    this.hint = '',
    this.width = 380,
  });

  final String title;
  final String subtitle;

  /// 最底下那一行操作說明
  final String hint;
  final double width;
  final Widget child;

  /// 面板的內距. 右邊留的是整個畫面的安全邊界.
  static const double padLeft = 20;
  static const double padRight = TvLayout.safeX - 12;

  /// 標題、清單裡的字離內距再縮多少. 反白的那一格會佔到這一段, 所以字對齊的
  /// 是這條線, 不是面板的內距.
  static const double inset = 14;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerRight,
      child: Container(
        key: const ValueKey('tv-panel'),
        width: width,
        height: double.infinity,
        decoration: const BoxDecoration(
          color: TvLayout.panel,
          border: Border(left: BorderSide(color: AgpColors.lineStrong)),
        ),
        padding: const EdgeInsets.fromLTRB(
            padLeft, TvLayout.safeY, padRight, TvLayout.safeY - 9),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(left: inset),
              child: Text(title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      fontSize: 23,
                      height: 1.2,
                      fontWeight: FontWeight.w800,
                      color: Colors.white)),
            ),
            if (subtitle.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: inset, top: 3),
                child: Text(subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 14, height: 1.3, color: TvLayout.dim)),
              ),
            const SizedBox(height: 12),
            Expanded(child: child),
            if (hint.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(left: inset, top: 8),
                child: Text(hint,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 13.5,
                        height: 1.3,
                        color: Color(0x8FFFFFFF))),
              ),
          ],
        ),
      ),
    );
  }
}

/// 面板裡的一列.
class TvPanelRow extends StatelessWidget {
  const TvPanelRow({
    super.key,
    required this.label,
    this.value = '',
    this.note = '',
    this.icon,
    this.focused = false,
    this.checked = false,
    this.chevron = false,
    this.toggle,
    this.enabled = true,
    this.onTap,
  });

  final String label;

  /// 右邊那個目前的值
  final String value;

  /// 標題底下的小字
  final String note;
  final IconData? icon;
  final bool focused;

  /// 這一列就是現在用的那個選項
  final bool checked;

  /// 點下去還有下一層
  final bool chevron;

  /// 開關: null = 這一列不是開關
  final bool? toggle;
  final bool enabled;
  final VoidCallback? onTap;

  /// 一列佔多高 (含列跟列之間的空隙). 面板靠它算要捲到哪.
  static const double extent = 54;

  @override
  Widget build(BuildContext context) {
    final foreground = focused
        ? TvLayout.ink
        : (enabled ? Colors.white : const Color(0x66FFFFFF));
    final secondary = focused ? const Color(0xA6000000) : TvLayout.dim;
    final on = toggle;
    return Semantics(
      button: true,
      enabled: enabled,
      focusable: enabled,
      focused: focused,
      selected: checked,
      toggled: on,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: Container(
          height: extent - 4,
          margin: const EdgeInsets.only(bottom: 4),
          padding: const EdgeInsets.symmetric(horizontal: TvPanel.inset),
          decoration: BoxDecoration(
            color: focused ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(children: [
            if (icon != null) ...[
              Icon(icon, size: 22, color: foreground),
              const SizedBox(width: 12),
            ],
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 17,
                          height: 1.2,
                          fontWeight:
                              focused ? FontWeight.w800 : FontWeight.w600,
                          color: foreground)),
                  if (note.isNotEmpty)
                    Text(note,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                            fontSize: 12.5, height: 1.25, color: secondary)),
                ],
              ),
            ),
            if (value.isNotEmpty) ...[
              const SizedBox(width: 10),
              Text(value,
                  maxLines: 1,
                  style: TextStyle(
                      fontSize: 15.5,
                      height: 1.2,
                      fontWeight: FontWeight.w600,
                      color: secondary,
                      fontFeatures: const [FontFeature.tabularFigures()])),
            ],
            if (on != null) ...[
              const SizedBox(width: 10),
              _TogglePill(on: on, focused: focused),
            ],
            if (checked) ...[
              const SizedBox(width: 10),
              Icon(Icons.check_rounded,
                  size: 24, color: focused ? TvLayout.ink : AgpColors.bahamut),
            ],
            if (chevron) ...[
              const SizedBox(width: 2),
              Icon(Icons.chevron_right_rounded, size: 24, color: secondary),
            ],
          ]),
        ),
      ),
    );
  }
}

class _TogglePill extends StatelessWidget {
  const _TogglePill({required this.on, required this.focused});

  final bool on;
  final bool focused;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 46,
      height: 26,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: on
            ? AgpColors.bahamut
            : (focused ? const Color(0x29000000) : const Color(0x29FFFFFF)),
        borderRadius: BorderRadius.circular(13),
      ),
      child: Text(on ? '開' : '關',
          style: TextStyle(
              fontSize: 13.5,
              height: 1.1,
              fontWeight: FontWeight.w800,
              color: on
                  ? Colors.white
                  : (focused ? const Color(0xA6000000) : TvLayout.dim))),
    );
  }
}

/// 面板裡的小標 (選集的分組名稱).
class TvPanelHeader extends StatelessWidget {
  const TvPanelHeader(this.text, {super.key});

  final String text;

  static const double extent = 34;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: extent,
      alignment: Alignment.bottomLeft,
      padding: const EdgeInsets.only(bottom: 6),
      child: Text(text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
              fontSize: 14,
              height: 1.2,
              fontWeight: FontWeight.w700,
              color: TvLayout.dim)),
    );
  }
}

/// 選集裡的一格.
class TvEpisodeTile extends StatelessWidget {
  const TvEpisodeTile({
    super.key,
    required this.label,
    this.focused = false,
    this.current = false,
    this.available = true,
    this.downloaded = false,
    this.onTap,
  });

  final String label;
  final bool focused;

  /// 正在播的那一集
  final bool current;

  /// 片庫裡有. false = 選了會邊看邊下載, 畫成空心的
  final bool available;

  /// 這台裝置上有離線檔
  final bool downloaded;
  final VoidCallback? onTap;

  static const double height = 46;

  @override
  Widget build(BuildContext context) {
    final Color background;
    final Color foreground;
    if (focused) {
      background = Colors.white;
      foreground = TvLayout.ink;
    } else if (current) {
      background = AgpColors.bahamut;
      foreground = Colors.white;
    } else if (available) {
      background = TvLayout.glass;
      foreground = Colors.white;
    } else {
      background = Colors.transparent;
      foreground = TvLayout.dim;
    }
    return Semantics(
      button: true,
      focusable: true,
      focused: focused,
      selected: current,
      label: label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Transform.scale(
          scale: focused ? 1.08 : 1,
          child: Container(
            height: height,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 5),
            decoration: BoxDecoration(
              color: background,
              borderRadius: BorderRadius.circular(10),
              border: focused && current
                  ? Border.all(color: AgpColors.bahamut, width: 3)
                  : (!available && !focused
                      ? Border.all(color: AgpColors.lineStrong)
                      : null),
            ),
            child: Stack(
              alignment: Alignment.center,
              children: [
                ExcludeSemantics(
                  child: Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 16.5,
                          height: 1.15,
                          fontWeight: focused || current
                              ? FontWeight.w800
                              : FontWeight.w600,
                          color: foreground,
                          fontFeatures: const [FontFeature.tabularFigures()])),
                ),
                if (downloaded)
                  Positioned(
                    top: 5,
                    right: 0,
                    child: Icon(Icons.circle,
                        size: 6,
                        color: focused || !current
                            ? AgpColors.bahamut
                            : Colors.white),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 播放器蓋在影片上的那兩道漸層 (上面墊片名, 下面墊控制列).
class TvScrim extends StatelessWidget {
  const TvScrim({super.key, this.top = true});

  /// false = 只要下面那一道 (只露出進度條的時候)
  final bool top;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [
              top ? const Color(0xB3000000) : Colors.transparent,
              Colors.transparent,
              Colors.transparent,
              const Color(0xD9000000),
            ],
            stops: const [0, 0.3, 0.5, 1],
          ),
        ),
      ),
    );
  }
}
