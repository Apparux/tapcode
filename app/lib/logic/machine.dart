// 這台機器的資源（後端 resources.rs，GET /system/resources）：整台的 CPU 與記憶體摘要。這裡是型別與算字的純函式。
// 對應 web/src/machine.ts，逐行搬過來；測試在 test/logic/machine_test.dart（搬自 web/src/machine.test.ts）。
// 「本机」那一頁（lib/pages/machine_sheet.dart）的各會話占用也在這裡（MachineDetail、shortCommand、reapedNote）。
import 'dart:math' as math;

import '../api/models.dart' show Json;

export 'memory_guard.dart';

/// JS 的 Math.round：剛好一半時往正無限大進位。
int _round(num value) {
  final down = value.floor();
  return value - down >= 0.5 ? down + 1 : down;
}

double? _double(Object? value) => value is num ? value.toDouble() : null;

/// JS 印數字的寫法：整數不帶「.0」（`Number(x.toFixed(1))` 印出 3、3.2）。
String _number(double value) => value.isFinite && value == value.truncateToDouble() ? '${value.toInt()}' : '$value';

({double cpu, double memory})? _tapCode(Object? value) {
  if (value is! Map) return null;
  final cpu = _double(value['cpu']);
  final memory = _double(value['memory']);
  if (cpu == null || memory == null) return null;
  return (cpu: cpu, memory: memory);
}

class MachineSummary {
  const MachineSummary({required this.at, this.cores, this.cpu, this.load, this.memory, this.tapCode});

  factory MachineSummary.fromJson(Json json) {
    final memory = json['memory'];
    final load = json['load'];
    return MachineSummary(
      at: json['at'] is num ? (json['at'] as num).toInt() : 0,
      cores: json['cores'] is num ? (json['cores'] as num).toInt() : null,
      cpu: _double(json['cpu']),
      load: load is List ? [for (final value in load) ?_double(value)] : null,
      memory: memory is Map && memory['total'] is num && memory['used'] is num
          ? (total: (memory['total'] as num).toDouble(), used: (memory['used'] as num).toDouble())
          : null,
      tapCode: _tapCode(json['tapCode']),
    );
  }

  final int at;
  final int? cores;

  /// CPU 佔整台的百分比（兩次量之間）。
  final double? cpu;
  final List<double>? load;

  /// 位元組。
  final ({double total, double used})? memory;

  /// 執行內核自身的 CPU（佔整台百分比）與記憶體（位元組）；舊版執行內核未提供時為 null。
  final ({double cpu, double memory})? tapCode;
}

/// 百分比：10 以上取整數，以下留一位小數（0 寫 0%）。
String percentText(double value) {
  if (value >= 10) return '${_round(value)}%';
  return '${_number(double.parse(value.toStringAsFixed(1)))}%';
}

/// 記憶體用掉幾成（百分比）。
double memoryShare(({double total, double used}) memory) => memory.total > 0 ? (memory.used / memory.total) * 100 : 0;

/// 標籤列與抽屜底部那一行：「CPU 37% · 内存 61%」；還沒量到時是 null。
String? summaryText(MachineSummary? summary) {
  final cpu = summary?.cpu;
  final memory = summary?.memory;
  if (cpu == null || memory == null) return null;
  return 'CPU ${percentText(cpu)} · 内存 ${percentText(memoryShare(memory))}';
}

/// CPU 或記憶體用到這麼多就換成提醒的顏色（狀態列的「本机」、抽屜底部、「本机」那一頁）。
const _mb = 1024 * 1024;
const _gb = 1024 * _mb;

/// 記憶體的大小：1 GB 以上留一位小數（16.0 寫 16），以下寫 MB，不到 1 MB 寫「<1 MB」。
String memoryText(double bytes) {
  if (bytes >= _gb) return '${(bytes / _gb).toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '')} GB';
  if (bytes >= _mb) return '${_round(bytes / _mb)} MB';
  return '<1 MB';
}

const machineHigh = 85;

/// 狀態列「本机」鈕上的一行：`label` 是「CPU」或「内存」，`value` 是用了幾成（細條照它填），`text` 是鈕上寫的
/// （整數百分比，最多 100%），`high` 是用到 [machineHigh] 以上（那一行換成提醒的顏色）。
typedef MachineLine = ({String label, double value, String text, bool high});

/// 狀態列「本机」鈕上疊的兩行小字（與額度雙行樣式一致）：上面 CPU、下面記憶體；
/// 還沒量到時是 null。
List<MachineLine>? machineLines(MachineSummary? summary) {
  final cpu = summary?.cpu;
  final memory = summary?.memory;
  if (cpu == null || memory == null) return null;
  MachineLine line(String label, double value) =>
      (label: label, value: value, text: '${math.min(100, _round(value))}%', high: value >= machineHigh);
  return [line('CPU', cpu), line('内存', memoryShare(memory))];
}

int _int(Object? value) => value is num ? value.toInt() : 0;

List<T> _list<T>(Object? value, T Function(Json json) parse) => [
  if (value is List)
    for (final item in value)
      if (item is Map) parse(item.cast<String, dynamic>()),
];

