// 跟框裡網頁上的標注腳本說話（網頁端 web/src/PreviewFeedback.tsx 的 useBridge；腳本是 bridge/src/tapBridge.ts，後端在開了
// 標注的預覽頁加進去）：只收那個框、那個來源送來的 `tap: 'tap-bridge'` 訊息（平台層照來源過濾，見 platform/frame_spec.dart），
// 送給它的也只送給那個來源。點的元素、框與筆跡記在草稿裡；預覽頁重新載入後照存下來的畫回去、接著用正在用的工具、捲回原處。
// 截圖照網頁端由腳本產生（照這一屏、畫上記號），傳回來的圖由平台層轉成位元組（原生的外殼頁先讀成 base64，見
// logic/file_preview.dart 的 nestedFramePage）。
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../logic/preview_feedback.dart';
import '../platform/frame_spec.dart' show FrameChannel, bridgeTag;
import 'feedback_drafts.dart';

/// 標注腳本照的這一屏（`captured`）：圖（PNG）、視口的大小與那一頁的網址。
typedef FeedbackCapture = ({Uint8List bytes, String type, num width, num height, String url});

/// 截圖時腳本沒回應、腳本自己說截不成：訊息照網頁端（「预览页没有回应截图」「截图失败」）。
class CaptureError implements Exception {
  const CaptureError(this.message);

  final String message;

  @override
  String toString() => message;
}

class FeedbackBridge extends ChangeNotifier {
  FeedbackBridge({required this.channel, required this.draft});

  /// 開了標注之後等預覽頁回應多久；沒回應就當它載不進標注腳本（READY_MS）。
  static const readyWait = Duration(seconds: 10);

  /// 截圖最多等多久（CAPTURE_MS）。
  static const captureWait = Duration(seconds: 20);

  /// 送給框裡的頁面（只送給預覽的來源）。
  final FrameChannel channel;
  final FeedbackDraftHandle draft;

  var _active = false;
  var _ready = false;
  var _failed = false;
  PreviewPage? _page;
  BridgeTool? _tool;
  List<PageError> _errors = const [];

  /// 捲到哪裡（`scrolled`）：重新整理、收起再回來後捲回去。
  ({num x, num y})? _scroll;
  ({num x, num y})? _restoreScroll;
  Timer? _readyTimer;
  Completer<FeedbackCapture>? _waiting;
  Timer? _captureTimer;
  var _disposed = false;

  bool get active => _active;

  /// 標注腳本說了 ready。
  bool get ready => _ready;

  /// 等了 [readyWait] 還沒回應：多半載不進標注腳本（不是網頁、頁面的安全策略擋住腳本）。
  bool get failed => _failed;

  /// 標注腳本回報的這一頁（網址會跟著單頁應用換路由）。
  PreviewPage? get page => _page;

  /// 現在用的工具（點元素、框一塊、手繪）；沒開是 null。
  BridgeTool? get tool => _tool;

  /// 工具開著（網頁端的 picking）。
  bool get picking => _tool != null;

  /// 預覽頁打開以來的報錯（標注腳本記的）。
  List<PageError> get errors => _errors;

  List<Pick> get picks => draft.draft.picks;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _send(Map<String, Object?> message) => channel.post({'tap': bridgeTag, ...message});

  /// 開始聽（網頁端 useBridge 的 effect：active、來源換了重新來過）：還沒連上，[readyWait] 後還沒回應就算失敗；先問一次
  /// （腳本一載入就會說 ready，這邊晚一步才聽時再問）。
  void start() {
    _active = true;
    _ready = false;
    _failed = false;
    _readyTimer?.cancel();
    _readyTimer = Timer(readyWait, () {
      _failed = true;
      _changed();
    });
    _send({'type': 'hello'});
    _changed();
  }

  /// 不聽了（關掉標注腳本的預覽、拆掉）。
  void stop() {
    _active = false;
    _readyTimer?.cancel();
    _readyTimer = null;
  }

