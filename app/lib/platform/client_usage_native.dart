// 原生平台（macOS、iOS、Windows、Linux、Android）的本客戶端 CPU 與記憶體取樣。
// - 常駐記憶體與歷史峰值：dart:io 的 ProcessInfo.currentRss 與 ProcessInfo.maxRss。
// - 專用實體記憶體：macOS／iOS 呼叫 proc_pid_rusage(RUSAGE_INFO_V0) 讀取 ri_phys_footprint；
//   Windows 呼叫 K32GetProcessMemoryInfo 讀取 PROCESS_MEMORY_COUNTERS_EX.PrivateUsage；
//   Linux／Android 讀取 /proc/self/smaps_rollup 的 Pss（失敗時回落至 /proc/self/status 的 RssAnon）。
// - CPU：dart:ffi 呼叫各平台系統函式，計算兩次取樣之間的增量佔本裝置整台 CPU 的百分比。
//   注意 Darwin（macOS／iOS）的 `timeval.tv_usec` 是 32 位元 `suseconds_t`（後面有 4 位元組對齊填充），
//   不可當成 64 位元讀取。
import 'dart:ffi';
import 'dart:io' show File, Platform, ProcessInfo;

import 'package:flutter/foundation.dart' show visibleForTesting;

import '../logic/machine.dart';
import 'client_usage.dart';

const _rusageSelf = 0;
const _rusageBufferBytes = 256;
const _rusageInfoV0 = 0;
const _darwinRusageUint64Count = 16;
const _darwinPhysFootprintIndex = 9;
const _heapZeroMemory = 0x00000008;

/// Darwin（macOS／iOS）的 `struct timeval`：`tv_sec` 為 `long`、`tv_usec` 為 32 位元 `suseconds_t`。
final class _DarwinTimeval extends Struct {
  @Long()
  external int tvSec;

  @Int32()
  external int tvUsec;
}

/// Darwin `struct rusage` 開頭的 `ru_utime` 與 `ru_stime`。
final class _DarwinRusageHead extends Struct {
  external _DarwinTimeval ruUtime;
  external _DarwinTimeval ruStime;
}

/// Linux／Android 的 `struct timeval`：`tv_sec` 與 `tv_usec` 皆為 `long`。
final class _PosixTimeval extends Struct {
  @Long()
  external int tvSec;

  @Long()
  external int tvUsec;
}

/// Linux／Android `struct rusage` 開頭的 `ru_utime` 與 `ru_stime`。
final class _PosixRusageHead extends Struct {
  external _PosixTimeval ruUtime;
  external _PosixTimeval ruStime;
}

/// Win32 `FILETIME`（100 奈秒刻度）。
final class _WinFileTime extends Struct {
  @Uint32()
  external int low;

  @Uint32()
  external int high;
}

/// Win32 `GetProcessTimes` 輸出的四個 `FILETIME` 連續緩衝區。
final class _WinProcessTimes extends Struct {
  external _WinFileTime creation;
  external _WinFileTime exit;
  external _WinFileTime kernel;
  external _WinFileTime user;
}

/// Win32 `PROCESS_MEMORY_COUNTERS_EX`（64 位元下為 8 + 9 * 8 = 80 位元組，第 9 個指標寬度欄位為 `PrivateUsage`）。
final class _WinProcessMemoryCountersEx extends Struct {
  @Uint32()
  external int cb;

  @Uint32()
  external int pageFaultCount;

  @IntPtr()
  external int peakWorkingSetSize;

  @IntPtr()
  external int workingSetSize;

  @IntPtr()
  external int quotaPeakPagedPoolUsage;

  @IntPtr()
  external int quotaPagedPoolUsage;

  @IntPtr()
  external int quotaPeakNonPagedPoolUsage;

  @IntPtr()
  external int quotaNonPagedPoolUsage;

  @IntPtr()
  external int pagefileUsage;

  @IntPtr()
  external int peakPagefileUsage;

  @IntPtr()
  external int privateUsage;
}

