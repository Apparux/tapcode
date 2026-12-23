// 把檔案拖進會話畫面（對應網頁端 SessionView.tsx 的 onDragEnter、onDragOver、onDragLeave、onDrop）：系統的拖放交給
// 眼前、能輸入的那個會話畫面（[DropReceiver]，pages/session/drop_hint.dart 的 SessionDrop）。
// - macOS：主視窗的 Flutter 畫面上蓋一層只收拖放的 view（滑鼠事件照常交給 Flutter）：Finder 拖來的檔案、照片這類 App 給的
//   檔案承諾（file promise）、只有圖片資料的（macos/Runner/MainFlutterWindow.swift 的 DropFiles）。
// - iOS：Flutter 畫面加上 UIDropInteraction，收別的 App（照片、文件，分割畫面或另一隻手指切過去）拖來的圖片與檔案
//   （ios/Runner/AppDelegate.swift 的 DropFiles）。
// - Windows：Flutter 畫面的視窗登記成 OLE 的拖放目標（windows/runner/drop_target.cpp）：檔案總管拖來的檔案（CF_HDROP）、
//   瀏覽器與 Outlook 這類只給內容的虛擬檔案（FileGroupDescriptorW 加 FileContents）、只有圖片資料的（PNG、CF_DIB）。
// - 網頁版：聽頁面的 dragenter、dragover、dragleave、drop（drop_files_web.dart）。
// 拖動中要當下回答收不收（游標的「+」、iPhone 鬆手時圖片飛回去），原生那邊不能等 Dart：會話畫面把收得下的範圍與上方的
// 取消區交給它（平台通道 `tap-code/drop` 的 `zones`），它照這份判斷，同時把位置送過來（`over`），Dart 照同一份範圍顯示提示；
// 離開、結束時送 `leave`；在收得下的地方鬆手時讀好檔案經 `drop` 交過來（格式跟貼上的 `paste` 一樣，太大的沒有內容）。
// App 自己的拖動（長按對話裡的圖拖進會話）不經這裡，見 drop_hint.dart。
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../logic/drop_zone.dart';
import 'drop_files_none.dart' if (dart.library.js_interop) 'drop_files_web.dart' as browser;
import 'paste_files.dart';

/// 收拖進來的檔案的會話畫面。
abstract interface class DropReceiver {
  /// 收得下的範圍與取消區（整個畫面的邏輯座標）；還沒排好時是 null。
  DropZones? get dropZones;

  /// 拖著檔案經過：在哪一塊；離開、結束、換別的會話畫面收時是 null。
  void dropHover(DropPhase? phase);

  /// 在加入的那一塊鬆手：拖進來的檔案（太大的沒有內容）。
  void dropFiles(List<PastedFile> files);
}

class DropFiles {
  const DropFiles._();

  static const _channel = MethodChannel('tap-code/drop');

  static DropReceiver? _receiver;
  static DropPhase? _hover;
  static var _listening = false;

  /// 上一次交給原生那邊的範圍（一樣的不再送）；`false` 是還沒送過。
  static Object? _sent = false;

  /// 現在收拖放的會話畫面（測試用）。
  @visibleForTesting
  static DropReceiver? get receiver => _receiver;

  /// 會話畫面眼前、能輸入：之後拖進來的檔案交給它（同時只有一個，後來的接手）。
  /// 換手時不通知原本的那一個（它這時看不到了，自己收起提示；可能正在畫面的建置中，不能要它重畫）。
  static void claim(DropReceiver receiver) {
    if (!identical(_receiver, receiver)) {
      _hover = null;
      _receiver = receiver;
      listen();
    }
    refresh(receiver);
  }

  /// 不收了（看不到、不能輸入、上面蓋著別的頁面、收掉了）；換成別的會話畫面收時不動它。不通知它（它自己收起提示，見上面）。
  static void release(DropReceiver receiver) {
    if (!identical(_receiver, receiver)) return;
    _hover = null;
    _receiver = null;
    _push(null);
  }

  /// 會話畫面的位置、大小可能變了：把新的範圍交給原生那邊（一樣的不送）。
  static void refresh(DropReceiver receiver) {
    if (identical(_receiver, receiver)) _push(receiver.dropZones);
  }

  static void _push(DropZones? zones) {
    if (kIsWeb || zones == _sent) return;
    _sent = zones;
    _channel.invokeMethod<void>('zones', zones?.toMap()).catchError((Object _) {});
  }

  /// 拖著檔案經過這一點（原生的 `over`、網頁的 dragenter／dragover）：傳回鬆手會怎樣（不在會話畫面上、沒有會話畫面收時是
  /// null）。會話畫面可能在拖動中移動（側欄收起、視窗改大小）：順便把現在的範圍交給原生那邊。
  static DropPhase? over(Offset point) {
    final receiver = _receiver;
    if (receiver == null) return null;
    final zones = receiver.dropZones;
    if (!kIsWeb && zones != _sent) _push(zones);
    final phase = zones?.phaseAt(point);
    if (phase != _hover) {
      _hover = phase;
      receiver.dropHover(phase);
    }
    return phase;
  }

  /// 拖動離開了、結束了（沒有在這裡鬆手）。
  static void leave() => _leave();

  static void _leave() {
    if (_hover == null) return;
    _hover = null;
    _receiver?.dropHover(null);
  }

  /// 在 [point] 鬆手：在加入的那一塊時把檔案交給會話畫面，在取消區、不在會話畫面上時不收。
  static void drop(Offset point, List<PastedFile> files) {
    final receiver = _receiver;
    final phase = receiver?.dropZones?.phaseAt(point);
    _leave();
    if (receiver == null || phase != DropPhase.add || files.isEmpty) return;
    receiver.dropFiles(files);
  }

  /// 接上平台的拖放（只接一次）。會話畫面一出現就接（還不能輸入時也接）：網頁版從這時起拖檔案進頁面一律攔下，瀏覽器不會
  /// 打開檔案、把整頁換掉。
  static void listen() {
    if (_listening) return;
    _listening = true;
    if (kIsWeb) {
      browser.listenDrops(over: over, leave: leave, drop: drop);
      return;
    }
    _channel.setMethodCallHandler((call) async {
      final raw = call.arguments;
      final point = raw is Map ? Offset((raw['x'] as num? ?? 0).toDouble(), (raw['y'] as num? ?? 0).toDouble()) : null;
      switch (call.method) {
        case 'over' when point != null:
          over(point);
        case 'leave':
          leave();
        case 'drop' when point != null && raw is Map:
          drop(point, PasteFiles.decode(raw).files);
      }
    });
  }

  /// 測試用：清掉登記的會話畫面，下一次重新接上通道、重新送範圍。
  @visibleForTesting
  static void reset() {
    _receiver = null;
    _hover = null;
    _listening = false;
    _sent = false;
  }
}
