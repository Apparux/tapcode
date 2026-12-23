// 二維碼（web/src/QrCode.tsx：uqr 算出黑白格畫成 SVG）：qr 套件算出黑白格，自己畫；一律白底黑格、糾錯 M、外圍 2 格，
// 任何主題下相機都掃得到。外框（`.qr-code`）：內距 6、1 的框、圓角 10、白底。
import 'package:flutter/widgets.dart';
import 'package:qr/qr.dart';

import '../../theme/theme.dart';
import '../../ui/form.dart' show cssPx;

class QrCodeView extends StatelessWidget {
  const QrCodeView({super.key, required this.text, required this.size, required this.label});

  final String text;

  /// 整個外框多大（CSS 像素）：網頁端的 `<svg width={size}>` 是 border-box，內距 6 與框 1 算在裡面，黑白格（含外圍 2 格）
  /// 畫在扣掉兩邊 7 的那一塊（184 的格子區是 170；以前 App 把格子區畫成 184，外框 198）。
  final double size;
  final String label;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final image = QrImage(QrCode(payload: QrPayload.fromString(text), errorCorrectLevel: QrErrorCorrectLevel.medium));
    return Semantics(
      image: true,
      label: label,
      child: Container(
        width: size * k,
        height: size * k,
        padding: EdgeInsets.all(6 * k),
        decoration: BoxDecoration(
          color: const Color(0xffffffff),
          border: Border.all(color: c.border, width: k),
          borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
        ),
        child: CustomPaint(size: Size.square((size - 14) * k), painter: _QrPainter(image)),
      ),
    );
  }
}

class _QrPainter extends CustomPainter {
  _QrPainter(this.image);

  final QrImage image;

  /// 外圍留白幾格（uqr 的 border: 2）。
  static const border = 2;

  @override
  void paint(Canvas canvas, Size size) {
    final count = image.moduleCount + border * 2;
    final cell = size.width / count;
    canvas.drawRect(Offset.zero & size, Paint()..color = const Color(0xffffffff));
    final dark = Paint()
      ..color = const Color(0xff000000)
      ..isAntiAlias = false;
    final path = Path();
    for (var row = 0; row < image.moduleCount; row++) {
      for (var col = 0; col < image.moduleCount; col++) {
        if (!image.isDark(row, col)) continue;
        path.addRect(Rect.fromLTWH((col + border) * cell, (row + border) * cell, cell, cell));
      }
    }
    canvas.drawPath(path, dark);
  }

  @override
  bool shouldRepaint(_QrPainter old) => old.image != image;
}
