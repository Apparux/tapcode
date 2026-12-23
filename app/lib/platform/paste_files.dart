// 在輸入卡貼上截圖或檔案（網頁端 Composer.tsx 的 onPaste）：讀出剪貼簿裡的檔案，交給有焦點的輸入卡上傳。
// - 實體鍵盤的 ⌘／Ctrl＋V：輸入卡的 PasteTextIntent 經 [PasteFiles.read] 問原生那邊（平台通道 `tap-code/paste`）剪貼簿裡
//   的檔案、文字與類型清單，依 [PasteFiles.filesToUpload] 判斷上傳或貼上文字（pages/session/composer.dart 的 _PasteAction）。
// - 系統的「粘贴」（iPhone 長按輸入框的選單、Mac 選單列的「编辑 → 粘贴」）：輸入卡拿到焦點、能收檔案時（[PasteFiles.focus]
//   送 `accept`），iOS 原生那邊經 `paste` 交來要上傳的檔案；Mac 選單列經 `menuPaste` 觸發目前焦點元件的 [PasteTextIntent]，
//   與 ⌘V 走同一條路（會話輸入卡由 `_PasteAction` 問 `read` 決定上傳或貼文字，一般輸入框走 Flutter 原生貼上，保留輸入法組字範圍）。
// - Android：原生只有 `read`（android/app/src/main/kotlin/com/tapcode/client/PasteFiles.kt），鍵盤上方工具列的「粘贴」鍵與
//   實體鍵盤的 Ctrl＋V 都經它。長按的選單是 Flutter 自己畫的，原生攔不到，剪貼簿只有截圖時選單裡沒有「粘贴」。
// - Windows：原生只有 `read`（windows/runner/clipboard_files.cpp），Ctrl＋V 經它讀檔案總管拷貝的檔案（CF_HDROP）與截圖、
//   瀏覽器拷貝的圖片（PNG，沒有時把 CF_DIB 轉成 PNG）；`accept` 不需要記住，直接回應。
// - 網頁版：瀏覽器自己貼文字，這裡聽頁面的 paste 事件（paste_files_web.dart），有要上傳的檔案時攔下來交給輸入卡。
// 上傳與貼文字的判斷統一收斂於 logic/composer.dart 的 pastedFiles。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../logic/composer.dart' show pastedFiles;
import 'paste_files_none.dart' if (dart.library.js_interop) 'paste_files_web.dart' as browser;

/// 從剪貼簿或拖放拿到的一個項目：名稱、MIME 類型與內容。超過後端上傳上限時原生不讀內容（[bytes] 是 null，會話頁顯示「文件太大」）；
/// 資料夾時 [isDirectory] 為 true，會話頁顯示「不支持上传文件夹」；原生或瀏覽器讀取失敗時帶 [error] 供頁面顯示失敗原因。
class PastedFile {
  const PastedFile({required this.name, required this.type, this.bytes, this.isDirectory = false, this.error});

  final String name;
  final String type;
  final Uint8List? bytes;
  final bool isDirectory;
  final String? error;
}

/// 剪貼簿這一刻的內容：檔案、文字與剪貼簿類型識別碼清單（未回報類型時 [types] 為 null）。
typedef ClipboardFiles = ({List<PastedFile> files, String text, List<String>? types});

class PasteFiles {
  const PasteFiles._();

  static const _channel = MethodChannel('tap-code/paste');

  /// 有焦點、能收檔案的輸入卡（同時只有一個）與它收檔案的方法。
  static Object? _owner;
  static ValueChanged<List<PastedFile>>? _receive;
  static var _listening = false;

  /// 輸入卡拿到焦點、能收檔案：之後系統的「粘贴」與網頁的 paste 事件裡的檔案交給它。
  static void focus(Object owner, ValueChanged<List<PastedFile>> receive) {
    final changed = !identical(_owner, owner);
    _owner = owner;
    _receive = receive;
    listen();
    if (changed) _accept(true);
  }

  /// 輸入卡失去焦點、不能輸入、收掉了：不再收（換成別的輸入卡拿到焦點時不動它）。
  static void blur(Object owner) {
    if (!identical(_owner, owner)) return;
    _owner = null;
    _receive = null;
    _accept(false);
  }

  /// 依單一規則篩出要交給會話畫面上傳（或提示資料夾）的項目；應貼純文字時傳回空清單。
  static List<PastedFile> filesToUpload(ClipboardFiles clip) => pastedFiles(
    clip.files,
    clip.text,
    (file) => file.type,
    types: clip.types,
    isDirectory: (file) => file.isDirectory,
  );

  /// 剪貼簿裡的檔案、文字與類型（⌘／Ctrl＋V 時問）；原生那邊沒有這個通道（測試、網頁版、舊的殼）時是 null，貼純文字。
  static Future<ClipboardFiles?> read() async {
    if (kIsWeb) return null;
    try {
      final result = await _channel.invokeMapMethod<String, Object?>('read');
      return result == null ? null : decode(result);
    } on MissingPluginException {
      return null;
    } on PlatformException catch (error) {
      debugPrint('读取剪贴板失败：$error');
      return null;
    }
  }

  /// 原生那邊交來的內容：`{text, types?, files: [{name, type, data?, directory?, error?}]}`。拖進會話畫面的檔案
  /// （drop_files.dart 的 `drop`）也是這個格式。
  static ClipboardFiles decode(Map<Object?, Object?> raw) => (
    text: raw['text'] as String? ?? '',
    types: switch (raw['types']) {
      final List<Object?> list => [
        for (final item in list)
          if (item is String) item,
      ],
      _ => null,
    },
    files: [
      for (final item in raw['files'] as List? ?? const [])
        if (item is Map)
          PastedFile(
            name: item['name'] as String? ?? '',
            type: item['type'] as String? ?? 'application/octet-stream',
            bytes: item['data'] as Uint8List?,
            isDirectory: item['directory'] == true,
            error: item['error'] as String?,
          ),
    ],
  );

  /// 接上平台的系統「粘贴」通道（只接一次）。App 啟動與輸入卡聚焦時皆會呼叫，確保一般文字欄位點選單「粘贴」亦能觸發貼上。
  static void listen() {
    if (_listening) return;
    _listening = true;
    if (kIsWeb) {
      browser.listenPaste(() => _receive);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'menuPaste') {
        _invokePasteIntent();
        return;
      }
      final raw = call.arguments;
      if (call.method != 'paste' || raw is! Map) return;
      final clip = decode(raw);
      final receive = _receive;
      if (receive != null) {
        final files = filesToUpload(clip);
        if (files.isNotEmpty) {
          receive(files);
          return;
        }
      }
      _invokePasteIntent();
    });
  }

  /// 對目前聚焦的元件觸發 Flutter 原生 [PasteTextIntent]（與 ⌘V 同一條路徑，保留組字範圍、檢查 pasteEnabled 並捲入可視區）。
  static void _invokePasteIntent() {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null || !context.mounted) return;
    Actions.maybeInvoke<PasteTextIntent>(context, const PasteTextIntent(SelectionChangedCause.toolbar));
  }

  /// 告訴原生那邊現在有沒有輸入卡要收檔案（系統的「粘贴」照它決定要不要讀檔案與啟用選單項）。
  static void _accept(bool value) {
    if (kIsWeb) return;
    _channel.invokeMethod<void>('accept', value).catchError((Object _) {});
  }

  /// 測試用：清掉登記的輸入卡，下一次重新接上通道。
  @visibleForTesting
  static void reset() {
    _owner = null;
    _receive = null;
    _listening = false;
  }
}
