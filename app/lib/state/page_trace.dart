// 網頁版在手機上的頁面診斷（網頁端 web/src/focusTrace.ts；手機上沒有開發者工具）：記下最近的焦點、選取、可視視口、觸碰事件（名稱、
// 時間、尺寸與元素的標籤，不記輸入的內容，見 platform/page_web.dart 的 watchPageEvents），加上輸入卡自己的取得、失去焦點。輸入卡在
// 沒碰頁面時失去焦點、隔一下也沒回來（iPhone 長按空白鍵移游標時鍵盤收起）時，把這一段送到後端寫進日誌
// （`POST /api/v1/diagnostics`，設定的「日志」裡是「页面诊断：…」，見 server/src/http.rs 的 page_diagnostics），`client` 寫
// `flutter-web`，跟 React 網頁端送的分得開。只在觸控裝置上記，一分鐘最多送一則。
import 'dart:async';

import '../logic/page_trace.dart';
import '../platform/page.dart' as page;
import '../platform/platform.dart' show coarsePointer, isWebApp;
import 'workspace.dart';

class PageTrace {
  PageTrace._();

  static final instance = PageTrace._();

  static const _limit = 100;

  /// 失去焦點後等這麼久再看焦點有沒有回來（順便記下之後發生的事）。
  static const _settle = Duration(milliseconds: 400);

  /// 手指還按著時等它放開（最多這麼久），放開後再記這麼久才送：看長按接下來選到了哪裡。
  static const _holdMax = 5000;
  static const _tail = Duration(milliseconds: 600);
  static const _every = 60000;

  final _clock = Stopwatch()..start();
  final _marks = <Map<String, Object?>>[];
  var _started = false;
  var _lastTouch = -_every;
  var _lastSent = -_every * 2;
  var _fingers = 0;

  /// 這一下按在輸入卡上（長按輸入框的字）。
  var _pressOnComposer = false;
  var _composerFocused = false;
  Workspace? _workspace;

  int get _now => _clock.elapsedMilliseconds;

  /// 網頁版、觸控裝置：開始記（整個 App 一次）。診斷交給本機（給這個頁面的那台）。
  void watch(Workspace workspace) {
    _workspace = workspace;
    if (!isWebApp || !coarsePointer || _started) return;
    _started = true;
    page.watchPageEvents(
      mark: trace,
      touched: () => _lastTouch = _now,
      fingers: (count) {
        _fingers = count;
        if (count == 0) _pressOnComposer = false;
      },
    );
  }

  /// 記一筆。
  void trace(String event, [String? detail]) {
    if (!_started) return;
    _marks.add({'t': _now, 'e': event, if (detail != null && detail.isNotEmpty) 'd': detail});
    if (_marks.length > _limit) _marks.removeAt(0);
  }

  /// 手指按在輸入卡上（輸入卡的 Listener）。
  void composerPressed() {
    if (!_started) return;
    _pressOnComposer = _fingers <= 1;
    trace('composer-press');
  }

  /// 輸入卡拿到、失去焦點。失去時照 [unexpectedBlur] 判斷要不要送。
  void composerFocus(bool focused) {
    if (!_started || focused == _composerFocused) return;
    _composerFocused = focused;
    trace(focused ? 'composer-focus' : 'composer-blur');
    if (focused) return;
    final now = _now;
    final holding = _fingers > 0 && _pressOnComposer;
    if (!unexpectedBlur(now: now, touchedAt: _lastTouch, visible: page.pageVisible, holding: holding)) return;
    if (now - _lastSent < _every) return;
    Timer(_settle, () {
      // 焦點自己回來了（例如 iOS 換鍵盤時先放開再拿回）就不算。
      if (_composerFocused) return;
      // 手指還按著（長按）就等它放開，再記一小段才送：看接下來選取落在哪裡。
      final began = _now;
      void wait() {
        if (_fingers > 0 && _now - began < _holdMax) {
          Timer(const Duration(milliseconds: 200), wait);
        } else {
          Timer(_tail, () => report('composer-blur'));
        }
      }

      wait();
    });
  }

  /// 把最近的事件送到後端（一分鐘最多一則）；[kind] 是哪一種情況。
  void report(String kind) {
    if (!_started) return;
    final now = _now;
    if (now - _lastSent < _every) return;
    _lastSent = now;
    trace('reported', kind);
    final head = <String, Object?>{
      'kind': kind,
      'client': 'flutter-web',
      'userAgent': page.pageUserAgent,
      'standalone': page.standalonePage,
    };
    final fit = fitEvents(head, [..._marks]);
    final api = _workspace?.spaces.where((space) => !space.direct && space.relay == null).firstOrNull?.api;
    unawaited(
      api
          ?.post<Object?>('/diagnostics', {...head, if (fit.dropped > 0) 'dropped': fit.dropped, 'events': fit.events})
          .catchError((Object _) => null),
    );
  }
}
