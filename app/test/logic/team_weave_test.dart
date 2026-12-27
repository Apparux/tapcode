import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/team_weave.dart';

import '../weave_sample.dart';

void main() {
  final input = weaveSampleInput();
  const metrics = WeaveMetrics(width: 450);
  final dyes = WeaveDyes(dark: false, brand: 0x5E56DE);

  test('只有做過事的成員成為一束經線，順序不變', () {
    final only = WeaveInput(
      now: input.now,
      members: input.members,
      tasks: [
        for (final t in input.tasks)
          if (t.memberId != 'b') t,
      ],
    );
    expect([for (final m in layoutWeave(only, metrics).columns) m.id], ['a', 'c', 'd', 'e']);
  });

  test('各段由新到舊往下排，進行中的任務不佔一列', () {
    final layout = layoutWeave(input, metrics);
    final ys = [for (final e in layout.entries) e.y];
    expect(ys, [...ys]..sort());
    expect(layout.entries.where((e) => e.task?.open ?? false), isEmpty);
    expect(layout.entries.where((e) => e.kind == WeaveEntryKind.task), hasLength(9));
  });

  test('多人一起完成的批次織人物花邊，其餘是窄花邊', () {
    final layout = layoutWeave(input, metrics);
    final merges = [
      for (final e in layout.entries)
        if (e.merges.isNotEmpty) e,
    ];
    expect([for (final e in merges) e.kind], [WeaveEntryKind.frieze, WeaveEntryKind.merge]);
    expect(merges.first.who, ['a', 'b', 'c', 'e']);
  });

  test('超過 90 分鐘沒有人工作時，布上摺一道', () {
    final gaps = layoutWeave(input, metrics).entries.where((e) => e.kind == WeaveEntryKind.gap).toList();
    expect(gaps, hasLength(1));
    // 從登入那一批合入，到下一項任務開始
    expect(gaps.single.idleMs, (462 - 230) * 60000);
  });

  test('時間與位置互為反函數，現在在最上面', () {
    final layout = layoutWeave(input, metrics);
    expect(layout.yOf(input.now), 0);
    for (final e in layout.entries) {
      if (e.kind == WeaveEntryKind.gap) continue;
      expect(layout.yOf(e.at), closeTo(e.y, 0.01), reason: e.key);
    }
    var last = input.now + 1;
    for (var y = 0.0; y < layout.height; y += 7) {
      final at = layout.timeAt(y);
      expect(at, lessThanOrEqualTo(last));
      last = at;
      expect(layout.yOf(at), closeTo(y, 1.5));
    }
  });

  test('原處展開：上面不動，下面整段往下移同樣的距離，織紋不變', () {
    final base = layoutWeave(input, metrics), open = layoutWeave(input, metrics, detailKey: 'T38', detailHeight: 130);
    final insert = open.insert!;
    expect(insert.rows * metrics.thread, greaterThanOrEqualTo(130));
    final shift = insert.rows * metrics.thread, at = base.entries.indexWhere((e) => e.task?.key == 'T38');
    for (var i = 0; i < base.entries.length; i++) {
      expect(open.entries[i].y - base.entries[i].y, closeTo(i <= at ? 0 : shift, 0.01));
    }
    final a = weaveCloth(base, dyes), b = weaveCloth(open, dyes);
    var same = 0, total = 0;
    for (var y = 0; y < a.height; y++) {
      final to = y < insert.row ? y : y + insert.rows;
      for (var x = 0; x < a.width; x += 3) {
        total++;
        if (a.weftUpAt(x, y) == b.weftUpAt(x, to) && a.colorAt(x, y) == b.colorAt(x, to)) same++;
      }
    }
    expect(same / total, greaterThan(0.99));
  });

  test('同一份紀錄永遠織出同一塊布', () {
    WeaveGrid weave() => weaveCloth(layoutWeave(weaveSampleInput(), metrics), dyes);
    final a = weave(), b = weave();
    expect(a.cells(0, a.height), b.cells(0, b.height));
  });

  test('派工線走到那位成員為止，遇到別人的織紋從底下過', () {
    final layout = layoutWeave(input, metrics), g = weaveCloth(layout, dyes);
    final q = input.dispatches.firstWhere((d) => d.code == 'T36'), row = layout.rowOf(q.at);
    final end = layout.warpRange(layout.columnOf('c')).$1;
    var visible = 0;
    for (var x = metrics.selvage; x < end; x++) {
      final thread = g.colorAt(x, row) == dyes.selvage.packed;
      if (g.ownerAt(x, row) >= 0) expect(thread, isFalse, reason: '第 $x 條經線上是別人的織紋');
      if (thread) visible++;
    }
    expect(visible, greaterThan(20));
    expect(g.colorAt(end + 4, row), isNot(dyes.selvage.packed));
  });

  test('點到的是那位成員那段時間的任務', () {
    final layout = layoutWeave(input, metrics), g = weaveCloth(layout, dyes);
    for (final t in input.tasks) {
      final (l, r) = layout.warpRange(layout.columnOf(t.memberId));
      final y = t.open ? 4.0 : layout.rowOf(t.end) + 4.0;
      expect(g.blockAt((l + r) / 2, y)?.task.key, t.key);
    }
    expect(g.blockAt(2, 20), isNull);
  });

  test('格子圖全部不透明，浮長不超過 4', () {
    final g = weaveCloth(layoutWeave(input, metrics), dyes), cells = g.cells(0, g.height);
    expect(cells.length, g.width * 3 * g.height * 4);
    for (var i = 3; i < cells.length; i += 4) {
      if (cells[i] != 255) fail('第 $i 個位元組不是 255');
    }
    for (var y = 0; y < g.height; y += 17) {
      for (var x = 0; x < g.width; x++) {
        final i = (y * g.width * 3 + g.width * 2 + x) * 4;
        expect(cells[i + 1], lessThanOrEqualTo(240));
        expect(cells[i + 2], lessThanOrEqualTo(240));
      }
    }
  });

  test('橫貫的花邊有記號，其餘緯線沒有：只看一項時花邊整條一起褪色', () {
    final layout = layoutWeave(input, metrics), g = weaveCloth(layout, dyes), cells = g.cells(0, g.height);
    int up(int y) => cells[(y * g.width * 3 + g.width * 2) * 4];
    final merges = layout.entries.where((e) => e.kind == WeaveEntryKind.frieze || e.kind == WeaveEntryKind.merge);
    expect(merges, isNotEmpty);
    for (final e in merges) {
      final y = (e.y / metrics.thread).round();
      expect(g.bandAt(y) && g.bandAt(y + 5), isTrue);
      expect(up(y), anyOf(55, 200));
    }
    for (final t in layout.entries.where((e) => e.kind == WeaveEntryKind.task)) {
      final y = layout.rowOf(t.at) + 1;
      if (!g.bandAt(y)) expect(up(y), anyOf(0, 255));
    }
    expect([for (var y = 0; y < g.height; y++) g.bandAt(y)].where((on) => on).length, lessThan(g.height ~/ 2));
  });

  test('花邊用的像素角色都讀得懂', () {
    for (final name in {for (final p in weaveMotifPoses.values) ...p}) {
      final motif = WeaveMotif.parse(File('assets/mascots/$name.svg').readAsStringSync());
      expect(motif, isNotNull, reason: name);
      expect(motif!.width, inInclusiveRange(8, 32), reason: name);
      expect(motif.height, inInclusiveRange(6, 26), reason: name);
    }
    expect(WeaveMotif.parse('<svg></svg>'), isNull);
  });

  test('沒有任務或只有一項剛開始的任務都織得出來', () {
    final empty = layoutWeave(WeaveInput(now: input.now, members: input.members, tasks: const []), metrics);
    expect(empty.height, 0);
    expect(weaveCloth(empty, dyes).height, 0);
    final one = WeaveTask(key: 'x', code: 'T1', title: '', memberId: 'a', rounds: [(input.now, input.now)], open: true);
    final layout = layoutWeave(WeaveInput(now: input.now, members: input.members, tasks: [one]), metrics);
    expect(weaveCloth(layout, dyes).blocks.single.bottom, greaterThanOrEqualTo(9));
  });

  test('手機的窄布放得下八位成員', () {
    final members = [for (var i = 0; i < 8; i++) WeaveMember(id: '$i', name: '$i', agent: 'codex', colorIndex: i)];
    final layout = layoutWeave(
      WeaveInput(
        now: input.now,
        members: members,
        tasks: [
          for (final m in members)
            WeaveTask(
              key: m.id,
              code: 'T1',
              title: '',
              memberId: m.id,
              rounds: [(input.now - 3600000, input.now - 60000)],
              open: false,
            ),
        ],
      ),
      const WeaveMetrics.compact(),
    );
    for (var i = 0; i < 8; i++) {
      final (l, r) = layout.warpRange(i);
      expect(r - l, greaterThanOrEqualTo(4));
    }
    expect(weaveCloth(layout, dyes).blocks, hasLength(8));
  });

  test('針腳落在花邊裡時移到花邊下緣，最底下的留在布裡', () {
    final layout = layoutWeave(weaveSampleInput(), WeaveMetrics(width: 405));
    final band = layout.entries.firstWhere((e) => e.kind == WeaveEntryKind.frieze);
    final bottom = band.y + ((layout.metrics.frieze / layout.metrics.thread).round() - 1) * layout.metrics.thread;
    expect(layout.stitchY(layout.timeAt(band.y + 30)), closeTo(bottom + 5, 0.01));
    final plain = layout.timeAt(bottom + 20);
    expect(layout.stitchY(plain), layout.yOf(plain));
    expect(layout.stitchY(0), lessThanOrEqualTo(layout.height - 7));
  });
}
