// 多 Agent 團隊協作介面整合測試（新建團隊面板、團隊群聊主頁、側欄整合與電腦／手機淺深色截圖）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoDatePicker;
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData, Tooltip;
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/events.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/approval_flow.dart' show Decision;
import 'package:tap_code/logic/team.dart';
import 'package:tap_code/pages/session/approval.dart' show ApprovalFields;
import 'package:tap_code/pages/session/composer.dart' show Composer;
import 'package:tap_code/pages/session/files_panel.dart' show clearFileListings;
import 'package:tap_code/pages/session/status_row.dart' show StatusRow;
import 'package:tap_code/pages/sidebar.dart';
import 'package:tap_code/pages/sidebar_rail.dart';
import 'package:tap_code/pages/team/team_inspector.dart' show TeamInspector;
import 'package:tap_code/pages/team/team_create_sheet.dart';
import 'package:tap_code/pages/team/team_approval_card.dart';
import 'package:tap_code/pages/team/team_member_detail.dart';
import 'package:tap_code/pages/team/team_member_options.dart' show clearTeamModelCaches;
import 'package:tap_code/pages/team/team_member_progress.dart' show TeamMemberProgressInline;
import 'package:tap_code/pages/team/team_member_status.dart' show TeamMemberStatusInline;
import 'package:tap_code/pages/team/team_ops.dart' show TeamOps;
import 'package:tap_code/pages/team/team_chat.dart' show teamWorkLogText;
import 'package:tap_code/pages/team/team_page.dart';
import 'package:tap_code/pages/team/team_tap.dart' show TeamTap;
import 'package:tap_code/pages/team/team_role_prompt.dart';
import 'package:tap_code/ui/status_gauges.dart' show ContextPie, QuotaRing;
import 'package:tap_code/plugins/composer_addons.dart' show ComposerAddon, ComposerContext;
import 'package:tap_code/plugins/host.dart' show cpaQuotaPlugin;
import 'package:tap_code/plugins/lang_convert/composer_addon.dart' show LangConvertAddon;
import 'package:tap_code/plugins/lang_convert/load.dart' show ZhTwLoader;
import 'package:tap_code/plugins/lang_convert/sync.dart' show zhSessionOverrides;
import 'package:tap_code/state/prefs.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/session_requests.dart';
import 'package:tap_code/state/teams.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';
import 'package:tap_code/ui/agent_pages.dart' show SettingSwitch;
import 'package:tap_code/ui/controls.dart' show TapButton;
import 'package:tap_code/ui/jump_button.dart' show JumpButton;
import 'package:tap_code/ui/markdown.dart' show MarkdownView;
import 'package:tap_code/ui/markdown_plugins.dart' show MarkdownPlugins, markdownPlugins;
import 'package:tap_code/ui/ui_scale.dart' show UiScale;
import 'package:tap_code/ui/view_prefs.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

class _TeamApi extends Api {
  _TeamApi() : super('http://fake', 'token');

  final requests = <(String method, String path, Object? body)>[];

  Map<String, Object?> get detailJson => _detail;
  set detailJson(Map<String, Object?> value) => _detail = _counted(value);
  late Map<String, Object?> _detail = _counted(_initialDetail());

  /// 任務數跟後端一樣照任務算（不含已取消）：頁面一律取 `stats`，不數手上的任務。
  static Map<String, Object?> _counted(Map<String, Object?> detail) {
    final tasks = (detail['tasks'] as List? ?? const []).cast<Map>().where((task) => task['status'] != 'cancelled');
    return {
      ...detail,
      'stats': {
        ...?(detail['stats'] as Map?)?.cast<String, Object?>(),
        'totalTasks': tasks.length,
        'doneTasks': tasks.where((task) => task['status'] == 'done').length,
      },
    };
  }

  /// 照後端的規則回時間線（server/src/teams.rs 的 `load_event_page`）：一頁最多 200 筆；沒帶參數是最新的一頁，
  /// `beforeSeq` 往前翻、`afterSeq` 往後讀，`hasOlder`、`hasMore` 說這一頁之外還有沒有。
  static const pageSize = teamEventPage;

  /// 設定後團隊詳情的讀取先等著（測試讀取中收到推送）。
  Completer<void>? gate;

  /// 送訊息時回錯（測試送出失敗時放回原文）。
  bool failMessages = false;

  /// 審批時回 409（測試別處處理過的審批）。
  bool approvalHandledElsewhere = false;

  /// 設定後這些路徑（方法 路徑）回這個錯（測試各動作失敗）。
  final failures = <String, Object>{};

  /// 設定後這些路徑（方法 路徑）的回應先等著（測試防連點、忙碌時轉圈）。
  final holds = <String, Completer<void>>{};

  /// 歸檔時回的結束會話、清理 worktree 的結果（`PATCH` 的 `archive`）；沒設時照舊的後端不帶。
  Map<String, Object?>? archiveJson;

  /// `GET /teams/team_1/verify` 回的驗證項目與工作；要求驗證時把新的工作接在後面。
  Map<String, Object?> verifyJson = {'verify': const <Object>[], 'jobs': const <Object>[]};

  /// 收到的驗證要求（`POST /teams/team_1/verify` 的內容）。
  final verifyRequests = <Map<String, Object?>>[];

  /// 驗證日誌（工作 ID → 純文字，`/verify/{job}/log` 回的）。
  final verifyLogs = <String, String>{};

  /// 語言轉換插件設定（測試 `LangConvertAddon` 時可覆寫）。
  Map<String, Object?>? langConvertSettings;

  /// 成員評價歷史（sessionId → 評價清單）。
  final memberReviews = <String, List<Map<String, Object?>>>{};

  /// 已在等待評價中的成員會話 ID（測試去重回饋用）。
  final pendingReviewIds = <String>{};

  /// 專案目錄的 git 狀態、檔案清單與分支選單資料（測試團隊頁狀態列時可覆寫）。
  Map<String, Object?>? projectGitJson;
  Map<String, Object?>? projectFilesJson;
  Map<String, Object?>? gitBranchesJson;

  int get lastSeq => detailJson['lastSeq']! as int;

  List<Map<String, Object?>> get allEvents =>
      [for (final raw in detailJson['events']! as List) (raw as Map).cast<String, Object?>()]
        ..sort((a, b) => (a['seq']! as int).compareTo(b['seq']! as int));

  /// 追加一筆事件（序號接在最後），跟後端的 `append_event` 一樣。
  void append(Map<String, Object?> event) {
    final seq = lastSeq + 1;
    detailJson = {
      ...detailJson,
      'lastSeq': seq,
      'events': [
        ...allEvents,
        {'teamId': 'team_1', 'createdAt': testNow, ...event, 'seq': seq},
      ],
    };
  }

  Map<String, Object?> _detailPage(String path) {
    final query = Uri.parse(path).queryParameters;
    final after = int.tryParse(query['afterSeq'] ?? '') ?? 0;
    final before = int.tryParse(query['beforeSeq'] ?? '');
    final events = allEvents;
    if (after > 0) {
      final newer = [
        for (final event in events)
          if ((event['seq']! as int) > after) event,
      ];
      return {
        ...detailJson,
        'events': newer.take(pageSize).toList(),
        'hasOlder': false,
        'hasMore': newer.length > pageSize,
      };
    }
    final pool = [
      for (final event in events)
        if (before == null || (event['seq']! as int) < before) event,
    ];
    final start = pool.length > pageSize ? pool.length - pageSize : 0;
    return {...detailJson, 'events': pool.sublist(start), 'hasOlder': start > 0, 'hasMore': false};
  }

  static Map<String, Object?> _initialDetail() {
    final now = testNow;
    return {
      'id': 'team_1',
      'name': '登录与设置重构组',
      'projectId': 'p1',
      'autoWorktree': true,
      'idleSleepMinutes': 10,
      'status': 'active',
      'createdAt': now - 3600000,
      'updatedAt': now - 60000,
      'lastSeq': 6,
      'stats': {'totalTasks': 3, 'doneTasks': 1, 'runningMembers': 1, 'waitingApprovals': 1, 'blockedTasks': 1},
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '架构统筹',
          'role': 'leader',
          'useWorktree': false,
          'sortOrder': 0,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          'pendingApprovals': 0,
          'queueLength': 0,
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 1,
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'pendingApprovals': 0,
          'queueLength': 0,
          'branch': 'team/s_be',
          'taskId': 'task_1',
          'taskCode': '#1',
          'taskTitle': '补全 teams REST 接口与增量推送',
        },
        {
          'sessionId': 's_qa',
          'displayName': '审查验证',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 2,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'blocked',
          'pendingApprovals': 1,
          'queueLength': 0,
          'branch': 'team/s_qa',
          'taskId': 'task_3',
          'taskCode': '#3',
          'taskTitle': '回归登录集成测试与权限校验',
        },
      ],
      'tasks': [
        {
          'id': 'task_1',
          'teamId': 'team_1',
          'code': '#1',
          'title': '补全 teams REST 接口与增量推送',
          'assigneeSessionId': 's_be',
          'status': 'running',
          'summary': '已完成建表与事件广播，正在补充单测',
          'createdAt': now - 1800000,
          'updatedAt': now - 120000,
        },
        {
          'id': 'task_2',
          'teamId': 'team_1',
          'code': '#2',
          'title': '梳理前端团队数据模型与筛选函数',
          'assigneeSessionId': 's_lead',
          'status': 'done',
          'summary': '已合入主分支',
          'createdAt': now - 2400000,
          'updatedAt': now - 900000,
        },
        {
          'id': 'task_3',
          'teamId': 'team_1',
          'code': '#3',
          'title': '回归登录集成测试与权限校验',
          'assigneeSessionId': 's_qa',
          'status': 'blocked',
          'summary': '测试环境缺少 mock token，等待处理',
          'createdAt': now - 1200000,
          'updatedAt': now - 60000,
        },
      ],
      'events': [
        {
          'seq': 1,
          'teamId': 'team_1',
          'kind': 'system',
          'createdAt': now - 3500000,
          'payload': {'text': '已创建团队「登录与设置重构组」，共 3 名成员（自动启用 worktree 隔离）'},
        },
        {
          'seq': 2,
          'teamId': 'team_1',
          'kind': 'user_msg',
          'createdAt': now - 2500000,
          'payload': {'targetName': '架构统筹', 'text': '请先拆分团队后端接口与 Flutter 页面任务，各自并行推进并做好测试验证。'},
        },
        {
          'seq': 3,
          'teamId': 'team_1',
          'sessionId': 's_lead',
          'kind': 'dispatch',
          'createdAt': now - 2000000,
          'payload': {
            'text': '已将需求拆分为 3 项子任务并派发至成员独立 worktree：',
            'assignments': [
              {'code': '#1', 'title': '补全 teams REST 接口与增量推送', 'sessionId': 's_be'},
              {'code': '#3', 'title': '回归登录集成测试与权限校验', 'sessionId': 's_qa'},
            ],
          },
        },
        {
          'seq': 4,
          'teamId': 'team_1',
          'sessionId': 's_be',
          'kind': 'agent_update',
          'taskId': 'task_1',
          'createdAt': now - 600000,
          'payload': {
            'taskCode': '#1',
            'taskTitle': '补全 teams REST 接口与增量推送',
            'text': '已完成 SQLite 四张表与增量 afterSeq 事件查询，正在验证并发写入锁。',
          },
        },
        {
          'seq': 5,
          'teamId': 'team_1',
          'sessionId': 's_be',
          'kind': 'approval',
          'taskId': 'task_1',
          'createdAt': now - 90000,
          'payload': {
            'approvalId': 'ap_101',
            'tool': 'Bash',
            'summary': 'cargo test --lib teams::tests',
            'detail': 'CARGO_TARGET_DIR=/tmp/t cargo test --lib teams::tests',
            'sessionRule': 'Bash(cargo test:*)',
            'taskCode': '#1',
            'taskTitle': '补全 teams REST 接口与增量推送',
            'text': '请求批准 Bash：cargo test --lib teams::tests',
            'resolved': false,
          },
        },
        {
          'seq': 6,
          'teamId': 'team_1',
          'sessionId': 's_qa',
          'kind': 'task_blocked',
          'taskId': 'task_3',
          'createdAt': now - 60000,
          'payload': {'taskCode': '#3', 'taskTitle': '回归登录集成测试与权限校验', 'text': '集成测试在验证会话鉴权时受阻，需要重试或转派给其他成员处理。'},
        },
      ],
    };
  }

  Map<String, Object?> changesJson = {
    'teamId': 'team_1',
    'branches': [
      {
        'sessionId': 's_be',
        'displayName': '后端开发',
        'agent': 'codex',
        'branch': 'tap/team-1-be',
        'base': 'main',
        'ahead': 3,
        'dirtyCount': 0,
        'merged': false,
        'files': ['server/src/teams.rs', 'shared/protocol.json'],
      },
      {
        'sessionId': 's_qa',
        'displayName': '审查验证',
        'agent': 'claude',
        'branch': 'tap/team-1-qa',
        'base': 'main',
        'ahead': 1,
        'dirtyCount': 1,
        'merged': false,
        'files': ['app/test/team_page_test.dart', 'shared/protocol.json'],
      },
    ],
    'conflicts': [
      {
        'file': 'shared/protocol.json',
        'members': [
          {'sessionId': 's_be', 'displayName': '后端开发', 'branch': 'tap/team-1-be'},
          {'sessionId': 's_qa', 'displayName': '审查验证', 'branch': 'tap/team-1-qa'},
        ],
      },
    ],
  };

  Object? _reply(String method, String path, Object? body) {
    if (failures['$method $path'] case final failure?) throw failure;
    if (method == 'GET' && path == '/plugins') {
      return {
        'plugins': [
          {
            'manifest': {'id': 'lang-convert'},
            'installed': true,
            'enabled': true,
          },
        ],
      };
    }
    if (method == 'GET' && path == '/plugins/lang-convert/settings') {
      return {'settings': langConvertSettings};
    }
    if (method == 'GET' && path == '/agents/claude/models') {
      return {
        'models': [
          {'id': 'default', 'name': '默认模型', 'description': '照 Claude Code 的设置'},
          {
            'id': 'opus',
            'name': 'Opus',
            'description': 'Opus 5.5 · 复杂推理',
            'speeds': [
              {'id': 'fast', 'description': '2.5x speed'},
            ],
          },
          {'id': 'sonnet', 'name': 'Sonnet', 'description': 'Sonnet 5.5 · 日常编码'},
        ],
      };
    }
    if (method == 'GET' && path == '/agents/codex/models') {
      return {
        'models': [
          {
            'id': 'gpt-5.4',
            'name': 'GPT-5.4',
            'description': '最新推理模型',
            'defaultEffort': 'medium',
            'efforts': [
              {'id': 'low'},
              {'id': 'medium'},
              {'id': 'high'},
            ],
          },
        ],
      };
    }
    final vacationPath = RegExp(r'^/teams/team_1/members/([^/]+)/vacation$').firstMatch(path);
    if (vacationPath != null && (method == 'POST' || method == 'DELETE')) {
      final sid = Uri.decodeComponent(vacationPath.group(1)!);
      final map = body is Map ? body.cast<String, Object?>() : const <String, Object?>{};
      final members = [
        for (final raw in detailJson['members']! as List)
          if ((raw as Map)['sessionId'] == sid)
            {
              ...raw.cast<String, Object?>(),
              'vacation': method == 'DELETE' ? null : {'since': debugVacationNowMs ?? testNow, 'until': map['until']},
            }
          else
            raw,
      ];
      detailJson = {...detailJson, 'members': members, 'updatedAt': (detailJson['updatedAt']! as int) + 1};
      return detailJson;
    }
    if (method == 'GET' && path.startsWith('/teams/team_1/reviews')) {
      final memberId = Uri.parse(path).queryParameters['member'];
      final list = memberId == null
          ? [for (final items in memberReviews.values) ...items]
          : (memberReviews[memberId] ?? const <Map<String, Object?>>[]);
      return {'reviews': list};
    }
    if (method == 'POST' && path == '/teams/team_1/reviews/request') {
      final map = body is Map ? body.cast<String, Object?>() : const <String, Object?>{};
      final requestedIds = map['members'] is List ? (map['members']! as List).cast<String>() : null;
      final targets = [
        for (final raw in detailJson['members']! as List)
          if ((raw as Map)['role'] != 'leader' && (requestedIds == null || requestedIds.contains(raw['sessionId'])))
            raw['sessionId'] as String,
      ];
      final requested = <String>[];
      final pending = <String>[];
      for (final sid in targets) {
        if (pendingReviewIds.contains(sid)) {
          pending.add(sid);
        } else {
          requested.add(sid);
          pendingReviewIds.add(sid);
        }
      }
      final requestId = requested.isEmpty ? null : 'req_${lastSeq + 1}';
      if (requested.isNotEmpty) {
        append({
          'kind': 'system',
          'sessionId': 's_lead',
          'payload': {'text': '已请求统筹评价成员', 'reviewRequestId': requestId, 'members': requested},
        });
      }
      return {'requestId': requestId, 'requestedMembers': requested, 'pendingMembers': pending};
    }
    if (method == 'GET' && path == '/teams/team_1/changes') {
      return changesJson;
    }
    if (method == 'GET' && path == '/projects/p1/git' && projectGitJson != null) {
      return projectGitJson!;
    }
    if (method == 'GET' && path.startsWith('/projects/p1/files') && projectFilesJson != null) {
      return projectFilesJson!;
    }
    if (method == 'GET' && path.endsWith('/git/branches') && gitBranchesJson != null) {
      return gitBranchesJson!;
    }
    if (method == 'POST' && path == '/teams/team_1/merge') {
      return {
        'results': [
          {
            'sessionId': 's_be',
            'displayName': '后端开发',
            'branch': 'tap/team-1-be',
            'ok': true,
            'commit': '9a8b7c6',
            'commits': 3,
          },
          {
            'sessionId': 's_qa',
            'displayName': '审查验证',
            'branch': 'tap/team-1-qa',
            'ok': true,
            'commit': '1f2e3d4',
            'commits': 1,
          },
        ],
      };
    }
    final approvalPath = RegExp(r'^/sessions/([^/]+)/approvals/([^/]+)$').firstMatch(path);
    if (method == 'POST' && approvalPath != null) {
      if (approvalHandledElsewhere) {
        throw const ApiError('这个请求已经处理过了（可能已在终端里选择）', 409);
      }
      final approvalId = approvalPath.group(2);
      final sessionId = approvalPath.group(1);
      final map = (body as Map).cast<String, Object?>();
      final events = List<Map<String, Object?>>.from(detailJson['events']! as List);
      for (var i = 0; i < events.length; i++) {
        final ev = Map<String, Object?>.from(events[i]);
        final payload = Map<String, Object?>.from((ev['payload']! as Map).cast<String, Object?>());
        if (payload['approvalId'] == approvalId) {
          payload['resolved'] = true;
          payload['decision'] = map['decision'];
          if (map['message'] != null) payload['decisionMessage'] = map['message'];
          ev['payload'] = payload;
          events[i] = ev;
        }
      }
      detailJson = {...detailJson, 'events': events};
      // 後端在 hook 收尾時另追加一筆帶 approvalId 的事件（只做增量讀取的裝置靠它把卡片標成已處理）。
      append({
        'kind': 'system',
        'sessionId': sessionId,
        'payload': {
          'text': map['message'] != null ? '已拒绝权限请求并附上说明，成员将按说明继续处理' : '已处理权限请求',
          'approvalId': approvalId,
          'decision': map['decision'],
          'decisionMessage': ?map['message'],
        },
      });
      return {'ok': true};
    }
    if (method == 'POST' && RegExp(r'^/teams/team_1/members/[^/]+/interrupt$').hasMatch(path)) {
      return {'sent': true};
    }
    if (method == 'POST' && path.startsWith('/teams/team_1/tasks/') && path.endsWith('/reassign')) {
      return {'id': path.split('/')[4], 'status': 'running'};
    }
    if (method == 'POST' && path == '/teams/team_1/tasks/task_1/stop') {
      return {'id': 'task_1', 'status': 'blocked'};
    }
    // 驗證佇列：項目與最近的工作、要求驗證。
    if (method == 'GET' && path == '/teams/team_1/verify') {
      return verifyJson;
    }
    if (method == 'POST' && path == '/teams/team_1/verify') {
      final map = (body as Map).cast<String, Object?>();
      final job = {
        'jobId': 'job-new-${verifyRequests.length}',
        'name': map['name'],
        'group': 'build',
        'status': 'queued',
        'requesters': [?map['sessionId']],
        'queuedAt': testNow,
        'durationMs': 0,
        'tail': '',
      };
      verifyRequests.add(map);
      verifyJson = {
        ...verifyJson,
        'jobs': [...(verifyJson['jobs']! as List), job],
      };
      return {'ok': true, 'job': job, 'cached': false, 'position': 1, 'text': '已加入队列，第 1 位'};
    }
    // 修改成員的角色說明或名稱：只改帶了的那一欄，回更新後的摘要。
    final memberPath = RegExp(r'^/teams/team_1/members/([^/]+)$').firstMatch(path);
    if (method == 'PATCH' && memberPath != null) {
      final sid = Uri.decodeComponent(memberPath.group(1)!);
      final fields = body as Map;
      final text = (fields['rolePrompt'] as String?)?.trim();
      final name = (fields['displayName'] as String?)?.trim();
      detailJson = {
        ...detailJson,
        'revision': (detailJson['revision'] as int? ?? 0) + 1,
        'members': [
          for (final raw in detailJson['members']! as List)
            if ((raw as Map)['sessionId'] == sid)
              {
                ...raw.cast<String, Object?>(),
                if (text != null) 'rolePrompt': text.isEmpty ? null : text,
                'displayName': ?name,
              }
            else
              raw,
        ],
      };
      return detailJson;
    }
    if (method == 'GET' && path.startsWith('/teams/team_1')) {
      return _detailPage(path);
    }
    if (method == 'POST' && path == '/teams') {
      final map = (body as Map).cast<String, Object?>();
      final next = _initialDetail();
      next['id'] = 'team_new';
      next['name'] = map['name'] ?? '新团队';
      next['projectId'] = map['projectId'] ?? 'p1';
      return next;
    }
    if (method == 'POST' && path == '/teams/team_1/messages') {
      if (failMessages) {
        throw const ApiError('成员会话未在运行，消息未送达，请先唤醒成员后重试', 400);
      }
      final map = (body as Map).cast<String, Object?>();
      final targetId = map['targetSessionId'] as String?;
      final members = (detailJson['members']! as List).cast<Map>();
      String targetName = '架构统筹';
      if (targetId != null) {
        for (final m in members) {
          if (m['sessionId'] == targetId) {
            targetName = m['displayName'] as String? ?? targetName;
            break;
          }
        }
      }
      append({
        'kind': 'user_msg',
        'sessionId': targetId ?? 's_lead',
        'payload': {'targetName': targetName, 'targetSessionId': ?targetId, 'text': map['text'] ?? ''},
      });
      return {'ok': true, 'targetName': targetName, 'queued': false};
    }
    if (method == 'POST' && path == '/teams/team_1/members') {
      final map = (body as Map).cast<String, Object?>();
      final members = List<Map<String, Object?>>.from(detailJson['members']! as List);
      members.add({
        'sessionId': 'pending:s_extra',
        'displayName': map['displayName'] ?? '新成员',
        'role': 'member',
        'useWorktree': map['useWorktree'] == true,
        'sortOrder': members.length,
        'agent': map['agent'] ?? 'claude',
        'status': 'standby',
        'liveState': 'standby',
        'pendingApprovals': 0,
        'queueLength': 0,
      });
      detailJson = {...detailJson, 'members': members};
      return detailJson;
    }
    if (method == 'POST' && path.startsWith('/teams/team_1/members/') && path.endsWith('/wake')) {
      final segments = path.split('/');
      final oldSid = Uri.decodeComponent(segments[segments.length - 2]);
      final nextSid = oldSid.startsWith('pending:') ? 's_woken_${oldSid.substring(8)}' : '${oldSid}_resumed';
      final members = [
        for (final raw in detailJson['members']! as List)
          if ((raw as Map)['sessionId'] == oldSid)
            {...raw.cast<String, Object?>(), 'sessionId': nextSid, 'status': 'running', 'liveState': 'idle'}
          else
            raw,
      ];
      detailJson = {...detailJson, 'members': members};
      return {'sessionId': nextSid, 'summary': detailJson};
    }
    if (method == 'DELETE' && path.startsWith('/teams/team_1/members/')) {
      final sid = path.split('/').last;
      final members = [
        for (final m in detailJson['members']! as List)
          if ((m as Map)['sessionId'] != sid) m,
      ];
      detailJson = {...detailJson, 'members': members};
      return detailJson;
    }
    if (method == 'POST' && path == '/teams/team_1/tasks/task_3/retry') {
      return {'ok': true};
    }
    // 不再處理：任務標成已取消，時間線多一則 task_cancelled，blockedTasks 與 totalTasks 不算它。
    final cancelPath = RegExp(r'^/teams/team_1/tasks/([^/]+)/cancel$').firstMatch(path);
    if (method == 'POST' && cancelPath != null) {
      final id = cancelPath.group(1)!;
      Map<String, Object?>? cancelled;
      final tasks = [
        for (final raw in detailJson['tasks']! as List)
          if ((raw as Map)['id'] == id) cancelled = {...raw.cast<String, Object?>(), 'status': 'cancelled'} else raw,
      ];
      final code = cancelled?['code'];
      detailJson = {
        ...detailJson,
        'tasks': tasks,
        'stats': {...(detailJson['stats']! as Map).cast<String, Object?>(), 'totalTasks': 2, 'blockedTasks': 0},
      };
      append({
        'kind': 'task_cancelled',
        'sessionId': cancelled?['assigneeSessionId'],
        'taskId': id,
        'payload': {'taskCode': code, 'taskTitle': cancelled?['title'], 'text': '已取消任务 $code，不再处理'},
      });
      return {'task': cancelled};
    }
    if (method == 'PATCH' && path == '/teams/team_1') {
      final map = (body as Map).cast<String, Object?>();
      detailJson = {
        ...detailJson,
        if (map.containsKey('name')) 'name': map['name'],
        if (map.containsKey('status')) 'status': map['status'],
        if (map.containsKey('autoWorktree')) 'autoWorktree': map['autoWorktree'],
        if (map.containsKey('idleSleepMinutes')) 'idleSleepMinutes': map['idleSleepMinutes'],
        if (map.containsKey('notifyLeader')) 'notifyLeader': map['notifyLeader'],
      };
      // 歸檔時後端另帶結束會話、清理 worktree 的結果。
      if (map['archived'] == true && archiveJson != null) return {...detailJson, 'archive': archiveJson};
      return detailJson;
    }
    return <String, Object?>{};
  }

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add(('GET', path, null));
    if (path == '/agents/codex/cpa/quota') {
      return {
        'configured': true,
        'enabled': true,
        'provider': 'codex',
        'summary': {'total': 2, 'available': 2, 'avgRemainingPercent': 37},
        'accounts': [],
      } as T;
    }
    if (holds['GET $path'] case final hold?) await hold.future;
    // 照收到請求那一刻的資料回覆（與後端相同），回應稍後才送達。
    final reply = jsonDecode(jsonEncode(_reply('GET', path, null))) as T;
    if (gate case final waiting? when path.startsWith('/teams/team_1') && !path.contains('/changes')) {
      await waiting.future;
    }
    return reply;
  }

  @override
  Future<Uint8List> bytes(String path) async {
    requests.add(('GET', path, null));
    if (failures['GET $path'] case final failure?) throw failure;
    final log = RegExp(r'^/teams/team_1/verify/([^/]+)/log').firstMatch(path);
    if (log != null) return Uint8List.fromList(utf8.encode(verifyLogs[log.group(1)] ?? ''));
    return Uint8List(0);
  }

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add(('POST', path, body));
    if (holds['POST $path'] case final hold?) await hold.future;
    return jsonDecode(jsonEncode(_reply('POST', path, body))) as T;
  }

  @override
  Future<T> patch<T>(String path, [Object? body, Duration wait = Api.timeout]) async {
    requests.add(('PATCH', path, body));
    if (holds['PATCH $path'] case final hold?) await hold.future;
    return jsonDecode(jsonEncode(_reply('PATCH', path, body))) as T;
  }

  @override
  Future<T> delete<T>(String path, {Duration wait = Api.timeout}) async {
    requests.add(('DELETE', path, null));
    return jsonDecode(jsonEncode(_reply('DELETE', path, null))) as T;
  }
}

