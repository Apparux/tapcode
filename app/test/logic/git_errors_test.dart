// 搬自 web/src/gitErrors.test.ts：同一批案例、同樣的預期值（下一步的名稱照 Dart 的寫法：force-delete 是 forceDelete）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/git.dart';
import 'package:tap_code/logic/git_errors.dart';

void main() {
  test('未完全合併的分支：刪除時問要不要強制刪除', () {
    final advice = adviceFor(GitErrorKind.notMerged, '「x」还没有完全合并', GitDoing.delete);
    expect(advice.title, '「x」还没有完全合并');
    expect(advice.steps, [NextStep.forceDelete]);
  });

  test('有改動擋住：能贮藏的操作給「贮藏改动后继续」，其他只叫你先提交', () {
    expect(adviceFor(GitErrorKind.dirty, 'x', GitDoing.checkout).steps, [NextStep.autostash, NextStep.commit]);
    expect(adviceFor(GitErrorKind.dirty, 'x', GitDoing.cherryPick).steps, [NextStep.commit]);
  });

  test('推送被拒絕：先拉取或強制推送；強制推送也被拒絕時先獲取；推送／刪除標籤不提供強制選項', () {
    expect(adviceFor(GitErrorKind.rejected, 'x', GitDoing.push).steps, [NextStep.pull, NextStep.forcePush]);
    expect(adviceFor(GitErrorKind.rejected, 'x', GitDoing.forcePush).steps, [NextStep.fetch]);
    final pushTag = adviceFor(GitErrorKind.rejected, '远程已存在同名标签', GitDoing.pushTag);
    expect(pushTag.steps, isEmpty);
    expect(pushTag.hint, contains('不支持强制覆盖'));
    final deleteTag = adviceFor(GitErrorKind.rejected, '远程标签已变化', GitDoing.deleteTag);
    expect(deleteTag.steps, isEmpty);
    expect(deleteTag.hint, contains('刷新标签列表'));
  });

  test('認證失敗：請在伺服器上設定憑據，不提供輸入密碼', () {
    final advice = adviceFor(GitErrorKind.auth, 'x', GitDoing.push);
    expect(advice.hint, contains('请在服务器上配置 git 凭据'));
    expect(advice.steps, [NextStep.retry]);
  });

  test('衝突：去「改动」解決；標記為已解決時檔案裡還有標記就再確認一次', () {
    expect(adviceFor(GitErrorKind.conflict, 'x', GitDoing.merge).steps, [NextStep.resolve]);
    expect(adviceFor(GitErrorKind.conflict, 'x', GitDoing.resolve).steps, [NextStep.forceResolve]);
  });

  test('沒有上游：推送並設定上游', () {
    expect(adviceFor(GitErrorKind.noUpstream, 'x', GitDoing.pull).steps, [NextStep.push]);
  });

  test('危險的下一步（強制推送、強制刪除、仍然標記為已解決）是說明下面的小字連結，名稱帶「…」，點了先確認', () {
    expect(riskySteps, {NextStep.forceDelete, NextStep.forcePush, NextStep.forceResolve});
    for (final step in riskySteps) {
      expect(stepLabel[step], endsWith('…'));
    }
    expect(riskySteps.contains(NextStep.pull), isFalse);
  });

  test('強制刪除與標記為已解決的確認：寫明是哪個分支、哪個文件，會丟掉什麼', () {
    expect(forceStepText(NextStep.forceDelete, name: 'feat/x'), (
      confirm: '强制删除 feat/x？只在这个分支上的提交将丢失，无法恢复。',
      action: '强制删除',
    ));
    expect(
      forceStepText(NextStep.forceResolve, path: 'src/app.ts').confirm,
      '将 app.ts 标记为已解决？文件中仍有 <<<<<<< 冲突标记，会按原样加入暂存区。',
    );
  });

  test('網路問題只在連遠端的操作給重試', () {
    expect(adviceFor(GitErrorKind.network, 'x', GitDoing.fetch).steps, [NextStep.retry]);
    final other = adviceFor(GitErrorKind.other, '奇怪的错误', GitDoing.merge);
    // record 裡的清單只比是不是同一個物件：拆開比。
    expect((other.title, other.hint), ('奇怪的错误', null));
    expect(other.steps, isEmpty);
  });

  test('後端送的錯誤類型（not_merged 這類）換成 Dart 的名稱，認不得的是 other', () {
    expect(GitErrorKind.parse('not_merged'), GitErrorKind.notMerged);
    expect(GitErrorKind.parse('checked_out'), GitErrorKind.checkedOut);
    expect(GitErrorKind.parse('somethingNew'), GitErrorKind.other);
  });
}