typedef _CallocNative = Pointer<Void> Function(Size, Size);
typedef _CallocDart = Pointer<Void> Function(int, int);
typedef _FreeNative = Void Function(Pointer<Void>);
typedef _FreeDart = void Function(Pointer<Void>);
typedef _GetRusageNative = Int32 Function(Int32, Pointer<Void>);
typedef _GetRusageDart = int Function(int, Pointer<Void>);
typedef _GetPidNative = Int32 Function();
typedef _GetPidDart = int Function();
typedef _ProcPidRusageNative = Int32 Function(Int32, Int32, Pointer<Uint64>);
typedef _ProcPidRusageDart = int Function(int, int, Pointer<Uint64>);

typedef _GetCurrentProcessNative = IntPtr Function();
typedef _GetCurrentProcessDart = int Function();
typedef _GetProcessTimesNative = Int32 Function(IntPtr, Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>);
typedef _GetProcessTimesDart = int Function(int, Pointer<Void>, Pointer<Void>, Pointer<Void>, Pointer<Void>);
typedef _K32GetProcessMemoryInfoNative = Int32 Function(IntPtr, Pointer<Void>, Uint32);
typedef _K32GetProcessMemoryInfoDart = int Function(int, Pointer<Void>, int);
typedef _GetProcessHeapNative = IntPtr Function();
typedef _GetProcessHeapDart = int Function();
typedef _HeapAllocNative = Pointer<Void> Function(IntPtr, Uint32, Size);
typedef _HeapAllocDart = Pointer<Void> Function(int, int, int);
typedef _HeapFreeNative = Int32 Function(IntPtr, Uint32, Pointer<Void>);
typedef _HeapFreeDart = int Function(int, int, Pointer<Void>);

class _PosixFfi {
  _PosixFfi._(this.calloc, this.free, this.getrusage, this.getpid, this.procPidRusage);

  final _CallocDart calloc;
  final _FreeDart free;
  final _GetRusageDart getrusage;
  final _GetPidDart? getpid;
  final _ProcPidRusageDart? procPidRusage;

  static _PosixFfi? _instance;
  static var _loaded = false;

  static _PosixFfi? get instance {
    if (_loaded) return _instance;
    _loaded = true;
    try {
      final lib = DynamicLibrary.process();
      _GetPidDart? getpid;
      _ProcPidRusageDart? procPidRusage;
      if (Platform.isMacOS || Platform.isIOS) {
        try {
          getpid = lib.lookupFunction<_GetPidNative, _GetPidDart>('getpid');
          procPidRusage = lib.lookupFunction<_ProcPidRusageNative, _ProcPidRusageDart>('proc_pid_rusage');
        } catch (_) {
          getpid = null;
          procPidRusage = null;
        }
      }
      _instance = _PosixFfi._(
        lib.lookupFunction<_CallocNative, _CallocDart>('calloc'),
        lib.lookupFunction<_FreeNative, _FreeDart>('free'),
        lib.lookupFunction<_GetRusageNative, _GetRusageDart>('getrusage'),
        getpid,
        procPidRusage,
      );
    } catch (_) {
      _instance = null;
    }
    return _instance;
  }
}

class _WindowsFfi {
  _WindowsFfi._(
    this.getCurrentProcess,
    this.getProcessTimes,
    this.getProcessMemoryInfo,
    this.getProcessHeap,
    this.heapAlloc,
    this.heapFree,
  );

  final _GetCurrentProcessDart getCurrentProcess;
  final _GetProcessTimesDart getProcessTimes;
  final _K32GetProcessMemoryInfoDart? getProcessMemoryInfo;
  final _GetProcessHeapDart getProcessHeap;
  final _HeapAllocDart heapAlloc;
  final _HeapFreeDart heapFree;

  static _WindowsFfi? _instance;
  static var _loaded = false;