  /// 框裡的頁面送來的話（平台層只轉那個框、那個來源送的 `tap-bridge` 訊息）。
  void handle(Map<String, Object?> data) {
    if (!_active || data['tap'] != bridgeTag) return;
    switch (data['type']) {
      case 'ready':
        _readyTimer?.cancel();
        _ready = true;
        _failed = false;
        final viewport = data['viewport'];
        _page = PreviewPage(
          '${data['url']}',
          viewport is Map && viewport['width'] is num ? viewport['width'] as num : 0,
          viewport is Map && viewport['height'] is num ? viewport['height'] as num : 0,
        );
        _errors = PageError.listOf(data['errors']);
        // 預覽頁重新載入過：之前的記號畫回去（元素照選擇器找，找不到的標成不在這一頁；框與筆跡照整頁上的位置），正在用的
        // 工具接著用。
        final picks = draft.draft.picks;
        if (picks.isNotEmpty) {
          _send({
            'type': 'restore',
            'marks': [for (final pick in picks) pick.toMark()],
          });
        }
        if (_tool != null) _send({'type': 'tool', 'tool': _tool!.id});
        final back = _restoreScroll;
        if (back != null) {
          _send({'type': 'scroll', 'x': back.x, 'y': back.y});
          _restoreScroll = null;
        }
        _changed();
      case 'picked':
        final pick = Pick.of(data['pick']);
        if (pick == null) return;
        draft.update(
          (current) => current.copyWith(
            picks: [
              ...current.picks,
              pick.copyWith(index: current.picks.length + 1, note: '', live: true),
            ],
          ),
        );
        _changed();
      case 'restored':
        final found = {
          for (final index in data['found'] is List ? data['found'] as List : const [])
            if (index is num) index.toInt(),
        };
        draft.update(
          (current) => current.copyWith(
            picks: [for (final pick in current.picks) pick.copyWith(live: found.contains(pick.index))],
          ),
        );
        _changed();
      case 'navigated':
        final page = _page;
        if (page != null) _page = page.withUrl('${data['url']}');
        _changed();
      case 'errors':
        if (data['list'] is List) {
          _errors = PageError.listOf(data['list']);
          _changed();
        }
      case 'scrolled':
        _scroll = (x: data['x'] is num ? data['x'] as num : 0, y: data['y'] is num ? data['y'] as num : 0);
      case 'pick-off':
        _tool = null;
        _changed();
      case 'captured':
        final waiting = _waiting;
        _waiting = null;
        _captureTimer?.cancel();
        final bytes = data['image'];
        if (waiting == null || waiting.isCompleted) return;
        if (bytes is! Uint8List || bytes.isEmpty) {
          waiting.completeError(const CaptureError('截图失败'));
          return;
        }
        waiting.complete((
          bytes: bytes,
          type: data['mime'] is String && (data['mime'] as String).isNotEmpty ? data['mime'] as String : 'image/png',
          width: data['width'] is num ? data['width'] as num : 0,
          height: data['height'] is num ? data['height'] as num : 0,
          url: '${data['url'] ?? ''}',
        ));
      case 'error':
        final waiting = _waiting;
        _waiting = null;
        _captureTimer?.cancel();
        final message = '${data['message'] ?? ''}';
        if (waiting != null && !waiting.isCompleted) {
          waiting.completeError(CaptureError(message.isEmpty ? '截图失败' : message));
        }
    }
  }

  /// 換工具（點了開，再點一次關）。
  void setTool(BridgeTool? next) {
    _tool = next;
    _send({'type': 'tool', 'tool': next?.id});
    _changed();
  }

  /// 工具開著時關掉（網頁端的 setPicking(false)）。
  void stopPicking() {
    if (_tool != null) setTool(null);
  }

  /// 去掉第 [index] 處（後面的編號往前補）。
  void remove(int index) {
    _send({'type': 'remove', 'index': index});
    draft.update(
      (current) => current.copyWith(
        picks: [
          for (final (at, pick) in current.picks.where((pick) => pick.index != index).indexed)
            pick.copyWith(index: at + 1),
        ],
      ),
    );
    _changed();
  }

  /// 頁面上的記號都拿掉（送出了、清空草稿）。
  void clear() => _send({'type': 'clear'});

  /// 第 [index] 處要怎麼改。
  void note(int index, String text) {
    draft.update(
      (current) => current.copyWith(
        picks: [for (final pick in current.picks) pick.index == index ? pick.copyWith(note: text) : pick],
      ),
    );
  }

  /// 照這一屏（記號畫在上面）；[captureWait] 還沒回應算失敗。
  Future<FeedbackCapture> capture() {
    final waiting = Completer<FeedbackCapture>();
    _waiting = waiting;
    _send({'type': 'capture'});
    _captureTimer?.cancel();
    _captureTimer = Timer(captureWait, () {
      if (!identical(_waiting, waiting)) return;
      _waiting = null;
      if (!waiting.isCompleted) waiting.completeError(const CaptureError('预览页没有回应截图'));
    });
    return waiting.future;
  }

  /// 框載入完：問一次標注腳本在不在。
  void hello() => _send({'type': 'hello'});

  /// 要重新載入預覽了：載入好之後捲回現在的位置。
  void keepScroll() => _restoreScroll = _scroll;

  @override
  void dispose() {
    // 等著的截圖不回了（畫面已經拆掉，沒有人收）。
    _disposed = true;
    _waiting = null;
    _readyTimer?.cancel();
    _captureTimer?.cancel();
    super.dispose();
  }
}
