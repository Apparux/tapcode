// GitHub Issues 資料模型、Worktree 名稱生成與新會話提示詞整理（供 `github_issues_sheet.dart`、`new_draft.dart` 與
// `new_session.dart` 共用）。
import 'package:flutter/foundation.dart';

import '../api/models.dart' show Json;
import 'worktree.dart' show worktreeNameProblem;

@immutable
class GitHubIssueLabel {
  const GitHubIssueLabel({required this.name, this.color = ''});

  factory GitHubIssueLabel.fromJson(Json json) =>
      GitHubIssueLabel(name: (json['name'] as String? ?? '').trim(), color: (json['color'] as String? ?? '').trim());

  final String name;
  final String color;
}

@immutable
class GitHubIssue {
  const GitHubIssue({
    required this.number,
    required this.title,
    this.body = '',
    this.url = '',
    this.state = 'open',
    this.labels = const [],
    this.author = '',
    this.updatedAt = '',
  });

  factory GitHubIssue.fromJson(Json json) => GitHubIssue(
    number: (json['number'] as num?)?.toInt() ?? 0,
    title: json['title'] as String? ?? '',
    body: json['body'] as String? ?? '',
    url: json['url'] as String? ?? '',
    state: (json['state'] as String? ?? 'open').toLowerCase(),
    labels: [
      for (final raw in json['labels'] as List? ?? const [])
        if (raw is Map) GitHubIssueLabel.fromJson(raw.cast<String, dynamic>()),
    ],
    author: json['author'] as String? ?? '',
    updatedAt: json['updatedAt'] as String? ?? '',
  );

  final int number;
  final String title;
  final String body;
  final String url;
  final String state;
  final List<GitHubIssueLabel> labels;
  final String author;
  final String updatedAt;
}

@immutable
class GitHubIssuesResponse {
  const GitHubIssuesResponse({required this.available, this.reason, this.issues = const []});

  factory GitHubIssuesResponse.fromJson(Json json) => GitHubIssuesResponse(
    available: json['available'] == true,
    reason: json['reason'] is String ? json['reason'] as String : null,
    issues: [
      for (final item in json['issues'] as List? ?? const [])
        if (item is Map) GitHubIssue.fromJson(item.cast<String, dynamic>()),
    ],
  );

  final bool available;
  final String? reason;
  final List<GitHubIssue> issues;
}

final _asciiWords = RegExp(r'[a-z0-9]+');

/// 從 Issue 編號與標題生成合法的 Worktree 名稱（預設上限 32 字元，相容多方案附加 `-a`/`-b`/`-c`）：
/// 標題含英文詞時提取前幾個詞（例如 `issue-42-fix-login`），純中文或無可用詞時退回 `issue-42`。
String issueWorktreeSlug(int number, String title, {int maxLength = 32}) {
  final fallback = 'issue-$number';
  if (fallback.length >= maxLength) return fallback;
  final words = [
    for (final match in _asciiWords.allMatches(title.toLowerCase()))
      if (match.group(0) case final word? when word.isNotEmpty) word,
  ];
  if (words.isEmpty) return fallback;
  var slug = fallback;
  var added = 0;
  for (final word in words) {
    if (added >= 4) break;
    if (word == '$number' && added == 0) continue;
    if (slug.length + 1 + word.length > maxLength) break;
    slug = '$slug-$word';
    added++;
  }
  return worktreeNameProblem(slug) == null ? slug : fallback;
}

/// 整理選中 Issue 後填入新會話輸入框的提示詞（正文最多保留 [maxBodyChars] 個字元，空白時省略正文段落）。
String formatIssueSessionPrompt(GitHubIssue issue, {int maxBodyChars = 4000}) {
  final head = StringBuffer()..writeln('请处理 GitHub Issue #${issue.number}：${issue.title.trim()}');
  if (issue.url.trim().isNotEmpty) {
    head.write('链接：${issue.url.trim()}');
  }
  final trimmedBody = issue.body.trim();
  if (trimmedBody.isEmpty) return head.toString().trimRight();
  final runes = trimmedBody.runes.toList();
  final capped = runes.length <= maxBodyChars
      ? trimmedBody
      : '${String.fromCharCodes(runes.take(maxBodyChars)).trimRight()}\n…（内容已截断）';
  return '${head.toString().trimRight()}\n\n$capped';
}

/// 將 Issue 提示詞寫入現有草稿：若草稿為空或等於上一次未修改的 Issue 模板則直接替換，否則換行附加在末尾。
String applyIssuePromptToDraft(String currentDraft, String nextPrompt, {String? previousIssuePrompt}) {
  if (currentDraft.trim().isEmpty) return nextPrompt;
  if (previousIssuePrompt != null && previousIssuePrompt.isNotEmpty) {
    if (currentDraft == previousIssuePrompt) return nextPrompt;
    final suffix = '\n\n$previousIssuePrompt';
    if (currentDraft.endsWith(suffix)) {
      return '${currentDraft.substring(0, currentDraft.length - suffix.length)}\n\n$nextPrompt';
    }
    final singleSuffix = '\n$previousIssuePrompt';
    if (currentDraft.endsWith(singleSuffix)) {
      return '${currentDraft.substring(0, currentDraft.length - singleSuffix.length)}\n$nextPrompt';
    }
  }
  return '${currentDraft.trimRight()}\n\n$nextPrompt';
}