  static _WindowsFfi? get instance {
    if (_loaded) return _instance;
    _loaded = true;
    try {
      final kernel32 = DynamicLibrary.open('kernel32.dll');
      _K32GetProcessMemoryInfoDart? getMemoryInfo;
      try {
        getMemoryInfo = kernel32.lookupFunction<_K32GetProcessMemoryInfoNative, _K32GetProcessMemoryInfoDart>(
          'K32GetProcessMemoryInfo',
        );
      } catch (_) {
        getMemoryInfo = null;
      }
      _instance = _WindowsFfi._(
        kernel32.lookupFunction<_GetCurrentProcessNative, _GetCurrentProcessDart>('GetCurrentProcess'),
        kernel32.lookupFunction<_GetProcessTimesNative, _GetProcessTimesDart>('GetProcessTimes'),
        getMemoryInfo,
        kernel32.lookupFunction<_GetProcessHeapNative, _GetProcessHeapDart>('GetProcessHeap'),
        kernel32.lookupFunction<_HeapAllocNative, _HeapAllocDart>('HeapAlloc'),
        kernel32.lookupFunction<_HeapFreeNative, _HeapFreeDart>('HeapFree'),
      );
    } catch (_) {
      _instance = null;
    }
    return _instance;
  }
}

/// 讀取目前程序的累計 CPU 時間（微秒）；不支援或呼叫失敗時傳回 null。
@visibleForTesting
int? readNativeProcessCpuMicros() {
  if (Platform.isWindows) {
    final win = _WindowsFfi.instance;
    if (win == null) return null;
    final heap = win.getProcessHeap();
    if (heap == 0) return null;
    final buf = win.heapAlloc(heap, _heapZeroMemory, sizeOf<_WinProcessTimes>());
    if (buf == nullptr) return null;
    try {
      final ok = win.getProcessTimes(
        win.getCurrentProcess(),
        buf,
        Pointer<Void>.fromAddress(buf.address + sizeOf<_WinFileTime>()),
        Pointer<Void>.fromAddress(buf.address + sizeOf<_WinFileTime>() * 2),
        Pointer<Void>.fromAddress(buf.address + sizeOf<_WinFileTime>() * 3),
      );
      if (ok == 0) return null;
      final times = buf.cast<_WinProcessTimes>().ref;
      return windowsProcessCpuMicros(
        kernelHigh: times.kernel.high,
        kernelLow: times.kernel.low,
        userHigh: times.user.high,
        userLow: times.user.low,
      );
    } catch (_) {
      return null;
    } finally {
      win.heapFree(heap, 0, buf);
    }
  }

  if (Platform.isMacOS || Platform.isIOS || Platform.isLinux || Platform.isAndroid) {
    final posix = _PosixFfi.instance;
    if (posix == null) return null;
    final buf = posix.calloc(1, _rusageBufferBytes);
    if (buf == nullptr) return null;
    try {
      if (posix.getrusage(_rusageSelf, buf) != 0) return null;
      if (Platform.isMacOS || Platform.isIOS) {
        final head = buf.cast<_DarwinRusageHead>().ref;
        return posixRusageCpuMicros(
          userSec: head.ruUtime.tvSec,
          userUsec: head.ruUtime.tvUsec,
          sysSec: head.ruStime.tvSec,
          sysUsec: head.ruStime.tvUsec,
        );
      }
      final head = buf.cast<_PosixRusageHead>().ref;
      return posixRusageCpuMicros(
        userSec: head.ruUtime.tvSec,
        userUsec: head.ruUtime.tvUsec,
        sysSec: head.ruStime.tvSec,
        sysUsec: head.ruStime.tvUsec,
      );
    } catch (_) {
      return null;
    } finally {
      posix.free(buf);
    }
  }

  return null;
}

/// 供測試核對 Darwin `struct timeval` 保留 32 位元 `tv_usec` 與 64 位元對齊填充。
@visibleForTesting
int get darwinTimevalSize => sizeOf<_DarwinTimeval>();

double? _parseProcKbField(String content, String key) {
  final pattern = RegExp('^$key:\\s+(\\d+)\\s+kB', multiLine: true);
  final match = pattern.firstMatch(content);
  if (match == null) return null;
  final kb = int.tryParse(match.group(1)!);
  if (kb == null || kb <= 0) return null;
  return kb * 1024.0;
}

