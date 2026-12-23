// 搬自 web/src/machine.test.ts：同一批案例、同樣的預期值。只搬了 machine.dart 有的函式的部分（machineBusy 還沒搬）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/machine.dart';

const mb = 1024.0 * 1024;
const gb = 1024 * mb;

void main() {
  group('memoryText 與 percentText', () {
    test('記憶體寫成 MB 或 GB，不到 1 MB 寫「<1 MB」', () {
      expect(memoryText(820 * mb), '820 MB');
      expect(memoryText(1.25 * gb), '1.3 GB');
      expect(memoryText(16 * gb), '16 GB');
      expect(memoryText(300 * 1024), '<1 MB');
    });

    test('百分比：10 以上取整數，以下留一位小數', () {
      expect(percentText(37.26), '37%');
      expect(percentText(3.24), '3.2%');
      expect(percentText(0), '0%');
    });
  });

  group('摘要', () {
    test('寫成「CPU 37% · 内存 61%」，還沒量到時沒有', () {
      const summary = MachineSummary(at: 1, cpu: 37.2, memory: (total: 16 * gb, used: 9.76 * gb));
      expect(memoryShare(summary.memory!), closeTo(61, 0.5));
      expect(summaryText(summary), 'CPU 37% · 内存 61%');
      expect(summaryText(const MachineSummary(at: 1)), isNull);
      expect(summaryText(null), isNull);
    });

    test('狀態列「本机」的兩行：上面 CPU、下面記憶體，整數、最多 100%，85% 以上換提醒色', () {
      expect(machineLines(const MachineSummary(at: 1, cpu: 4.6, memory: (total: 200, used: 122))), [
        (label: 'CPU', value: 4.6, text: '5%', high: false),
        (label: '内存', value: 61.0, text: '61%', high: false),
      ]);
      final busy = machineLines(const MachineSummary(at: 1, cpu: 100.4, memory: (total: 100, used: 85)));
      expect(busy?.map((line) => [line.text, line.high]).toList(), [
        ['100%', true],
        ['85%', true],
      ]);
      // 還沒量到（剛開機、讀不到記憶體）時不畫。
      expect(machineLines(const MachineSummary(at: 1, cpu: 3)), isNull);
      expect(machineLines(const MachineSummary(at: 1, memory: (total: 10, used: 5))), isNull);
      expect(machineLines(null), isNull);
    });
  });

  // 後端的 JSON（GET /system/resources）：網頁端沒有這一項（TypeScript 直接當成型別），這裡另外確認讀得到。
  test('讀後端的摘要：還沒量到 CPU 時只有時間；有、沒有 tapCode 都正確解析', () {
    final summary = MachineSummary.fromJson({
      'at': 1794363053817,
      'cores': 4,
      'cpu': 14.6,
      'load': [0.38, 0.76, 0.96],
      'memory': {'total': 6207586304, 'used': 3344420864},
    });
    expect(summaryText(summary), 'CPU 15% · 内存 54%');
    expect(summary.cores, 4);
    expect(summary.tapCode, isNull);
    expect(machineLines(MachineSummary.fromJson({'at': 1})), isNull);

    final withKernel = MachineSummary.fromJson({
      'at': 1794363056817,
      'cores': 4,
      'cpu': 18.2,
      'memory': {'total': 6207586304, 'used': 3344420864},
      'tapCode': {'cpu': 1.2, 'memory': 88 * mb},
    });
    expect(withKernel.tapCode, isNotNull);
    expect(withKernel.tapCode!.cpu, closeTo(1.2, 0.001));
    expect(memoryText(withKernel.tapCode!.memory), '88 MB');

    // 欄位缺漏時不當成有效取樣。
    final broken = MachineSummary.fromJson({
      'at': 2,
      'tapCode': {'cpu': 1.2},
    });
    expect(broken.tapCode, isNull);
  });

  group('本客戶端 CPU 取樣算法', () {
    test('兩次取樣之間的 CPU 時間除以經過時間與核心數，算成佔整台的百分比', () {
      final tracker = ClientCpuTracker();
      // 首次取樣只記錄基準。
      expect(tracker.add(const ClientCpuRaw(wallMicros: 1_000_000, cpuMicros: 500_000, cores: 4)), isNull);
      // 經過 3 秒、4 核心、用掉 600ms CPU → 600ms / (3000ms * 4) = 5.0%。
      expect(
        tracker.add(const ClientCpuRaw(wallMicros: 4_000_000, cpuMicros: 1_100_000, cores: 4)),
        closeTo(5.0, 0.0001),
      );
      // 接下來 3 秒無額外 CPU 消耗 → 0%。
      expect(
        tracker.add(const ClientCpuRaw(wallMicros: 7_000_000, cpuMicros: 1_100_000, cores: 4)),
        closeTo(0.0, 0.0001),
      );
      // 超過整機上限時夾在 100%。
      expect(
        tracker.add(const ClientCpuRaw(wallMicros: 8_000_000, cpuMicros: 6_000_000, cores: 4)),
        closeTo(100.0, 0.0001),
      );
    });

    test('無效經過時間、無效核心數或 CPU 時間倒退時回傳 null', () {
      const a = ClientCpuRaw(wallMicros: 5_000_000, cpuMicros: 2_000_000, cores: 4);
      expect(clientCpuPercent(a, const ClientCpuRaw(wallMicros: 5_000_000, cpuMicros: 2_100_000, cores: 4)), isNull);
      expect(clientCpuPercent(a, const ClientCpuRaw(wallMicros: 4_000_000, cpuMicros: 2_100_000, cores: 4)), isNull);
      expect(clientCpuPercent(a, const ClientCpuRaw(wallMicros: 8_000_000, cpuMicros: 2_100_000, cores: 0)), isNull);
      expect(clientCpuPercent(a, const ClientCpuRaw(wallMicros: 8_000_000, cpuMicros: 1_900_000, cores: 4)), isNull);
    });

    test('POSIX rusage 與 Windows FILETIME 換算為微秒', () {
      expect(posixRusageCpuMicros(userSec: 2, userUsec: 350_000, sysSec: 1, sysUsec: 150_000), 3_500_000);
      // Windows FILETIME 以 100 奈秒為單位：kernel = 1.5s (15_000_000), user = 2.25s (22_500_000)。
      expect(
        windowsProcessCpuMicros(kernelHigh: 0, kernelLow: 15_000_000, userHigh: 0, userLow: 22_500_000),
        3_750_000,
      );
      // 高 32 位元進位測試：1 << 32 個 100ns = 429496729.6 微秒（整除為 429496729）。
      expect(windowsProcessCpuMicros(kernelHigh: 1, kernelLow: 4, userHigh: 0, userLow: 0), 429_496_730);
    });
  });

  group('shortCommand', () {
    test('到第一個選項為止，程式與腳本兩段，路徑只留檔名；run／exec 多留一段', () {
      expect(shortCommand('node /x/node_modules/vite/bin/vite.js --port 5173'), 'node vite.js');
      expect(shortCommand('node server.mjs /tmp/port-file'), 'node server.mjs');
      expect(shortCommand('npm run dev'), 'npm run dev');
      expect(shortCommand('uv run app.py serve'), 'uv run app.py');
      expect(shortCommand('/usr/bin/python3 manage.py runserver 0.0.0.0:8000'), 'python3 manage.py');
      expect(shortCommand('cargo test --lib resources'), 'cargo test');
      expect(shortCommand('--weird'), '--weird');
    });
  });

  group('reapedNote', () {
    test('寫哪個會話開的；一組不只一個程序時寫連同幾個；會話刪掉了寫「已删除的会话」', () {
      const item = MachineReaped(at: 0, session: 's', command: 'npm run dev', count: 1, memory: 0);
      expect(reapedNote(item, '修复登录页'), '来自「修复登录页」');
      expect(
        reapedNote(const MachineReaped(at: 0, session: 's', command: 'npm run dev', count: 3, memory: 0), '修复登录页'),
        '来自「修复登录页」 · 连同它开的 2 个程序',
      );
      expect(reapedNote(item, null), '来自「已删除的会话」');
    });
  });

  // 後端的 JSON（GET /system/resources?detail=true）。
  test('讀「本机」那一頁的資料：會話、留下的程式、自動結束的、Tap-Code 自己', () {
    final detail = MachineDetail.fromJson({
      'at': 1,
      'cpu': 37.2,
      'load': [0.52, 0.61, 0.7],
      'sessions': [
        {
          'id': 's1',
          'cpu': 12.4,
          'memory': 820 * mb,
          'count': 5,
          'processes': [
            {'pid': 101, 'start': 1, 'command': 'claude', 'cpu': 3.1, 'memory': 1, 'since': 5, 'root': 'cli'},
            {
              'pid': 102,
              'start': 2,
              'command': 'node vite.js',
              'cpu': 9.3,
              'memory': 1,
              'since': 6,
              'ports': [5173],
            },
          ],
        },
      ],
      'leftovers': [
        {'pid': 201, 'start': 5, 'command': 'python3', 'cpu': 0.4, 'memory': 1, 'since': 7, 'session': 'gone'},
      ],
      'reaped': [
        {'at': 9, 'session': 'gone', 'command': 'npm run dev', 'count': 3, 'memory': 2},
      ],
      'tapCode': {'cpu': 1.2, 'memory': 88 * mb},
    });
    expect(detail.summary.cpu, 37.2);
    expect(loadText(detail.summary.load!), '0.52 0.61 0.70');
    expect(detail.sessions.single.count, 5);
    expect(detail.sessions.single.processes.map((item) => item.root).toList(), ['cli', null]);
    expect(detail.sessions.single.processes.last.ports, [5173]);
    expect(detail.leftovers.single.session, 'gone');
    expect(detail.reaped.single.count, 3);
    expect(memoryText(detail.tapCode!.memory), '88 MB');
    // 舊的後端沒有這幾項。
    final bare = MachineDetail.fromJson({'at': 1});
    expect([bare.sessions, bare.leftovers, bare.reaped], [isEmpty, isEmpty, isEmpty]);
    expect(bare.tapCode, isNull);
  });
}