/// 一個程序（網頁端的 `MachineProcess`）。
class MachineProcess {
  const MachineProcess({
    required this.pid,
    required this.start,
    required this.command,
    required this.cpu,
    required this.memory,
    required this.since,
    this.ports = const [],
    this.root,
    this.session,
  });

  factory MachineProcess.fromJson(Json json) => MachineProcess(
    pid: _int(json['pid']),
    start: json['start'] is num ? json['start'] as num : 0,
    command: json['command'] is String ? json['command'] as String : '',
    cpu: _double(json['cpu']) ?? 0,
    memory: _double(json['memory']) ?? 0,
    since: _int(json['since']),
    ports: [
      if (json['ports'] is List)
        for (final port in json['ports'] as List)
          if (port is num) port.toInt(),
    ],
    root: json['root'] is String ? json['root'] as String : null,
    session: json['session'] is String ? json['session'] as String : null,
  );

  final int pid;

  /// 啟動時間（開機後的時脈刻度）：結束時一起送，PID 換了人用時後端不結束。照後端給的數字原樣送回。
  final num start;
  final String command;

  /// 佔整台的百分比。
  final double cpu;
  final double memory;

  /// 什麼時候開始跑的（毫秒）。
  final int since;
  final List<int> ports;

  /// 會話本身（`cli`）或會話裡另外開的終端（`terminal`）：不能從這裡結束。
  final String? root;

  /// 留下來的程式：哪個會話開的。
  final String? session;
}

class MachineSession {
  const MachineSession({
    required this.id,
    required this.cpu,
    required this.memory,
    required this.count,
    required this.processes,
  });

  factory MachineSession.fromJson(Json json) => MachineSession(
    id: json['id'] is String ? json['id'] as String : '',
    cpu: _double(json['cpu']) ?? 0,
    memory: _double(json['memory']) ?? 0,
    count: _int(json['count']),
    processes: _list(json['processes'], MachineProcess.fromJson),
  );

  final String id;
  final double cpu;
  final double memory;

  /// 一共幾個程序（列出來的最多 40 個）。
  final int count;
  final List<MachineProcess> processes;
}

/// 會話結束後自動結束的一組程式：留下來的程式連同它開的子程序（後端只記最近一天、最多 30 組）。
class MachineReaped {
  const MachineReaped({
    required this.at,
    required this.session,
    required this.command,
    required this.count,
    required this.memory,
  });

  factory MachineReaped.fromJson(Json json) => MachineReaped(
    at: _int(json['at']),
    session: json['session'] is String ? json['session'] as String : '',
    command: json['command'] is String ? json['command'] as String : '',
    count: _int(json['count']),
    memory: _double(json['memory']) ?? 0,
  );

  /// 什麼時候結束的（毫秒）。
  final int at;

  /// 哪個會話開的（會話裡另外開的終端寫它的主會話）。
  final String session;
  final String command;

  /// 這一組一共幾個程序、結束前佔了多少記憶體。
  final int count;
  final double memory;
}

/// 「本机」那一頁的資料（`GET /system/resources?detail=true`）。
class MachineDetail {
  const MachineDetail({
    required this.summary,
    this.sessions = const [],
    this.leftovers = const [],
    this.reaped = const [],
    this.tapCode,
  });

  factory MachineDetail.fromJson(Json json) {
    final summary = MachineSummary.fromJson(json);
    final own = json['tapCode'];
    return MachineDetail(
      summary: summary,
      sessions: _list(json['sessions'], MachineSession.fromJson),
      leftovers: _list(json['leftovers'], MachineProcess.fromJson),
      reaped: _list(json['reaped'], MachineReaped.fromJson),
      tapCode:
          summary.tapCode ?? (own is Map ? (cpu: _double(own['cpu']) ?? 0, memory: _double(own['memory']) ?? 0) : null),
    );
  }

  final MachineSummary summary;
  final List<MachineSession> sessions;
  final List<MachineProcess> leftovers;
  final List<MachineReaped> reaped;
  final ({double cpu, double memory})? tapCode;
}

/// 後面還要接一段才看得出在做什麼的子命令（npm run dev、uv run app、pnpm exec vite）。
const _runs = {'run', 'exec', 'x', 'dlx'};

/// 程序叫什麼：命令列開頭到第一個選項為止，路徑只留檔名；一般是程式與腳本兩段（「node vite.js」
/// 「python3 manage.py」），`npm run dev` 這類 run／exec 的子命令多留一段。
String shortCommand(String command) {
  final parts = <String>[];
  for (final token in command.trim().split(RegExp(r'\s+'))) {
    if (token.isEmpty || token.startsWith('-')) break;
    final limit = parts.length >= 2 && _runs.contains(parts[1]) ? 3 : 2;
    if (parts.length >= limit) break;
    parts.add(token.contains('/') ? token.replaceFirst(RegExp(r'/+$'), '').split('/').last : token);
  }
  final text = parts.join(' ');
  return text.isEmpty ? command.trim() : text;
}

