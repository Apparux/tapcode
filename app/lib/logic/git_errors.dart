// git 操作失敗時的文案與下一步（參考 IntelliJ 的通知：說清楚原因，附上能直接按的動作）。對應 web/src/gitErrors.ts；
// 測試在 test/logic/git_errors_test.dart（搬自 gitErrors.test.ts）。
import 'git.dart' show GitErrorKind;

/// 出錯時可以接著做的事（介面上變成按鈕）。名稱照網頁端（`force-delete` 寫成 forceDelete）。
enum NextStep { retry, forceDelete, autostash, commit, pull, forcePush, push, fetch, resolve, forceResolve }

/// 正在做什麼操作：同一類錯誤在不同操作裡的下一步不同。
enum GitDoing {
  checkout,
  create,
  merge,
  rebase,
  pull,
  push,
  forcePush,
  delete,
  fetch,
  update,
  commit,
  discard,
  resolve,
  continue_,
  abort,
  stash,
  unstash,
  cherryPick,
  revert,
  reset,
  tag,
  pushTag,
  deleteTag,
  detach,
}

typedef Advice = ({String title, String? hint, List<NextStep> steps});

/// 可以「贮藏後再試」的操作。
const _stashable = {GitDoing.checkout, GitDoing.merge, GitDoing.rebase, GitDoing.pull, GitDoing.detach};

/// 連遠端的操作：網路與認證失敗時給「重试」。
const _remote = {
  GitDoing.pull,
  GitDoing.push,
  GitDoing.forcePush,
  GitDoing.fetch,
  GitDoing.update,
  GitDoing.delete,
  GitDoing.pushTag,
  GitDoing.deleteTag,
};

const stepLabel = {
  NextStep.retry: '重试',
  NextStep.forceDelete: '强制删除…',
  NextStep.autostash: '贮藏改动后继续',
  NextStep.commit: '去提交',
  NextStep.pull: '拉取',
  NextStep.forcePush: '强制推送…',
  NextStep.push: '推送并设置上游',
  NextStep.fetch: '获取',
  NextStep.resolve: '去解决冲突',
  NextStep.forceResolve: '仍然标记为已解决…',
};

/// 危險的下一步：錯誤說明下面一行小字的連結（不是按鈕），點了先確認。
const riskySteps = {NextStep.forcePush, NextStep.forceDelete, NextStep.forceResolve};

/// 「强制删除…」「仍然标记为已解决…」先確認的那一句（[name] 是失敗的那個操作的分支名稱，[path] 是檔案路徑）。
({String confirm, String action}) forceStepText(NextStep next, {String? name, String? path}) {
  if (next == NextStep.forceDelete) {
    return (confirm: '强制删除 ${name ?? '这个分支'}？只在这个分支上的提交将丢失，无法恢复。', action: '强制删除');
  }
  final file = path == null ? '这个文件' : path.substring(path.lastIndexOf('/') + 1);
  return (confirm: '将 $file 标记为已解决？文件中仍有 <<<<<<< 冲突标记，会按原样加入暂存区。', action: '标记为已解决');
}

/// 依錯誤類型與正在做的操作給文案與下一步。
Advice adviceFor(GitErrorKind kind, String message, GitDoing doing) {
  final title = message;
  switch (kind) {
    case GitErrorKind.auth:
      return (
        title: '远程仓库认证失败',
        hint: '请在服务器上配置 git 凭据：ssh key，或用 gh auth login 设置凭据助手。Tap-Code 不保存密码或 token。',
        steps: [NextStep.retry],
      );
    case GitErrorKind.network:
      return (
        title: '连不上远程仓库',
        hint: '检查执行机器的网络，或稍后重试。',
        steps: _remote.contains(doing) ? [NextStep.retry] : <NextStep>[],
      );
    case GitErrorKind.locked:
      return (title: title, hint: '等 CLI 的 git 命令跑完再试一次。', steps: [NextStep.retry]);
    case GitErrorKind.timeout:
      return (title: title, hint: '可能是仓库很大或网络很慢。', steps: [NextStep.retry]);
    case GitErrorKind.conflict:
      if (doing == GitDoing.resolve) {
        return (title: title, hint: '文件里还有 <<<<<<< 冲突标记。确定已经改好了吗？', steps: [NextStep.forceResolve]);
      }
      if (doing == GitDoing.continue_) {
        return (title: title, hint: '先把冲突文件逐个解决或采用某一边的版本。', steps: [NextStep.resolve]);
      }
      return (title: title, hint: '冲突文件排在「改动」最上面：逐个解决或采用某一边的版本，再点「继续」；也可以中止。', steps: [NextStep.resolve]);
    case GitErrorKind.notMerged:
      return (
        title: title,
        hint: '强制删除会丢掉只在这个分支上的提交。',
        steps: doing == GitDoing.delete ? [NextStep.forceDelete] : <NextStep>[],
      );
    case GitErrorKind.dirty:
      return (
        title: title,
        hint: _stashable.contains(doing) ? '可以先贮藏改动，做完再自动恢复；或者先提交。' : '先提交或贮藏这些改动。',
        steps: _stashable.contains(doing) ? [NextStep.autostash, NextStep.commit] : [NextStep.commit],
      );
    case GitErrorKind.noUpstream:
      return (title: title, hint: '这个分支还没推送过：推送时会把远程的同名分支设成上游。', steps: [NextStep.push]);
    case GitErrorKind.rejected:
      if (doing == GitDoing.push) {
        return (title: title, hint: '先拉取远程的提交再推送；只有确定要覆盖远程时才强制推送。', steps: [NextStep.pull, NextStep.forcePush]);
      }
      if (doing == GitDoing.forcePush) {
        return (title: title, hint: '先获取，看看远程多了什么再决定。', steps: [NextStep.fetch]);
      }
      if (doing == GitDoing.update) {
        return (title: title, hint: '切换到这个分支后拉取，再选择合并或变基。', steps: <NextStep>[]);
      }
      if (doing == GitDoing.pushTag) {
        return (title: title, hint: '远程已存在同名标签且指向不同提交，不支持强制覆盖。', steps: <NextStep>[]);
      }
      if (doing == GitDoing.deleteTag) {
        return (title: title, hint: '远程标签已发生变化，请刷新标签列表后重新确认。', steps: <NextStep>[]);
      }
      return (title: title, hint: null, steps: <NextStep>[]);
    case GitErrorKind.identity:
      return (
        title: '还没有设置提交者',
        hint: '在服务器上运行 git config --global user.name "你的名字" 和 git config --global user.email "你的邮箱"。',
        steps: <NextStep>[],
      );
    case GitErrorKind.checkedOut:
      return (title: title, hint: '先在那个工作树里切到别的分支。', steps: <NextStep>[]);
    default:
      return (title: title, hint: null, steps: <NextStep>[]);
  }
}
