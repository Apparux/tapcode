// 這台裝置收到新的對話內容到顯示出來花了多久（效能指標，對應 web/src/renderTiming.ts；後端見 server/src/metrics.rs），
// 分兩段量：
// - 處理完：看著對話的會話畫面，帶著新內容的那一格建好、排好、畫好（那一格的 post-frame；網頁端是 React 把新內容放進頁面
//   的 layout effect）；
// - 畫完：那一格點陣化完成（引擎回報那一格的 FrameTiming，從 buildFinish 到 rasterFinish 加上去；原生版一秒內、Flutter
//   網頁版每 0.1 秒回報一批，照格的編號對上）。拿不到那一格的編號時（-1），照處理完之後的下一個工作記下，跟網頁端的做法
//   一樣。之後的合成與螢幕刷新通常再晚一格以內。
// 攢夠一批（20 筆）才從本機的事件連線交給伺服器一次（`render`），App 要到背景時把剩下的送出去，不定時回報（閒著時什麼都
// 不送）；最近的也留給設定的「性能」頁看（「这台」那一行）。在背景收到、之後才切回來看的不算（超過 10 秒的不記）。
import 'dart:async';
import 'dart:ui' show FramePhase, FrameTiming, PlatformDispatcher;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

class RenderTiming {
  RenderTiming._();

  static final instance = RenderTiming._();

  /// 攢到這麼多筆才送一次。
  static const batch = 20;

  /// 交給伺服器（本機的事件連線）：傳回送出去了沒有（沒連上時留著，下次再送）。
  bool Function(Map<String, Object?> message)? sender;

  final _clock = Stopwatch()..start();
  double get _now => _clock.elapsedMicroseconds / 1000;

  /// 收到新內容、還沒畫的會話（第一次收到的時刻）。
  final _received = <String, double>{};

  /// 處理完、等引擎回報點陣化的那幾格。
  final _pending = <({int frame, double commit, double at})>[];
  var _watching = false;

  /// 最近的（毫秒，各留 200 筆）。
  final commits = <double>[];
  final paints = <double>[];
  var _unsentCommits = <double>[];
  var _unsentPaints = <double>[];

  var _foreground = true;
  AppLifecycleListener? _lifecycle;

  /// 這一格的編號（引擎回報的 FrameTiming 照它對上；拿不到時是 -1）。測試換成自己給的。
  @visibleForTesting
  int Function() frameNumber = () => PlatformDispatcher.instance.frameData.frameNumber;

  /// App 啟動時接上：要到背景、結束時把攢著的送出去。
  void install(bool Function(Map<String, Object?> message) send) {
    sender = send;
    _lifecycle ??= AppLifecycleListener(
      onStateChange: (state) {
        _foreground = state == AppLifecycleState.resumed;
        if (state == AppLifecycleState.hidden ||
            state == AppLifecycleState.paused ||
            state == AppLifecycleState.detached) {
          flush();
        }
      },
    );
  }

  /// 收到這個會話新的對話內容（還沒畫）。
  void noteReceived(String id) => _received.putIfAbsent(id, () => _now);

  /// 看著這個會話的對話時，新內容交給對話視圖了：等帶著它的那一格畫好記下處理完，再等點陣化完成記下畫完。
  void noteCommitted(String id) {
    final since = _received.remove(id);
    if (since == null) return;
    final binding = SchedulerBinding.instance;
    binding.addPostFrameCallback((_) {
      final commit = _now - since;
      if (!_foreground || commit > 10000) return;
      final frame = frameNumber();
      if (frame < 0) {
        // 拿不到這一格的編號：這一格已經交給引擎，照接下來的第一個工作記下畫完（跟網頁端一樣）。
        Timer.run(() => _record(commit, _now - since));
        return;
      }
      _pending.add((frame: frame, commit: commit, at: _now));
      if (!_watching) {
        _watching = true;
        binding.addTimingsCallback(_timings);
      }
    });
    binding.ensureVisualUpdate();
  }

  void _timings(List<FrameTiming> timings) {
    for (final timing in timings) {
      final index = _pending.indexWhere((item) => item.frame == timing.frameNumber);
      if (index < 0) continue;
      final item = _pending.removeAt(index);
      final raster =
          (timing.timestampInMicroseconds(FramePhase.rasterFinish) -
              timing.timestampInMicroseconds(FramePhase.buildFinish)) /
          1000;
      _record(item.commit, item.commit + (raster < 0 ? 0 : raster));
    }
    // 引擎沒回報的（那一格沒畫出來）過了 5 秒就不等了。
    final now = _now;
    _pending.removeWhere((item) => now - item.at > 5000);
    if (_pending.isEmpty && _watching) {
      _watching = false;
      SchedulerBinding.instance.removeTimingsCallback(_timings);
    }
  }

  void _record(double commit, double paint) {
    _keep(commits, commit);
    _keep(paints, paint);
    _unsentCommits.add(commit);
    _unsentPaints.add(paint);
    if (_unsentCommits.length >= batch) flush();
  }

  static void _keep(List<double> list, double value) {
    list.add((value * 10).round() / 10);
    if (list.length > 200) list.removeAt(0);
  }

  /// 把攢著的送出去（一次最多 100 筆）；沒連上時留著（太多時只留最近的 200 筆），下次再送。
  void flush() {
    if (_unsentCommits.isEmpty) return;
    List<double> round(List<double> list) => [for (final value in list.take(100)) (value * 10).round() / 10];
    final sent =
        sender?.call({'type': 'render', 'samples': round(_unsentCommits), 'paints': round(_unsentPaints)}) ?? false;
    if (sent) {
      _unsentCommits = _unsentCommits.skip(100).toList();
      _unsentPaints = _unsentPaints.skip(100).toList();
    } else if (_unsentCommits.length > 400) {
      _unsentCommits = _unsentCommits.sublist(_unsentCommits.length - 200);
      _unsentPaints = _unsentPaints.sublist(_unsentPaints.length - 200);
    }
  }

  /// 測試用：直接記一筆（不經過畫面的那一格）。
  @visibleForTesting
  void debugRecord(double commit, double paint) => _record(commit, paint);

  /// 測試用：還沒送出去的筆數。
  @visibleForTesting
  int get debugUnsent => _unsentCommits.length;

  /// 測試用：清掉記下的與還沒送的。
  @visibleForTesting
  void reset() {
    _received.clear();
    _pending.clear();
    if (_watching) {
      _watching = false;
      SchedulerBinding.instance.removeTimingsCallback(_timings);
    }
    frameNumber = () => PlatformDispatcher.instance.frameData.frameNumber;
    commits.clear();
    paints.clear();
    _unsentCommits = [];
    _unsentPaints = [];
    _foreground = true;
  }
}

/// 這台裝置最近的「收到到處理完」或「收到到畫完」（MetricsSection.tsx 的 localSummary）：筆數、中位、95%、最慢，
/// 跟伺服器給的「全部」同一個樣子（`count`、`p50`、`p95`、`max`）。
Map<String, num> renderSummary(List<double> recent) {
  if (recent.isEmpty) return const {'count': 0};
  final values = [...recent]..sort();
  double pick(double fraction) => (values[((values.length - 1) * fraction).round()] * 10).round() / 10;
  return {'count': values.length, 'p50': pick(0.5), 'p95': pick(0.95), 'max': pick(1)};
}