/// 什麼都不做的插件：欄位上有插件時 AddonField 改用 LayoutBuilder 排（審批卡不能量它的內在尺寸）。
class _PlainAddon extends ComposerAddon {}

class _FakeSpace extends ServerSpace {
  _FakeSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 'token')) {
    loaded = true;
    link = Link.online;
    projects = const [Project(id: 'p1', name: 'Tap-Code', path: '/srv/Tap-Code')];
    agents = const [
      {'id': 'claude', 'name': 'Claude Code', 'available': true},
      {'id': 'codex', 'name': 'Codex', 'available': true},
      {'id': 'shell', 'name': '终端', 'available': true},
    ];
    sessions = [
      Session.fromJson({
        'id': 's_lead',
        'projectId': 'p1',
        'title': '架构统筹',
        'agent': 'claude',
        'createdAt': testNow - 3600000,
        'status': 'running',
        'cli': {'state': 'idle', 'since': testNow - 120000},
      }),
      Session.fromJson({
        'id': 's_be',
        'projectId': 'p1',
        'title': '后端开发',
        'agent': 'codex',
        'createdAt': testNow - 3500000,
        'status': 'running',
        'cli': {'state': 'running', 'since': testNow - 60000},
      }),
      Session.fromJson({
        'id': 's_qa',
        'projectId': 'p1',
        'title': '审查验证',
        'agent': 'claude',
        'createdAt': testNow - 3400000,
        'status': 'running',
        'cli': {'state': 'idle', 'since': testNow - 60000},
        'approval': {'id': 'ap1', 'tool': 'Bash', 'summary': 'cargo test'},
      }),
    ];
    teams = [TeamSummary.fromJson(_TeamApi._initialDetail())];
  }

  final _TeamApi fake;

  @override
  Api get api => fake;
}

class _FakeWorkspace extends Workspace {
  _FakeWorkspace(this.local) : super(Servers(MemoryStore()));

  final _FakeSpace local;

  @override
  List<ServerSpace> get spaces => [local];
}

Widget _app(Widget child, {required Brightness brightness, required Size size}) {
  return MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: ThemeData(fontFamily: testSans, brightness: brightness),
    builder: (context, inner) => TapThemeScope(
      brightness: brightness,
      child: DefaultTextStyle.merge(
        style: const TextStyle(fontFamily: testSans, decoration: TextDecoration.none),
        child: inner ?? const SizedBox.shrink(),
      ),
    ),
    home: child,
  );
}

