// Windows 的貼上與拖入（windows/runner/clipboard_files.cpp、drop_target.cpp）：Linux 上編不了 Windows 的原生程式，這裡核對
// Dart 認得 Windows 剪貼簿的格式名稱，原生那邊登記了 `tap-code/paste`、`tap-code/drop`，判斷規則跟 lib/logic/composer.dart
// 的 pastedFiles 用同一組類型，建置設定列入新的原始檔與程式庫。真的編譯由 windows-check 負責。
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/composer.dart';

String _read(String path) => File(path).readAsStringSync();

void main() {
  test('Windows 剪貼簿的格式名稱：CF_HDROP 是檔案，HTML Format、Rich Text Format 是富文字，UniformResourceLocatorW 是網址', () {
    expect(hasClipboardFileUrl(const ['CF_HDROP', 'FileNameW']), isTrue);
    expect(hasClipboardFileUrl(const ['CF_DIB', 'PNG']), isFalse);
    expect(hasClipboardRichText(const ['HTML Format', 'CF_UNICODETEXT']), isTrue);
    expect(hasClipboardRtf(const ['Rich Text Format', 'CF_UNICODETEXT']), isTrue);
    expect(hasClipboardRtf(const ['HTML Format']), isFalse);
    expect(hasClipboardUrlType(const ['UniformResourceLocatorW']), isTrue);
    expect(hasClipboardUrlType(const ['UniformResourceLocator']), isTrue);
    expect(hasClipboardRichText(const ['CF_UNICODETEXT', 'CF_DIB']), isFalse);
  });

  test('原生那邊：登記貼上與拖放的通道、用 OLE 初始化、拖放只複製', () {
    final window = _read('windows/runner/flutter_window.cpp');
    expect(window, contains('"tap-code/paste"'));
    expect(window, contains('"tap-code/drop"'));
    expect(window, contains('RegisterDragDrop'));
    expect(window, contains('RevokeDragDrop'));
    for (final method in ['"read"', '"accept"', '"zones"', '"over"', '"leave"', '"drop"']) {
      expect(window, contains(method), reason: method);
    }
    // 交給 Dart 的欄位跟 PasteFiles.decode 讀的一樣。
    for (final key in ['"name"', '"type"', '"data"', '"directory"', '"error"', '"text"', '"types"', '"files"']) {
      expect(window, contains(key), reason: key);
    }
    // 範圍的欄位跟 DropZones.toMap 一樣。
    for (final key in [
      '"x"',
      '"y"',
      '"width"',
      '"height"',
      '"cancelX"',
      '"cancelY"',
      '"cancelWidth"',
      '"cancelHeight"',
    ]) {
      expect(window, contains(key), reason: key);
    }

    final main = _read('windows/runner/main.cpp');
    expect(main, contains('OleInitialize'));
    expect(main, isNot(contains('CoInitializeEx')));

    final drop = _read('windows/runner/drop_target.cpp');
    // 回 DROPEFFECT_MOVE 時檔案總管會刪掉原本的檔案。
    expect(drop, isNot(contains('return DROPEFFECT_MOVE')));
  });

  test('原生的「讀不讀圖片」用跟 pastedFiles 一樣的類型名稱', () {
    final source = _read('windows/runner/clipboard_files.cpp').toLowerCase();
    for (final name in [
      'html format',
      'rich text',
      'uniformresourcelocatorw',
      'uniformresourcelocator',
      'text/uri-list',
    ]) {
      expect(source, contains('"$name"'), reason: name);
    }
    // 上傳上限跟 macOS（AppDelegate.swift 的 PasteFiles.limit）一樣是 25 MB。
    expect(_read('windows/runner/clipboard_files.h'), contains('25 * 1024 * 1024'));
  });

  test('建置設定：列入新的原始檔，連結 WIC 與 uuid', () {
    final cmake = _read('windows/runner/CMakeLists.txt');
    expect(cmake, contains('"clipboard_files.cpp"'));
    expect(cmake, contains('"drop_target.cpp"'));
    expect(cmake, contains('windowscodecs.lib'));
    expect(cmake, contains('uuid.lib'));
  });
}
