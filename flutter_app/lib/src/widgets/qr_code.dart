/// 白底黑碼的 QR 碼. 掃碼設定與電視上連結 Discord 共用.
library;

import 'package:flutter/material.dart';
import 'package:qr/qr.dart';

import '../theme.dart';

class QrCodeView extends StatefulWidget {
  const QrCodeView({
    super.key,
    required this.data,
    required this.semanticLabel,
    this.size = 212,
  });

  final String data;
  final String semanticLabel;
  final double size;

  @override
  State<QrCodeView> createState() => _QrCodeViewState();
}

class _QrCodeViewState extends State<QrCodeView> {
  late QrImage _image = _encode(widget.data);

  static QrImage _encode(String data) => QrImage(QrCode.fromData(
        data: data,
        errorCorrectLevel: QrErrorCorrectLevel.M,
      ));

  @override
  void didUpdateWidget(QrCodeView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) _image = _encode(widget.data);
  }

  @override
  Widget build(BuildContext context) => Semantics(
        label: widget.semanticLabel,
        image: true,
        child: Container(
          width: widget.size,
          height: widget.size,
          decoration: BoxDecoration(
            // 深色主題下也得是白底黑碼, 不然有些相機認不出來
            color: Colors.white,
            borderRadius: BorderRadius.circular(kRadiusSmall),
          ),
          child: CustomPaint(painter: _QrPainter(_image)),
        ),
      );
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.image);

  final QrImage image;

  /// 四周留白四格 —— 規格要的, 少了相機常常對不到焦
  static const int _quiet = 4;

  @override
  void paint(Canvas canvas, Size size) {
    final count = image.moduleCount + _quiet * 2;
    final cell = size.shortestSide / count;
    final paint = Paint()
      ..color = Colors.black
      // 關掉反鋸齒, 相鄰的格子之間才不會透出一條細白線
      ..isAntiAlias = false;
    final path = Path();
    for (var row = 0; row < image.moduleCount; row++) {
      for (var col = 0; col < image.moduleCount; col++) {
        if (!image.isDark(row, col)) continue;
        path.addRect(Rect.fromLTWH(
          (col + _quiet) * cell,
          (row + _quiet) * cell,
          cell + 0.5,
          cell + 0.5,
        ));
      }
    }
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(_QrPainter oldDelegate) => oldDelegate.image != image;
}
