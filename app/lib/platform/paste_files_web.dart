// 網頁版在輸入卡貼上截圖或檔案（網頁端 Composer.tsx 的 onPaste）：⌘／Ctrl＋V 與瀏覽器選單的「粘贴」由瀏覽器貼進 Flutter 的
// 輸入框（只有文字）。這裡在頁面上聽 paste 事件（先於輸入框收到），輸入卡有焦點、剪貼簿裡有要上傳的檔案時攔下來（不貼
// 文字），讀出內容交給輸入卡；其他情況照常交給瀏覽器。
import 'dart:js_interop';

import 'package:flutter/foundation.dart' show ValueChanged;
import 'package:web/web.dart' as web;

import '../logic/composer.dart' show pastedFiles;
import 'paste_files.dart' show PastedFile;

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

void listenPaste(ValueChanged<List<PastedFile>>? Function() target) {
  if (_installed) return;
  _installed = true;
  void paste(web.ClipboardEvent event) {
    final receive = target();
    final data = event.clipboardData;
    if (receive == null || data == null) return;
    final items = data.items;
    final entries = <({web.File? file, String name, String type, bool isDir, bool? knownFile})>[];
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
        entries.add((file: file, name: file.name, type: file.type, isDir: isDir, knownFile: knownFile));
      } else if (isDir) {
        entries.add((file: null, name: entry.name, type: '', isDir: true, knownFile: false));
      }
    }
    if (entries.isEmpty) {
      final list = data.files;
      for (var at = 0; at < list.length; at++) {
        final file = list.item(at);
        if (file != null) {
          entries.add((file: file, name: file.name, type: file.type, isDir: false, knownFile: null));
        }
      }
    }
    final types = [for (final type in data.types.toDart) type.toDart];
    final kinds = pastedFiles(
      entries,
      data.getData('text/plain'),
      (entry) => entry.type,
      types: types,
      isDirectory: (entry) => entry.isDir,
    );
    if (kinds.isEmpty) return;
    event.preventDefault();
    event.stopPropagation();
    () async {
      final read = <PastedFile>[];
      for (final entry in kinds) {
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
      if (read.isNotEmpty) receive(read);
    }();
  }

  // 用捕獲：在 Flutter 的輸入框收到之前先看。
  web.window.addEventListener('paste', paste.toJS, true.toJS);
}
