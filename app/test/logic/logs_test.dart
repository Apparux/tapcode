// 搬自 web/src/logs.test.ts：同一批案例、同樣的預期值（時間用本地時間建構，任何時區跑都一樣）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/logs.dart';

int at(String time) {
  final [h, m, s] = time.split(':').map(int.parse).toList();
  return DateTime(2026, 11, 5, h, m, s).millisecondsSinceEpoch;
}

LogEntry entry(
  int seq,
  String time, {
  String level = 'info',
  String source = 'server',
  String? device,
  String? message,
}) => LogEntry(seq: seq, at: at(time), level: level, source: source, device: device, message: message ?? '第 $seq 条');

void main() {
  test('接上新拿到的：去掉重複、照時間排（App 的日誌讀到時才編號）', () {
    final current = [entry(1, '10:00:00'), entry(2, '10:00:05')];
    final merged = mergeLogs(current, [entry(2, '10:00:05'), entry(3, '09:59:00', source: 'app')]);
    expect(merged.map((item) => item.seq), [3, 1, 2]);
    expect(lastSeq(merged), 3);
    expect(lastSeq([]), isNull);
  });

  test('照來源、等級與關鍵字篩選，新的在前', () {
    final entries = [
      entry(1, '10:00:00', message: '会话已开始：修好登录（claude）'),
      entry(2, '10:00:01', level: 'warn', source: 'page', device: 'iPhone · Safari', message: '工作区连线中断'),
      entry(3, '10:00:02', level: 'error', message: '推送到 web.push.apple.com 失败'),
    ];
    const all = (query: '', source: 'all', problems: false);
    List<int> seqs(LogFilter filter) => [for (final item in filterLogs(entries, filter)) item.seq];
    expect(seqs(all), [3, 2, 1]);
    expect(seqs((query: '', source: 'all', problems: true)), [3, 2]);
    expect(seqs((query: '', source: 'page', problems: false)), [2]);
    // 關鍵字不分大小寫，裝置名稱也算；幾個字都要有。
    expect(seqs((query: 'iphone', source: 'all', problems: false)), [2]);
    expect(seqs((query: '推送 APPLE', source: 'all', problems: false)), [3]);
  });

  test('時間：今天的只寫時刻，更早的加日期；頁面的寫上裝置', () {
    expect(logTime(at('14:03:22'), at('20:00:00')), '14:03:22');
    expect(logTime(at('14:03:22'), at('14:03:22') + 86400000), '11/5 14:03:22');
    expect(logSource(entry(1, '10:00:00', source: 'page', device: 'Mac · Tap-Code 应用')), '客户端 · Mac · Tap-Code 应用');
    expect(logSource(entry(1, '10:00:00', source: 'app')), '旧版托管应用');
  });

  test('複製出去的文字：一條一行，舊的在前，含日期', () {
    final text = logText([entry(2, '10:00:05', level: 'error', message: '出错'), entry(1, '10:00:00', message: '启动')]);
    expect(text.split('\n'), ['2026-11-05 10:00:00 [信息] [执行内核] 启动', '2026-11-05 10:00:05 [错误] [执行内核] 出错']);
  });
}
