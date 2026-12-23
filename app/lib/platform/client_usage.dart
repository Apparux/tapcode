// 本客戶端（這個 App 程序或瀏覽器分頁）自身的 CPU 與記憶體取樣（純資料與算法在 logic/machine.dart）：
// - 原生（client_usage_native.dart）：常駐記憶體讀 `ProcessInfo.currentRss`、歷史峰值讀 `ProcessInfo.maxRss`，
//   專用實體記憶體讀 macOS／iOS `proc_pid_rusage`（`ri_phys_footprint`）、Windows `K32GetProcessMemoryInfo`
//   （`PrivateUsage`）或 Linux／Android `/proc/self/smaps_rollup`（`Pss`）／`/proc/self/status`（`RssAnon`）；
//   CPU 以 `dart:ffi` 呼叫 `getrusage(RUSAGE_SELF)` 或 `GetProcessTimes(GetCurrentProcess())`，由兩次增量算整機百分比。
// - 網頁版（client_usage_web.dart）：CPU 瀏覽器不提供；記憶體於 Chrome／Edge 讀取
//   `performance.memory.usedJSHeapSize` 與 `totalJSHeapSize`（不依賴跨來源隔離），其他瀏覽器標示不提供。
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../logic/machine.dart';
import 'client_usage_native.dart' if (dart.library.js_interop) 'client_usage_web.dart' as impl;

export '../logic/machine.dart' show ClientCpuRaw, ClientCpuTracker, ClientMemoryKind, ClientUsage, clientCpuPercent;

/// 讀取一次本客戶端 CPU 與記憶體的取樣器；由「本机」浮層打開時建立、每 3 秒呼叫 [sample]，關閉即停止。
abstract class ClientUsageSampler {
  ClientUsage sample();
}

/// 測試替換為假的取樣器；null 時照目前平台實作。
@visibleForTesting
ClientUsageSampler Function()? debugClientUsageSamplerFactory;

/// 建立目前平台的本客戶端取樣器。
ClientUsageSampler createClientUsageSampler() =>
    (debugClientUsageSamplerFactory ?? impl.createPlatformClientUsageSampler)();
