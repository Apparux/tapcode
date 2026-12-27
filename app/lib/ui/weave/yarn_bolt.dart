// 一匹織好的布：把格子（lib/logic/yarn.dart）交給著色器，烘成一段一段的圖片。
//
// 著色器每一點要算十幾次雜訊，直接畫在畫面上的話，同一個視窗裡只要有別的東西在動（轉圈、游標），整塊布每一格都要重算。
// 所以平常只畫烘好的圖片，只有手指附近那一小塊即時算（[YarnBolt.paintLight]）。
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../logic/yarn.dart';

/// 保留原色的範圍（左、上、右、下，以紗計；右、下不含）。
typedef YarnKeep = (int, int, int, int);

/// 紗的著色器；裝置不支援時是 null，頁面只顯示文字清單，不顯示布。
class YarnShader {
  YarnShader._();

  static const _asset = 'shaders/yarn.frag';
  static Future<ui.FragmentProgram?>? _loading;
  static ui.FragmentProgram? _program;

  /// 載入過就直接給，不再等一輪。這次沒載到（網頁版網路中斷）時，下次再試。
  static FutureOr<ui.FragmentProgram?> load() => _program ?? (_loading ??= _load());

  static Future<ui.FragmentProgram?> _load() async {
    try {
      return _program = await ui.FragmentProgram.fromAsset(_asset);
    } catch (e) {
      debugPrint('織布的著色器無法載入：$e');
      return null;
    } finally {
      _loading = null;
    }
  }
}

/// 格子圖：連續幾條緯線一張，大小在各平台的貼圖上限之內。
class _Sheet {
  _Sheet(this.first, this.rows, this.image);

  final int first;
  final int rows;
  final ui.Image image;
}

class _TileKey {
  const _TileKey(this.from, this.to, this.thread, this.keep);

  final int from;
  final int to;

  /// 一條紗幾個實際像素。
  final double thread;

  /// null 是原色的那一張；有值是「其餘褪色」的那一張。
  final YarnKeep? keep;

  @override
  bool operator ==(Object other) =>
      other is _TileKey && other.from == from && other.to == to && other.thread == thread && other.keep == keep;

  @override
  int get hashCode => Object.hash(from, to, thread, keep);
}

/// 織好、可以畫的布。用完要 [dispose]。
class YarnBolt<G extends YarnCells> {
  YarnBolt._(this.grid, this._program, this._sheets);

  /// 一張格子圖有幾條緯線是自己的，另外多帶幾條給跨過邊界的那一段用。
  static const _sheetRows = 768;
  static const _sheetSpare = 260;

  /// 一段最多幾條緯線（要放得進一張格子圖）。
  static const maxTileRows = 256;

  /// 同時留著幾張烘好的圖片。
  static const _maxTiles = 24;

  static Future<YarnBolt<G>?> weave<G extends YarnCells>(G grid) async {
    final program = await YarnShader.load();
    if (program == null || grid.width == 0 || grid.height == 0) return null;
    final sheets = <_Sheet>[];
    for (var at = 0; at < grid.height; at += _sheetRows) {
      final first = math.max(0, at - 2), last = math.min(grid.height, at + _sheetRows + _sheetSpare);
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(
        grid.cells(first, last),
        grid.width * 3,
        last - first,
        ui.PixelFormat.rgba8888,
        done.complete,
      );
      sheets.add(_Sheet(first, last - first, await done.future));
    }
    return YarnBolt._(grid, program, sheets);
  }

  final G grid;
  final ui.FragmentProgram _program;
  final List<_Sheet> _sheets;
  final Map<_TileKey, ui.Image> _tiles = {};
  ui.FragmentShader? _light;
  bool _disposed = false;

  void _uniforms(
    ui.FragmentShader shader,
    _Sheet sheet, {
    required Offset origin,
    required double thread,
    required double pixel,
    required YarnKeep? keep,
    required double fade,
    Offset touch = Offset.zero,
    double strength = 0,
  }) {
    final insert = grid.insert, dyes = grid.dyes;
    final (l, t, r, b) = keep ?? (0, 0, grid.width, grid.height);
    final values = <double>[
      grid.width.toDouble(), grid.height.toDouble(), //
      sheet.first.toDouble(), sheet.rows.toDouble(), //
      origin.dx, origin.dy, //
      thread, pixel, dyes.dark ? 1 : 0, //
      insert == null ? 1e6 : insert.end.toDouble(),
      insert == null ? 0 : insert.rows.toDouble(), //
      touch.dx, touch.dy, strength, //
      l.toDouble(), t.toDouble(), r.toDouble(), b.toDouble(), //
      fade, //
      dyes.linenB.r / 255, dyes.linenB.g / 255, dyes.linenB.b / 255,
    ];
    for (var i = 0; i < values.length; i++) {
      shader.setFloat(i, values[i]);
    }
    shader.setImageSampler(0, sheet.image);
  }