/// 讀取目前程序的專用實體記憶體（位元組）；平台不提供或呼叫失敗時傳回 null。
@visibleForTesting
double? readNativeProcessPrivateMemoryBytes() {
  if (Platform.isMacOS || Platform.isIOS) {
    final posix = _PosixFfi.instance;
    final getpid = posix?.getpid;
    final procPidRusage = posix?.procPidRusage;
    if (posix == null || getpid == null || procPidRusage == null) return null;
    final buf = posix.calloc(_darwinRusageUint64Count, sizeOf<Uint64>());
    if (buf == nullptr) return null;
    try {
      final pid = getpid();
      if (pid <= 0) return null;
      final words = buf.cast<Uint64>();
      if (procPidRusage(pid, _rusageInfoV0, words) != 0) return null;
      final footprint = (words + _darwinPhysFootprintIndex).value;
      return footprint > 0 ? footprint.toDouble() : null;
    } catch (_) {
      return null;
    } finally {
      posix.free(buf);
    }
  }

  if (Platform.isWindows) {
    final win = _WindowsFfi.instance;
    final getMemoryInfo = win?.getProcessMemoryInfo;
    if (win == null || getMemoryInfo == null) return null;
    final heap = win.getProcessHeap();
    if (heap == 0) return null;
    final cb = sizeOf<_WinProcessMemoryCountersEx>();
    final buf = win.heapAlloc(heap, _heapZeroMemory, cb);
    if (buf == nullptr) return null;
    try {
      final counters = buf.cast<_WinProcessMemoryCountersEx>();
      counters.ref.cb = cb;
      if (getMemoryInfo(win.getCurrentProcess(), buf, cb) == 0) return null;
      final privateBytes = counters.ref.privateUsage;
      return privateBytes > 0 ? privateBytes.toDouble() : null;
    } catch (_) {
      return null;
    } finally {
      win.heapFree(heap, 0, buf);
    }
  }

  if (Platform.isLinux || Platform.isAndroid) {
    try {
      final rollup = File('/proc/self/smaps_rollup');
      if (rollup.existsSync()) {
        final pss = _parseProcKbField(rollup.readAsStringSync(), 'Pss');
        if (pss != null) return pss;
      }
    } catch (_) {}
    try {
      final status = File('/proc/self/status');
      if (status.existsSync()) {
        final anon = _parseProcKbField(status.readAsStringSync(), 'RssAnon');
        if (anon != null) return anon;
      }
    } catch (_) {}
    return null;
  }

  return null;
}

class _NativeClientUsageSampler implements ClientUsageSampler {
  final _watch = Stopwatch()..start();
  final _tracker = ClientCpuTracker();

  @override
  ClientUsage sample() {
    double? memory;
    try {
      final rss = ProcessInfo.currentRss;
      if (rss > 0) memory = rss.toDouble();
    } catch (_) {
      memory = null;
    }

    double? peakMemory;
    try {
      final maxRss = ProcessInfo.maxRss;
      if (maxRss > 0) peakMemory = maxRss.toDouble();
    } catch (_) {
      peakMemory = null;
    }

    final privateMemory = readNativeProcessPrivateMemoryBytes();

    final cpuMicros = readNativeProcessCpuMicros();
    double? cpu;
    if (cpuMicros != null) {
      final cores = Platform.numberOfProcessors;
      cpu = _tracker.add(ClientCpuRaw(wallMicros: _watch.elapsedMicroseconds, cpuMicros: cpuMicros, cores: cores));
    }

    return ClientUsage(
      cpu: cpu,
      memory: memory,
      privateMemory: privateMemory,
      peakMemory: peakMemory,
      memoryKind: ClientMemoryKind.rss,
      cpuSupported: true,
      memorySupported: memory != null || privateMemory != null,
    );
  }
}

ClientUsageSampler createPlatformClientUsageSampler() => _NativeClientUsageSampler();
