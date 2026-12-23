// 網頁版把檔案拖進會話畫面（網頁端 SessionView.tsx 的 onDragEnter、onDragOver、onDragLeave、onDrop）：Flutter 畫在 canvas 上，
// 頁面自己不收拖放。這裡在整個頁面上聽（捕獲），拖的是檔案（types 有 Files）時照會話畫面交來的範圍決定收不收：
// - dragenter、dragover 一律攔下（不然瀏覽器會打開拖進來的檔案，整頁換掉）；在加入的那一塊 dropEffect 是 copy，在取消區、
//   不在會話畫面上時是 none（鬆手不收，iPhone 上圖片飛回去）。網頁端只在會話畫面上攔，拖到會話欄上鬆手時瀏覽器會打開檔案。
// - 進出元素各算一次（dragenter 加一、dragleave 減一），減到 0 是離開了頁面。
// - 在取消區鬆手時瀏覽器不送 drop，離開的事件也不一定送（iPhone 上拖動中進出元素的次數對不上），只有從頁面裡拖起的會在來源
//   送 dragend；從頁面外拖進來的沒有 dragend，下一次點擊畫面時收起（跟網頁端一樣）。
import 'dart:js_interop';
import 'dart:ui' show Offset, VoidCallback;

import 'package:web/web.dart' as web;

import '../logic/drop_zone.dart' show DropPhase;
import 'paste_files.dart' show PastedFile;

/// 後端上傳的上限（server/src/uploads.rs 的 LIMIT）：超過的不讀進記憶體，輸入卡照後端的回應寫「文件太大」。
const _limit = 25 * 1024 * 1024;

extension type _WebTransferItem._(JSObject _) implements JSObject {
  external String get kind;
  external web.File? getAsFile();
  external _WebFileEntry? webkitGetAsEntry();
}

extension type _WebFileEntry._(JSObject _) implements JSObject {
  external String get name;
  external bool get isDirectory;
  external bool get isFile;
}

bool _isDirectoryReadFailure(web.File file, bool? knownFile, Object error) {
  if (knownFile == true || file.type.isNotEmpty) return false;
  final name = error.isA<web.DOMException>() ? (error as web.DOMException).name : '$error';
  if (name.contains('NotAllowedError') || name.contains('SecurityError')) return false;
  return true;
}

var _installed = false;

void listenDrops({
  required DropPhase? Function(Offset point) over,
  required VoidCallback leave,
  required void Function(Offset point, List<PastedFile> files) drop,
}) {
  if (_installed) return;
  _installed = true;
  var depth = 0;
  var dragging = false;

  bool carriesFiles(web.DragEvent event) {
    final types = event.dataTransfer?.types.toDart ?? const <JSString>[];
    return types.any((type) => type.toDart == 'Files');
  }

  Offset pointOf(web.DragEvent event) => Offset(event.clientX.toDouble(), event.clientY.toDouble());

  void end() {
    depth = 0;
    if (!dragging) return;
    dragging = false;
    leave();
  }

  void enter(web.DragEvent event) {
    if (!carriesFiles(event)) return;
    event.preventDefault();
    depth += 1;
    dragging = true;
    over(pointOf(event));
  }

  void move(web.DragEvent event) {
    if (!carriesFiles(event)) return;
    event.preventDefault();
    dragging = true;
    final phase = over(pointOf(event));
    event.dataTransfer?.dropEffect = phase == DropPhase.add ? 'copy' : 'none';
  }

  void exit(web.DragEvent event) {
    if (depth == 0) return;
    depth -= 1;
    if (depth == 0) end();
  }

  void release(web.DragEvent event) {
    end();
    final transfer = event.dataTransfer;
    if (!carriesFiles(event) || transfer == null) return;
    event.preventDefault();
    final point = pointOf(event);
    final items = transfer.items;
    final entries = <({web.File? file, String name, bool isDir, bool? knownFile})>[];
    for (var at = 0; at < items.length; at++) {
      final rawItem = items[at] as _WebTransferItem;
      if (rawItem.kind != 'file') continue;
      _WebFileEntry? entry;
      try {
        entry = rawItem.webkitGetAsEntry();
      } catch (_) {}
      final file = rawItem.getAsFile();
      final isDir = entry != null && entry.isDirectory;
      final knownFile = entry?.isFile;
      if (file != null) {
        entries.add((file: file, name: file.name, isDir: isDir, knownFile: knownFile));
      } else if (isDir) {
        entries.add((file: null, name: entry.name, isDir: true, knownFile: false));
      }
    }
    if (entries.isEmpty) {
      final list = transfer.files;
      for (var at = 0; at < list.length; at++) {
        final file = list.item(at);
        if (file != null) entries.add((file: file, name: file.name, isDir: false, knownFile: null));
      }
    }
    if (entries.isEmpty) return;
    () async {
      final read = <PastedFile>[];
      for (final entry in entries) {
        if (entry.isDir || entry.file == null) {
          read.add(PastedFile(name: entry.name, type: '', isDirectory: true));
          continue;
        }
        final file = entry.file!;
        final type = file.type.isEmpty ? 'application/octet-stream' : file.type;
        if (file.size > _limit) {
          read.add(PastedFile(name: file.name, type: type));
          continue;
        }
        try {
          final buffer = await file.arrayBuffer().toDart;
          read.add(PastedFile(name: file.name, type: type, bytes: buffer.toDart.asUint8List()));
        } catch (error) {
          if (_isDirectoryReadFailure(file, entry.knownFile, error)) {
            read.add(PastedFile(name: file.name, type: '', isDirectory: true));
          } else {
            read.add(PastedFile(name: file.name, type: type, error: '无法读取文件'));
          }
        }
      }
      drop(point, read);
    }();
  }

  // 用捕獲：在頁面的其他東西收到之前先看。
  web.window.addEventListener('dragenter', enter.toJS, true.toJS);
  web.window.addEventListener('dragover', move.toJS, true.toJS);
  web.window.addEventListener('dragleave', exit.toJS, true.toJS);
  web.window.addEventListener('drop', release.toJS, true.toJS);
  web.window.addEventListener('dragend', ((web.Event _) => end()).toJS, true.toJS);
  web.window.addEventListener('pointerdown', ((web.Event _) => end()).toJS, true.toJS);
}
