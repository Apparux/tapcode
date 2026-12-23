// 「本机」浮層的「执行内核」與「本客户端」兩列（含原生 Linux 實際 getrusage／RSS 取樣、3 秒輪詢與關閉停採、網頁模式呈現）。
import 'dart:io' show Platform;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tap_code/logic/machine.dart';
import 'package:tap_code/pages/session/machine_panel.dart';
import 'package:tap_code/pages/session/more_panel.dart';
import 'package:tap_code/platform/client_usage.dart';
import 'package:tap_code/platform/client_usage_native.dart' show darwinTimevalSize, readNativeProcessCpuMicros;
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/ui_scale.dart';

import 'flutter_test_config.dart' show testSans;

const _mb = 1024.0 * 1024;
const _gb = 1024 * _mb;

class _QueueSampler implements ClientUsageSampler {
  _QueueSampler(this._samples);

  final List<ClientUsage> _samples;
  int calls = 0;

  @override
  ClientUsage sample() {
    calls++;
    final index = calls - 1 < _samples.length ? calls - 1 : _samples.length - 1;
    return _samples[index];
  }
}

Widget _wrap(Widget child, {bool touch = false, double width = 280}) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans),
  builder: (context, body) => UiScale(
    touch: touch,
    child: TapThemeScope(brightness: Brightness.light, child: body!),
  ),
  home: Scaffold(
    body: Center(
      child: SizedBox(width: width, child: child),
    ),
  ),
);

MachineSummary _summary({({double cpu, double memory})? tapCode}) =>
    MachineSummary(at: 1700000000000, cores: 4, cpu: 42, memory: (used: 4 * _gb, total: 8 * _gb), tapCode: tapCode);