  _Sheet _sheetFor(int row) => _sheets[math.min(row ~/ _sheetRows, _sheets.length - 1)];

  /// 烘好的一段：第 [from] 到 [to] 條緯線（不含），一條紗 [thread] 個實際像素；上下各多一個像素，接縫才不會透光。
  ui.Image _tile(int from, int to, double thread, YarnKeep? keep) {
    final key = _TileKey(from, to, thread, keep);
    final hit = _tiles.remove(key);
    if (hit != null) return _tiles[key] = hit;
    final width = (grid.width * thread).ceil(), height = ((to - from) * thread).ceil() + 2;
    final shader = _program.fragmentShader();
    _uniforms(
      shader,
      _sheetFor(from),
      origin: Offset(0, 1 - from * thread),
      thread: thread,
      pixel: 1,
      keep: keep,
      fade: keep == null ? 0 : 1,
    );
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()), Paint()..shader = shader);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(width, height);
    picture.dispose();
    shader.dispose();
    while (_tiles.length >= _maxTiles) {
      _tiles.remove(_tiles.keys.first)!.dispose();
    }
    return _tiles[key] = image;
  }

  /// 整塊烘成一張圖片（只有幾條緯線的小塊用；大塊的布用 [paintTile] 分段）。上下各多一個像素。呼叫的人負責 dispose。
  ui.Image bake(double thread) {
    assert(grid.height <= maxTileRows, '太高的布要分段');
    return _tile(0, grid.height, thread, null).clone();
  }

  /// 把第 [from] 到 [to] 條緯線畫進 [rect]。[fade] 是褪色的進度：原色的圖上疊一張褪色的，不必每一格重算。
  void paintTile(
    Canvas canvas,
    Rect rect,
    int from,
    int to, {
    required double thread,
    YarnKeep? keep,
    double fade = 0,
  }) {
    if (_disposed || to <= from) return;
    final src = Rect.fromLTWH(0, 1, grid.width * thread, (to - from) * thread);
    final paint = Paint()..filterQuality = FilterQuality.medium;
    if (keep == null || fade < 1) canvas.drawImageRect(_tile(from, to, thread, null), src, rect, paint);
    if (keep != null && fade > 0) {
      canvas.drawImageRect(
        _tile(from, to, thread, keep),
        src,
        rect,
        paint..color = Color.fromRGBO(0, 0, 0, fade.clamp(0, 1)),
      );
    }
  }

  /// 手指附近的光：[touch] 是在布上的位置（以紗計），[strength] 0–1。[origin] 是布的左上角，[thread] 是一條紗的寬度（邏輯像素）。
  void paintLight(
    Canvas canvas, {
    required Offset origin,
    required double thread,
    required double pixelRatio,
    required Offset touch,
    required double strength,
    YarnKeep? keep,
    double fade = 0,
  }) {
    if (_disposed || strength <= 0.01) return;
    const reach = 70.0;
    final top = (touch.dy - reach).floor().clamp(0, grid.height),
        bottom = (touch.dy + reach).ceil().clamp(0, grid.height);
    final left = math.max(0.0, touch.dx - reach), right = math.min(grid.width.toDouble(), touch.dx + reach);
    if (bottom <= top || right <= left) return;
    final shader = _light ??= _program.fragmentShader();
    _uniforms(
      shader,
      _sheetFor(top),
      origin: origin,
      thread: thread,
      pixel: 1 / pixelRatio,
      keep: keep,
      fade: keep == null ? 0 : fade,
      touch: touch,
      strength: strength,
    );
    canvas.drawRect(
      Rect.fromLTRB(
        origin.dx + left * thread,
        origin.dy + top * thread,
        origin.dx + right * thread,
        origin.dy + bottom * thread,
      ),
      Paint()..shader = shader,
    );
  }

  /// 系統收回顯示記憶體之後（App 從背景回來）重新烘。
  void dropTiles() {
    for (final image in _tiles.values) {
      image.dispose();
    }
    _tiles.clear();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    dropTiles();
    _light?.dispose();
    for (final s in _sheets) {
      s.image.dispose();
    }
  }
}
