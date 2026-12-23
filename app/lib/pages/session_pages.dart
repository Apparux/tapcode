// 「管理会话」裡跟設定有關的共用幾頁（見 session_manage.dart）：專案裡的設定檔、會話等級的設定讀到哪了、重新連接。各 CLI
// 的「权限」那幾頁在它的適配器旁（lib/cli/<id>_rules.dart，見 lib/cli/pages.dart 的 RulesPages）。對應
// web/src/SessionPages.tsx 的 SettingsGate、FilesPage、Reconnect。專案裡的設定檔（CLAUDE.md、AGENTS.md…）打開就能改；
// 改了以後這個專案新開的會話直接用，這個會話要馬上生效就重新連接。
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart';
import '../logic/agent_files.dart';
import '../logic/agent_kinds.dart';
import '../state/session_settings.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';

/// 還在讀、讀不到時寫明；讀到了畫出內容（SessionPages.tsx 的 SettingsGate）。
class SettingsGate extends StatelessWidget {
  const SettingsGate({super.key, required this.state, required this.builder});

  final SessionSettingsState state;
  final Widget Function(BuildContext context, SessionSettings data) builder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: state,
    builder: (context, _) {
      final data = state.data;
      if (data != null) return builder(context, data);
      if (state.error != null) return FormError(state.error!);
      return const DocLoading('正在读这个会话的设置…');
    },
  );
}

/// 「项目里的设置文件」：一個檔一列，寫什麼時候改的；點了打開編輯，沒有的新建。
class FilesPage extends StatelessWidget {
  const FilesPage({
    super.key,
    required this.api,
    required this.session,
    required this.state,
    required this.onEdit,
    this.agents = const [],
    this.onReplaced,
  });

  final Api api;
  final Session session;
  final SessionSettingsState state;
  final ValueChanged<AgentFile> onEdit;

  /// 那台 /info 的 CLI 清單（加進來的 CLI 的名稱）。
  final List<Map<String, dynamic>> agents;
  final ValueChanged<Session>? onReplaced;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final name = agentNameOf(session.agent, agents);
    return SettingsGate(
      state: state,
      builder: (context, data) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsSection(
            note: DocNote(
              '',
              spans: [
                TextSpan(
                  text: data.dir,
                  style: TapText.mono(11.1429, height: 17.2714, color: c.mutedFg),
                ),
                TextSpan(text: ' 里的，只管这个项目，跟 $name 全局的设置（设置 → Agent）分开。点了打开编辑，没有的新建。'),
              ],
            ),
            children: [
              for (final file in data.files)
                Entry(
                  label: file.label,
                  mono: true,
                  value: file.exists
                      ? '${file.note.split('：').first}${file.modified != null ? ' · 改于 ${when(file.modified!)}' : ''}'
                      : '还没有，点了新建',
                  onTap: () => onEdit(file),
                ),
            ],
          ),
          if (data.running && resumes(session.agent))
            Reconnect(api: api, session: session, granted: data.granted.length, onReplaced: onReplaced),
        ],
      ),
    );
  }
}

/// 改了要馬上生效、或要清掉本會話的允許：重新連接（空著的現在做，工作中的做完這一輪）。上面一條線，左邊說明、右邊按鈕
/// （`.session-settings-foot`，上面隔 18）。
class Reconnect extends StatefulWidget {
  const Reconnect({
    super.key,
    required this.api,
    required this.session,
    required this.granted,
    this.note,
    this.onReplaced,
  });

  final Api api;
  final Session session;
  final int granted;

  /// 還沒按時寫的說明（沒寫照設定檔的寫法）。
  final String? note;

  /// 現在就換好了（傳回取代它的新會話）。
  final ValueChanged<Session>? onReplaced;

  @override
  State<Reconnect> createState() => _ReconnectState();
}

class _ReconnectState extends State<Reconnect> {
  var _busy = false;

  /// 按過之後的結果：現在就換好了（true）、這一輪做完再換（false）。
  bool? _done;
  String? _error;

  Future<void> _reconnect() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final result = await widget.api.post<Map<String, dynamic>>(
        '/sessions/${Uri.encodeComponent(widget.session.id)}/reconnect',
      );
      final next = result['session'];
      if (next is Map) widget.onReplaced?.call(Session.fromJson(next.cast<String, dynamic>()));
      if (mounted) setState(() => _done = next is Map);
    } on ApiError catch (failure) {
      if (mounted) setState(() => _error = failure.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final done = _done;
    final text = done != null
        ? (done ? '已经重新连接，对话接着' : '这一轮做完就重新连接')
        : widget.note ?? '改了以后，这个项目新开的会话直接用；这个会话要马上生效${widget.granted > 0 ? '、或要清掉本会话的允许' : ''}，就重新连接（对话接着，不会丢）。';
    final style = TapText.sans(11.6071, height: 17.4107, color: c.mutedFg);
    final button = TapButton(
      label: '重新连接',
      icon: TapIcon.rotateCw,
      iconSize: 14 * k,
      gap: 6,
      spin: _busy,
      onPressed: _busy || done != null ? null : _reconnect,
    );
    return Container(
      margin: EdgeInsets.only(top: 18 * k),
      padding: EdgeInsets.only(top: 12 * k),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: c.border, width: k),
        ),
      ),
      child: LayoutBuilder(
        builder: (context, box) {
          // 說明至少 16em 寬（`flex: 1 1 16em`），跟按鈕放不下一列時按鈕換到下一列、靠右。
          final wide = box.maxWidth >= 16 * 11.6071 + 12 * k + 110;
          final children = [
            Text(text, style: style),
            if (_error != null) Text(_error!, style: TapText.sans(11.6071, height: 17.4107, color: c.destructive)),
          ];
          if (!wide) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 8 * k,
              children: [
                ...children,
                Align(alignment: Alignment.centerRight, child: button),
              ],
            );
          }
          return Row(
            spacing: 12 * k,
            children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 8 * k, children: children),
              ),
              button,
            ],
          );
        },
      ),
    );
  }
}