void main() {
  /// 檢查器的分頁鍵（任务、成员、验证、分支改动）：照按鈕找，不跟卡片裡同名的字混在一起。
  Finder inspectorTab(String label) => find.widgetWithText(TeamTap, label).last;

  testWidgets('新建团队面板支持切换模板、增删成员并提交 POST /teams', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api);
    TeamDetail? created;

    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () async {
              created = await showCreateTeamSheet(context, space: space, initialProjectId: 'p1');
            },
            child: const Center(child: Text('打开新建团队')),
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );

    await tester.tap(find.text('打开新建团队'));
    await tester.pumpAndSettle();

    expect(find.text('新建团队协作'), findsOneWidget);
    expect(find.text('全栈并行三人组'), findsOneWidget);
    expect(find.text('开发与审查二人组'), findsOneWidget);
    // 本機可用清單僅有 claude / codex（無 agy），預設模板應自動避開不可用 CLI
    expect(find.text('Antigravity'), findsNothing);

    if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/create-sheet-light.png'));
    }

    // 切換編制模板
    await tester.tap(find.text('开发与审查二人组'));
    await tester.pumpAndSettle();
    expect(find.textContaining('成员编制（2 人'), findsOneWidget);

    // 自由新增成員
    await tester.tap(find.text('+ 添加成员'));
    await tester.pumpAndSettle();
    expect(find.textContaining('成员编制（3 人'), findsOneWidget);

    // 調整空閒休眠時長為 30 分钟
    expect(find.text('统筹以外的成员空闲时自动休眠'), findsOneWidget);
    expect(find.textContaining('统筹保持在线不自动休眠'), findsOneWidget);
    await tester.tap(find.text('30 分钟'));
    await tester.pumpAndSettle();

    // 提交建立
    await tester.tap(find.text('创建团队'));
    await tester.pumpAndSettle();

    expect(created, isNotNull);
    expect(created!.summary.id, 'team_new');
    final post = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams').single;
    final body = (post.$3! as Map).cast<String, Object?>();
    expect(body['projectId'], 'p1');
    expect(body['idleSleepMinutes'], 30);
    expect((body['members'] as List).length, 3);
    expect(tester.takeException(), isNull);
  });

  testWidgets('团队群聊主页支持动态筛选、失败重试、@补全发送、检查器与归档', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api);
    final openedSessions = <String>[];
    var archived = false;

    await tester.pumpWidget(
      _app(
        TeamScreen(
          plugins: const [],
          teamId: 'team_1',
          space: space,
          onOpenSession: openedSessions.add,
          onArchived: () => archived = true,
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('登录与设置重构组'), findsOneWidget);
    expect(find.text('待处理 (2)'), findsOneWidget);
    expect(find.textContaining('已完成 SQLite 四张表', findRichText: true), findsOneWidget);
    // 已移除大顆的「@ 成员」按鈕與「默认发给统筹拆分任务…」說明。
    expect(find.text('@ 成员'), findsNothing);
    expect(find.textContaining('默认发给统筹拆分任务'), findsNothing);
    expect(find.byType(Composer), findsOneWidget);

    // 篩選「待处理」：過濾掉一般進度，保留就地審批與受阻卡片
    await tester.tap(find.text('待处理 (2)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已完成 SQLite 四张表', findRichText: true), findsNothing);
    expect(find.text('允许'), findsOneWidget);
    expect(find.text('本会话都允许'), findsOneWidget);
    expect(find.text('重试此任务'), findsOneWidget);

    // 在群聊內直接批准成員的 Bash 權限請求
    await tester.tap(find.text('允许'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/sessions/s_be/approvals/ap_101'), isTrue);

    // 點擊重試任務
    await tester.tap(find.text('重试此任务'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/tasks/task_3/retry'), isTrue);

    // 切回全部並驗證審批卡已收斂為「已允许此操作」，點擊進入原生會話
    await tester.tap(find.text('全部动态'));
    await tester.pumpAndSettle();
    expect(find.text('已允许此操作'), findsOneWidget);
    await tester.tap(find.text('进入会话').first);
    await tester.pumpAndSettle();
    expect(openedSessions, isNotEmpty);

    // 直接輸入 @ 觸發 Composer 浮出成員清單，點選成員後送出訊息
    await tester.tap(find.byType(EditableText));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '@');
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('后端开发').last);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '@后端开发 ');
    await tester.enterText(find.byType(EditableText), '@后端开发 请先补齐并发单测');
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();

    final msgReq = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/messages').single;
    final msgBody = (msgReq.$3! as Map).cast<String, Object?>();
    expect(msgBody['text'], '@后端开发 请先补齐并发单测');
    expect(msgBody['targetSessionId'], 's_be');

    // 打開右側檢查器並切換「分支改动」檢查衝突預檢與批量合併
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    // 任務與成員分開：預設在「任务」分頁，成員在「成员」分頁。
    expect(find.text('当前任务 (1/3)'), findsOneWidget);
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    expect(find.text('群成员 (3)'), findsOneWidget);
    await tester.tap(find.text('分支改动'));
    await tester.pumpAndSettle();
    expect(find.text('发现 1 个文件存在交叉修改'), findsOneWidget);
    expect(find.textContaining('shared/protocol.json'), findsWidgets);
    await tester.tap(find.text('按顺序全部合并 (2)'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/merge'), isTrue);

    // 打開團隊設定並歸檔（含清理已合併 worktree）
    await tester.tap(find.bySemanticsLabel('团队设置'));
    await tester.pumpAndSettle();
    expect(find.text('团队设置与归档'), findsOneWidget);
    expect(find.text('自动清理已合并的 worktree 分支'), findsOneWidget);
    if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/manage-sheet-light.png'));
    }
    await tester.tap(find.text('仅归档团队'));
    await tester.pumpAndSettle();
    expect(archived, isTrue);
    final patchReq = api.requests.where((r) => r.$1 == 'PATCH' && r.$2 == '/teams/team_1').single;
    expect((patchReq.$3! as Map)['cleanupMergedWorktrees'], isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('审批卡片支持拒绝并说明与运行中任务停止', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api);

    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 執行中任務卡片提供「停止」控制
    await tester.tap(find.text('停止').first);
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/tasks/task_1/stop'), isTrue);

    // 切到「待处理」展開「拒绝并说明」行內輸入框送出修改指示
    await tester.tap(find.text('待处理 (2)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('拒绝并说明…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, '请先只跑 teams 单测，不要全量构建');
    await tester.pumpAndSettle();
    await tester.tap(find.text('拒绝并发送'));
    await tester.pumpAndSettle();

    final denyReq = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/sessions/s_be/approvals/ap_101').single;
    final denyBody = (denyReq.$3! as Map).cast<String, Object?>();
    expect(denyBody['decision'], 'deny');
    expect(denyBody['message'], '请先只跑 teams 单测，不要全量构建');

    // 切回全部驗證已收斂且呈現說明引用條
    await tester.tap(find.text('全部动态'));
    await tester.pumpAndSettle();
    expect(find.text('已拒绝此权限请求'), findsOneWidget);
    expect(find.textContaining('请先只跑 teams 单测'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('检查器支持动态添加与移出成员，收起侧栏 Rail 显示团队入口', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api);
    final workspace = _FakeWorkspace(space);
    TeamSummary? pickedTeam;
    final openedSessions = <String>[];

    await tester.pumpWidget(
      _app(
        Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SidebarRail(
              workspace: workspace,
              activeId: null,
              activeTeamId: 'team_1',
              now: testNow,
              onSelect: (_) {},
              onSelectTeam: (t) => pickedTeam = t,
              onExpand: () {},
              onNew: () {},
              onMissing: (_) {},
            ),
            Expanded(
              child: TeamScreen(
                plugins: const [],
                teamId: 'team_1',
                space: space,
                onOpenSession: openedSessions.add,
                onArchived: () {},
              ),
            ),
          ],
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 點擊收起側欄 Rail 的團隊入口
    // 收起側欄的團隊入口標籤後面接「 · 工作資料夾名」，用前綴比對。
    await tester.tap(find.bySemanticsLabel(RegExp(r'^团队协作：登录与设置重构组( · |$)')));
    await tester.pumpAndSettle();
    expect(pickedTeam?.id, 'team_1');

    // 打開右側檢查器並動態添加一名成員
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    // 成員在「成员」分頁（任務與成員分開）。
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/rail-inspector-light.png'));
    }
    await tester.tap(find.text('+ 添加'));
    await tester.pumpAndSettle();
    expect(find.text('添加团队成员'), findsOneWidget);
    await tester.tap(find.text('添加成员'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/members'), isTrue);
    expect(find.text('群成员 (4)'), findsOneWidget);
    // 新成員預設為待启动，點進成員詳情後可就地喚醒（點成員列不會直接跳會話）
    expect(find.textContaining('待启动'), findsOneWidget);
    await tester.tap(find.textContaining('待启动').first);
    await tester.pumpAndSettle();
    expect(find.byType(TeamMemberDetail), findsOneWidget);
    expect(openedSessions, isEmpty);
    await tester.tap(find.widgetWithText(TapButton, '唤醒'));
    await tester.pumpAndSettle();
    expect(
      api.requests.any((r) => r.$1 == 'POST' && r.$2.startsWith('/teams/team_1/members/') && r.$2.endsWith('/wake')),
      isTrue,
    );
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();

    // 點進「审查验证」詳情並移出（先展開 0.6s 防誤觸確認框，確認後才送出 DELETE 並自動回到成員清單）
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「审查验证」的设置')));
    await tester.pumpAndSettle();
    expect(find.byType(TeamMemberDetail), findsOneWidget);
    await tester.tap(find.widgetWithText(TapButton, '移出成员'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'DELETE' && r.$2 == '/teams/team_1/members/s_qa'), isFalse);
    expect(find.text('确认移出'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 650));
    await tester.ensureVisible(find.text('确认移出'));
    await tester.tap(find.text('确认移出'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'DELETE' && r.$2 == '/teams/team_1/members/s_qa'), isTrue);
    expect(find.text('群成员 (3)'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('待启动与休眠成员在侧栏与检查器清晰呈现，并支持调整空闲自动休眠时长', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'idleSleepMinutes': 10,
      'members': [
        {
          'sessionId': 'pending:lead',
          'displayName': '架构统筹',
          'role': 'leader',
          'useWorktree': false,
          'sortOrder': 0,
          'agent': 'claude',
          'status': 'standby',
          'liveState': 'standby',
          'pendingApprovals': 0,
          'queueLength': 0,
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 1,
          'agent': 'codex',
          'status': 'ended',
          'liveState': 'sleeping',
          'pendingApprovals': 0,
          'queueLength': 0,
        },
      ],
    };
    final space = _FakeSpace(api);
    space.teams = [TeamSummary.fromJson(api.detailJson)];
    final workspace = _FakeWorkspace(space);

    await tester.pumpWidget(
      _app(
        Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Builder(
              builder: (context) => Container(
                width: 272,
                decoration: BoxDecoration(
                  color: TapTheme.colorsOf(context).sidebarBg,
                  border: Border(right: BorderSide(color: TapTheme.colorsOf(context).border)),
                ),
                child: Sidebar(
                  workspace: workspace,
                  activeId: null,
                  activeTeamId: 'team_1',
                  openIds: const {},
                  onSelect: (_) {},
                  onSelectTeam: (_) {},
                  onNewTeam: (_) {},
                  onClose: () {},
                  onNew: (_) {},
                  onMissing: (_) {},
                  mobile: false,
                ),
              ),
            ),
            Expanded(
              child: TeamScreen(
                plugins: const [],
                teamId: 'team_1',
                space: space,
                onOpenSession: (_) {},
                onArchived: () {},
              ),
            ),
          ],
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 側欄應顯示「待启动」與「休眠」微標籤
    expect(find.text('待启动'), findsOneWidget);
    expect(find.text('休眠'), findsOneWidget);

    // 打開右側檢查器，確認成員清單呈現待启动／休眠中狀態，點進詳情才提供「唤醒」與「进入会话」／「启动并进入」
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    // 成員在「成员」分頁（任務與成員分開）。
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    expect(find.text('Codex · 休眠中'), findsOneWidget);
    expect(find.text('唤醒'), findsNothing);
    if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
      await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/lazy-sleep-light.png'));
    }
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TapButton, '进入会话'), findsOneWidget);
    expect(find.widgetWithText(TapButton, '查看过程'), findsOneWidget);
    expect(find.widgetWithText(TapButton, '唤醒'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「架构统筹」的设置')));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TapButton, '启动并进入'), findsOneWidget);
    expect(find.widgetWithText(TapButton, '查看过程'), findsNothing);
    expect(find.widgetWithText(TapButton, '唤醒'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();

    // 打開團隊設定並修改空閒自動休眠時長為 5 分钟
    await tester.tap(find.bySemanticsLabel('团队设置'));
    await tester.pumpAndSettle();
    expect(find.text('统筹以外的成员空闲时自动休眠'), findsOneWidget);
    expect(find.textContaining('统筹保持在线不自动休眠'), findsOneWidget);
    await tester.tap(find.text('5 分钟'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存更改'));
    await tester.pumpAndSettle();

    final patch = api.requests.where((r) => r.$1 == 'PATCH' && r.$2 == '/teams/team_1').single;
    expect((patch.$3! as Map)['idleSleepMinutes'], 5);
    expect(tester.takeException(), isNull);
  });

  testWidgets('超过一页的动态：打开时显示最新一页，可加载更早的动态，增量读满一页时接着读', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'lastSeq': 230,
      'events': [
        for (var n = 1; n <= 230; n++)
          {
            'seq': n,
            'teamId': 'team_1',
            'kind': 'system',
            'createdAt': testNow - (230 - n) * 1000,
            'payload': {'text': '第 $n 条'},
          },
      ],
    };
    final space = _FakeSpace(api);
    space.teams = [TeamSummary.fromJson(api.detailJson)];

    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 打開時讀最新的一頁（第 31–230 條），頂端可載入更早的動態。
    expect(api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/teams/team_1?slim=1'), hasLength(1));
    expect(find.text('第 31 条'), findsOneWidget);
    expect(find.text('第 30 条'), findsNothing);
    await tester.tap(find.text('加载更早的动态'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'GET' && r.$2 == '/teams/team_1?beforeSeq=31&eventsOnly=1'), isTrue);
    expect(find.text('第 1 条'), findsOneWidget);
    expect(find.text('加载更早的动态'), findsNothing);

    // 推送表示有 450 條新的：增量讀滿一頁就接著讀，直到最後一條。
    for (var n = 231; n <= 680; n++) {
      api.append({
        'kind': 'system',
        'payload': {'text': '第 $n 条'},
      });
    }
    space.putTeam(TeamSummary.fromJson(api.detailJson));
    await tester.pumpAndSettle();
    final incremental = [
      for (final r in api.requests)
        if (r.$1 == 'GET' && r.$2.contains('afterSeq=')) r.$2,
    ];
    expect(incremental, [
      for (final seq in [230, 430, 630]) '/teams/team_1?afterSeq=$seq&slim=1',
    ]);
    await tester.scrollUntilVisible(
      find.text('第 680 条'),
      4000,
      // 時間線是第一個直向的 Scrollable（輸入框裡的在它之後）。
      scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down).first,
    );
    expect(find.text('第 680 条'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('别处处理过的审批：增量读到结果时卡片标为已处理，提交时收到 409 也标为已处理', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('允许'), findsOneWidget);

    // 另一台裝置已允許：原本那一筆不變，後端只追加一筆帶 approvalId 的結果，這台只做增量讀取。
    api.append({
      'kind': 'system',
      'sessionId': 's_be',
      'payload': {'text': '已允许一次', 'approvalId': 'ap_101', 'decision': 'allow'},
    });
    space.putTeam(TeamSummary.fromJson(api.detailJson));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'GET' && r.$2 == '/teams/team_1?afterSeq=6&slim=1'), isTrue);
    expect(find.text('允许'), findsNothing);
    expect(find.text('已允许此操作'), findsOneWidget);

    // 換成尚未讀到結果的一台：按下時後端回覆已處理過（409），卡片同樣標成已處理，不再提供按鈕。
    final other = _TeamApi()..approvalHandledElsewhere = true;
    final otherSpace = _FakeSpace(other);
    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: otherSpace, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('允许'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('允许'));
    await tester.pumpAndSettle();
    expect(other.requests.any((r) => r.$1 == 'POST' && r.$2 == '/sessions/s_be/approvals/ap_101'), isTrue);
    expect(find.text('允许'), findsNothing);
    expect(find.text('已处理'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧任务的卡片不显示停止与恢复按钮，卡头写任务自己的状态', (tester) async {
    tester.view.physicalSize = const Size(1280, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'tasks': [
        ...api.detailJson['tasks']! as List,
        {
          'id': 'task_4',
          'teamId': 'team_1',
          'code': '#4',
          'title': '整理审查清单',
          'assigneeSessionId': 's_qa',
          'status': 'done',
          'createdAt': testNow - 3000000,
          'updatedAt': testNow - 2000000,
        },
      ],
    };
    // 後端開發正在做 #1，另有它之前完成的 #2 的卡片；審查驗證的 #3 已暫停，另有它之前完成的 #4 的卡片。
    for (final (session, task, code, title, text) in [
      ('s_be', 'task_2', '#2', '梳理前端团队数据模型与筛选函数', '旧任务的结论'),
      ('s_qa', 'task_4', '#4', '整理审查清单', '审查清单已整理完'),
    ]) {
      api.append({
        'kind': 'member_update',
        'sessionId': session,
        'taskId': task,
        'payload': {'taskCode': code, 'taskTitle': title, 'text': text},
      });
    }
    final space = _FakeSpace(api);
    space.teams = [TeamSummary.fromJson(api.detailJson)];
    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 2400),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('旧任务的结论', findRichText: true), findsOneWidget);
    expect(find.text('审查清单已整理完', findRichText: true), findsOneWidget);
    // 只有 #1（進行中）的最後一張卡片有「停止」，只有 #3（已暫停）的最後一張卡片有恢復列。
    expect(find.text('停止'), findsOneWidget);
    expect(find.text('重试此任务'), findsOneWidget);
    expect(find.text('任务已暂停'), findsOneWidget);
    // 卡頭寫任務自己的狀態：已完成的寫「已完成」，不寫成員現在的「工作中」「已暂停」。
    expect(find.text('已完成'), findsNWidgets(2));
    expect(find.text('进行中'), findsOneWidget);
    expect(find.text('已暂停'), findsOneWidget);
    expect(find.text('工作中'), findsNothing);

    // #3 又有一張較新的卡片：恢復列移到最新的那一張，不重複出現。
    api.append({
      'kind': 'member_update',
      'sessionId': 's_qa',
      'taskId': 'task_3',
      'payload': {'taskCode': '#3', 'taskTitle': '回归登录集成测试与权限校验', 'text': '已补充失败原因'},
    });
    space.putTeam(TeamSummary.fromJson(api.detailJson));
    await tester.pumpAndSettle();
    expect(find.text('已补充失败原因', findRichText: true), findsOneWidget);
    expect(find.text('重试此任务'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员结论卡写出修改的文件数：worktree 照分支、项目目录照这一轮，没有改动时不写', (tester) async {
    tester.view.physicalSize = const Size(1280, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    for (final (session, text, files, scope) in [
      ('s_be', '分支上的结论', 3, 'branch'),
      ('s_qa', '这一轮的结论', 1, 'turn'),
      ('s_qa', '只回答问题', 0, 'turn'),
    ]) {
      api.append({
        'kind': 'member_update',
        'sessionId': session,
        'payload': {'text': text, 'autoProjected': true, 'filesChanged': files, 'filesScope': scope},
      });
    }
    final space = _FakeSpace(api);
    space.teams = [TeamSummary.fromJson(api.detailJson)];
    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 2400),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('分支共改动 3 个文件'), findsOneWidget);
    expect(find.text('本轮改动 1 个文件'), findsOneWidget);
    expect(find.textContaining('0 个文件'), findsNothing);
    expect(find.text('只回答问题', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('发送失败时把打的字放回输入框', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi()..failMessages = true;
    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(EditableText), '请先补齐并发单测');
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/messages'), isTrue);
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '请先补齐并发单测');
    expect(find.text('成员会话未在运行，消息未送达，请先唤醒成员后重试'), findsOneWidget);

    // 送出成功時照常清空。
    api.failMessages = false;
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, isEmpty);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('读取中收到推送：读完后再读一次，晚到的旧摘要不盖掉新的', (tester) async {
    tester.view.physicalSize = const Size(1280, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi()..gate = Completer<void>();
    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 2400),
      ),
    );
    await tester.pump();
    // 打開時的讀取尚未回來，推送表示有新的一筆。
    api.append({
      'kind': 'user_msg',
      'payload': {'targetName': '架构统筹', 'text': '读取中送来的消息'},
    });
    space.putTeam(TeamSummary.fromJson(api.detailJson));
    await tester.pump();
    final gate = api.gate!;
    api.gate = null;
    gate.complete();
    await tester.pumpAndSettle();

    expect(api.requests.any((r) => r.$1 == 'GET' && r.$2 == '/teams/team_1?afterSeq=6&slim=1'), isTrue);
    expect(find.text('读取中送来的消息', findRichText: true), findsOneWidget);
    // 打開時那次讀到的摘要（第 6 筆）比推送的舊：不寫回清單。
    expect(space.teams.single.lastSeq, 7);
    expect(tester.takeException(), isNull);
  });

  testWidgets('审批卡「拒绝并说明」打到一半的字跟着那张卡，切换筛选后仍在', (tester) async {
    tester.view.physicalSize = const Size(1280, 1800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 1800),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('拒绝并说明…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).first, '请只跑 teams 单测');
    await tester.pumpAndSettle();
    // 切到「待处理」：審批卡從第 5 項變成第 1 項，說明框與輸入的字跟著它。
    await tester.tap(find.text('待处理 (2)'));
    await tester.pumpAndSettle();
    expect(find.text('拒绝并发送'), findsOneWidget);
    expect(tester.widget<EditableText>(find.byType(EditableText).first).controller.text, '请只跑 teams 单测');
    expect(tester.takeException(), isNull);
  });

  testWidgets('ServerSpace 的通知只在这个团队的摘要变化时更新团队页', (tester) async {
    final api = _TeamApi();
    final space = _FakeSpace(api);
    final controller = TeamController(space: space, teamId: 'team_1');
    addTearDown(controller.dispose);
    await tester.pump();
    await tester.pump();
    expect(controller.loaded, isTrue);
    var notified = 0;
    controller.addListener(() => notified++);

    // 會話、專案變動（團隊未變）；推送內容相同的新摘要。
    space.notifyListeners();
    space.putTeam(TeamSummary.fromJson(api.detailJson));
    expect(notified, 0);

    // 成員的狀態變動：更新。
    final members = [
      for (final raw in api.detailJson['members']! as List)
        if ((raw as Map)['sessionId'] == 's_be') {...raw.cast<String, Object?>(), 'liveState': 'idle'} else raw,
    ];
    space.putTeam(TeamSummary.fromJson({...api.detailJson, 'members': members}));
    expect(notified, 1);
    expect(controller.summary!.memberBySession('s_be')!.liveState, 'idle');
  });

  // ── 審批卡跟會話頁一致、手機與輸入、錯誤處理與防連點 ──

  /// 打開團隊頁（[wrap] 給了時包在外面，例如偏好）。
  Future<List<String>> openTeam(
    WidgetTester tester,
    _TeamApi api, {
    Size size = const Size(1280, 1800),
    Widget Function(Widget child)? wrap,
    _FakeSpace? space,
    VoidCallback? onArchived,
    Brightness brightness = Brightness.light,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final opened = <String>[];
    final screen = TeamScreen(
      plugins: const [],
      teamId: 'team_1',
      space: space ?? _FakeSpace(api),
      onOpenSession: opened.add,
      onArchived: onArchived ?? () {},
      onMenu: size.width < 768 ? () {} : null,
    );
    await tester.pumpWidget(_app(wrap == null ? screen : wrap(screen), brightness: brightness, size: size));
    await tester.pumpAndSettle();
    return opened;
  }

  /// 追加一張審批卡（後端投影的格式，帶 questions、drive、detailKind）。
  void addApproval(
    _TeamApi api,
    String session,
    String id, {
    List<Map<String, Object?>>? questions,
    bool drive = false,
  }) {
    api.append({
      'kind': 'approval',
      'sessionId': session,
      'payload': {
        'approvalId': id,
        'tool': questions == null ? 'Bash' : 'AskUserQuestion',
        'summary': questions == null ? 'npm test' : '${questions.first['question']}',
        if (questions == null) 'detailKind': 'command',
        'questions': questions ?? const [],
        'drive': drive,
        'resolved': false,
      },
    });
  }

  List<(String, String, Object?)> posts(_TeamApi api, String path) => [
    for (final r in api.requests)
      if (r.$1 == 'POST' && r.$2 == path) r,
  ];

  setUp(SessionRequests.instance.reset);

  testWidgets('多位 Codex 成员共用一次账号池读取，打开详情及切换插件不刷新额度', (tester) async {
    final api = _TeamApi();
    final space = _FakeSpace(api);
    final original = cpaQuotaPlugin.value;
    addTearDown(() => cpaQuotaPlugin.value = original);
    cpaQuotaPlugin.value = false;
    api.detailJson['members'] = [
      for (final m in (api.detailJson['members'] as List).cast<Map<String, Object?>>())
        {...m, 'agent': 'codex', 'cliStatus': null},
    ];
    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    List<String> quotaRequests() => [
      for (final req in api.requests)
        if (req.$2.contains('quota') || req.$2.contains('/cpa') || req.$2.contains('statusline')) req.$2,
    ];
    expect(quotaRequests(), isEmpty);
    cpaQuotaPlugin.value = true;
    await tester.pumpAndSettle();
    final be = find.bySemanticsLabel(RegExp('^后端开发 状态.*额度 63%')).last;
    expect(be, findsOneWidget);
    await tester.tap(be);
    await tester.pumpAndSettle();
    expect(find.text('账号池额度'), findsOneWidget);
    expect(find.text('平均已用 63%'), findsOneWidget);
    cpaQuotaPlugin.value = false;
    await tester.pumpAndSettle();
    expect(find.text('账号池额度'), findsNothing);
    cpaQuotaPlugin.value = true;
    await tester.pumpAndSettle();
    expect(quotaRequests(), ['/agents/codex/cpa/quota']);
  });

  testWidgets('审批卡的文字与会话页一致：允许、拒绝并说明…、在终端里选，送出时被按的那一颗转圈', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api);
    expect(find.text('允许'), findsOneWidget);
    expect(find.text('允许一次'), findsNothing);
    expect(find.text('本会话都允许'), findsOneWidget);
    expect(find.text('拒绝'), findsOneWidget);
    expect(find.text('拒绝并说明…'), findsOneWidget);
    expect(find.text('在终端里选'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^Codex 等待批准')), findsOneWidget);
    expect(find.textContaining('本会话都允许」会在这个会话里加上'), findsOneWidget);

    final hold = api.holds['POST /sessions/s_be/approvals/ap_101'] = Completer<void>();
    await tester.tap(find.text('允许'));
    await tester.pump();
    // 被按的那一顆轉圈、字不換；其他的先按不下。
    expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '允许')).busy, isTrue);
    expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '拒绝')).onPressed, isNull);
    expect(find.text('正在提交…'), findsNothing);
    // 送出中再按一次不會送第二次。
    await tester.tap(find.text('允许'), warnIfMissed: false);
    await tester.pump();
    expect(posts(api, '/sessions/s_be/approvals/ap_101'), hasLength(1));
    hold.complete();
    await tester.pumpAndSettle();
    expect(find.text('已允许此操作'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('说明栏与「其他」接上插件时审批卡照常画出（不量内在尺寸）', (tester) async {
    final api = _TeamApi();
    addApproval(
      api,
      's_qa',
      'ap_ask',
      questions: [
        {
          'question': '用哪个测试数据库',
          'multiSelect': false,
          'options': [
            {'label': 'SQLite'},
          ],
        },
      ],
    );
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _app(
        TeamScreen(
          plugins: [(_) => _PlainAddon()],
          teamId: 'team_1',
          space: _FakeSpace(api),
          onOpenSession: (_) {},
          onArchived: () {},
        ),
        brightness: Brightness.light,
        size: const Size(390, 1600),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('拒绝并说明…'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('拒绝并发送'), findsOneWidget);
    // 卡片沒有畫成空白：標題與按鈕都在，說明欄有高度。
    expect(find.bySemanticsLabel(RegExp('^Codex 等待批准')), findsOneWidget);
    expect(tester.getSize(find.byType(TeamApprovalCard).first).height, greaterThan(200));
    await tester.tap(find.text('其他').first);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('提交回答'), findsOneWidget);
  });

  testWidgets('Claude Code 的提问在团队卡上作答，答案送到 hook', (tester) async {
    final api = _TeamApi();
    addApproval(
      api,
      's_qa',
      'ap_ask',
      questions: [
        {
          'question': '用哪个测试数据库',
          'multiSelect': false,
          'options': [
            {'label': 'SQLite', 'description': '本机文件'},
            {'label': 'Postgres'},
          ],
        },
      ],
    );
    await openTeam(tester, api);
    expect(find.bySemanticsLabel(RegExp('^Claude Code 等待回答')), findsOneWidget);
    await tester.tap(find.text('Postgres'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('提交回答'));
    await tester.pumpAndSettle();
    final sent = posts(api, '/sessions/s_qa/approvals/ap_ask').single.$3! as Map;
    expect(sent['decision'], 'answer');
    expect(sent['answers'], {'用哪个测试数据库': 'Postgres'});
    expect(find.text('已回答提问'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Codex 的提问要在终端里替你选：团队卡给「进入会话回答」，不送允许', (tester) async {
    final api = _TeamApi();
    addApproval(
      api,
      's_be',
      'ap_drive',
      drive: true,
      questions: [
        {
          'question': '要不要覆盖现有的迁移',
          'multiSelect': false,
          'options': [
            {'label': '覆盖'},
            {'label': '保留'},
          ],
        },
      ],
    );
    final opened = await openTeam(tester, api);
    expect(find.text('要不要覆盖现有的迁移'), findsOneWidget);
    expect(find.text('这个问题需要在成员的会话里作答，作答后将自动在终端中选择。'), findsOneWidget);
    expect(find.descendant(of: find.byType(TeamApprovalCard), matching: find.textContaining('Tap-Code')), findsNothing);
    expect(find.text('提交回答'), findsNothing);
    await tester.tap(find.text('进入会话回答'));
    await tester.pumpAndSettle();
    expect(opened, ['s_be']);
    expect(posts(api, '/sessions/s_be/approvals/ap_drive'), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('拒绝 Codex（没写说明）后停下它这一轮；拒绝 Claude Code 不另外停', (tester) async {
    final api = _TeamApi();
    addApproval(api, 's_qa', 'ap_qa');
    await openTeam(tester, api);
    // 第一張是 Codex（後端開發）的。
    await tester.tap(find.text('拒绝').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect((posts(api, '/sessions/s_be/approvals/ap_101').single.$3! as Map)['decision'], 'deny');
    expect(posts(api, '/teams/team_1/members/s_be/interrupt'), hasLength(1));

    await tester.tap(find.text('拒绝').first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect((posts(api, '/sessions/s_qa/approvals/ap_qa').single.$3! as Map)['decision'], 'deny');
    expect(posts(api, '/teams/team_1/members/s_qa/interrupt'), isEmpty);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('在终端里选：进入成员的会话看终端；Codex 先交回终端', (tester) async {
    final api = _TeamApi();
    addApproval(api, 's_qa', 'ap_qa');
    final opened = await openTeam(tester, api);
    await tester.tap(find.text('在终端里选').first);
    await tester.pumpAndSettle();
    expect((posts(api, '/sessions/s_be/approvals/ap_101').single.$3! as Map)['decision'], 'terminal');
    expect(opened, ['s_be']);
    expect(SessionRequests.instance.takePanel('s_be'), PanelRequest.terminal);

    // Claude Code 照舊等著 hook：不送決定，直接看終端。
    await tester.tap(find.text('在终端里选').last);
    await tester.pumpAndSettle();
    expect(posts(api, '/sessions/s_qa/approvals/ap_qa'), isEmpty);
    expect(opened, ['s_be', 's_qa']);
    expect(SessionRequests.instance.takePanel('s_qa'), PanelRequest.terminal);
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  /// agy 的終端畫面審批卡（後端投影帶 options、screenFingerprint、supportsAmend、truncated）。
  void addScreenApproval(_TeamApi api, String session, String id, {bool amend = false, bool truncated = true}) {
    api.append({
      'kind': 'approval',
      'sessionId': session,
      'payload': {
        'approvalId': id,
        'tool': 'Command',
        'summary': 'rm -f /tmp/demo-temp.txt',
        'detail': 'rm -f /tmp/demo-temp.txt',
        'detailKind': 'command',
        'questions': const [],
        'drive': false,
        'resolved': false,
        'options': [
          {'index': 0, 'label': 'Yes, run command', 'role': 'allow'},
          {'index': 1, 'label': 'Yes, and always allow (Persist to settings.json)', 'role': 'persist', 'persist': true},
          {'index': 2, 'label': 'No, cancel', 'role': 'deny'},
        ],
        'screenFingerprint': 'fp-$id',
        'supportsAmend': ?(amend ? true : null),
        'truncated': ?(truncated ? true : null),
      },
    });
  }

  testWidgets('终端画面审批卡（统筹会话里，能带输入权）：照画面原文列出选项，写入设置文件先确认，不能说明时没有「拒绝并说明…」，标出只显示部分内容', (tester) async {
    tester.view.physicalSize = const Size(1280, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final api = _TeamApi();
    addScreenApproval(api, 's_be', 'ap_agy');
    final event = TeamEvent.fromJson(api.allEvents.last.cast<String, dynamic>());
    final decided = <(Decision, int?, bool)>[];
    await tester.pumpWidget(
      _app(
        SingleChildScrollView(
          child: TeamApprovalCard(
            event: event,
            agent: 'agy',
            approving: null,
            onDecide: (decision, {message, answers, option, persist = false}) =>
                decided.add((decision, option, persist)),
            onOpenSession: () {},
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 1000),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Yes, run command'), findsOneWidget);
    expect(find.text('Yes, and always allow (Persist to settings.json)（写入设置文件）'), findsOneWidget);
    expect(find.text('No, cancel'), findsOneWidget);
    expect(find.text('拒绝并说明…'), findsNothing);
    // 截斷的命令：琥珀色的警示，按鈕照常能按。
    expect(find.text('终端仅显示部分内容，允许前请在终端按 Ctrl+G 展开命令预览'), findsOneWidget);
    expect(find.text('可在终端按 Ctrl+G 展开命令预览'), findsNothing);

    await tester.tap(find.text('Yes, and always allow (Persist to settings.json)（写入设置文件）'));
    await tester.pumpAndSettle();
    expect(decided, isEmpty);
    expect(find.textContaining('之后的会话遇到同类操作将不再询问'), findsOneWidget);
    await tester.tap(find.text('确认写入设置文件'));
    await tester.pumpAndSettle();
    expect(decided, [(Decision.allow, 1, true)]);
    await tester.tap(find.text('No, cancel'));
    await tester.pumpAndSettle();
    expect(decided.last, (Decision.deny, 2, false));
    expect(tester.takeException(), isNull);
  });

  testWidgets('沙箱外执行的团队审批卡：照事件列出琥珀色的「执行环境」，写入设置的确认写明包括沙箱外执行', (tester) async {
    final api = _TeamApi();
    addScreenApproval(api, 'member', 'ap-sandbox', truncated: false);
    final raw = api.allEvents.last.cast<String, dynamic>();
    final event = TeamEvent.fromJson({
      ...raw,
      'payload': {
        ...(raw['payload'] as Map),
        'fields': [
          {'name': '执行环境', 'value': '沙箱外（可完整访问网络与磁盘）'},
        ],
        'sandboxBypass': true,
        'sessionRule': 'rm -f /tmp/demo-temp.txt',
      },
    });
    expect(event.approval!.sandboxBypass, isTrue);
    final decided = <(Decision, int?, bool)>[];
    await tester.pumpWidget(
      _app(
        SingleChildScrollView(
          child: TeamApprovalCard(
            event: event,
            agent: 'agy',
            approving: null,
            onDecide: (decision, {message, answers, option, persist = false}) =>
                decided.add((decision, option, persist)),
            onOpenSession: () {},
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 1000),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('执行环境'), findsOneWidget);
    expect(find.text('沙箱外（可完整访问网络与磁盘）'), findsOneWidget);
    expect(tester.widget<ApprovalFields>(find.byType(ApprovalFields)).warning, isTrue);
    expect(find.textContaining('（包括在沙箱外执行，不写进设置文件）'), findsOneWidget);
    await tester.tap(find.text('Yes, and always allow (Persist to settings.json)（写入设置文件）'));
    await tester.pumpAndSettle();
    expect(find.textContaining('之后的会话遇到同类操作（包括在沙箱外执行）将不再询问'), findsOneWidget);
    expect(decided, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('团队审批从事件显示空白警告，旧事件和错误类型仍可读取', (tester) async {
    final api = _TeamApi();
    addScreenApproval(api, 'member', 'ap-width');
    final raw = api.allEvents.last.cast<String, dynamic>();
    final payload = raw['payload'] as Map;
    for (final value in [null, 7, 'whitespace']) {
      final event = TeamEvent.fromJson({
        ...raw,
        'payload': {...payload, 'commandWarning': ?value},
      });
      expect(event.approval!.commandWarning, value is String ? value : null);
      if (value is! String) continue;
      await tester.pumpWidget(
        _app(
          SingleChildScrollView(
            child: TeamApprovalCard(event: event, agent: 'agy', onOpenSession: () {}, approving: null, onDecide: null),
          ),
          brightness: Brightness.light,
          size: const Size(1280, 860),
        ),
      );
      expect(find.text('无法确认命令中的空白或换行。请在允许前核对。'), findsOneWidget);
      expect(find.textContaining('终端仅显示部分内容'), findsNothing);
    }
  });
  testWidgets('独立的团队页带不了统筹会话的输入权：终端画面审批卡不直接作答，给「进入会话处理」', (tester) async {
    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'events': api.allEvents.where((event) => event['kind'] != 'approval').toList(),
    };
    addScreenApproval(api, 's_qa', 'ap_agy', truncated: false);
    final opened = await openTeam(tester, api);
    // 內容照樣列出，命令卡一律提示可在終端按 Ctrl+G 查看完整命令。
    expect(find.text('可在终端按 Ctrl+G 展开命令预览'), findsOneWidget);
    expect(find.text('此请求需要在统筹会话或成员会话中处理。'), findsOneWidget);
    expect(find.text('Yes, run command'), findsNothing);
    expect(find.text('在终端里选'), findsNothing);
    await tester.tap(find.text('进入会话处理'));
    await tester.pumpAndSettle();
    expect(opened, ['s_qa']);
    expect(posts(api, '/sessions/s_qa/approvals/ap_agy'), isEmpty);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('结果未确认（uncertain）：卡片标成待在终端确认，不写成已允许或已拒绝', (tester) async {
    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'events': api.allEvents.where((event) => event['kind'] != 'approval').toList(),
    };
    addScreenApproval(api, 's_be', 'ap_agy');
    api.append({
      'kind': 'system',
      'sessionId': 's_be',
      'payload': {'text': '结果未确认，请在终端中查看', 'approvalId': 'ap_agy', 'decision': 'uncertain'},
    });
    final opened = await openTeam(tester, api);
    expect(find.text('待在终端确认'), findsOneWidget);
    expect(find.text('结果未确认，请在终端中查看。'), findsOneWidget);
    expect(find.text('已允许此操作'), findsNothing);
    expect(find.text('已拒绝此权限请求'), findsNothing);
    expect(find.text('Yes, run command'), findsNothing);
    await tester.tap(find.text('进入会话查看'));
    await tester.pumpAndSettle();
    expect(opened, ['s_be']);
    final resolved = TeamEvent.fromJson({
      'seq': 1,
      'kind': 'approval',
      'payload': {'approvalId': 'ap_agy', 'tool': 'Command', 'resolved': true, 'decision': 'uncertain'},
    });
    expect(teamWorkLogText(resolved), startsWith('结果未确认，待在终端确认'));
  });

  group('统筹页作答终端画面审批', () {
    Future<({TeamOps ops, TeamController controller, List<String> opened})> setUpOps(
      WidgetTester tester,
      _TeamApi api,
    ) async {
      late BuildContext context;
      await tester.pumpWidget(
        _app(
          Builder(
            builder: (c) {
              context = c;
              return const SizedBox();
            },
          ),
          brightness: Brightness.light,
          size: const Size(1280, 860),
        ),
      );
      final space = _FakeSpace(api);
      final controller = TeamController(space: space, teamId: 'team_1');
      addTearDown(controller.dispose);
      await controller.refresh();
      final opened = <String>[];
      final ops = TeamOps(
        controller: controller,
        space: space,
        contextOf: () => context,
        onOpenSession: opened.add,
        onArchived: () {},
        onMissing: (_) {},
        controlContext: () => (page: 'p_lead', ownerKey: 'ok_lead'),
      );
      return (ops: ops, controller: controller, opened: opened);
    }

    TeamEvent screenEvent(TeamController controller) =>
        controller.events.firstWhere((event) => event.approvalId == 'ap_agy' && event.kind == 'approval');

    testWidgets('带统筹会话的输入权（page、ownerKey）与选项序号', (tester) async {
      final api = _TeamApi();
      addScreenApproval(api, 's_be', 'ap_agy');
      final (:ops, :controller, opened: _) = await setUpOps(tester, api);
      await ops.decideApproval(screenEvent(controller), 's_be', Decision.allow, option: 0);
      await tester.pump();
      final body = posts(api, '/sessions/s_be/approvals/ap_agy').single.$3! as Map;
      expect(body, {'decision': 'allow', 'optionIndex': 0, 'page': 'p_lead', 'ownerKey': 'ok_lead'});
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('在终端里选：先交回 terminal，再进入成员的会话看终端', (tester) async {
      final api = _TeamApi();
      addScreenApproval(api, 's_qa', 'ap_agy');
      final (:ops, :controller, :opened) = await setUpOps(tester, api);
      await ops.decideApproval(screenEvent(controller), 's_qa', Decision.terminal);
      await tester.pump();
      expect((posts(api, '/sessions/s_qa/approvals/ap_agy').single.$3! as Map)['decision'], 'terminal');
      expect(opened, ['s_qa']);
      expect(SessionRequests.instance.takePanel('s_qa'), PanelRequest.terminal);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('经 hook 交来的请求不带输入权', (tester) async {
      final api = _TeamApi();
      final (:ops, :controller, opened: _) = await setUpOps(tester, api);
      final event = controller.events.firstWhere((event) => event.approvalId == 'ap_101' && event.kind == 'approval');
      await ops.decideApproval(event, 's_be', Decision.allow);
      await tester.pump();
      expect(posts(api, '/sessions/s_be/approvals/ap_101').single.$3, {'decision': 'allow'});
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('正在处理：卡片保持处理中、不再送，也不标成已处理', (tester) async {
      final api = _TeamApi();
      addScreenApproval(api, 's_be', 'ap_agy');
      api.failures['POST /sessions/s_be/approvals/ap_agy'] = const ApiError('这个请求正在处理中，请勿重复操作', 409, {
        'code': 'approval_in_progress',
        'error': '这个请求正在处理中，请勿重复操作',
      });
      final (:ops, :controller, opened: _) = await setUpOps(tester, api);
      await ops.decideApproval(screenEvent(controller), 's_be', Decision.allow, option: 0);
      await tester.pump();
      expect(controller.decidingApprovals['ap_agy'], 'option:0');
      expect(screenEvent(controller).approvalResolved, isFalse);
      // 再按一次不送。
      await ops.decideApproval(screenEvent(controller), 's_be', Decision.deny, option: 2);
      expect(posts(api, '/sessions/s_be/approvals/ap_agy'), hasLength(1));
      await tester.pump(const Duration(seconds: 16));
      expect(controller.decidingApprovals.containsKey('ap_agy'), isFalse);
    });

    testWidgets('提示已变化：不标成已处理，写出原因', (tester) async {
      final api = _TeamApi();
      addScreenApproval(api, 's_be', 'ap_agy');
      api.failures['POST /sessions/s_be/approvals/ap_agy'] = const ApiError('终端提示已变化，未发送任何按键', 409, {
        'code': 'approval_prompt_changed',
        'error': '终端提示已变化，未发送任何按键',
      });
      final (:ops, :controller, opened: _) = await setUpOps(tester, api);
      await ops.decideApproval(screenEvent(controller), 's_be', Decision.allow, option: 0);
      await tester.pump();
      expect(screenEvent(controller).approvalResolved, isFalse);
      expect(controller.decidingApprovals.containsKey('ap_agy'), isFalse);
      expect(find.text('终端提示已变化，未发送任何按键'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('已处理：卡片标成已处理', (tester) async {
      final api = _TeamApi();
      addScreenApproval(api, 's_be', 'ap_agy');
      api.failures['POST /sessions/s_be/approvals/ap_agy'] = const ApiError('这个请求已经处理过了（可能已在终端里选择）', 409, {
        'code': 'approval_already_handled',
        'error': '这个请求已经处理过了（可能已在终端里选择）',
      });
      final (:ops, :controller, opened: _) = await setUpOps(tester, api);
      await ops.decideApproval(screenEvent(controller), 's_be', Decision.allow, option: 0);
      await tester.pump();
      expect(screenEvent(controller).approvalResolved, isTrue);
      expect(find.text('这个请求已经处理过了（可能已在终端里选择）'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
    });

    testWidgets('要到终端处理：提示给「进入终端」，按了进入成员的会话看终端', (tester) async {
      final api = _TeamApi();
      addScreenApproval(api, 's_be', 'ap_agy');
      api.failures['POST /sessions/s_be/approvals/ap_agy'] = const ApiError('无法确认操作结果，请在终端中处理', 409, {
        'code': 'approval_terminal_required',
        'error': '无法确认操作结果，请在终端中处理',
      });
      final (:ops, :controller, :opened) = await setUpOps(tester, api);
      await ops.decideApproval(screenEvent(controller), 's_be', Decision.allow, option: 0);
      await tester.pump();
      expect(screenEvent(controller).approvalResolved, isFalse);
      expect(find.text('无法确认操作结果，请在终端中处理'), findsOneWidget);
      await tester.tap(find.text('进入终端'));
      await tester.pump();
      expect(opened, ['s_be']);
      expect(SessionRequests.instance.takePanel('s_be'), PanelRequest.terminal);
      await tester.pump(const Duration(seconds: 9));
    });

    for (final (code, message) in [
      ('input_control_required', '输入权属于其他设备，请先切换到这台'),
      ('terminal_input_busy', '终端正在操作，请稍后重试'),
      ('invalid_request', '该选项会写入永久设置，需明确确认后才能选择'),
    ]) {
      testWidgets('$code：照后端的说明提示，卡片照旧能作答', (tester) async {
        final api = _TeamApi();
        addScreenApproval(api, 's_be', 'ap_agy');
        api.failures['POST /sessions/s_be/approvals/ap_agy'] = ApiError(
          message,
          code == 'invalid_request' ? 400 : 409,
          {'code': code, 'error': message},
        );
        final (:ops, :controller, opened: _) = await setUpOps(tester, api);
        await ops.decideApproval(screenEvent(controller), 's_be', Decision.allow, option: 0);
        await tester.pump();
        expect(screenEvent(controller).approvalResolved, isFalse);
        expect(controller.decidingApprovals.containsKey('ap_agy'), isFalse);
        expect(find.text(message), findsOneWidget);
        await tester.pump(const Duration(seconds: 5));
      });
    }
  });

  testWidgets('组字中按回车不送出；选字后按回车照「回车发送」送出', (tester) async {
    final api = _TeamApi();
    await openTeam(
      tester,
      api,
      wrap: (child) =>
          ViewPrefs(data: const ViewPrefsData(uiSize: 14, chatSize: 15, enterSends: true, keybar: false), child: child),
    );
    await tester.showKeyboard(find.byType(EditableText));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: 'ni',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(posts(api, '/teams/team_1/messages'), isEmpty);

    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '你好', selection: TextSelection.collapsed(offset: 2)),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect((posts(api, '/teams/team_1/messages').single.$3! as Map)['text'], '你好');
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('没设「回车发送」时单按回车不送出', (tester) async {
    final api = _TeamApi();
    await openTeam(
      tester,
      api,
      wrap: (child) =>
          ViewPrefs(data: const ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true), child: child),
    );
    await tester.showKeyboard(find.byType(EditableText));
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(text: '你好', selection: TextSelection.collapsed(offset: 2)),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(posts(api, '/teams/team_1/messages'), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机上键盘升起时输入卡在键盘上方，提示只占一行', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api, size: const Size(390, 844));
    final idle = tester.getRect(find.byType(EditableText));
    // 提示只有一行：輸入框的高跟一行字差不多。
    expect(idle.height, lessThan(32));
    await tester.showKeyboard(find.byType(EditableText));
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
    await tester.pumpAndSettle();
    final send = tester.getRect(find.bySemanticsLabel('发送'));
    expect(send.bottom, lessThanOrEqualTo(844 - 336));
    expect(send.bottom, greaterThan(844 - 336 - 40));
    // 手機頂欄的兩顆圖示觸控範圍 44。
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(tester.getSize(find.bySemanticsLabel('团队设置')).height, greaterThanOrEqualTo(44));
    expect(tester.getSize(find.bySemanticsLabel('切换检查器')).width, greaterThanOrEqualTo(44));
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机上展开「拒绝并说明…」、键盘升起时，说明栏与「拒绝并发送」不被输入卡盖住', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api, size: const Size(390, 844));
    await tester.ensureVisible(find.text('拒绝并说明…'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('拒绝并说明…'));
    await tester.pumpAndSettle();
    expect(find.text('拒绝并发送'), findsOneWidget);
    await tester.showKeyboard(find.byType(EditableText).first);
    for (final inset in [120.0, 240.0, 336.0]) {
      tester.view.viewInsets = FakeViewPadding(bottom: inset);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    final composerTop = tester.getRect(find.byType(Composer)).top;
    expect(tester.getRect(find.text('拒绝并发送')).bottom, lessThanOrEqualTo(composerTop));
    expect(tester.getRect(find.text('拒绝并发送')).top, greaterThan(150));
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机上团队设置与新建面板打开键盘时，下面的栏位与按钮看得到', (tester) async {
    final api = _TeamApi();
    final space = _FakeSpace(api);
    await openTeam(tester, api, size: const Size(390, 844), space: space);
    await tester.tap(find.bySemanticsLabel('团队设置'));
    await tester.pumpAndSettle();
    await tester.showKeyboard(find.byType(EditableText).last);
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('保存更改')).bottom, lessThanOrEqualTo(844 - 336));
    await tester.ensureVisible(find.text('结束全部会话并归档'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('结束全部会话并归档')).bottom, lessThanOrEqualTo(844 - 336));
    tester.view.viewInsets = FakeViewPadding.zero;
    // 「关闭」也是休眠時長的一個選項：按面板底下那一顆。
    await tester.tap(find.widgetWithText(TapButton, '关闭'));
    await tester.pumpAndSettle();

    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => unawaited(showCreateTeamSheet(context, space: space, initialProjectId: 'p1')),
            child: const Center(child: Text('打开新建团队')),
          ),
        ),
        brightness: Brightness.light,
        size: const Size(390, 844),
      ),
    );
    await tester.tap(find.text('打开新建团队'));
    await tester.pumpAndSettle();
    await tester.showKeyboard(find.byType(EditableText).first);
    tester.view.viewInsets = const FakeViewPadding(bottom: 336);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('创建团队')).bottom, lessThanOrEqualTo(844 - 336));
    await tester.ensureVisible(find.text('+ 添加成员'));
    await tester.pumpAndSettle();
    expect(tester.getRect(find.text('+ 添加成员')).bottom, lessThanOrEqualTo(844 - 336));
    expect(tester.takeException(), isNull);
  });

  testWidgets('转派：在按钮旁列出可以接手的成员，选了才送', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api, size: const Size(390, 844));
    await tester.tap(find.text('待处理 (2)'));
    await tester.pumpAndSettle();
    final button = tester.getRect(find.text('转派给其他成员'));
    await tester.tap(find.text('转派给其他成员'));
    await tester.pumpAndSettle();
    expect(posts(api, '/teams/team_1/tasks/task_3/reassign'), isEmpty);
    // 統籌與現在的負責人（審查驗證）不列；選單浮在按鈕旁（下面或上面），不從底部彈出。
    final entry = find.text('后端开发').last;
    final rect = tester.getRect(entry);
    expect((rect.top - button.bottom).abs() < 80 || (button.top - rect.bottom).abs() < 80, isTrue);
    expect(rect.bottom, lessThan(844 - 20));
    expect(find.text('工作中'), findsOneWidget);
    await tester.tap(entry);
    await tester.pumpAndSettle();
    final sent = posts(api, '/teams/team_1/tasks/task_3/reassign').single.$3! as Map;
    expect(sent['assigneeSessionId'], 's_be');
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('重试、停止、保存、归档：失败时说明原因，连点只送一次', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api);

    // 重試送出中再按：只送一次，按鈕轉圈。
    final hold = api.holds['POST /teams/team_1/tasks/task_3/retry'] = Completer<void>();
    await tester.tap(find.text('重试此任务'));
    await tester.pump();
    expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '重试此任务')).busy, isTrue);
    await tester.tap(find.text('重试此任务'), warnIfMissed: false);
    await tester.pump();
    expect(posts(api, '/teams/team_1/tasks/task_3/retry'), hasLength(1));
    api.holds.clear();
    hold.complete();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));

    // 後端回錯：寫它的話；不是後端的錯：不印出例外原文。
    api.failures['POST /teams/team_1/tasks/task_3/retry'] = const ApiError('任务当前的状态无法重试', 400);
    await tester.tap(find.text('重试此任务'));
    await tester.pumpAndSettle();
    expect(find.text('任务当前的状态无法重试'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    api.failures['POST /teams/team_1/tasks/task_1/stop'] = StateError('boom');
    await tester.tap(find.text('停止').first);
    await tester.pumpAndSettle();
    expect(find.text('停止任务失败，请稍后重试'), findsOneWidget);
    expect(find.textContaining('Bad state'), findsNothing);
    await tester.pump(const Duration(seconds: 5));

    // 保存時名稱空白：提示「请输入名称」，不送。
    await tester.tap(find.bySemanticsLabel('团队设置'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText).last, '  ');
    await tester.tap(find.text('保存更改'));
    await tester.pumpAndSettle();
    expect(find.text('请输入名称'), findsOneWidget);
    expect(api.requests.where((r) => r.$1 == 'PATCH'), isEmpty);
    // 保存失敗：原因寫在面板裡。
    await tester.enterText(find.byType(EditableText).last, '新的名称');
    api.failures['PATCH /teams/team_1'] = const ApiError('团队数据读写失败：database is locked', 500);
    await tester.tap(find.text('保存更改'));
    await tester.pumpAndSettle();
    expect(find.text('团队数据读写失败：database is locked'), findsOneWidget);
    api.failures.clear();

    // 歸檔送出中再按：只送一次。
    final archiving = api.holds['PATCH /teams/team_1'] = Completer<void>();
    await tester.tap(find.text('仅归档团队'));
    await tester.pump();
    await tester.tap(find.text('仅归档团队'), warnIfMissed: false);
    await tester.tap(find.text('结束全部会话并归档'), warnIfMissed: false);
    await tester.pump();
    expect(api.requests.where((r) => r.$1 == 'PATCH' && (r.$3! as Map)['archived'] == true), hasLength(1));
    archiving.complete();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  // ── 任務可以「不再处理」，待处理只列現在要處理的 ──

  // 電腦 1280×860 與手機 390×844、淺色與深色各看一次；設了 TAP_TEAM_SHOTS 時另存截圖（有暫停任務的「待处理」、
  // 按了不再处理之後、檢查器的「已取消」一組）。
  for (final size in const [Size(1280, 860), Size(390, 844)]) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      final mode = size.width < 768 ? 'mobile' : 'desktop';
      testWidgets('不再处理：待处理只列现在要处理的，已取消的收在检查器最下面并可重试（$mode ${brightness.name}）', (tester) async {
        final api = _TeamApi();
        // #1 停過一次、之後已重試（執行中）：舊的恢復卡不再列在「待处理」。
        api.append({
          'kind': 'recovery',
          'sessionId': 's_be',
          'taskId': 'task_1',
          'payload': {'taskCode': '#1', 'taskTitle': '补全 teams REST 接口与增量推送', 'text': '已停止任务 #1，可重试或转派给其他成员'},
        });
        // #3 暫停過兩次：只列最後一張。
        api.append({
          'kind': 'recovery',
          'sessionId': 's_qa',
          'taskId': 'task_3',
          'payload': {'taskCode': '#3', 'taskTitle': '回归登录集成测试与权限校验', 'text': '已停止任务 #3，可重试或转派给其他成员'},
        });
        final space = _FakeSpace(api)..capabilities = const {'teamTaskCancel': true};
        await openTeam(tester, api, space: space, brightness: brightness, size: size);
        final mobile = size.width < 768;

        // 頁頂與篩選膠囊的數目跟清單一致：一張審批卡加 #3 最後一張恢復卡。
        expect(find.text('待处理 (2)'), findsOneWidget);
        expect(find.text(mobile ? '2 待处理' : '2 项待处理'), findsOneWidget);
        if (!mobile) expect(find.text('1 人工作中 · 任务 1/3'), findsOneWidget);
        await tester.tap(find.text('待处理 (2)'));
        await tester.pumpAndSettle();
        expect(find.textContaining('已停止任务 #1', findRichText: true), findsNothing);
        expect(find.textContaining('已停止任务 #3', findRichText: true), findsOneWidget);
        expect(find.textContaining('集成测试在验证会话鉴权时受阻', findRichText: true), findsNothing);
        expect(find.text('重试此任务'), findsOneWidget);
        expect(find.text('不再处理'), findsOneWidget);
        if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('$dir/dismiss-action-$mode-${brightness.name}.png'),
          );
        }

        // 按下「不再处理」：不另外確認，送出中那一顆轉圈、同一個任務的其他按鈕按不下，連點只送一次。
        final hold = api.holds['POST /teams/team_1/tasks/task_3/cancel'] = Completer<void>();
        await tester.tap(find.text('不再处理'));
        await tester.pump();
        expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '不再处理')).busy, isTrue);
        expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '重试此任务')).onPressed, isNull);
        await tester.tap(find.text('不再处理'), warnIfMissed: false);
        await tester.pump();
        expect(posts(api, '/teams/team_1/tasks/task_3/cancel'), hasLength(1));
        api.holds.clear();
        hold.complete();
        await tester.pumpAndSettle();
        expect(find.text('已取消任务 #3'), findsOneWidget);
        // 取消之後「待处理」只剩審批卡，數目跟著少；已取消的任務不算在「任务 x/y」裡。
        expect(find.text('待处理 (1)'), findsOneWidget);
        expect(find.textContaining('已停止任务 #3', findRichText: true), findsNothing);
        expect(find.text('重试此任务'), findsNothing);
        expect(find.text('允许'), findsOneWidget);
        if (!mobile) expect(find.text('1 人工作中 · 任务 1/2'), findsOneWidget);
        if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('$dir/dismiss-after-$mode-${brightness.name}.png'),
          );
        }
        // 手機上提示浮在篩選列上面：等它收起再按。
        await tester.pump(const Duration(seconds: 8));
        await tester.pumpAndSettle();

        // 「全部动态」看得到取消的記錄，卡頭寫「已取消」。
        await tester.tap(find.text('全部动态'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.textContaining('已取消任务 #3，不再处理', findRichText: true),
          200,
          scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down).first,
        );
        expect(find.text('已取消'), findsWidgets);

        // 檢查器：已取消的收在最下面一組，預設收起，展開後每列有「重试」。
        await tester.tap(find.bySemanticsLabel('切换检查器'));
        await tester.pumpAndSettle();
        expect(find.text('当前任务 (1/2)'), findsOneWidget);
        expect(find.text('已取消 (1)'), findsOneWidget);
        // 時間線的卡片也寫著任務名稱：照展開前後多了一列來看。
        final titled = find.text('回归登录集成测试与权限校验').evaluate().length;
        await tester.ensureVisible(find.text('已取消 (1)'));
        await tester.tap(find.text('已取消 (1)'));
        await tester.pumpAndSettle();
        expect(find.text('回归登录集成测试与权限校验'), findsNWidgets(titled + 1));
        // 執行中的 #1 在檢查器裡有「停止」與「不再处理」。
        expect(find.widgetWithText(TapButton, '不再处理'), findsOneWidget);
        if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('$dir/dismiss-inspector-$mode-${brightness.name}.png'),
          );
        }
        final retry = find.widgetWithText(TapButton, '重试').last;
        await tester.ensureVisible(retry);
        await tester.tap(retry);
        await tester.pumpAndSettle();
        expect(posts(api, '/teams/team_1/tasks/task_3/retry'), hasLength(1));
        await tester.pump(const Duration(seconds: 5));
        expect(tester.takeException(), isNull);
      });
    }
  }

  for (final size in [const Size(1280, 1800), const Size(390, 1400)]) {
    testWidgets('任务分页依状态分组：需要处理、进行中，本批已完成与历史任务收起，可搜索（${size.width.toInt()}）', (tester) async {
      final api = _TeamApi();
      final now = testNow;
      Map<String, Object?> task(
        int n,
        String status, {
        String? batch,
        String? rework,
        String? wait,
        String who = 's_be',
      }) => {
        'id': 'task_x$n',
        'teamId': 'team_1',
        'code': 'T$n',
        'title': '任务 $n 的标题',
        'assigneeSessionId': who,
        'status': status,
        'createdAt': now - 100000 + n,
        'updatedAt': now,
        'batchId': ?batch,
        'reworkOf': ?rework,
        'waitReason': ?wait,
      };
      api.detailJson = {
        ...api.detailJson,
        'tasks': [
          for (var n = 10; n < 40; n++) task(n, 'done', batch: 'B1'),
          task(40, 'done', batch: 'B2'),
          task(41, 'done', batch: 'B2'),
          task(42, 'running', batch: 'B2', rework: 'T40'),
          task(43, 'pending', batch: 'B2', wait: '等待资源：本机可用内存 0.9 GB，低于 1.1 GB'),
          task(44, 'blocked', batch: 'B2', who: 's_qa'),
          task(45, 'done'),
          task(46, 'cancelled', batch: 'B2'),
        ],
        'batches': [
          {
            'id': 'B1',
            'title': '登录改版',
            'status': 'merged',
            'mergedCommit': 'abcdef1234',
            'startedAt': 1,
            'updatedAt': 2,
            'endedAt': 2,
          },
          {'id': 'B2', 'title': '设置页', 'status': 'running', 'startedAt': 3, 'updatedAt': 4},
        ],
      };
      await openTeam(tester, api, size: size);
      await tester.tap(find.bySemanticsLabel('切换检查器'));
      await tester.pumpAndSettle();

      expect(find.text('当前任务 (33/36)'), findsOneWidget);
      expect(find.text('需要处理 (1)'), findsOneWidget);
      expect(find.text('进行中 (2)'), findsOneWidget);
      // 進行中的列寫負責成員、狀態與返工來源。
      expect(find.text('后端开发 · 执行中 · T40 的返工'), findsOneWidget);
      expect(find.text('后端开发 · 等待资源'), findsOneWidget);
      expect(find.text('审查验证 · 已暂停'), findsOneWidget);
      // 收起的組：已完成的任務不攤開。
      expect(find.text('本批 B2 已完成 2/5'), findsOneWidget);
      expect(find.text('历史任务 (31)'), findsOneWidget);
      expect(find.text('已取消 (1)'), findsOneWidget);
      expect(find.text('任务 41 的标题'), findsNothing);
      expect(find.text('任务 10 的标题'), findsNothing);

      await tester.ensureVisible(find.text('本批 B2 已完成 2/5'));
      await tester.tap(find.text('本批 B2 已完成 2/5'));
      await tester.pumpAndSettle();
      expect(find.text('任务 41 的标题'), findsOneWidget);

      await tester.ensureVisible(find.text('历史任务 (31)'));
      await tester.tap(find.text('历史任务 (31)'));
      await tester.pumpAndSettle();
      // 由新到舊平鋪；已結束的批次寫出標題與合入的提交，沒有批次的不寫。
      expect(find.text('任务 45 的标题'), findsOneWidget);
      expect(find.text('后端开发 · 已完成'), findsWidgets);
      expect(find.text('后端开发 · 已完成 · 登录改版 · 已合入 abcdef1'), findsWidgets);
      expect(tester.getTopLeft(find.text('任务 45 的标题')).dy, lessThan(tester.getTopLeft(find.text('任务 39 的标题')).dy));

      // 搜尋：跨分組平鋪；清空後回到分組。
      final search = find.descendant(of: find.byType(TeamInspector), matching: find.byType(EditableText));
      await tester.ensureVisible(search);
      await tester.enterText(search, 't1');
      await tester.pumpAndSettle();
      expect(find.text('搜索结果 (10)'), findsOneWidget);
      expect(find.text('任务 10 的标题'), findsOneWidget);
      expect(find.text('需要处理 (1)'), findsNothing);
      await tester.enterText(search, '不存在');
      await tester.pumpAndSettle();
      expect(find.text('没有匹配的任务'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('清除搜索'));
      await tester.pumpAndSettle();
      expect(find.text('需要处理 (1)'), findsOneWidget);
      if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/tasks-tab-${size.width.toInt()}.png'));
      }
      await tester.pump(const Duration(seconds: 5));
    });
  }

  testWidgets('收到仅带未结束批次的团队推送与增量更新后，历史任务仍写出批次标题与合入提交', (tester) async {
    final api = _TeamApi();
    final now = testNow;
    const openB2 = {'id': 'B2', 'title': '设置页', 'status': 'running', 'startedAt': 30, 'updatedAt': 40};
    api.detailJson = {
      ...api.detailJson,
      'revision': 10,
      'tasks': [
        {
          'id': 'task_b0',
          'teamId': 'team_1',
          'code': 'T1',
          'title': '初版任务',
          'assigneeSessionId': 's_be',
          'status': 'done',
          'createdAt': now - 90000,
          'updatedAt': now - 1000,
          'batchId': 'B0',
        },
        {
          'id': 'task_b1a',
          'teamId': 'team_1',
          'code': 'T2',
          'title': '登录任务一',
          'assigneeSessionId': 's_be',
          'status': 'done',
          'createdAt': now - 80000,
          'updatedAt': now - 50000,
          'batchId': 'B1',
        },
        {
          'id': 'task_b1b',
          'teamId': 'team_1',
          'code': 'T3',
          'title': '登录任务二',
          'assigneeSessionId': 's_qa',
          'status': 'done',
          'createdAt': now - 70000,
          'updatedAt': now - 40000,
          'batchId': 'B1',
        },
        {
          'id': 'task_b2',
          'teamId': 'team_1',
          'code': 'T4',
          'title': '设置页拆分',
          'assigneeSessionId': 's_be',
          'status': 'running',
          'createdAt': now - 20000,
          'updatedAt': now - 5000,
          'batchId': 'B2',
        },
      ],
      'batches': [
        {
          'id': 'B0',
          'title': '初版骨架',
          'status': 'merged',
          'mergedCommit': '1122334455',
          'startedAt': 1,
          'updatedAt': 5,
          'endedAt': 5,
        },
        {
          'id': 'B1',
          'title': '登录改版',
          'status': 'merged',
          'mergedCommit': 'abcdef1234',
          'startedAt': 10,
          'updatedAt': 20,
          'endedAt': 20,
        },
        openB2,
      ],
    };
    final space = _FakeSpace(api)
      ..teams = [
        TeamSummary.fromJson({
          ...api.detailJson,
          'batches': const [openB2],
        }),
      ];
    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('历史任务 (3)'));
    await tester.pumpAndSettle();
    void expectNotes() {
      expect(find.text('后端开发 · 已完成 · 登录改版 · 已合入 abcdef1'), findsOneWidget);
      expect(find.text('审查验证 · 已完成 · 登录改版 · 已合入 abcdef1'), findsOneWidget);
      expect(find.text('后端开发 · 已完成 · 初版骨架 · 已合入 1122334'), findsOneWidget);
    }

    expectNotes();

    // 1. 收到修訂號較新、僅帶未結束批次 B2 的推送摘要（無新時間線事件）：歷史任務仍寫出批次標題與合入提交。
    space.putTeam(
      TeamSummary.fromJson({
        ...api.detailJson,
        'revision': 50,
        'batches': const [openB2],
      }),
    );
    await tester.pumpAndSettle();
    expectNotes();

    // 2. 新增時間線事件且推送修訂號（99）先更新至與詳情一致（_adopt 不替換 summary）：增量刷新後仍不遺失。
    api.append({
      'kind': 'system',
      'payload': {'text': '成员状态已同步'},
    });
    api.detailJson = {...api.detailJson, 'revision': 99};
    space.putTeam(
      TeamSummary.fromJson({
        ...api.detailJson,
        'revision': 99,
        'batches': const [openB2],
      }),
    );
    await tester.pumpAndSettle();
    expectNotes();
    expect(tester.takeException(), isNull);
  });

  testWidgets('批次改成已合入（后端只升修订号、不写事件）：不刷新页面也移出「本批」，历史任务写出合入提交', (tester) async {
    final api = _TeamApi();
    final now = testNow;
    const openB2 = {'id': 'B2', 'title': '设置页', 'status': 'running', 'startedAt': 30, 'updatedAt': 40};
    Map<String, Object?> doneTask(String id, String code) => {
      'id': id,
      'teamId': 'team_1',
      'code': code,
      'title': '设置页任务 $code',
      'assigneeSessionId': 's_be',
      'status': 'done',
      'createdAt': now - 20000,
      'updatedAt': now - 5000,
      'batchId': 'B2',
    };
    api.detailJson = {
      ...api.detailJson,
      'revision': 10,
      'tasks': [doneTask('task_b2a', 'T4'), doneTask('task_b2b', 'T5')],
      'batches': const [openB2],
    };
    final space = _FakeSpace(api)
      ..teams = [
        TeamSummary.fromJson({
          ...api.detailJson,
          'batches': const [openB2],
        }),
      ];
    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    expect(find.text('本批 B2 已完成 2/2'), findsOneWidget);
    final reads = api.requests.where((request) => request.$1 == 'GET' && request.$2.startsWith('/teams/team_1')).length;

    // 統籌把 B2 標成已合入：後端只升修訂號，推送的摘要不再帶 B2，沒有新的團隊事件。
    api.detailJson = {
      ...api.detailJson,
      'revision': 11,
      'batches': const [
        {
          'id': 'B2',
          'title': '设置页',
          'status': 'merged',
          'mergedCommit': 'feedbee123',
          'startedAt': 30,
          'updatedAt': 60,
          'endedAt': 60,
        },
      ],
    };
    space.putTeam(TeamSummary.fromJson({...api.detailJson, 'batches': const []}));
    await tester.pumpAndSettle();
    // 開著的批次變了：增量重讀詳情一次，B2 的任務移到「历史任务」。
    expect(
      api.requests.where((request) => request.$1 == 'GET' && request.$2.startsWith('/teams/team_1')).length,
      reads + 1,
    );
    expect(find.text('本批 B2 已完成 2/2'), findsNothing);
    await tester.tap(find.text('历史任务 (2)'));
    await tester.pumpAndSettle();
    expect(find.text('后端开发 · 已完成 · 设置页 · 已合入 feedbee'), findsNWidgets(2));

    // 只改標題、更新時間（開著的批次編號與狀態不變）：不另外重讀。
    space.putTeam(TeamSummary.fromJson({...api.detailJson, 'revision': 12, 'batches': const []}));
    await tester.pumpAndSettle();
    expect(
      api.requests.where((request) => request.$1 == 'GET' && request.$2.startsWith('/teams/team_1')).length,
      reads + 1,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('任务标题提示框：桌面套用主题样式且排除重复读屏语义，手机触屏不挂 Tooltip', (tester) async {
    final api = _TeamApi();
    await openTeam(
      tester,
      api,
      size: const Size(1280, 900),
      wrap: (child) => UiScale(touch: false, child: child),
    );
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();

    final tooltips = tester.widgetList<Tooltip>(
      find.descendant(of: find.byType(TeamInspector), matching: find.byType(Tooltip)),
    );
    expect(tooltips, isNotEmpty);
    for (final tip in tooltips) {
      expect(tip.excludeFromSemantics, isTrue);
      expect(tip.decoration, isA<BoxDecoration>());
    }

    // 切換為手機觸屏模式：任務標題不掛 Tooltip，長按不彈出提示框。
    await openTeam(
      tester,
      api,
      size: const Size(390, 844),
      wrap: (child) => UiScale(touch: true, child: child),
    );
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byType(TeamInspector), matching: find.byType(Tooltip)), findsNothing);
    await tester.longPress(find.text('补全 teams REST 接口与增量推送').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧的后端没有「不再处理」的接口时不显示按钮', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api);
    // 舊的後端：capabilities 沒寫、也沒有已取消的資料，時間線與檢查器都不放。
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    expect(find.text('当前任务 (1/3)'), findsOneWidget);
    expect(find.text('不再处理'), findsNothing);
    expect(find.text('重试此任务'), findsOneWidget);
  });

  testWidgets('检查器的「不再处理」送出接口，失败时说明原因', (tester) async {
    final api2 = _TeamApi();
    final space = _FakeSpace(api2)..capabilities = const {'teamTaskCancel': true};
    await openTeam(tester, api2, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    // 時間線的恢復列一顆、檢查器執行中的 #1 與已暫停的 #3 各一顆。
    expect(find.widgetWithText(TapButton, '不再处理'), findsNWidgets(3));
    // 照畫面的順序：時間線的恢復列（#3）、檢查器的 #3、檢查器的 #1（檢查器的任務從新到舊排）。
    await tester.tap(find.widgetWithText(TapButton, '不再处理').at(2));
    await tester.pumpAndSettle();
    expect(posts(api2, '/teams/team_1/tasks/task_1/cancel'), hasLength(1));
    expect(find.text('已取消任务 #1'), findsOneWidget);
    expect(find.text('已取消 (1)'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));

    // 失敗時說明原因。
    api2.failures['POST /teams/team_1/tasks/task_3/cancel'] = const ApiError('任务已完成，无法取消', 400);
    await tester.tap(find.widgetWithText(TapButton, '不再处理').first);
    await tester.pumpAndSettle();
    expect(find.text('任务已完成，无法取消'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  // ── 一則訊息一組，下面列出所有角色的氣泡 ──

  /// 新版後端的團隊：成員帶 activity 一欄，時間線有 reply 事件。兩則訊息、四位成員（工作中、休息中、有審批、
  /// 有暫停任務各一）。
  void useRounds(_TeamApi api, {int extraReplies = 0}) {
    final now = testNow;
    final members = [
      for (final raw in api.detailJson['members']! as List)
        {
          ...(raw as Map).cast<String, Object?>(),
          'activity': raw['sessionId'] == 's_be'
              ? {'kind': 'command', 'text': 'cargo test --lib teams::tests', 'at': now - 5000}
              : null,
        },
      {
        'sessionId': 's_fe',
        'displayName': '前端开发',
        'role': 'member',
        'useWorktree': true,
        'sortOrder': 3,
        'agent': 'claude',
        'status': 'running',
        'liveState': 'sleeping',
        'activity': null,
      },
    ];
    Map<String, Object?> ev(int seq, String kind, Map<String, Object?> payload, {String? sid, String? task}) => {
      'seq': seq,
      'teamId': 'team_1',
      'kind': kind,
      'sessionId': ?sid,
      'taskId': ?task,
      'createdAt': now - 100000 + seq * 1000,
      'payload': payload,
    };
    final events = [
      ev(1, 'system', {'text': '已创建团队「登录与设置重构组」，共 4 名成员'}),
      ev(2, 'user_msg', {'targetName': '架构统筹', 'text': '请先拆分团队后端接口与 Flutter 页面任务。'}, sid: 's_lead'),
      ev(3, 'reply', {'text': '已拆分为 2 项任务，分别派给后端开发与审查验证。', 'key': 'r1', 'at': now - 97000}, sid: 's_lead'),
      ev(4, 'dispatch', {'text': '已将任务 #1 分派给「后端开发」：补全 teams REST 接口与增量推送'}, sid: 's_lead', task: 'task_1'),
      ev(5, 'reply', {'text': '开始补全 **teams** 接口。', 'key': 'r2', 'at': now - 95000}, sid: 's_be', task: 'task_1'),
      ev(
        6,
        'member_update',
        {
          'text': '开始补全 **teams** 接口。',
          'autoProjected': true,
          'replyKey': 'r2',
          'filesChanged': 2,
          'filesScope': 'branch',
          'taskCode': '#1',
          'taskTitle': '补全 teams REST 接口与增量推送',
        },
        sid: 's_be',
        task: 'task_1',
      ),
      ev(7, 'reply', {'text': '集成测试在验证会话鉴权时受阻。', 'key': 'r3', 'at': now - 93000}, sid: 's_qa', task: 'task_3'),
      ev(
        8,
        'task_blocked',
        {'taskCode': '#3', 'taskTitle': '回归登录集成测试与权限校验', 'text': '测试环境缺少 mock token，需要重试或转派。'},
        sid: 's_qa',
        task: 'task_3',
      ),
      ev(9, 'user_msg', {'targetName': '架构统筹', 'text': '继续推进，先跑单测。'}, sid: 's_lead'),
      ev(10, 'reply', {'text': '正在跑单测。', 'key': 'r4', 'at': now - 90000}, sid: 's_be', task: 'task_1'),
      for (var i = 0; i < extraReplies; i++)
        ev(
          11 + i,
          'reply',
          {'text': '第 ${i + 1} 段输出\n\n${List.filled(6, '一行说明').join('\n\n')}', 'key': 'x$i', 'at': now - 80000 + i},
          sid: 's_be',
          task: 'task_1',
        ),
      ev(
        11 + extraReplies,
        'approval',
        {
          'approvalId': 'ap_101',
          'tool': 'Bash',
          'summary': 'cargo test --lib teams::tests',
          'detail': 'cargo test --lib teams::tests',
          'detailKind': 'command',
          'resolved': false,
        },
        sid: 's_be',
        task: 'task_1',
      ),
      ev(12 + extraReplies, 'system', {'text': '已通知统筹：「后端开发」完成了 #1 的一轮工作', 'notice': true}, sid: 's_lead'),
    ];
    api.detailJson = {
      ...api.detailJson,
      'members': members,
      'events': events,
      'lastSeq': events.length,
      'stats': {'totalTasks': 3, 'doneTasks': 1, 'runningMembers': 1, 'waitingApprovals': 1, 'blockedTasks': 1},
    };
  }

  testWidgets('旧的后端没有回复事件时照原本的时间线显示', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api);
    expect(find.text('休息中'), findsNothing);
    expect(find.textContaining('已完成 SQLite 四张表', findRichText: true), findsOneWidget);
  });

  // ── 右側欄分成任务、成员、验证、分支改动；角色說明與驗證 ──

  /// 新版後端：成員帶 rolePrompt 一欄、有驗證佇列（capabilities.teamVerify）。
  _FakeSpace useRolesAndVerify(_TeamApi api) {
    final now = testNow;
    api.detailJson = {
      ...api.detailJson,
      'stats': {...(api.detailJson['stats']! as Map).cast<String, Object?>(), 'verifyRunning': 1, 'verifyQueued': 1},
      'members': [
        for (final raw in api.detailJson['members']! as List)
          {
            ...(raw as Map).cast<String, Object?>(),
            'rolePrompt': switch (raw['sessionId']) {
              's_lead' => '负责拆分需求、分派任务并验收成员的结果。\n第二行说明',
              's_qa' => '负责审查代码与测试。',
              _ => null,
            },
          },
      ],
    };
    api.verifyJson = {
      'verify': [
        {'name': '后端测试', 'command': 'cd server && cargo test', 'group': 'build'},
        {'name': '格式检查', 'command': 'sleep 3 && echo ok', 'group': 'light'},
      ],
      'jobs': [
        {
          'jobId': 'job-run',
          'name': '后端测试',
          'group': 'build',
          'status': 'running',
          'requesters': ['s_be'],
          'commit': 'abcdef1234567',
          'queuedAt': now - 60000,
          'startedAt': now - 30000,
          'durationMs': 30000,
          'tail': '',
        },
        {
          'jobId': 'job-wait',
          'name': '后端测试',
          'group': 'build',
          'status': 'queued',
          'requesters': [],
          'queuedAt': now - 20000,
          'durationMs': 0,
          'tail': '',
        },
        {
          'jobId': 'job-fail',
          'sourceDir': '/project/worktrees/backend',
          'branch': 'team/backend',
          'name': '格式检查',
          'group': 'light',
          'status': 'failed',
          'requesters': ['s_qa'],
          'commit': '1234567abcdef',
          'queuedAt': now - 400000,
          'startedAt': now - 300000,
          'finishedAt': now - 297000,
          'exitCode': 1,
          'durationMs': 3000,
          'tail': 'error: formatting',
        },
        {
          'jobId': 'job-pass',
          'name': '后端测试',
          'group': 'build',
          'status': 'passed',
          'requesters': [],
          'queuedAt': now - 900000,
          'startedAt': now - 800000,
          'finishedAt': now - 700000,
          'exitCode': 0,
          'durationMs': 100000,
          'tail': 'ok',
        },
      ],
    };
    api.verifyLogs['job-fail'] = '\$ sleep 3 && exit 1\nchecking format…\nerror: app/lib/main.dart needs formatting\n';
    final space = _FakeSpace(api)..capabilities = const {'teamTaskCancel': true, 'teamVerify': true};
    space.teams = [TeamSummary.fromJson(api.detailJson)];
    return space;
  }

  testWidgets('右侧栏分成任务、成员、验证、分支改动四个分页；成员分页显示角色说明的第一行', (tester) async {
    final api = _TeamApi();
    final space = useRolesAndVerify(api);
    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();

    for (final tab in ['任务', '成员', '验证', '分支改动']) {
      expect(find.bySemanticsLabel(tab), findsOneWidget);
    }
    // 頁頂寫驗證進行中的數目。
    expect(find.text('验证 2 项进行中'), findsOneWidget);
    // 「任务」只有任務，沒有成員。
    expect(find.text('当前任务 (1/3)'), findsOneWidget);
    expect(find.textContaining('群成员'), findsNothing);

    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    expect(find.text('群成员 (3)'), findsOneWidget);
    expect(find.textContaining('当前任务'), findsNothing);
    // 角色說明只寫第一行；沒有的寫「未设置角色说明」；點整列進詳情維護，不再單獨放「编辑角色说明」連結。
    expect(find.text('负责拆分需求、分派任务并验收成员的结果。'), findsOneWidget);
    expect(find.textContaining('第二行说明'), findsNothing);
    expect(find.text('未设置角色说明'), findsOneWidget);
    expect(find.text('编辑角色说明'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧的后端没有角色说明与验证时不显示编辑入口与「验证」分页', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('验证'), findsNothing);
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    expect(find.text('编辑角色说明'), findsNothing);
    expect(find.text('未设置角色说明'), findsNothing);
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(find.byType(TeamMemberDetail), findsOneWidget);
    expect(find.text('角色说明'), findsNothing);
  });

  testWidgets('后端宣告 teamMemberRename 时成员详情可以改名：只送 displayName，返回列表后卡片换成新名称', (tester) async {
    final api = _TeamApi();
    final space = useRolesAndVerify(api)..capabilities = const {'teamVerify': true, 'teamMemberRename': true};
    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    final field = find.descendant(
      of: find.byKey(const ValueKey('member-name-field')),
      matching: find.byType(EditableText),
    );
    expect(field, findsOneWidget);
    await tester.enterText(field, ' 接口开发 ');
    await tester.pump();
    await tester.tap(find.widgetWithText(TapButton, '保存名称'));
    await tester.pumpAndSettle();
    expect(find.text('已保存'), findsOneWidget);
    final patch = api.requests.where((r) => r.$1 == 'PATCH' && r.$2 == '/teams/team_1/members/s_be').single;
    expect(patch.$3, {'displayName': '接口开发'});
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('^查看「接口开发」的设置')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员详情就地编辑角色说明：保存送 PATCH，写「已保存」；超过 4000 字不送出；保存失败写出原因', (tester) async {
    final api = _TeamApi();
    final space = useRolesAndVerify(api);
    final openedSessions = await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();

    // 點擊「后端开发」列：在同一個右側欄打開成員詳情，不跳轉會話也不彈新視窗。
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(openedSessions, isEmpty);
    expect(find.byType(TeamMemberDetail), findsOneWidget);
    expect(find.text('角色说明'), findsOneWidget);
    expect(find.text(teamRolePromptNote), findsOneWidget);
    // 詳情裡另有名稱欄，角色說明的欄位照編輯器找。
    final field = find.descendant(of: find.byType(TeamMemberRolePromptEditor), matching: find.byType(EditableText));

    // 超過 4000 字：提示，「保存」按不下，不送。
    await tester.enterText(field, '长' * 4001);
    await tester.pump();
    expect(find.text('角色说明最多 4000 字'), findsOneWidget);
    expect(tester.widget<TapButton>(find.widgetWithText(TapButton, '保存')).onPressed, isNull);
    expect(api.requests.where((r) => r.$1 == 'PATCH'), isEmpty);

    // 保存失敗：寫出原因。
    api.failures['PATCH /teams/team_1/members/s_be'] = const ApiError('成员不在团队中', 404);
    await tester.enterText(field, '负责后端接口与数据。');
    await tester.pump();
    await tester.tap(find.widgetWithText(TapButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text('保存失败：成员不在团队中'), findsOneWidget);
    api.failures.clear();

    // 保存：送出改好的字，寫「已保存」，返回成員清單後換成新的第一行。
    final hold = api.holds['PATCH /teams/team_1/members/s_be'] = Completer<void>();
    await tester.tap(find.widgetWithText(TapButton, '保存'));
    await tester.pump();
    expect(find.text('正在保存…'), findsOneWidget);
    api.holds.clear();
    hold.complete();
    await tester.pumpAndSettle();
    expect(find.text('已保存'), findsOneWidget);
    final patch = api.requests.where((r) => r.$1 == 'PATCH' && r.$2 == '/teams/team_1/members/s_be').last;
    expect((patch.$3! as Map)['rolePrompt'], '负责后端接口与数据。');
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();
    expect(find.text('负责后端接口与数据。'), findsOneWidget);
    expect(find.text('未设置角色说明'), findsNothing);
    expect(openedSessions, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('右侧栏点击成员列就地打开设置不跳转会话，点击「进入会话」或「启动并进入」才跳转，并可查看模型权限与过程', (tester) async {
    final api = _TeamApi();
    final space = useRolesAndVerify(api);
    final members = [
      for (final raw in api.detailJson['members']! as List)
        Map<String, Object?>.from((raw as Map).cast<String, Object?>()),
    ];
    members[1] = {
      ...members[1],
      'args': ['--model', 'gpt-5.4', '-c', 'model_reasoning_effort="high"', '--full-auto'],
      'profile': '主力账号',
      'cliStatus': {'model': 'gpt-5.4', 'contextPercent': 42},
    };
    members.add({
      'sessionId': 'pending:fe',
      'displayName': '前端开发',
      'role': 'member',
      'useWorktree': true,
      'sortOrder': 3,
      'agent': 'claude',
      'status': 'standby',
      'liveState': 'standby',
      'pendingApprovals': 0,
      'queueLength': 0,
      'args': ['--model', 'opus', '--permission-mode', 'plan'],
      'rolePrompt': '负责前端界面实现。',
    });
    api.detailJson = {...api.detailJson, 'members': members};
    space.teams = [TeamSummary.fromJson(api.detailJson)];

    final openedSessions = await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();

    // 成員清單的卡片寫模型與思考強度；讀屏念卡片時也念到這一行（併在卡片按鈕的標籤裡）。
    final modelLine = find.byKey(const ValueKey('member-model-line:s_be'));
    expect(modelLine, findsOneWidget);
    expect(tester.widget<Text>(modelLine).data, 'GPT-5.4 · High');
    final semantics = tester.ensureSemantics();
    expect(tester.getSemantics(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置'))).label, contains('GPT-5.4 · High'));
    semantics.dispose();

    // 點擊「后端开发」列：進入詳情頁，不跳轉會話。
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(openedSessions, isEmpty);
    final detail = find.byType(TeamMemberDetail);
    expect(detail, findsOneWidget);
    // 這個後端沒有宣告 teamMemberRename（舊後端只送名稱會回 422）：名稱只顯示、不能改。
    expect(find.byKey(const ValueKey('member-name-field')), findsNothing);
    expect(find.descendant(of: detail, matching: find.text('名称')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.text('状态与操作')), findsOneWidget);
    // 模型與權限併進「成员信息」（名稱、工具、模型、思考強度、審批模式），排在狀態之後、評價之前。
    expect(find.descendant(of: detail, matching: find.text('成员信息')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.byType(TeamMemberStatusInline)), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.text('GPT-5.4')), findsWidgets);
    expect(find.descendant(of: detail, matching: find.text('High')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.text('主力账号')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '进入会话')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '查看过程')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '移出成员')), findsOneWidget);

    // 點擊「进入会话」才觸發跳轉會話。
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '进入会话')));
    await tester.pumpAndSettle();
    expect(openedSessions, ['s_be']);

    // 返回清單，點統籌：不顯示「移出成员」。
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「架构统筹」的设置')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '移出成员')), findsNothing);
    expect(find.descendant(of: detail, matching: find.textContaining('第二行说明')), findsOneWidget);

    // 返回清單，點待啟動成員：顯示「启动并进入」與「唤醒」、不顯示「查看过程」，點「启动并进入」喚醒並進入。
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「前端开发」的设置')));
    await tester.pumpAndSettle();
    expect(openedSessions, ['s_be']);
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '启动并进入')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '唤醒')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '查看过程')), findsNothing);
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '启动并进入')));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/members/pending%3Afe/wake'), isTrue);
    expect(openedSessions.length, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机 390 宽推入团队面板：点击成员列留在同一页内维护角色说明，点「进入会话」才跳转', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = useRolesAndVerify(api);
    final openedSessions = <String>[];
    await tester.pumpWidget(
      _app(
        UiScale(
          touch: true,
          child: TeamScreen(
            teamId: 'team_1',
            space: space,
            plugins: const [],
            onOpenSession: openedSessions.add,
            onArchived: () {},
          ),
        ),
        brightness: Brightness.light,
        size: const Size(390, 844),
      ),
    );
    await tester.pumpAndSettle();

    // 打開手機推入的團隊面板並切到「成员」。
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();

    // 點擊「后端开发」：留在同一個推入頁內展開詳情，不跳會話，也不另開新彈窗。
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(openedSessions, isEmpty);
    expect(find.byType(TeamMemberDetail), findsOneWidget);

    // 就地修改角色說明並保存。
    // 詳情裡另有名稱欄，角色說明的欄位照編輯器找。
    final field = find.descendant(of: find.byType(TeamMemberRolePromptEditor), matching: find.byType(EditableText));
    await tester.enterText(field, '手机端更新的角色说明');
    await tester.pump();
    // 角色說明排在成員資訊之後，手機上先捲到「保存」。
    await tester.ensureVisible(find.widgetWithText(TapButton, '保存'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TapButton, '保存'));
    await tester.pumpAndSettle();
    expect(find.text('已保存'), findsOneWidget);

    // 點擊「进入会话」才關閉推入頁並跳轉（剛才捲到下面的角色說明，先捲回按鈕）。
    await tester.ensureVisible(find.widgetWithText(TapButton, '进入会话'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(TapButton, '进入会话'));
    await tester.pumpAndSettle();
    expect(openedSessions, ['s_be']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员评价：旧后端无 teamReviews 能力时不显示评价按钮与区块', (tester) async {
    final legacyApi = _TeamApi();
    await openTeam(tester, legacyApi);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TapButton, '请求评价'), findsNothing);
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(find.text('工作评价'), findsNothing);
    expect(find.widgetWithText(TapButton, '请求评价'), findsNothing);
    expect(legacyApi.requests.where((r) => r.$2.contains('/reviews')), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员评价：支持请求全部与单一成员、去重提示、等待标记与历次评价（不轮询），统筹本人不显示', (tester) async {
    final api = _TeamApi();
    final members = [
      for (final raw in api.detailJson['members']! as List)
        Map<String, Object?>.from((raw as Map).cast<String, Object?>()),
    ];
    members[1] = {
      ...members[1],
      'latestReview': {'score': 88, 'comment': '接口实现稳妥，并发单测覆盖完整。', 'createdAt': testNow - 1800000},
      'averageScore': 84.5,
      'reviewCount': 2,
    };
    api.detailJson = {...api.detailJson, 'members': members};
    api.memberReviews['s_be'] = [
      {
        'id': 'rev_2',
        'teamId': 'team_1',
        'memberSessionId': 's_be',
        'reviewerSessionId': 's_lead',
        'score': 88,
        'comment': '接口实现稳妥，并发单测覆盖完整。',
        'createdAt': testNow - 1800000,
        'requestId': 'req_old',
      },
      {
        'id': 'rev_1',
        'teamId': 'team_1',
        'memberSessionId': 's_be',
        'reviewerSessionId': 's_lead',
        'score': 81,
        'comment': '初版设计清晰，可补充边界校验。',
        'createdAt': testNow - 86400000,
        'requestId': null,
      },
    ];
    // 預先讓「审查验证」已在等待評價，測全部請求時的去重回饋。
    api.pendingReviewIds.add('s_qa');

    final space = _FakeSpace(api)..capabilities = const {'teamReviews': true};
    space.teams = [TeamSummary.fromJson(api.detailJson)];
    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();

    // 成員列顯示「后端开发」的最近分數「88 分」，頂部有「请求评价」按鈕。
    expect(find.text('88 分'), findsOneWidget);
    expect(find.widgetWithText(TapButton, '请求评价'), findsOneWidget);

    // 點擊頂部「请求评价」：送 POST /reviews/request（不帶 members），並提示去重結果。
    await tester.tap(find.widgetWithText(TapButton, '请求评价'));
    await tester.pumpAndSettle();
    final allReq = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/reviews/request').single;
    expect((allReq.$3! as Map).containsKey('members'), isFalse);
    expect(find.textContaining('已请求统筹评价 1 位成员'), findsOneWidget);
    expect(find.textContaining('审查验证'), findsWidgets);
    // 成員列標出「等待统筹评价」。
    expect(find.text('等待统筹评价'), findsNWidgets(2));

    // 點進「后端开发」詳情：只讀一次 GET /reviews?member=s_be（不輪詢），顯示分數、均分、次數、歷次清單與「等待统筹评价」。
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    final detail = find.byType(TeamMemberDetail);
    expect(find.descendant(of: detail, matching: find.text('工作评价')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.text('等待统筹评价')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.text('均分 84.5 · 共 2 次')), findsOneWidget);
    // 只顯示最新一則；較早的收成「历史评价（1）」，點開才看得到。
    expect(find.descendant(of: detail, matching: find.text('接口实现稳妥，并发单测覆盖完整。')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.text('历史评价（1）')), findsOneWidget);
    expect(find.descendant(of: detail, matching: find.text('初版设计清晰，可补充边界校验。')), findsNothing);
    await tester.tap(find.descendant(of: detail, matching: find.text('历史评价（1）')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: detail, matching: find.text('初版设计清晰，可补充边界校验。')), findsOneWidget);
    expect(api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/teams/team_1/reviews?member=s_be').length, 1);

    // 等待一段時間確認不會輪詢 GET /reviews。
    await tester.pump(const Duration(seconds: 10));
    expect(api.requests.where((r) => r.$1 == 'GET' && r.$2 == '/teams/team_1/reviews?member=s_be').length, 1);

    // 在詳情裡再次點「请求评价」：送出單一成員 ['s_be']，回報已在等待、未重複送出。
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '请求评价')));
    await tester.pumpAndSettle();
    final singleReq = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/reviews/request').last;
    expect((singleReq.$3! as Map)['members'], ['s_be']);
    expect(find.textContaining('已在等待统筹评价，无需重复请求'), findsOneWidget);

    // 返回清單並點統籌本人：完全不顯示「工作评价」與「请求评价」。
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「架构统筹」的设置')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: detail, matching: find.text('工作评价')), findsNothing);
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '请求评价')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员休假：旧后端无 teamVacation 能力时不显示休假区块', (tester) async {
    final api = _TeamApi();
    await openTeam(tester, api);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byType(TeamMemberDetail), matching: find.text('休假')), findsNothing);
    expect(find.widgetWithText(TapButton, '开启休假'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员休假：支持手动销假、固定时区跨日定时回归、修改回归时间、销假、统筹不显示与 @ 休假提示', (tester) async {
    final prevOffset = debugVacationUtcOffset;
    final prevNow = debugVacationNowMs;
    addTearDown(() {
      debugVacationUtcOffset = prevOffset;
      debugVacationNowMs = prevNow;
    });
    // 固定為 UTC+8 且現在時間為 UTC 2026/12/03 14:00（當地 2026/12/03 22:00）。
    debugVacationUtcOffset = const Duration(hours: 8);
    debugVacationNowMs = DateTime.utc(2026, 12, 3, 14, 0).millisecondsSinceEpoch;

    final api = _TeamApi();
    final space = _FakeSpace(api)..capabilities = const {'teamVacation': true};
    space.teams = [TeamSummary.fromJson(api.detailJson)];
    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();

    // 1. 統籌本人不顯示休假區塊。
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「架构统筹」的设置')));
    await tester.pumpAndSettle();
    final detail = find.byType(TeamMemberDetail);
    expect(find.descendant(of: detail, matching: find.text('休假')), findsNothing);
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();

    // 2. 點進「后端开发」開啟休假：先測不選日期（手動銷假）。
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: detail, matching: find.text('休假')), findsOneWidget);
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '开启休假')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '确认休假')));
    await tester.pumpAndSettle();

    final manualReq = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/members/s_be/vacation').single;
    expect((manualReq.$3! as Map)['until'], isNull);
    expect(find.descendant(of: detail, matching: find.text('休假中 · 需手动销假')), findsOneWidget);

    // 3. 修改回歸時間：改用日期選擇器（月曆）與時間選擇器（24 小時滾輪）；不出現「浏览器时区」。
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '修改回归时间')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('定时回归'));
    await tester.pumpAndSettle();
    expect(find.textContaining('浏览器'), findsNothing);
    expect(find.text('按本机时区选择，到期自动回归；不选日期则为手动销假。'), findsOneWidget);

    // 選今天（2026/12/03）＋早於現在的 21:00 被攔截。
    await tester.tap(find.bySemanticsLabel('选择回归日期'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('选择回归日期面板'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('选择 2026-12-03'));
    await tester.pumpAndSettle();
    expect(tester.getSemantics(find.bySemanticsLabel('选择回归日期')).value, '2026-12-03');

    await tester.tap(find.bySemanticsLabel('选择回归时间'));
    await tester.pumpAndSettle();
    final earlyPicker = tester.widget<CupertinoDatePicker>(find.byType(CupertinoDatePicker));
    expect(earlyPicker.use24hFormat, isTrue);
    earlyPicker.onDateTimeChanged(DateTime(2000, 1, 1, 21, 0));
    await tester.pump();
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(tester.getSemantics(find.bySemanticsLabel('选择回归时间')).value, '21:00');

    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '保存回归时间')));
    await tester.pumpAndSettle();
    expect(find.text('回归时间必须晚于当前时间'), findsOneWidget);

    // 改選跨日 2026/12/04 02:30（UTC 12/03 18:30）並確認送出 UTC 毫秒。
    await tester.tap(find.bySemanticsLabel('选择回归日期'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('选择 2026-12-04'));
    await tester.pumpAndSettle();
    expect(tester.getSemantics(find.bySemanticsLabel('选择回归日期')).value, '2026-12-04');

    await tester.tap(find.bySemanticsLabel('选择回归时间'));
    await tester.pumpAndSettle();
    tester.widget<CupertinoDatePicker>(find.byType(CupertinoDatePicker)).onDateTimeChanged(DateTime(2000, 1, 1, 2, 30));
    await tester.pump();
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    expect(tester.getSemantics(find.bySemanticsLabel('选择回归时间')).value, '02:30');

    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '保存回归时间')));
    await tester.pumpAndSettle();

    final timedReq = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/members/s_be/vacation').last;
    expect((timedReq.$3! as Map)['until'], DateTime.utc(2026, 12, 3, 18, 30).millisecondsSinceEpoch);
    expect(find.descendant(of: detail, matching: find.text('休假中 · 12-04 02:30 回归')), findsOneWidget);

    // 3b. 從日期選擇器點「不选日期」會切回手動銷假，送出 until: null。
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '修改回归时间')));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('选择回归日期'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('不选日期'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('选择回归日期'), findsNothing);
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '保存回归时间')));
    await tester.pumpAndSettle();
    final clearedReq = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/members/s_be/vacation').last;
    expect((clearedReq.$3! as Map)['until'], isNull);
    expect(find.descendant(of: detail, matching: find.text('休假中 · 需手动销假')), findsOneWidget);

    // 4. 返回成員列：休假成員預設收合於「已休假（1）」分組，展開後只留狀態行「休假中 · 需手动销假」，不再重複貼獨立「休假」標籤；@ 休假成員顯示提示且仍可送出。
    await tester.tap(find.bySemanticsLabel('返回成员列表'));
    await tester.pumpAndSettle();
    expect(find.text('已休假（1）'), findsOneWidget);
    expect(find.textContaining('休假中 · 需手动销假'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('inspector-vacation-group:team_1')));
    await tester.pumpAndSettle();
    expect(find.textContaining('休假中 · 需手动销假'), findsOneWidget);
    expect(find.text('休假'), findsNothing);

    final composerField = find.descendant(of: find.byType(Composer), matching: find.byType(EditableText));
    await tester.enterText(composerField, '@后端开发 临时看一眼线上日志');
    await tester.pumpAndSettle();
    expect(find.text(teamVacationMentionHint), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/messages'), isTrue);

    // 5. 進詳情手動銷假：送 DELETE /vacation 並清除休假狀態。
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '销假')));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$1 == 'DELETE' && r.$2 == '/teams/team_1/members/s_be/vacation'), isTrue);
    expect(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '开启休假')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员休假：额度已用完且有重置时间时开启休假自动带入重置时间（支持修改）', (tester) async {
    final prevOffset = debugVacationUtcOffset;
    final prevNow = debugVacationNowMs;
    addTearDown(() {
      debugVacationUtcOffset = prevOffset;
      debugVacationNowMs = prevNow;
    });
    debugVacationUtcOffset = const Duration(hours: 8);
    debugVacationNowMs = DateTime.utc(2026, 12, 3, 14, 0).millisecondsSinceEpoch;
    final resetUtc = DateTime.utc(2026, 12, 3, 19, 15).millisecondsSinceEpoch; // UTC+8 -> 12-04 03:15

    final api = _TeamApi();
    final members = [
      for (final raw in api.detailJson['members']! as List)
        Map<String, Object?>.from((raw as Map).cast<String, Object?>()),
    ];
    members[1] = {
      ...members[1],
      'liveState': 'quota_exhausted',
      'quota': {'exhausted': true, 'label': '5h', 'resetsAt': resetUtc},
    };
    api.detailJson = {...api.detailJson, 'members': members};
    final space = _FakeSpace(api)..capabilities = const {'teamVacation': true};
    space.teams = [TeamSummary.fromJson(api.detailJson)];

    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();

    final detail = find.byType(TeamMemberDetail);
    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '开启休假')));
    await tester.pumpAndSettle();

    expect(find.text('已自动带入额度重置时间，可自行修改。'), findsOneWidget);
    expect(tester.getSemantics(find.bySemanticsLabel('选择回归日期')).value, '2026-12-04');
    expect(tester.getSemantics(find.bySemanticsLabel('选择回归时间')).value, '03:15');

    await tester.tap(find.descendant(of: detail, matching: find.widgetWithText(TapButton, '确认休假')));
    await tester.pumpAndSettle();
    final req = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/members/s_be/vacation').single;
    expect((req.$3! as Map)['until'], resetUtc);
    expect(find.descendant(of: detail, matching: find.text('休假中 · 12-04 03:15 回归')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员休假中且仍在运行：列表与详情页的状态颜色一致（警示色），不重复贴休假标签', (tester) async {
    final prevOffset = debugVacationUtcOffset;
    final prevNow = debugVacationNowMs;
    addTearDown(() {
      debugVacationUtcOffset = prevOffset;
      debugVacationNowMs = prevNow;
    });
    debugVacationUtcOffset = const Duration(hours: 8);
    debugVacationNowMs = DateTime.utc(2026, 12, 3, 14, 0).millisecondsSinceEpoch;
    final returnUtc = DateTime.utc(2026, 12, 3, 18, 30).millisecondsSinceEpoch;

    final api = _TeamApi();
    final members = [
      for (final raw in api.detailJson['members']! as List)
        Map<String, Object?>.from((raw as Map).cast<String, Object?>()),
    ];
    members[1] = {
      ...members[1],
      'liveState': 'running',
      'vacation': {'since': debugVacationNowMs! - 60000, 'until': returnUtc},
    };
    api.detailJson = {...api.detailJson, 'members': members};
    final space = _FakeSpace(api)..capabilities = const {'teamVacation': true};
    space.teams = [TeamSummary.fromJson(api.detailJson)];

    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();

    // 休假成員預設收合於「已休假（1）」分組，展開後檢查狀態行與警示色。
    expect(find.text('已休假（1）'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('inspector-vacation-group:team_1')));
    await tester.pumpAndSettle();

    final listState = find.text('Codex · 休假中 · 12-04 02:30 回归');
    expect(listState, findsOneWidget);
    expect(find.text('休假'), findsNothing);
    final colors = TapTheme.colorsOf(tester.element(listState));
    expect(tester.widget<Text>(listState).style?.color, colors.warning);

    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    final detailState = find.descendant(of: find.byType(TeamMemberDetail), matching: find.text('Codex · 休假中'));
    expect(detailState, findsOneWidget);
    expect(tester.widget<Text>(detailState).style?.color, colors.warning);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机端成员详情内触发系统返回先回到成员列表，再次返回才关闭检查器', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api)..capabilities = const {'teamVacation': true};
    space.teams = [TeamSummary.fromJson(api.detailJson)];
    await tester.pumpWidget(
      _app(
        TeamScreen(teamId: 'team_1', space: space, plugins: const [], onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(390, 844),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    expect(find.byType(TeamMemberDetail), findsOneWidget);

    // 第一次系統返回：先退回成員清單，不關檢查器頁。
    final nav = Navigator.of(tester.element(find.byType(TeamMemberDetail)));
    await nav.maybePop();
    await tester.pumpAndSettle();
    expect(find.byType(TeamMemberDetail), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')), findsOneWidget);

    // 第二次系統返回：回到團隊頁，關閉檢查器。
    await nav.maybePop();
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员进度小卡在列表列与详情页均只在点击时打开，滑鼠移入不打开', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nowMs = testNow;
    final api = _TeamApi();
    final members = [
      for (final raw in api.detailJson['members']! as List)
        Map<String, Object?>.from((raw as Map).cast<String, Object?>()),
    ];
    members[1] = {
      ...members[1],
      'liveState': 'running',
      'progress': {'text': '正在跑回归测试\n\n已通过 12 项接口用例。', 'at': nowMs - 60000},
    };
    api.detailJson = {...api.detailJson, 'members': members};

    await openTeam(tester, api);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: Offset.zero);

    // 1. 列表列：滑鼠移入停留不展開，點擊才展開，移開仍保持打開，再點關閉鍵收起。
    final listProgress = find.bySemanticsLabel(RegExp('^后端开发 当前进度：正在跑回归测试')).last;
    await mouse.moveTo(tester.getCenter(listProgress));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsNothing);

    await tester.tap(listProgress);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsOneWidget);
    await mouse.moveTo(const Offset(100, 100));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('关闭进度详情'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsNothing);

    // 2. 成員詳情頁：滑鼠移入同樣不展開，點擊才展開。
    await tester.tap(find.bySemanticsLabel(RegExp('^查看「后端开发」的设置')));
    await tester.pumpAndSettle();
    final detailProgress = find.descendant(
      of: find.byType(TeamMemberDetail),
      matching: find.byType(TeamMemberProgressInline),
    );
    expect(detailProgress, findsOneWidget);
    await mouse.moveTo(tester.getCenter(detailProgress));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsNothing);

    await tester.tap(detailProgress);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('关闭进度详情'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建团队：模板带上角色说明，展开后可修改，提交时送 members[].rolePrompt', (tester) async {
    tester.view.physicalSize = const Size(1280, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final api = _TeamApi();
    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => showCreateTeamSheet(context, space: space, initialProjectId: 'p1'),
            child: const Center(child: Text('打开新建团队')),
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 1400),
      ),
    );
    await tester.tap(find.text('打开新建团队'));
    await tester.pumpAndSettle();
    // 預設收起，寫第一行。
    expect(find.text(teamLeaderRolePrompt), findsOneWidget);

    // 展開第二位成員的角色說明並改寫。
    await tester.tap(find.bySemanticsLabel('展开第 2 位成员的角色说明'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(of: find.byType(TeamRolePromptDraftField).at(1), matching: find.byType(EditableText)),
      '负责前端页面。',
    );
    await tester.pump();
    await tester.tap(find.text('创建团队'));
    await tester.pumpAndSettle();
    final post = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams').single;
    final members = ((post.$3! as Map)['members'] as List).cast<Map>();
    expect(members[0]['rolePrompt'], teamLeaderRolePrompt);
    expect(members[1]['rolePrompt'], '负责前端页面。');
    expect(members[2]['rolePrompt'], isNotEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('验证分页：列出项目、执行中、排队第几位与最近的结果，运行、展开日志、重新运行', (tester) async {
    final api = _TeamApi();
    final space = useRolesAndVerify(api);
    await openTeam(tester, api, space: space);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(inspectorTab('验证'));
    await tester.pumpAndSettle();

    expect(find.text('验证项目 (2)'), findsOneWidget);
    expect(find.text('cd server && cargo test'), findsOneWidget);
    expect(find.text('正在执行 (1)'), findsOneWidget);
    expect(find.text('排队中 (1)'), findsOneWidget);
    expect(find.textContaining('第 1 位'), findsOneWidget);
    expect(find.textContaining('要求者：后端开发'), findsOneWidget);
    expect(find.text('失败'), findsOneWidget);
    expect(find.text('通过'), findsOneWidget);
    expect(find.text('1 分 40 秒'), findsOneWidget);

    // 運行「格式检查」：後端開發與審查驗證在自己的 worktree 裡，先選照誰的工作目錄驗。
    await tester.tap(find.widgetWithText(TapButton, '运行').at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('「后端开发」的工作目录'));
    await tester.pumpAndSettle();
    expect(api.verifyRequests.single, {'name': '格式检查', 'sessionId': 's_be'});
    expect(find.text('验证「格式检查」：已加入队列，第 1 位'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));

    // 展開失敗的結果：日誌最後 200 行（等寬字），可以重新運行。
    await tester.tap(find.bySemanticsLabel(RegExp('^格式检查：失败')));
    await tester.pumpAndSettle();
    expect(api.requests.any((r) => r.$2 == '/teams/team_1/verify/job-fail/log?tail=200'), isTrue);
    expect(find.textContaining('team/backend'), findsWidgets);
    expect(find.text('重跑目标：审查验证 · team/backend'), findsOneWidget);
    expect(find.text('快照来源：/project/worktrees/backend'), findsOneWidget);
    expect(find.textContaining('needs formatting'), findsOneWidget);
    expect(find.widgetWithText(TapButton, '复制'), findsOneWidget);
    await tester.ensureVisible(find.widgetWithText(TapButton, '重新运行'));
    await tester.tap(find.widgetWithText(TapButton, '重新运行'));
    await tester.pumpAndSettle();
    expect(api.verifyRequests.last, {'name': '格式检查', 'rerun': true, 'rerunOf': 'job-fail', 'sessionId': 's_qa'});
    await tester.pump(const Duration(seconds: 5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('时间线的验证合并成一行小卡，只显示最新状态，点击到验证分页的那一笔', (tester) async {
    final api = _TeamApi();
    final space = useRolesAndVerify(api);
    useRounds(api);
    for (final status in ['queued', 'running', 'failed']) {
      api.append({
        'kind': 'verify',
        'payload': {
          'jobId': 'job-fail',
          'name': '格式检查',
          'status': status,
          'requesters': ['s_qa'],
          'durationMs': status == 'failed' ? 3000 : 0,
        },
      });
    }
    space.teams = [TeamSummary.fromJson(api.detailJson)];
    await openTeam(tester, api, space: space);
    await tester.scrollUntilVisible(
      find.text('验证「格式检查」'),
      300,
      scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down).first,
    );
    expect(find.text('验证「格式检查」'), findsOneWidget);
    expect(find.text('3 秒'), findsOneWidget);
    await tester.tap(find.text('验证「格式检查」'));
    await tester.pumpAndSettle();
    // 右側欄打開「验证」分頁，那一筆展開日誌。
    expect(find.text('验证项目 (2)'), findsOneWidget);
    expect(find.textContaining('needs formatting'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('读取中、读取失败与「分支改动」读取失败各自显示', (tester) async {
    final api = _TeamApi();
    final hold = api.holds['GET /teams/team_1?slim=1'] = Completer<void>();
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      _app(
        TeamScreen(
          plugins: const [],
          teamId: 'team_1',
          space: _FakeSpace(api),
          onOpenSession: (_) {},
          onArchived: () {},
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pump();
    expect(find.text('正在加载动态…'), findsOneWidget);
    expect(find.textContaining('发送第一条需求'), findsNothing);

    api.failures['GET /teams/team_1?slim=1'] = const ApiError('无法连接执行内核', 0);
    api.holds.clear();
    hold.complete();
    await tester.pumpAndSettle();
    expect(find.text('未能读取团队动态：无法连接执行内核'), findsOneWidget);
    api.failures.clear();
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已完成 SQLite 四张表', findRichText: true), findsOneWidget);

    api.failures['GET /teams/team_1/changes'] = const ApiError('团队数据读写失败：disk I/O error', 500);
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('分支改动'));
    await tester.pumpAndSettle();
    expect(find.text('未能读取分支改动：团队数据读写失败：disk I/O error'), findsOneWidget);
    expect(find.textContaining('没有成员使用独立'), findsNothing);
    api.failures.clear();
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    expect(find.text('发现 1 个文件存在交叉修改'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('从其他服务器的项目新建团队：建在那一台', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final localApi = _TeamApi();
    final remoteApi = _TeamApi();
    final local = _FakeSpace(localApi);
    final remote = _FakeSpace(remoteApi)
      ..projects = const [Project(id: 'p9', name: '远端项目', path: '/srv/remote', server: 'nas')];
    expect(teamSpaceFor([local, remote], 'p9'), same(remote));
    expect(teamSpaceFor([local, remote], 'p1'), same(local));
    expect(teamSpaceFor([local, remote], null), same(local));
    expect(teamSpaceFor([local, remote], 'gone'), same(local));

    final space = teamSpaceFor([local, remote], 'p9')!;
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => unawaited(showCreateTeamSheet(context, space: space, initialProjectId: 'p9')),
            child: const Center(child: Text('打开新建团队')),
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.tap(find.text('打开新建团队'));
    await tester.pumpAndSettle();
    expect(find.text('远端项目'), findsOneWidget);
    await tester.tap(find.text('创建团队'));
    await tester.pumpAndSettle();
    expect((posts(remoteApi, '/teams').single.$3! as Map)['projectId'], 'p9');
    expect(posts(localApi, '/teams'), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建面板换模板、删成员后，名称栏位跟着新的成员走', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final api = _TeamApi();
    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => GestureDetector(
            onTap: () => unawaited(showCreateTeamSheet(context, space: space, initialProjectId: 'p1')),
            child: const Center(child: Text('打开新建团队')),
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.tap(find.text('打开新建团队'));
    await tester.pumpAndSettle();
    List<String> names() => [
      for (final field in tester.widgetList<EditableText>(find.byType(EditableText)).skip(1)) field.controller.text,
    ];

    expect(names(), ['统筹', '前端主力', '后端主力']);
    await tester.tap(find.text('开发与审查二人组'));
    await tester.pumpAndSettle();
    expect(names(), ['统筹', '独立审查员']);
    await tester.enterText(find.byType(EditableText).at(2), '安全审查员');
    await tester.tap(find.text('+ 添加成员'));
    await tester.pumpAndSettle();
    expect(names(), ['统筹', '安全审查员', '协作成员 2']);
    // 刪掉中間那一位：後面那一列的欄位跟著它自己的名稱，打字照樣改到它。
    await tester.tap(find.bySemanticsLabel('移除第 2 位成员'));
    await tester.pumpAndSettle();
    expect(names(), ['统筹', '协作成员 2']);
    await tester.enterText(find.byType(EditableText).at(2), '回归测试员');
    await tester.pumpAndSettle();
    await tester.tap(find.text('创建团队'));
    await tester.pumpAndSettle();
    final body = posts(api, '/teams').single.$3! as Map;
    expect([for (final member in body['members'] as List) (member as Map)['displayName']], ['统筹', '回归测试员']);
    expect(tester.takeException(), isNull);
  });

  // ── 歸檔與合併的安全 ──

  // 淺色、深色各跑一次；設了 TAP_TEAM_SHOTS 時另存截圖（確認框、合併的選項）供人看過。
  for (final brightness in [Brightness.light, Brightness.dark]) {
    // 確認框：電腦淺色、手機深色各看一次。
    testWidgets('「结束全部会话并归档」先确认：写出结束的会话与删除的分支，确认键刚出现时按不下（${brightness.name}）', (tester) async {
      final size = brightness == Brightness.light ? const Size(1280, 1800) : const Size(390, 844);
      final api = _TeamApi();
      api.changesJson = {
        'teamId': 'team_1',
        'branches': [
          {
            'sessionId': 's_be',
            'displayName': '后端开发',
            'agent': 'codex',
            'branch': 'tap/team-1-be',
            'base': 'main',
            'ahead': 0,
            'dirtyCount': 0,
            'merged': true,
            'files': const <String>[],
          },
          {
            'sessionId': 's_qa',
            'displayName': '审查验证',
            'agent': 'claude',
            'branch': 'tap/team-1-qa',
            'base': 'main',
            'ahead': 1,
            'dirtyCount': 1,
            'merged': false,
            'files': ['app/test/team_page_test.dart'],
          },
        ],
        'conflicts': const <Object>[],
      };
      api.archiveJson = {
        'terminated': ['架构统筹', '后端开发', '审查验证'],
        'stillRunning': const <String>[],
        'cleaned': [
          {'sessionId': 's_be', 'displayName': '后端开发', 'branch': 'tap/team-1-be'},
        ],
        'skipped': [
          {'sessionId': 's_qa', 'displayName': '审查验证', 'branch': 'tap/team-1-qa', 'reason': 'dirty'},
        ],
      };
      var archived = 0;
      await openTeam(tester, api, onArchived: () => archived++, brightness: brightness, size: size);
      await tester.tap(find.bySemanticsLabel('团队设置'));
      await tester.pumpAndSettle();
      // 手機上設定是推入的一頁，下面的按鈕要先捲到看得見。
      Future<void> press(String label, {bool warn = true}) async {
        await tester.ensureVisible(find.text(label));
        await tester.pump();
        await tester.tap(find.text(label), warnIfMissed: warn);
      }

      // 按下只展開確認，不送；取消後回到原本的兩顆。
      await press('结束全部会话并归档');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(api.requests.where((r) => r.$1 == 'PATCH'), isEmpty);
      expect(find.textContaining('将结束 3 名成员的会话：架构统筹、后端开发、审查验证。'), findsOneWidget);
      expect(find.textContaining('将删除已合并的 worktree 及其分支：tap/team-1-be（后端开发）。'), findsOneWidget);
      expect(find.textContaining('尚未合并或有未提交改动的分支会保留。'), findsOneWidget);
      await press('取消');
      await tester.pump(const Duration(milliseconds: 700));
      expect(find.text('结束并归档'), findsNothing);
      expect(find.text('仅归档团队'), findsOneWidget);

      // 再按一次：確認鍵剛出現的 0.6 秒按了不算（連點兩下不會直接結束），之後才送。
      await press('结束全部会话并归档');
      await tester.pump();
      await press('结束并归档', warn: false);
      await tester.pump();
      expect(api.requests.where((r) => r.$1 == 'PATCH'), isEmpty);
      await tester.pump(const Duration(milliseconds: 700));
      if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('$dir/archive-confirm-${size.width < 768 ? 'mobile' : 'desktop'}-${brightness.name}.png'),
        );
      }
      await press('结束并归档');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final sent = api.requests.where((r) => r.$1 == 'PATCH').single.$3! as Map;
      expect(sent['archived'], isTrue);
      expect(sent['terminateSessions'], isTrue);
      expect(sent['cleanupMergedWorktrees'], isTrue);
      expect(archived, 1);
      // 歸檔後寫出結束了幾個、清理了幾個，沒清理的是誰、為什麼。
      expect(find.text('已归档团队，已结束 3 个会话，已清理 1 个已合并的 worktree'), findsOneWidget);
      expect(find.text('「审查验证」的分支尚未合并或有未提交的改动，已保留'), findsOneWidget);
      await tester.pump(const Duration(seconds: 7));
      expect(tester.takeException(), isNull);
    });

    testWidgets('合并默认不提交：分支卡标出未提交的改动与正在工作的成员，选了「合并前提交」才带上（${brightness.name}）', (tester) async {
      final api = _TeamApi();
      final branches = (api.changesJson['branches']! as List).cast<Map<String, Object?>>();
      api.changesJson = {
        ...api.changesJson,
        'branches': [
          branches[0],
          {...branches[1], 'working': true},
        ],
      };
      api.detailJson = {
        ...api.detailJson,
        'stats': {...(api.detailJson['stats']! as Map).cast<String, Object?>(), 'unmergedBranches': 2},
      };
      await openTeam(tester, api, brightness: brightness);
      await tester.tap(find.bySemanticsLabel('切换检查器'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('分支改动'));
      await tester.pumpAndSettle();
      expect(find.text('1 项未提交的改动'), findsOneWidget);
      expect(find.text('成员正在工作'), findsOneWidget);
      expect(find.text('合并前提交未提交的改动'), findsOneWidget);

      // 預設：只合併已提交的。
      await tester.tap(find.text('按顺序全部合并 (2)'));
      await tester.pumpAndSettle();
      expect((posts(api, '/teams/team_1/merge').last.$3! as Map)['commitDirty'], isFalse);
      expect(find.text('已合并 2 个分支'), findsOneWidget);
      expect(find.text('worktree 已保留，归档团队时可清理已合并的 worktree'), findsOneWidget);
      await tester.pump(const Duration(seconds: 7));

      // 選了「合并前提交未提交的改动」：全部合併與單一分支的「合并」都帶上。
      await tester.tap(find.text('合并前提交未提交的改动'));
      await tester.pumpAndSettle();
      if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
        await expectLater(find.byType(MaterialApp), matchesGoldenFile('$dir/merge-options-${brightness.name}.png'));
      }
      await tester.tap(find.text('按顺序全部合并 (2)'));
      await tester.pumpAndSettle();
      expect((posts(api, '/teams/team_1/merge').last.$3! as Map)['commitDirty'], isTrue);
      await tester.pump(const Duration(seconds: 7));
      await tester.tap(find.widgetWithText(TapButton, '合并').first);
      await tester.pumpAndSettle();
      final single = posts(api, '/teams/team_1/merge').last.$3! as Map;
      expect(single['commitDirty'], isTrue);
      expect(single['sessionIds'], ['s_be']);
      await tester.pump(const Duration(seconds: 7));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('转派之后「停止」不留在原负责人的卡片上，新负责人有了卡片才出现', (tester) async {
    final api = _TeamApi();
    final space = _FakeSpace(api);
    await openTeam(tester, api, space: space);
    expect(find.text('停止'), findsOneWidget);

    // 轉派 #1 給「审查验证」：後端改任務的負責人，寫一則系統提示（不算卡片）。
    api.detailJson = {
      ...api.detailJson,
      'tasks': [
        for (final raw in api.detailJson['tasks']! as List)
          if ((raw as Map)['id'] == 'task_1') {...raw.cast<String, Object?>(), 'assigneeSessionId': 's_qa'} else raw,
      ],
    };
    api.append({
      'kind': 'system',
      'sessionId': 's_qa',
      'taskId': 'task_1',
      'payload': {'text': '已将任务 #1 转派给「审查验证」'},
    });
    space.putTeam(TeamSummary.fromJson(api.detailJson));
    await tester.pumpAndSettle();
    expect(find.text('已将任务 #1 转派给「审查验证」'), findsOneWidget);
    expect(find.text('停止'), findsNothing);

    // 新負責人的卡片出來了：「停止」在那一張上。
    api.append({
      'kind': 'member_update',
      'sessionId': 's_qa',
      'taskId': 'task_1',
      'payload': {'taskCode': '#1', 'taskTitle': '补全 teams REST 接口与增量推送', 'text': '已接手，正在补测试'},
    });
    space.putTeam(TeamSummary.fromJson(api.detailJson));
    await tester.pumpAndSettle();
    expect(find.text('已接手，正在补测试', findRichText: true), findsOneWidget);
    expect(find.text('停止'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  // ── 成員做完自動通知統籌 ──

  // 電腦淺色、手機深色各看一次；設了 TAP_TEAM_SHOTS 時另存截圖（時間線上的通知記錄、團隊設定的開關）。
  for (final brightness in [Brightness.light, Brightness.dark]) {
    testWidgets('团队设置可关闭「成员完成后通知统筹」；通知记录写在时间线上，「待处理」不算它（${brightness.name}）', (tester) async {
      final size = brightness == Brightness.light ? const Size(1280, 1800) : const Size(390, 844);
      final mobile = size.width < 768;
      final api = _TeamApi();
      // 統籌正在等你批准：寫在它名下的通知記錄也不出現在「待处理」（只是記錄，不用你處理）。
      api.detailJson = {
        ...api.detailJson,
        'members': [
          for (final raw in api.detailJson['members']! as List)
            if ((raw as Map)['sessionId'] == 's_lead')
              {...raw.cast<String, Object?>(), 'liveState': 'waiting_approval', 'pendingApprovals': 1}
            else
              raw,
        ],
      };
      api.append({
        'kind': 'member_update',
        'sessionId': 's_be',
        'taskId': 'task_1',
        'payload': {
          'taskCode': '#1',
          'taskTitle': '补全 teams REST 接口与增量推送',
          'text': '已补齐并发写入的单测，全部通过。',
          'autoProjected': true,
          'filesChanged': 2,
          'filesScope': 'branch',
        },
      });
      api.append({
        'kind': 'system',
        'sessionId': 's_lead',
        'payload': {'text': '已通知统筹：「后端开发」完成了 #1 的一轮工作', 'notice': true},
      });
      final space = _FakeSpace(api);
      space.teams = [TeamSummary.fromJson(api.detailJson)];
      await openTeam(tester, api, space: space, brightness: brightness, size: size);
      const line = '已通知统筹：「后端开发」完成了 #1 的一轮工作';
      // 時間線從頂端排起：手機上捲到最後一則（還沒畫出來的項目要捲到才有）。
      await tester.scrollUntilVisible(
        find.text(line),
        200,
        scrollable: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.down).first,
      );
      await tester.pumpAndSettle();
      expect(find.text(line), findsOneWidget);
      if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('$dir/notice-line-${mobile ? 'mobile' : 'desktop'}-${brightness.name}.png'),
        );
      }
      await tester.tap(find.text('待处理 (2)'));
      await tester.pumpAndSettle();
      expect(find.text(line), findsNothing);
      await tester.tap(find.text('全部动态'));
      await tester.pumpAndSettle();

      // 團隊設定：開關預設打開，關掉後保存送 notifyLeader: false。
      await tester.tap(find.bySemanticsLabel('团队设置'));
      await tester.pumpAndSettle();
      const title = '成员完成后通知统筹';
      await tester.ensureVisible(find.text(title));
      await tester.pumpAndSettle();
      SettingSwitch toggle() => tester.widget<SettingSwitch>(find.widgetWithText(SettingSwitch, title));
      expect(toggle().value, isTrue);
      expect(find.textContaining('将结论与改动的文件数发送给统筹验收'), findsOneWidget);
      await tester.tap(find.text(title));
      await tester.pumpAndSettle();
      expect(toggle().value, isFalse);
      if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile('$dir/notice-setting-${mobile ? 'mobile' : 'desktop'}-${brightness.name}.png'),
        );
      }
      await tester.tap(find.text('保存更改'));
      await tester.pumpAndSettle();
      final patch = api.requests.where((r) => r.$1 == 'PATCH' && r.$2 == '/teams/team_1').single;
      expect((patch.$3! as Map)['notifyLeader'], isFalse);
      expect(space.teams.single.notifyLeader, isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  for (final desktop in [true, false]) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('多视口渲染与侧栏团队整合（${desktop ? 'desktop' : 'mobile'}-${brightness.name}）', (tester) async {
        final size = desktop ? const Size(1280, 860) : const Size(390, 844);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final api = _TeamApi();
        final space = _FakeSpace(api);
        final workspace = _FakeWorkspace(space);

        final screen = TeamScreen(
          plugins: const [],
          teamId: 'team_1',
          space: space,
          onOpenSession: (_) {},
          onArchived: () {},
          onMenu: desktop ? null : () {},
        );

        await tester.pumpWidget(
          _app(
            desktop
                ? Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Builder(
                        builder: (context) => Container(
                          width: 272,
                          decoration: BoxDecoration(
                            color: TapTheme.colorsOf(context).sidebarBg,
                            border: Border(right: BorderSide(color: TapTheme.colorsOf(context).border)),
                          ),
                          child: Sidebar(
                            workspace: workspace,
                            activeId: null,
                            activeTeamId: 'team_1',
                            openIds: const {'s_lead', 's_be'},
                            onSelect: (_) {},
                            onSelectTeam: (_) {},
                            onNewTeam: (_) {},
                            onClose: () {},
                            onNew: (_) {},
                            onMissing: (_) {},
                            mobile: false,
                          ),
                        ),
                      ),
                      Expanded(child: screen),
                    ],
                  )
                : screen,
            brightness: brightness,
            size: size,
          ),
        );
        await tester.pumpAndSettle();

        if (desktop) {
          // 桌面同時展開右側檢查器並切到「分支改动」與篩選「待处理」，一次檢視就地審批＋衝突預檢三欄視覺平衡
          expect(find.text('团队协作'), findsOneWidget);
          expect(find.text('登录与设置重构组'), findsNWidgets(2));
          await tester.tap(find.text('待处理 (2)'));
          await tester.pumpAndSettle();
          await tester.tap(find.bySemanticsLabel('切换检查器'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('分支改动'));
          await tester.pumpAndSettle();
        } else {
          expect(find.text('登录与设置重构组'), findsOneWidget);
          await tester.tap(find.text('待处理 (2)'));
          await tester.pumpAndSettle();
        }

        if (Platform.environment['TAP_TEAM_SHOTS'] case final dir?) {
          await expectLater(
            find.byType(MaterialApp),
            matchesGoldenFile('$dir/${desktop ? 'desktop' : 'mobile'}-${brightness.name}.png'),
          );
        }
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('团队输入卡复用会话 Composer：@ 键盘选人、草稿保存与恢复、输入历史', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api);
    final prefs = Prefs.memory();

    Widget buildScreen() => _app(
      TeamScreen(
        plugins: const [],
        teamId: 'team_1',
        space: space,
        prefs: prefs,
        onOpenSession: (_) {},
        onArchived: () {},
      ),
      brightness: Brightness.light,
      size: const Size(1280, 860),
    );

    await tester.pumpWidget(buildScreen());
    await tester.pumpAndSettle();

    // 不再出現大顆「@ 成员」按鈕與冗長說明；提示字短且不含 CLI 名稱。
    expect(find.text('@ 成员'), findsNothing);
    expect(find.textContaining('默认发给统筹拆分任务'), findsNothing);
    expect(find.textContaining('发给统筹…'), findsOneWidget);

    // 打 @ 彈出成員清單，方向鍵往下移動並按 Enter 選中第二位成員（后端开发）。
    await tester.tap(find.byType(EditableText));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '@');
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '@后端开发 ');
    // 左下角輕量收件人標示切為「发给 @后端开发」（可點收件人晶片）。
    expect(find.text('发给 @后端开发'), findsOneWidget);

    // 輸入草稿並重掛頁面，草稿由 Prefs.drafts 恢復。
    await tester.enterText(find.byType(EditableText), '@后端开发 请检查接口');
    await tester.pumpAndSettle();
    expect(prefs.drafts.text('team:team_1'), '@后端开发 请检查接口');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpAndSettle();
    await tester.pumpWidget(buildScreen());
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '@后端开发 请检查接口');

    // 送出後草稿清空，按 ↑ 取回剛送出的歷史訊息。
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, isEmpty);
    expect(prefs.drafts.text('team:team_1'), isEmpty);

    await tester.tap(find.byType(EditableText));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '@后端开发 请检查接口');
    expect(tester.takeException(), isNull);
  });

  testWidgets('团队时间线以对话模式 MarkdownView 渲染正文与插件，系统提示维持纯文字', (tester) async {
    tester.view.physicalSize = const Size(1280, 1400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final prevPlugins = markdownPlugins.value;
    addTearDown(() => markdownPlugins.value = prevPlugins);
    var highlighted = 0;
    markdownPlugins.value = MarkdownPlugins(
      highlight: (code, language, colors, {int? limit}) {
        highlighted++;
        return TextSpan(
          text: code,
          style: TextStyle(color: colors.brand),
        );
      },
      blocks: {'mermaid': (source, {required bool dark, required double size}) => Text('MERMAID:$source')},
    );

    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'lastSeq': 4,
      'events': [
        {
          'seq': 1,
          'teamId': 'team_1',
          'kind': 'system',
          'createdAt': testNow - 4000,
          'payload': {'text': '**系统提示保持纯文字**'},
        },
        {
          'seq': 2,
          'teamId': 'team_1',
          'kind': 'user_msg',
          'createdAt': testNow - 3000,
          'payload': {'targetName': '架构统筹', 'text': '请整理 **验收清单** 并附上 `cargo test` 结果'},
        },
        {
          'seq': 3,
          'teamId': 'team_1',
          'sessionId': 's_lead',
          'kind': 'dispatch',
          'createdAt': testNow - 2000,
          'payload': {
            'text': '已拆分任务并派发：',
            'prompt': '- 核对接口响应\n- 补充表格与代码说明',
            'assignments': [
              {'code': '#1', 'title': '后端接口', 'sessionId': 's_be'},
            ],
          },
        },
        {
          'seq': 4,
          'teamId': 'team_1',
          'sessionId': 's_be',
          'kind': 'member_update',
          'taskId': 'task_1',
          'createdAt': testNow - 1000,
          'payload': {
            'taskCode': '#1',
            'taskTitle': '后端接口',
            'text':
                '## 验收结论\n\n'
                '- 接口已补齐\n'
                '- 并发锁测试通过\n\n'
                '| 模块 | 状态 |\n'
                '| --- | --- |\n'
                '| teams | 通过 |\n\n'
                '```dart\n'
                'void main() {\n'
                '  print("ok");\n'
                '}\n'
                '```\n\n'
                '```mermaid\n'
                'graph TD; A-->B;\n'
                '```',
          },
        },
      ],
    };
    final space = _FakeSpace(api);
    space.teams = [TeamSummary.fromJson(api.detailJson)];

    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: const [], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 1400),
      ),
    );
    await tester.pumpAndSettle();

    // 系統提示維持純文字（原文中的 ** 不被解析成粗體，也不被包在 MarkdownView 裡）。
    expect(find.text('**系统提示保持纯文字**'), findsOneWidget);
    // 你的訊息、統籌分派說明、任務要求、成員結論都用 MarkdownView（且開啟程式碼區塊工具列）。
    final views = tester.widgetList<MarkdownView>(find.byType(MarkdownView)).toList();
    expect(views.length, 4);
    expect(views.every((v) => v.codeBlockTools), isTrue);
    expect(find.textContaining('验收结论', findRichText: true), findsOneWidget);
    expect(find.textContaining('接口已补齐', findRichText: true), findsOneWidget);
    expect(find.textContaining('teams', findRichText: true), findsOneWidget);
    expect(find.textContaining('补充表格与代码说明', findRichText: true), findsOneWidget);
    // 程式碼區塊有語言標籤、複製按鈕、行號與高亮；Mermaid 圍欄走 markdownPlugins.blocks。
    expect(find.text('dart'), findsOneWidget);
    expect(find.bySemanticsLabel('复制代码'), findsOneWidget);
    expect(highlighted, greaterThan(0));
    expect(find.text('MERMAID:graph TD; A-->B;'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('插件照收件人 CLI 切换工具键与送出前转换，审批卡说明栏照审批成员 CLI', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final seenComposer = <(String agent, String? sessionId)>[];
    final seenField = <(String agent, String? sessionId)>[];

    ComposerAddon probePlugin(ComposerContext ctx) {
      if (ctx.field) {
        seenField.add((ctx.agent, ctx.sessionId));
      } else {
        seenComposer.add((ctx.agent, ctx.sessionId));
      }
      return _AgentProbeAddon(ctx);
    }

    final api = _TeamApi();
    final space = _FakeSpace(api);

    await tester.pumpWidget(
      _app(
        TeamScreen(plugins: [probePlugin], teamId: 'team_1', space: space, onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 沒有 @ 時收件人是統籌（claude），插件工具鍵與提示照 claude。
    expect(seenComposer.last, ('claude', 's_lead'));
    expect(find.text('PLUGIN:claude'), findsOneWidget);
    expect(find.text('NOTE:claude'), findsOneWidget);

    // @ 了 codex 成員「后端开发」後，插件立刻重建為 codex，工具鍵與提示跟著切換。
    await tester.tap(find.byType(EditableText));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '@后端开发 请检查并发锁');
    await tester.pumpAndSettle();
    expect(seenComposer.last, ('codex', 's_be'));
    expect(find.text('PLUGIN:codex'), findsOneWidget);
    expect(find.text('NOTE:codex'), findsOneWidget);

    // 送出時先決定收件人（s_be），再經 prepareSendWith 轉換；即使 @成员 名字被改寫，targetSessionId 仍指著 s_be。
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();
    final msgReq = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/messages').single;
    final msgBody = (msgReq.$3! as Map).cast<String, Object?>();
    expect(msgBody['targetSessionId'], 's_be');
    expect(msgBody['text'], '[codex] @後端開發 请检查并发锁');
    // 時間線上顯示的也是轉換後的文字。
    expect(find.textContaining('[codex] @後端開發 请检查并发锁', findRichText: true), findsOneWidget);
    // 送出清空後插件回到統籌（claude）。
    expect(find.text('PLUGIN:claude'), findsOneWidget);

    // 審批卡屬於 s_be（codex）：展開「拒绝并说明…」，其說明欄收到的 CLI 是 codex（非統籌的 claude）。
    await tester.tap(find.text('待处理 (2)'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('拒绝并说明…'));
    await tester.pumpAndSettle();
    expect(seenField, isNotEmpty);
    expect(seenField.last, ('codex', 's_be'));
    expect(tester.takeException(), isNull);
  });

  testWidgets('语言转换插件照收件人 CLI 的 convertOnSend 自动转换并送出转换后的文字', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    zhSessionOverrides.clear();
    addTearDown(zhSessionOverrides.clear);

    final loader = ZhTwLoader(read: () => File('assets/zhtw/zhtw.json').readAsString());
    await tester.runAsync(() => loader.load());

    final api = _TeamApi()
      ..langConvertSettings = {
        'convertOnSend': jsonEncode({'claude': false, 'codex': true}),
      };
    final space = _FakeSpace(api);

    await tester.pumpWidget(
      _app(
        TeamScreen(
          plugins: [(ctx) => LangConvertAddon(ctx, loader: loader)],
          teamId: 'team_1',
          space: space,
          onOpenSession: (_) {},
          onArchived: () {},
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 給統籌（claude，convertOnSend=false）發訊息：保持簡體不自動轉。
    await tester.enterText(find.byType(EditableText), '请优化软件界面');
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();

    // 給 @后端开发（codex，convertOnSend=true）發訊息：先決定收件人 s_be，再自動轉成繁體送出。
    await tester.enterText(find.byType(EditableText), '@后端开发 请优化软件界面');
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel('发送'));
    await tester.pumpAndSettle();

    final sent = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/messages').toList();
    expect(sent, hasLength(2));
    final first = (sent[0].$3! as Map).cast<String, Object?>();
    final second = (sent[1].$3! as Map).cast<String, Object?>();
    expect(first['targetSessionId'], isNull);
    expect(first['text'], '请优化软件界面');
    expect(second['targetSessionId'], 's_be');
    // @ 成員引用受語言轉換保護維持原名，正文依收件人（codex）自動轉成繁體。
    expect(second['text'], '@后端开发 請優化軟體介面');
    expect(find.textContaining('@后端开发 請優化軟體介面', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建团队面板支持各成员模型、思考强度、审批模式与配置，换 CLI 回默认，手机 390 折行不挤压名称', (tester) async {
    clearTeamModelCaches();
    addTearDown(clearTeamModelCaches);
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api)
      ..agents = [
        {
          'id': 'claude',
          'name': 'Claude Code',
          'available': true,
          'defaultProfile': 'official',
          'profiles': [
            {'id': 'official', 'name': '官方'},
            {'id': 'relay', 'name': '中转站', 'model': 'sonnet'},
          ],
        },
        {'id': 'codex', 'name': 'Codex', 'available': true},
      ];

    await tester.pumpWidget(
      _app(
        Builder(
          builder: (context) => Center(
            child: TapButton(
              label: '打开新建团队',
              onPressed: () => showCreateTeamSheet(context, space: space, initialProjectId: 'p1'),
            ),
          ),
        ),
        brightness: Brightness.light,
        size: const Size(390, 844),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('打开新建团队'));
    await tester.pumpAndSettle();

    // 手機 390 寬下，第一位成員名稱輸入框仍保有充裕寬度、不被選項擠壓。
    final leaderNameBox = tester.getSize(find.bySemanticsLabel('第 1 位成员的名称'));
    expect(leaderNameBox.width, greaterThan(160));

    // 為統籌（第一位，Claude）選配置「中转站」、審批模式「Plan mode」、模型「Opus」、思考強度「High」。
    await tester.tap(find.bySemanticsLabel(RegExp('^配置：')).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('中转站').last);
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Plan mode').last);
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel(RegExp('^模型：')).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Opus').last);
    await tester.pumpAndSettle();

    // 思考強度使用滑桿：點中間那一格（High），點選單外面套用。
    await tester.tap(find.bySemanticsLabel(RegExp('^思考强度：')).first);
    await tester.pumpAndSettle();
    final track = find.byWidgetPredicate((widget) => widget is Semantics && widget.properties.slider == true);
    await tester.tapAt(tester.getRect(track).center);
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    // 第二位成員（原本是 Codex 或 Claude）：先選 Codex 的 GPT-5.4，再換回 Claude 驗證選項回到預設。
    // 先把第二位成員切換到 Codex（點第二個 CLI 按鈕）。
    final member2Cli = find.widgetWithText(TapButton, 'Codex');
    if (member2Cli.evaluate().isEmpty) {
      await tester.ensureVisible(find.widgetWithText(TapButton, 'Claude Code').at(1));
      await tester.tap(find.widgetWithText(TapButton, 'Claude Code').at(1));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Codex').last);
      await tester.pumpAndSettle();
    }
    // 選第二位成員的模型 GPT-5.4。
    final modelChips = find.bySemanticsLabel(RegExp('^模型：'));
    await tester.ensureVisible(modelChips.at(1));
    await tester.tap(modelChips.at(1));
    await tester.pumpAndSettle();
    await tester.tap(find.text('GPT-5.4').last);
    await tester.pumpAndSettle();

    // 第三位成員（Codex）先選模型 GPT-5.4，接著切換 CLI 到 Claude Code，應自動回到預設模型。
    await tester.ensureVisible(modelChips.at(2));
    await tester.tap(modelChips.at(2));
    await tester.pumpAndSettle();
    await tester.tap(find.text('GPT-5.4').last);
    await tester.pumpAndSettle();

    final codexButtons = find.widgetWithText(TapButton, 'Codex');
    await tester.ensureVisible(codexButtons.last);
    await tester.tap(codexButtons.last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Claude Code').last);
    await tester.pumpAndSettle();

    // 送出建立團隊並驗證 POST /teams 的 members[].args 與 profile。
    await tester.tap(find.widgetWithText(TapButton, '创建团队'));
    await tester.pumpAndSettle();

    final req = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams').single;
    final body = (req.$3! as Map).cast<String, Object?>();
    final members = [for (final m in body['members']! as List) (m as Map).cast<String, Object?>()];
    expect(members[0]['agent'], 'claude');
    expect(members[0]['profile'], 'relay');
    expect(members[0]['args'], ['--permission-mode', 'plan', '--model', 'opus', '--effort', 'high']);
    expect(members[1]['agent'], 'codex');
    expect(members[1]['args'], ['-m', 'gpt-5.4']);
    // 第三位換過 CLI 後回到預設：不帶 args 與 profile。
    expect(members[2]['agent'], 'claude');
    expect(members[2].containsKey('args'), isFalse);
    expect(members[2].containsKey('profile'), isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('添加成员面板支持选择模型、思考强度、审批模式与配置，换 CLI 回默认', (tester) async {
    clearTeamModelCaches();
    addTearDown(clearTeamModelCaches);
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final space = _FakeSpace(api)
      ..agents = [
        {
          'id': 'claude',
          'name': 'Claude Code',
          'available': true,
          'defaultProfile': 'official',
          'profiles': [
            {'id': 'official', 'name': '官方'},
            {'id': 'proxy', 'name': '专线'},
          ],
        },
        {'id': 'codex', 'name': 'Codex', 'available': true},
      ];

    await tester.pumpWidget(
      _app(
        TeamScreen(teamId: 'team_1', space: space, plugins: const [], onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 打開檢查器 → 點「+ 添加」。
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    // 成員在「成员」分頁（任務與成員分開）。
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('+ 添加'));
    await tester.pumpAndSettle();

    // 先選 Claude 的 Opus，再切到 Codex 確認回到預設，接著選 Codex 的 GPT-5.4 與 Read Only。
    await tester.tap(find.bySemanticsLabel(RegExp('^模型：')).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Opus').last);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Codex').last);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel(RegExp('^模型：默认模型')), findsOneWidget);

    await tester.tap(find.bySemanticsLabel(RegExp('^审批模式：')).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Read only').last);
    await tester.pumpAndSettle();

    await tester.tap(find.bySemanticsLabel(RegExp('^模型：')).last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('GPT-5.4').last);
    await tester.pumpAndSettle();

    await tester.tap(find.widgetWithText(TapButton, '添加成员'));
    await tester.pumpAndSettle();

    final req = api.requests.where((r) => r.$1 == 'POST' && r.$2 == '/teams/team_1/members').single;
    final body = (req.$3! as Map).cast<String, Object?>();
    expect(body['agent'], 'codex');
    expect(body['args'], ['--sandbox', 'read-only', '--ask-for-approval', 'on-request', '-m', 'gpt-5.4']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员名称旁显示上下文与额度图标，点开展示完整详情，待启动成员仅显示模型', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nowSec = testNow ~/ 1000;
    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '架构统筹',
          'role': 'leader',
          'useWorktree': false,
          'sortOrder': 0,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          'args': ['--model', 'opus'],
          'cliStatus': {
            'model': 'claude-opus-4-6',
            'modelName': 'Opus 4.6',
            'effort': 'high',
            'permissionMode': 'plan',
            'contextTokens': 170000,
            'contextWindow': 200000,
            'limits': [
              {'kind': 'five_hour', 'usedPercent': 35, 'resetsAt': nowSec + 5400, 'windowMinutes': 300},
            ],
          },
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 1,
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'args': ['-m', 'gpt-5.4'],
          'cliStatus': {
            'model': 'gpt-5.4',
            'modelName': 'GPT-5.4',
            'effort': 'xhigh',
            'permissionMode': 'auto-review',
            'contextTokens': 64000,
            'contextWindow': 200000,
            'limits': [
              {'kind': 'five_hour', 'usedPercent': 86, 'resetsAt': nowSec + 3600, 'windowMinutes': 300},
            ],
          },
        },
        {
          'sessionId': 'pending:qa',
          'displayName': '审查验证',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 2,
          'agent': 'claude',
          'status': 'standby',
          'liveState': 'standby',
          'args': ['--model', 'sonnet', '--effort', 'medium'],
          'cliStatus': null,
        },
      ],
    };

    final space = _FakeSpace(api);
    // 帳號額度只提供 claude（覆寫統籌的 5 小時與本週）；codex 沒有帳號額度，應回落到 cliStatus.limits（86%）。
    space.quota.value = [
      {
        'agent': 'claude',
        'kind': 'five_hour',
        'usedPercent': 42,
        'resetsAt': nowSec + 7200,
        'windowMinutes': 300,
        'at': testNow,
      },
      {
        'agent': 'claude',
        'kind': 'seven_day',
        'usedPercent': 88,
        'resetsAt': nowSec + 172800,
        'windowMinutes': 10080,
        'at': testNow,
      },
    ];

    await tester.pumpWidget(
      _app(
        TeamScreen(teamId: 'team_1', space: space, plugins: const [], onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 時間線卡頭上已啟動成員顯示共用的 ContextPie 與 QuotaRing。
    expect(find.byType(ContextPie), findsWidgets);
    expect(find.byType(QuotaRing), findsWidgets);

    // 點開「架构统筹」時間線卡頭旁的狀態圖示 → 浮出詳情卡：85%、tokens/上限、模型、強度、審批模式、Claude 額度與重設時間。
    await tester.tap(find.bySemanticsLabel(RegExp('^架构统筹 状态')).first);
    await tester.pumpAndSettle();
    expect(find.text('上下文已用 85%'), findsOneWidget);
    expect(find.text('170k / 200k'), findsOneWidget);
    expect(find.text('Opus 4.6'), findsOneWidget);
    expect(find.text('High'), findsOneWidget);
    expect(find.text('Plan mode'), findsOneWidget);
    expect(find.text('Claude Code 额度'), findsOneWidget);
    expect(find.text('42%'), findsOneWidget);
    expect(find.text('88%'), findsOneWidget);
    expect(find.textContaining('后重置'), findsWidgets);

    // 點一次收起詳情。
    await tester.tap(find.bySemanticsLabel(RegExp('^架构统筹 状态')).first);
    await tester.pumpAndSettle();

    // 打開右側檢查器：成員列裡也有圖示，待啟動成員「审查验证」不畫 ContextPie 只顯示選的模型「Sonnet」。
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    // 成員在「成员」分頁（任務與成員分開）。
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    final qaStatus = find.byWidgetPredicate((w) => w is TeamMemberStatusInline && w.member.sessionId == 'pending:qa');
    expect(qaStatus, findsOneWidget);
    expect(find.descendant(of: qaStatus, matching: find.byType(ContextPie)), findsNothing);
    expect(find.descendant(of: qaStatus, matching: find.text('Sonnet')), findsOneWidget);

    // 在檢查器點開「后端开发」（codex）的狀態圖示：顯示從 cliStatus.limits 回落的 86% 額度與 32% 上下文。
    final beStatus = find.bySemanticsLabel(RegExp('^后端开发 状态')).last;
    await tester.tap(beStatus);
    await tester.pumpAndSettle();
    expect(find.text('上下文已用 32%'), findsOneWidget);
    expect(find.text('GPT-5.4'), findsOneWidget);
    expect(find.text('86%'), findsOneWidget);

    // 在輸入框打 @ 打開成員浮出清單：清單裡每位成員名稱旁也有對應的狀態圖示／待啟動模型。
    await tester.tap(find.byType(EditableText));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(EditableText), '@');
    await tester.pumpAndSettle();
    final nonInteractiveBadges = find.byWidgetPredicate((w) => w is TeamMemberStatusInline && !w.interactive);
    expect(nonInteractiveBadges, findsNWidgets(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('成员名称旁实时显示这一轮最新进度，点击展开 Markdown 全文，空闲与休眠不显示', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nowMs = testNow;
    final openedSessions = <String>[];
    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '架构统筹',
          'role': 'leader',
          'useWorktree': false,
          'sortOrder': 0,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
          // 空閒成員即使帶著舊 progress 也不應顯示進度列。
          'progress': {'text': '旧一轮不应显示的内容', 'at': nowMs - 120000},
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 1,
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'progress': {
            'text': '## **正在核对** `teams.rs` 的增量推送\n\n已完成表结构检查，接下来补齐单测：\n\n```rust\nlet progress = member.progress.clone();\n```',
            'at': nowMs - 65000,
          },
        },
        {
          'sessionId': 's_qa',
          'displayName': '审查验证',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 2,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'waiting_approval',
          'progress': {'text': '- 准备执行回归脚本，等待审批确认\n\n将覆盖登录与权限校验路径。', 'at': nowMs - 180000},
        },
        {
          'sessionId': 's_sleep',
          'displayName': '文档助手',
          'role': 'member',
          'useWorktree': false,
          'sortOrder': 3,
          'agent': 'codex',
          'status': 'running',
          'liveState': 'sleeping',
          'progress': {'text': '休眠成员不应显示', 'at': nowMs - 600000},
        },
      ],
    };

    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        TeamScreen(
          teamId: 'team_1',
          space: space,
          plugins: const [],
          onOpenSession: openedSessions.add,
          onArchived: () {},
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 空閒與休眠成員不顯示進度。
    expect(find.textContaining('旧一轮不应显示的内容'), findsNothing);
    expect(find.textContaining('休眠成员不应显示'), findsNothing);

    // 時間線卡頭上「后端开发」顯示去 Markdown 後的第一行與「1 分钟前」。
    final beProgressBtn = find.bySemanticsLabel(RegExp('^后端开发 当前进度：正在核对 teams\\.rs 的增量推送，1 分钟前')).first;
    expect(beProgressBtn, findsOneWidget);

    // 點擊時間線卡頭上的進度列 → 展開全文浮層並以 MarkdownView 渲染完整內容與程式碼區塊。
    await tester.tap(beProgressBtn);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsOneWidget);
    expect(find.text('当前进度'), findsOneWidget);
    expect(find.textContaining('已完成表结构检查，接下来补齐单测', findRichText: true), findsOneWidget);
    expect(find.textContaining('let progress = member.progress.clone();', findRichText: true), findsOneWidget);
    expect(find.bySemanticsLabel('复制代码'), findsOneWidget);

    // 點關閉鍵收起全文浮層。
    await tester.tap(find.bySemanticsLabel('关闭进度详情'));
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsNothing);

    // 打開右側檢查器：群成员列裡「后端开发」與「审查验证」都有進度列；點進度列只展開全文、不誤跳進會話。
    await tester.tap(find.bySemanticsLabel('切换检查器'));
    await tester.pumpAndSettle();
    // 成員在「成员」分頁（任務與成員分開）。
    await tester.tap(inspectorTab('成员'));
    await tester.pumpAndSettle();
    final qaInspectorProgress = find.bySemanticsLabel(RegExp('^审查验证 当前进度：准备执行回归脚本，等待审批确认，3 分钟前')).last;
    expect(qaInspectorProgress, findsOneWidget);
    await tester.tap(qaInspectorProgress);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('审查验证 进度详情'), findsOneWidget);
    expect(find.textContaining('将覆盖登录与权限校验路径', findRichText: true), findsOneWidget);
    expect(openedSessions, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机 390 宽时成员进度列放在名称下一行，不挤压名称并可展开全文', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final nowMs = testNow;
    final api = _TeamApi();
    api.detailJson = {
      ...api.detailJson,
      'members': [
        {
          'sessionId': 's_lead',
          'displayName': '架构统筹',
          'role': 'leader',
          'useWorktree': false,
          'sortOrder': 0,
          'agent': 'claude',
          'status': 'running',
          'liveState': 'idle',
        },
        {
          'sessionId': 's_be',
          'displayName': '后端开发',
          'role': 'member',
          'useWorktree': true,
          'sortOrder': 1,
          'agent': 'codex',
          'status': 'running',
          'liveState': 'running',
          'progress': {'text': '正在验证高并发写入锁与断点续传逻辑，确认不会出现重复序号\n\n补充了边界测试用例。', 'at': nowMs - 65000},
        },
      ],
    };

    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        TeamScreen(teamId: 'team_1', space: space, plugins: const [], onOpenSession: (_) {}, onArchived: () {}),
        brightness: Brightness.light,
        size: const Size(390, 844),
      ),
    );
    await tester.pumpAndSettle();

    final progressWidget = find.byType(TeamMemberProgressInline).last;
    expect(progressWidget, findsOneWidget);
    // 進度列位於同一張卡片的成員名稱「后端开发」下方，不擠壓名稱同一行。
    final nameRect = tester.getRect(find.text('后端开发').last);
    final progressRect = tester.getRect(progressWidget);
    expect(progressRect.top, greaterThanOrEqualTo(nameRect.bottom - 2));

    // 點擊進度列在手機 390 寬也能完整展開全文且不溢出。
    await tester.tap(progressWidget);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('后端开发 进度详情'), findsOneWidget);
    expect(find.textContaining('补充了边界测试用例', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('团队时间线回到最新按钮：往上翻阅出现、新动态亮品牌点、点按滚到底并清除红点与隐藏', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final longEvents = [
      for (var i = 1; i <= 14; i++)
        {
          'seq': i,
          'teamId': 'team_1',
          'kind': 'member_result',
          'sessionId': 's_be',
          'actorName': '后端开发',
          'text': '第 $i 轮完成说明：\n\n- 已验证时间线事件编号 #$i\n- 确认滚动位置与布局计算无误\n- 补充回归测试用例与日志校验',
          'createdAt': testNow - (15 - i) * 60000,
        },
    ];
    api.detailJson = {...api.detailJson, 'lastSeq': 14, 'events': longEvents};

    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        UiScale(
          touch: false,
          child: TeamScreen(
            teamId: 'team_1',
            space: space,
            plugins: const [],
            onOpenSession: (_) {},
            onArchived: () {},
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    Finder jumpHit() => find.bySemanticsLabel('回到最新').hitTestable();
    Finder jumpUnreadHit() => find.bySemanticsLabel('回到最新（有新内容）').hitTestable();

    // 初次載入停在頂端（距底超過 48）：顯示「回到最新」，不亮新動態紅點。
    expect(jumpHit(), findsOneWidget);
    expect(jumpUnreadHit(), findsNothing);

    // 尺寸與位置照對話頁：34 見方、電腦離右 26、離底 12，位於輸入卡上方不重疊。
    final feedList = find.byWidgetPredicate((w) => w is ListView && w.scrollDirection == Axis.vertical);
    final feedStack = tester.getRect(find.ancestor(of: feedList, matching: find.byType(Stack)).first);
    final jumpRect = tester.getRect(find.byType(JumpButton));
    final composerRect = tester.getRect(find.byType(Composer));
    expect(jumpRect.width, closeTo(34, 0.2));
    expect(jumpRect.height, closeTo(34, 0.2));
    expect(feedStack.right - jumpRect.right, closeTo(26, 0.2));
    expect(feedStack.bottom - jumpRect.bottom, closeTo(12, 0.2));
    expect(jumpRect.bottom, lessThanOrEqualTo(composerRect.top));

    // 點擊「回到最新」→ 動畫捲到最底且按鈕隱藏。
    await tester.tap(jumpHit());
    await tester.pumpAndSettle();
    final scroll = tester.widget<ListView>(feedList).controller!;
    expect(scroll.position.extentAfter, lessThanOrEqualTo(1));
    expect(jumpHit(), findsNothing);

    // 往上翻閱（離底超過 48）→ 按鈕重新出現，此時尚未有新動態，不亮點。
    scroll.jumpTo(scroll.position.maxScrollExtent - 360);
    await tester.pumpAndSettle();
    expect(jumpHit(), findsOneWidget);
    expect(jumpUnreadHit(), findsNothing);

    // 往上翻閱期間收到新動態 → 右上角亮品牌色的點（讀屏名稱「回到最新（有新内容）」）。
    api.append({'kind': 'member_result', 'sessionId': 's_be', 'actorName': '后端开发', 'text': '第 15 轮新动态已送达'});
    space.putTeam(TeamSummary.fromJson({...api.detailJson, 'revision': 99}));
    await tester.pumpAndSettle();
    expect(jumpUnreadHit(), findsOneWidget);

    // 點擊帶未讀點的按鈕 → 動畫捲到底、清掉未讀點並隱藏按鈕。
    await tester.tap(jumpUnreadHit());
    await tester.pumpAndSettle();
    expect(scroll.position.extentAfter, lessThanOrEqualTo(1));
    expect(jumpHit(), findsNothing);
    expect(jumpUnreadHit(), findsNothing);

    // 再往上翻閱也不應殘留舊的未讀點。
    scroll.jumpTo(scroll.position.maxScrollExtent - 360);
    await tester.pumpAndSettle();
    expect(jumpHit(), findsOneWidget);
    expect(jumpUnreadHit(), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机 390 宽时回到最新按钮位于右下角（离右 16、离底 10），键盘升起时跟随输入卡上移', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi();
    final longEvents = [
      for (var i = 1; i <= 14; i++)
        {
          'seq': i,
          'teamId': 'team_1',
          'kind': 'member_result',
          'sessionId': 's_be',
          'actorName': '后端开发',
          'text': '手机时间线第 $i 条结论：\n\n确认列表超出首屏高度后出现回到最新按钮。',
          'createdAt': testNow - (15 - i) * 60000,
        },
    ];
    api.detailJson = {...api.detailJson, 'lastSeq': 14, 'events': longEvents};

    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        UiScale(
          touch: true,
          child: TeamScreen(
            teamId: 'team_1',
            space: space,
            plugins: const [],
            onOpenSession: (_) {},
            onArchived: () {},
          ),
        ),
        brightness: Brightness.light,
        size: const Size(390, 844),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.bySemanticsLabel('回到最新').hitTestable(), findsOneWidget);
    final feedList = find.byWidgetPredicate((w) => w is ListView && w.scrollDirection == Axis.vertical);
    final feedBefore = tester.getRect(find.ancestor(of: feedList, matching: find.byType(Stack)).first);
    final jumpBefore = tester.getRect(find.byType(JumpButton));
    final composerBefore = tester.getRect(find.byType(Composer));
    expect(jumpBefore.width, closeTo(34, 0.2));
    expect(jumpBefore.height, closeTo(34, 0.2));
    expect(feedBefore.right - jumpBefore.right, closeTo(16, 0.2));
    expect(feedBefore.bottom - jumpBefore.bottom, closeTo(10, 0.2));
    expect(jumpBefore.bottom, lessThanOrEqualTo(composerBefore.top));

    // 鍵盤升起時，按鈕跟著輸入卡同步上移且不蓋住輸入卡。
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    await tester.pumpAndSettle();
    final feedAfter = tester.getRect(find.ancestor(of: feedList, matching: find.byType(Stack)).first);
    final jumpAfter = tester.getRect(find.byType(JumpButton));
    final composerAfter = tester.getRect(find.byType(Composer));
    expect(jumpAfter.bottom, lessThan(jumpBefore.bottom - 200));
    expect(feedAfter.bottom - jumpAfter.bottom, closeTo(10, 0.2));
    expect(jumpAfter.bottom, lessThanOrEqualTo(composerAfter.top));
    expect(tester.takeException(), isNull);
  });

  testWidgets('团队页输入卡下方显示项目分支与改动，点击改动打开分支改动分页、分支打开分支菜单、更多可打开文件，不显示会话专属状态', (tester) async {
    clearFileListings();
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi()
      ..projectGitJson = {
        'repo': true,
        'branch': 'main',
        'head': 'a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'ahead': 1,
        'behind': 0,
        'files': [
          {'path': 'lib/main.dart', 'status': 'M', 'added': 24, 'removed': 7, 'staged': false},
        ],
        'truncated': false,
      }
      ..projectFilesJson = {
        'files': ['README.md', 'lib/main.dart'],
        'truncated': false,
      }
      ..gitBranchesJson = {
        'current': 'main',
        'local': [
          {'name': 'main', 'current': true, 'ahead': 1},
          {'name': 'feat/status-row', 'current': false},
        ],
        'remote': [],
      };

    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        UiScale(
          touch: false,
          child: TeamScreen(
            teamId: 'team_1',
            space: space,
            plugins: const [],
            onOpenSession: (_) {},
            onArchived: () {},
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    // 專案目錄的 git 狀態直接讀 /projects/p1/git，不依賴某個會話。
    expect(api.requests.any((req) => req.$1 == 'GET' && req.$2 == '/projects/p1/git'), isTrue);

    // StatusRow 位於輸入卡下方，顯示分支 main 與改動 +24 −7；不顯示會話專屬狀態。
    final composerRect = tester.getRect(find.byType(Composer));
    final statusRect = tester.getRect(find.byType(StatusRow));
    expect(statusRect.top, greaterThanOrEqualTo(composerRect.bottom));
    expect(find.bySemanticsLabel(RegExp('^分支：main')), findsOneWidget);
    final changesBtn = find.bySemanticsLabel(RegExp('^改动：'));
    expect(changesBtn, findsOneWidget);
    expect(find.text('+24'), findsOneWidget);
    expect(find.text('−7'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('^上下文')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^整体状况')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^本机')), findsNothing);
    expect(find.bySemanticsLabel(RegExp('^终端尺寸')), findsNothing);

    // 點「改动」直接打開團隊檢查器的「分支改动」分頁並載入分支改動。
    await tester.tap(changesBtn);
    await tester.pumpAndSettle();
    expect(api.requests.any((req) => req.$1 == 'GET' && req.$2 == '/teams/team_1/changes'), isTrue);
    expect(find.textContaining('tap/team-1-be'), findsOneWidget);

    // 點分支按鈕照會話頁打開分支選單，列出其他分支。
    await tester.tap(find.bySemanticsLabel(RegExp('^分支：main')));
    await tester.pumpAndSettle();
    expect(api.requests.any((req) => req.$1 == 'GET' && req.$2 == '/sessions/s_lead/git/branches'), isTrue);
    expect(find.text('feat/status-row'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // 點「更多」→「文件」打開專案檔案面板並列出專案檔案。
    await tester.tap(find.bySemanticsLabel(RegExp('^更多状态：文件')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('文件'));
    await tester.pumpAndSettle();
    expect(api.requests.any((req) => req.$1 == 'GET' && req.$2.startsWith('/projects/p1/files')), isTrue);
    expect(find.text('README.md'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('团队项目非 git 仓库时状态列显示文件夹，点击显示目录与复制路径', (tester) async {
    tester.view.physicalSize = const Size(1280, 860);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi()..projectGitJson = {'repo': false};
    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        UiScale(
          touch: false,
          child: TeamScreen(
            teamId: 'team_1',
            space: space,
            plugins: const [],
            onOpenSession: (_) {},
            onArchived: () {},
          ),
        ),
        brightness: Brightness.light,
        size: const Size(1280, 860),
      ),
    );
    await tester.pumpAndSettle();

    final folderBtn = find.bySemanticsLabel(RegExp('Tap-Code'));
    expect(folderBtn, findsWidgets);
    expect(find.bySemanticsLabel(RegExp('^改动：')), findsNothing);
    // 點擊狀態列裡的資料夾膠囊（位於 StatusRow 內）→ 打開當前工作目錄與复制路径。
    final statusFolder = find.descendant(of: find.byType(StatusRow), matching: find.text('Tap-Code'));
    expect(statusFolder, findsOneWidget);
    await tester.tap(statusFolder);
    await tester.pumpAndSettle();
    expect(find.text('当前工作目录'), findsOneWidget);
    expect(find.text('/srv/Tap-Code'), findsOneWidget);
    expect(find.text('复制路径'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('手机 390 宽时团队状态列位于输入卡下方，键盘升起时跟随输入卡上移，点击改动打开分支改动分页', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final api = _TeamApi()
      ..projectGitJson = {
        'repo': true,
        'branch': 'main',
        'head': 'a09cf76aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
        'files': [
          {'path': 'lib/main.dart', 'status': 'M', 'added': 12, 'removed': 3, 'staged': false},
        ],
        'truncated': false,
      };
    final space = _FakeSpace(api);
    await tester.pumpWidget(
      _app(
        UiScale(
          touch: true,
          child: TeamScreen(
            teamId: 'team_1',
            space: space,
            plugins: const [],
            onOpenSession: (_) {},
            onArchived: () {},
          ),
        ),
        brightness: Brightness.light,
        size: const Size(390, 844),
      ),
    );
    await tester.pumpAndSettle();

    final composerBefore = tester.getRect(find.byType(Composer));
    final statusBefore = tester.getRect(find.byType(StatusRow));
    expect(statusBefore.top, greaterThanOrEqualTo(composerBefore.bottom));

    // 鍵盤升起時，狀態列緊貼在輸入卡下方並隨輸入卡上移。
    tester.view.viewInsets = const FakeViewPadding(bottom: 280);
    await tester.pumpAndSettle();
    final composerAfter = tester.getRect(find.byType(Composer));
    final statusAfter = tester.getRect(find.byType(StatusRow));
    expect(statusAfter.bottom, lessThan(statusBefore.bottom - 200));
    expect(statusAfter.top, greaterThanOrEqualTo(composerAfter.bottom));

    // 收起鍵盤後點「改动」→ 手機推入面板並直接切到「分支改动」分頁。
    tester.view.viewInsets = FakeViewPadding.zero;
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(RegExp('^改动：')));
    await tester.pumpAndSettle();
    expect(find.textContaining('tap/team-1-be'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}

/// 測試用插件：把目前收到的 CLI 畫在工具鍵與提示上，送出時替 codex 改寫文字（不寫回已清空的草稿）。
class _AgentProbeAddon extends ComposerAddon {
  _AgentProbeAddon(this.host);

  final ComposerContext host;

  @override
  Widget? action(BuildContext context) => Text('PLUGIN:${host.agent}');

  @override
  Widget? note(BuildContext context) => host.field ? null : Text('NOTE:${host.agent}');

  @override
  Future<String?> prepareSend(String text) async {
    if (host.agent != 'codex') return text;
    return '[codex] ${text.replaceAll('@后端开发', '@後端開發')}';
  }
}
