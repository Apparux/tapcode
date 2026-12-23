// 把檔案拖進會話畫面（網頁端 SessionView.tsx 的 dropping、overCancel，styles.css 的 `.drop-hint`）：拖動時會話畫面上方是
// 「移到这里取消」那一塊（在那裡鬆手不加入），其餘地方鬆手就上傳、放進輸入卡。這裡只算位置與名稱，畫面在
// pages/session/drop_hint.dart，平台的拖放在 platform/drop_files.dart。
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

/// 拖著檔案時在哪一塊：加到輸入框，或在取消區（鬆手不加入）。
enum DropPhase { add, cancel }

/// 會話畫面收得下的範圍與上方的取消區（整個畫面的邏輯座標：macOS 視窗內容、iPhone 畫面的點，網頁版的 CSS 像素）。
class DropZones {
  const DropZones({required this.target, required this.cancel});

  /// 照會話畫面的位置算（`.drop-hint` 的 inset 8、`.drop-cancel` 的高 76）：取消區左右離會話畫面的邊 [inset]、頂端離
  /// [top]，高 [height]。
  factory DropZones.of(Rect target, {required double inset, required double top, required double height}) => DropZones(
    target: target,
    cancel: Rect.fromLTWH(target.left + inset, target.top + top, math.max(0, target.width - inset * 2), height),
  );

  /// 原生那邊交回來的（`toMap` 的反向）；缺欄位時是 null。
  static DropZones? fromMap(Map<Object?, Object?>? raw) {
    double? at(String key) => (raw?[key] as num?)?.toDouble();
    final values = [for (final key in _keys) at(key)];
    if (values.any((value) => value == null)) return null;
    final v = values.cast<double>();
    return DropZones(target: Rect.fromLTWH(v[0], v[1], v[2], v[3]), cancel: Rect.fromLTWH(v[4], v[5], v[6], v[7]));
  }

  static const _keys = ['x', 'y', 'width', 'height', 'cancelX', 'cancelY', 'cancelWidth', 'cancelHeight'];

  final Rect target;
  final Rect cancel;

  /// 在這一點鬆手會怎樣；不在會話畫面上時是 null（不收、不顯示提示）。取消區含邊線（網頁端 overCancel 的 >=、<=）。
  DropPhase? phaseAt(Offset point) {
    if (!target.contains(point)) return null;
    final inCancel =
        point.dx >= cancel.left && point.dx <= cancel.right && point.dy >= cancel.top && point.dy <= cancel.bottom;
    return inCancel ? DropPhase.cancel : DropPhase.add;
  }

  /// 交給原生那邊（它在拖動中要當下回答收不收，不能等 Dart）。
  Map<String, double> toMap() => {
    'x': target.left,
    'y': target.top,
    'width': target.width,
    'height': target.height,
    'cancelX': cancel.left,
    'cancelY': cancel.top,
    'cancelWidth': cancel.width,
    'cancelHeight': cancel.height,
  };

  @override
  bool operator ==(Object other) => other is DropZones && other.target == target && other.cancel == cancel;

  @override
  int get hashCode => Object.hash(target, cancel);

  @override
  String toString() => 'DropZones($target, cancel: $cancel)';
}

/// 從對話裡拖出來的圖（App 自己的拖動，網頁端是瀏覽器把 `<img>` 當成檔案交過來）上傳時的名稱與類型：照內容認 PNG、JPEG、
/// GIF、WebP、SVG；工具寫入的圖片檔、回覆裡的圖有路徑時用它的檔名（換成實際的副檔名），沒有時叫 image。
({String name, String type}) draggedImageFile(Uint8List bytes, {String? path}) {
  final (type, ext) = _imageKind(bytes);
  var stem = 'image';
  // data: 的圖沒有檔名；網址去掉查詢與錨點。
  final base = path == null || path.toLowerCase().startsWith('data:')
      ? ''
      : path.split('?').first.split('#').first.split(RegExp(r'[/\\]')).last;
  if (base.isNotEmpty) {
    final dot = base.lastIndexOf('.');
    final name = dot > 0 ? base.substring(0, dot) : base;
    if (name.isNotEmpty) stem = _decoded(name);
  }
  return (name: '$stem.$ext', type: type);
}

String _decoded(String name) {
  try {
    return Uri.decodeComponent(name);
  } catch (_) {
    // 不完整的 % 編碼、不是 UTF-8 的照原樣。
    return name;
  }
}

(String, String) _imageKind(Uint8List b) {
  bool starts(List<int> sig, [int at = 0]) {
    if (b.length < at + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (b[at + i] != sig[i]) return false;
    }
    return true;
  }

  if (starts(const [0x89, 0x50, 0x4e, 0x47])) return ('image/png', 'png');
  if (starts(const [0xff, 0xd8, 0xff])) return ('image/jpeg', 'jpg');
  if (starts(const [0x47, 0x49, 0x46, 0x38])) return ('image/gif', 'gif');
  // RIFF....WEBP
  final webp = starts(const [0x52, 0x49, 0x46, 0x46]) && starts(const [0x57, 0x45, 0x42, 0x50], 8);
  if (webp) return ('image/webp', 'webp');
  final head = String.fromCharCodes(b.sublist(0, math.min(b.length, 1024)));
  if (head.trimLeft().startsWith('<') && head.contains('<svg')) return ('image/svg+xml', 'svg');
  return ('image/png', 'png');
}