/// 自動結束的那一組的第二行：哪個會話開的，一組不只一個程序時寫連同幾個。
String reapedNote(MachineReaped item, String? from) {
  final source = '来自「${from ?? '已删除的会话'}」';
  return item.count > 1 ? '$source · 连同它开的 ${item.count - 1} 个程序' : source;
}

/// 負載的寫法（JS 的 `toFixed(2)`）。
String loadText(List<double> load) => load.map((value) => value.toStringAsFixed(2)).join(' ');

/// 本客戶端記憶體指標的口徑。
enum ClientMemoryKind {
  /// 原生程序的常駐記憶體（RSS）。
  rss,

  /// 瀏覽器提供的頁面 JavaScript 堆記憶體（Chrome／Edge 的 `performance.memory.usedJSHeapSize`）。
  jsHeap,
}

/// 本客戶端（目前這個 App 或瀏覽器分頁）的一次資源取樣。
class ClientUsage {
  const ClientUsage({
    this.cpu,
    this.memory,
    this.privateMemory,
    this.peakMemory,
    this.memoryKind = ClientMemoryKind.rss,
    this.cpuSupported = true,
    this.memorySupported = true,
  });

  /// 佔客戶端所在裝置整台的 CPU 百分比；首次取樣尚無前一次基準，或平台不提供時為 null。
  final double? cpu;

  /// 記憶體佔用（位元組；原生為常駐 RSS，網頁版為已用 JS 堆）；不提供或讀不到時為 null。
  final double? memory;

  /// 原生程序專用實體記憶體（位元組；macOS／iOS 為 phys_footprint，Windows 為 PrivateUsage，Linux／Android 為 Pss 或 RssAnon）；不提供或讀不到時為 null。
  final double? privateMemory;

  /// 歷史峰值記憶體（位元組；原生為 maxRss，網頁版為已分配 JS 堆總量 totalJSHeapSize）；不提供或讀不到時為 null。
  final double? peakMemory;

  final ClientMemoryKind memoryKind;

  /// 目前平台是否支援量測客戶端 CPU（原生為 true，網頁版為 false）。
  final bool cpuSupported;

  /// 目前平台是否支援量測客戶端記憶體（原生為 true，網頁版視瀏覽器是否提供而定）。
  final bool memorySupported;
}

/// 原生客戶端的一次原始 CPU 取樣（供純函式計算兩次之間的整機 CPU 百分比）。
class ClientCpuRaw {
  const ClientCpuRaw({required this.wallMicros, required this.cpuMicros, required this.cores});

  /// 單調時鐘（微秒）。
  final int wallMicros;

  /// 本程序累計使用的 CPU 時間（使用者態加核心態，微秒）。
  final int cpuMicros;

  /// 裝置邏輯核心數（至少為 1）。
  final int cores;
}

/// 兩次原生取樣之間，本客戶端佔這台裝置整台的 CPU 百分比（0–100）。
/// 算法與執行內核一致：增量 CPU 時間除以經過時間與核心數；經過時間或核心數無效、累計 CPU 倒退時傳回 null。
double? clientCpuPercent(ClientCpuRaw previous, ClientCpuRaw current) {
  final elapsed = current.wallMicros - previous.wallMicros;
  final cores = current.cores;
  if (elapsed <= 0 || cores <= 0) return null;
  final used = current.cpuMicros - previous.cpuMicros;
  if (used < 0) return null;
  final pct = (used / (elapsed * cores)) * 100.0;
  if (!pct.isFinite) return null;
  return pct.clamp(0.0, 100.0);
}

/// 將 POSIX `getrusage` 的使用者態與核心態秒／微秒換算為累計微秒。
int posixRusageCpuMicros({required int userSec, required int userUsec, required int sysSec, required int sysUsec}) =>
    (userSec + sysSec) * 1000000 + userUsec + sysUsec;

/// 將 Windows `GetProcessTimes` 的核心態與使用者態 `FILETIME`（100 奈秒刻度）換算為累計微秒。
int windowsProcessCpuMicros({
  required int kernelHigh,
  required int kernelLow,
  required int userHigh,
  required int userLow,
}) {
  final kernel100Ns = ((kernelHigh & 0xFFFFFFFF) << 32) | (kernelLow & 0xFFFFFFFF);
  final user100Ns = ((userHigh & 0xFFFFFFFF) << 32) | (userLow & 0xFFFFFFFF);
  return (kernel100Ns + user100Ns) ~/ 10;
}

/// 有狀態的原生 CPU 取樣計算器：記住前一次原始取樣並計算每次新的整機百分比。
/// 單元測試可直接注入假的單調時間與假 CPU 時間驗證。
class ClientCpuTracker {
  ClientCpuRaw? _previous;

  /// 餵入一次原始樣本；首次僅記錄基準傳回 null，之後傳回兩次之間的整機 CPU 百分比。
  double? add(ClientCpuRaw sample) {
    final prev = _previous;
    _previous = sample;
    if (prev == null) return null;
    return clientCpuPercent(prev, sample);
  }

  void reset() => _previous = null;
}