void main() {
  tearDown(() {
    debugClientUsageSamplerFactory = null;
    clearMachineHistory();
  });

  group('原生實際取樣（Linux getrusage 與 ProcessInfo.currentRss）', () {
    test('Darwin timeval 結構保留 32 位元 tv_usec 與 64 位元對齊填充', () {
      // 64 位元系統上 Long(8) + Int32(4) + 填充(4) = 16 位元組。
      expect(darwinTimevalSize, 16);
    });

    test('實際呼叫原生取樣可讀到合理 RSS 與 CPU 百分比', () async {
      if (!Platform.isLinux && !Platform.isMacOS && !Platform.isWindows) return;
      final before = readNativeProcessCpuMicros();
      expect(before, isNotNull);
      expect(before!, greaterThanOrEqualTo(0));

      final sampler = createClientUsageSampler();
      final first = sampler.sample();
      expect(first.cpuSupported, isTrue);
      expect(first.memorySupported, isTrue);
      expect(first.memoryKind, ClientMemoryKind.rss);
      expect(first.memory, isNotNull);
      expect(first.memory!, greaterThan(_mb));
      expect(first.cpu, isNull);

      // 做一點短暫運算並等幾毫秒，確認第二次取樣能算出合理百分比。
      var sink = 0;
      for (var i = 0; i < 200000; i++) {
        sink += i & 7;
      }
      expect(sink, greaterThan(0));
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final after = readNativeProcessCpuMicros();
      expect(after, isNotNull);
      expect(after!, greaterThanOrEqualTo(before));

      final second = sampler.sample();
      expect(second.cpu, isNotNull);
      expect(second.cpu!.isFinite, isTrue);
      expect(second.cpu!, inInclusiveRange(0.0, 100.0));
      expect(second.memory, greaterThan(_mb));
    });
  });

  group('MachinePanel：执行内核與本客户端兩列', () {
    testWidgets('概覽帶有 tapCode 時顯示「执行内核」列，舊版缺少時隱藏', (tester) async {
      debugClientUsageSamplerFactory = () => _QueueSampler([const ClientUsage(cpu: 1.2, memory: 120 * _mb)]);

      await tester.pumpWidget(
        _wrap(
          MachinePanel(
            label: '本机',
            machine: _summary(tapCode: (cpu: 1.5, memory: 88 * _mb)),
            onDetail: () {},
          ),
        ),
      );
      expect(find.byKey(const ValueKey('machine-panel-kernel')), findsOneWidget);
      expect(find.bySemanticsLabel('执行内核 CPU 1.5% · 88 MB'), findsOneWidget);

      await tester.pumpWidget(_wrap(MachinePanel(label: '本机', machine: _summary(), onDetail: () {})));
      expect(find.byKey(const ValueKey('machine-panel-kernel')), findsNothing);
    });

    testWidgets('原生模式每 3 秒取樣一次，浮層關閉後立即停止', (tester) async {
      final sampler = _QueueSampler([
        const ClientUsage(cpu: null, memory: 128 * _mb),
        const ClientUsage(cpu: 2.4, memory: 132 * _mb),
        const ClientUsage(cpu: 3.1, memory: 136 * _mb),
      ]);
      debugClientUsageSamplerFactory = () => sampler;

      await tester.pumpWidget(_wrap(MachinePanel(label: '本机', machine: _summary(), onDetail: () {})));
      expect(sampler.calls, 1);
      expect(find.bySemanticsLabel('本客户端 当前设备 内存 128 MB'), findsOneWidget);

      // 未滿 3 秒不觸發第二次取樣。
      await tester.pump(const Duration(seconds: 2));
      expect(sampler.calls, 1);

      // 滿 3 秒觸發第二次取樣並更新 CPU 與記憶體。
      await tester.pump(const Duration(seconds: 1));
      expect(sampler.calls, 2);
      expect(find.bySemanticsLabel('本客户端 当前设备 CPU 2.4% · 内存 132 MB'), findsOneWidget);

      // 關閉浮層（卸載元件）後不再取樣。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 9));
      expect(sampler.calls, 2);
    });

    testWidgets('網頁版 Chrome／Edge 顯示「浏览器不提供」與「页面内存（JS 堆）」', (tester) async {
      final sampler = _QueueSampler([
        const ClientUsage(
          cpu: null,
          memory: 64 * _mb,
          memoryKind: ClientMemoryKind.jsHeap,
          cpuSupported: false,
          memorySupported: true,
        ),
      ]);
      debugClientUsageSamplerFactory = () => sampler;

      await tester.pumpWidget(
        _wrap(
          MachinePanel(
            label: 'build-01',
            machine: _summary(tapCode: (cpu: 0.8, memory: 76 * _mb)),
            onDetail: () {},
          ),
        ),
      );
      expect(find.bySemanticsLabel('执行内核 CPU 0.8% · 76 MB'), findsOneWidget);
      expect(find.bySemanticsLabel('本客户端 当前设备 CPU 浏览器不提供，页面内存（JS 堆） 64 MB'), findsOneWidget);
      expect(find.text('页面内存（JS 堆）'), findsOneWidget);
      expect(find.text('64 MB'), findsOneWidget);
      expect(find.text('浏览器不提供'), findsOneWidget);
      expect(find.text('当前设备'), findsOneWidget);
    });

    testWidgets('網頁版 Safari 等不提供 JS 堆時兩項皆寫「浏览器不提供」且不啟動輪詢', (tester) async {
      final sampler = _QueueSampler([
        const ClientUsage(
          cpu: null,
          memory: null,
          memoryKind: ClientMemoryKind.jsHeap,
          cpuSupported: false,
          memorySupported: false,
        ),
      ]);
      debugClientUsageSamplerFactory = () => sampler;

      await tester.pumpWidget(_wrap(MachinePanel(label: '本机', machine: _summary(), onDetail: () {})));
      expect(find.bySemanticsLabel('本客户端 当前设备 CPU 浏览器不提供，页面内存（JS 堆） 浏览器不提供'), findsOneWidget);
      expect(find.text('页面内存（JS 堆）'), findsOneWidget);
      expect(find.text('浏览器不提供'), findsNWidgets(2));
      expect(sampler.calls, 1);

      await tester.pump(const Duration(seconds: 6));
      expect(sampler.calls, 1);
    });

    testWidgets('手機版「更多 → 本机」顯示執行內核與本客戶端且無版面溢位', (tester) async {
      debugClientUsageSamplerFactory = () => _QueueSampler([
        const ClientUsage(
          cpu: null,
          memory: 58 * _mb,
          memoryKind: ClientMemoryKind.jsHeap,
          cpuSupported: false,
          memorySupported: true,
        ),
      ]);

      await tester.pumpWidget(
        _wrap(
          MorePanel(
            devices: const [],
            self: null,
            mine: true,
            onSwitch: () {},
            onKick: (_) {},
            onClose: () {},
            onMissing: (_) {},
            machine: (label: '本机', machine: _summary(tapCode: (cpu: 1.1, memory: 92 * _mb)), onDetail: () {}),
          ),
          touch: true,
          width: 248,
        ),
      );

      await tester.tap(find.text('本机'));
      await tester.pumpAndSettle();

      expect(find.bySemanticsLabel('执行内核 CPU 1.1% · 92 MB'), findsOneWidget);
      expect(find.bySemanticsLabel('本客户端 当前设备 CPU 浏览器不提供，页面内存（JS 堆） 58 MB'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });
}
