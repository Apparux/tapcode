// 網頁版的本客戶端資源取樣：
// - CPU：瀏覽器不提供。
// - 記憶體：僅 Chrome／Edge 提供非標準的 `performance.memory.usedJSHeapSize` 與 `totalJSHeapSize`（不需跨來源隔離），
//   其他瀏覽器（Safari、iPhone 主畫面網頁等）回傳不提供。
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'client_usage.dart';

double? _positiveJsNumber(JSObject object, String key) {
  final raw = object.getProperty<JSAny?>(key.toJS);
  if (raw == null || !raw.isA<JSNumber>()) return null;
  final value = (raw as JSNumber).toDartDouble;
  return value.isFinite && value > 0 ? value : null;
}

({double? used, double? total}) _readJsHeapBytes() {
  try {
    final perf = globalContext.getProperty<JSAny?>('performance'.toJS);
    if (perf == null || !perf.isA<JSObject>()) return (used: null, total: null);
    final mem = (perf as JSObject).getProperty<JSAny?>('memory'.toJS);
    if (mem == null || !mem.isA<JSObject>()) return (used: null, total: null);
    final memObj = mem as JSObject;
    return (
      used: _positiveJsNumber(memObj, 'usedJSHeapSize'),
      total: _positiveJsNumber(memObj, 'totalJSHeapSize'),
    );
  } catch (_) {
    return (used: null, total: null);
  }
}

class _WebClientUsageSampler implements ClientUsageSampler {
  @override
  ClientUsage sample() {
    final heap = _readJsHeapBytes();
    return ClientUsage(
      cpu: null,
      memory: heap.used,
      peakMemory: heap.total,
      memoryKind: ClientMemoryKind.jsHeap,
      cpuSupported: false,
      memorySupported: heap.used != null,
    );
  }
}

ClientUsageSampler createPlatformClientUsageSampler() => _WebClientUsageSampler();
