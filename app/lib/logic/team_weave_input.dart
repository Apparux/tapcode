// 把團隊時間線的紀錄（`GET /teams/{id}/timeline`）換成一塊布的輸入（純邏輯）。
//
// 每一筆都照原樣對應，不推測：一位成員在一項任務上的全部段落是一段織紋，派工是緯線，批次合入是花邊，驗證結果是白線或
// 斷開的紅線，使用者說的話是布邊上的小十字。
import 'dart:math' as math;

import 'team_timeline.dart';
import 'team_weave.dart';

/// [now] 是織口的時間（現在）。統籌不佔一束：派工線就是從布邊穿出來的。
WeaveInput weaveInputOf(TimelineSnapshot snapshot, {required int now}) {
  final colors = snapshot.memberColorMap();
  final members = [
    for (final m in snapshot.members)
      if (!m.isLeader) WeaveMember(id: m.sessionId, name: m.name, agent: m.agent, colorIndex: colors[m.sessionId]),
  ];
  final known = {for (final m in members) m.id};
  final started = {
    for (final mark in snapshot.marks)
      if (mark.kind == 'batchStarted') mark.ref: mark.at,
  };
  return WeaveInput(
    now: now,
    members: members,
    tasks: [
      for (final run in mergeTimelineTaskRuns(snapshot.segments))
        if (known.contains(run.sessionId))
          WeaveTask(
            key: run.id,
            code: run.taskCode,
            title: run.displayTitle,
            memberId: run.sessionId,
            rounds: [for (final r in run.rounds) (r.start, math.max(r.start, r.visualEnd(now)))],
            open: run.inProgress,
            rework: run.reworkOf != null,
          ),
    ],
    dispatches: [
      for (final link in snapshot.links)
        if (link.kind == 'dispatch' && known.contains(link.to))
          WeaveDispatch(at: link.at, memberId: link.to, code: link.taskCode),
    ],
    merges: [
      for (final mark in snapshot.marks)
        if (mark.kind == 'batchMerged')
          WeaveMerge(at: mark.at, startedAt: started[mark.ref], title: mark.title.isEmpty ? mark.ref : mark.title),
    ],
    passes: [
      for (final v in snapshot.verifies)
        if (v.isPassed) v.end ?? v.start,
    ],
    failures: [
      for (final v in snapshot.verifies)
        if (v.isFailed) WeaveFailure(at: v.end ?? v.start, id: v.id, name: v.name),
    ],
    words: [
      for (final link in snapshot.links)
        if (link.kind == 'user') link.at,
    ],
  );
}
