// 更改會話自己的工作目錄。對應 web/src/SessionDirectory.tsx；表單數字沿用管理會話的 doc-page（上14、左右20）
// 與 DirectoryPicker（間隔8、輸入欄與瀏覽清單），確認操作不修改專案的全域目錄。
import 'package:flutter/widgets.dart';

import '../api/models.dart';
import '../logic/agent_kinds.dart' show resumes;
import '../state/workspace.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import 'directory_picker.dart';

const directoryNote = '仅更改此会话的工作目录。更改时重新连接，保留当前对话；正在工作时等待本轮结束，不会中断。';
const directoryPendingNote = '已排定，当前工作结束后更改工作目录';

class SessionDirectoryPage extends StatefulWidget {
  const SessionDirectoryPage({super.key, required this.space, required this.session, required this.onChanged});

  final ServerSpace space;
  final Session session;
  final void Function(Session? session, bool pending, String path) onChanged;

  @override
  State<SessionDirectoryPage> createState() => _SessionDirectoryPageState();
}

class _SessionDirectoryPageState extends State<SessionDirectoryPage> {
  final _path = TextEditingController();
  String? _current;
  String? _pending;
  String? _error;
  var _busy = false;

  String get _base => '/sessions/${Uri.encodeComponent(widget.session.id)}/directory';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(SessionDirectoryPage old) {
    super.didUpdateWidget(old);
    if (old.session.id != widget.session.id) {
      _current = _pending = _error = null;
      _load();
    }
  }

  Future<void> _load() async {
    setState(() => _error = null);
    final id = widget.session.id;
    try {
      final json = await widget.space.api.get<Map<String, dynamic>>(_base);
      if (!mounted || widget.session.id != id) return;
      setState(() {
        _current = json['path'] as String;
        _pending = json['pending'] as String?;
        _path.text = _pending ?? _current!;
      });
    } catch (error) {
      if (mounted && widget.session.id == id) setState(() => _error = '$error');
    }
  }

  Future<void> _change() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final json = await widget.space.api.post<Map<String, dynamic>>(_base, {
        'path': _path.text.trim(),
      }, const Duration(seconds: 30));
      if (!mounted) return;
      final pending = json['pending'] == true;
      final path = json['path'] as String;
      final raw = json['session'];
      final session = raw is Map ? Session.fromJson(raw.cast<String, dynamic>()) : null;
      setState(() {
        _pending = pending ? path : null;
        _path.text = path;
      });
      widget.onChanged(session, pending, path);
    } catch (error) {
      if (mounted) setState(() => _error = '$error');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _path.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final note = TapText.sans(11.1429, height: 17.8286, color: c.mutedFg);
    final blocked = !widget.session.running
        ? '会话已结束，恢复后可更改工作目录。'
        : !resumes(widget.session.agent)
        ? '此类会话暂不支持更改工作目录。'
        : null;
    Widget path(String title, String value) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        Text(title, style: note),
        Text(value, style: TapText.mono(11.1429, height: 16.7143, color: c.fg)),
      ],
    );
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: DocScroll(
        top: 14,
        children: [
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 14 * k,
            children: [
              Text(directoryNote, style: note),
              if (blocked != null) Text(blocked, style: note),
              if (widget.session.worktree case final tree? when tree.removedAt == null)
                Text('此会话使用独立工作树，只能选择该工作树内的目录。', style: note),
              if (_current == null && _error == null) const DocLoading('正在读取…'),
              if (_current != null) ...[
                path('当前工作目录', _current!),
                if (_pending != null) Semantics(liveRegion: true, child: path(directoryPendingNote, _pending!)),
                AbsorbPointer(
                  absorbing: _busy || blocked != null,
                  child: DirectoryPicker(
                    api: widget.space.api,
                    controller: _path,
                    onChange: (_) => setState(() {}),
                    exclude: const [],
                    label: '新工作目录',
                  ),
                ),
              ],
              if (_error != null) FormError(_error!),
              if (_current == null && _error != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TapButton(label: '重新读取', onPressed: _load),
                ),
              if (_current != null)
                Align(
                  alignment: Alignment.centerRight,
                  child: TapButton(
                    label: _busy ? '正在更改…' : '确认更改',
                    primary: true,
                    busy: _busy,
                    onPressed:
                        _busy ||
                            blocked != null ||
                            _path.text.trim().isEmpty ||
                            _path.text.trim() == _current ||
                            _path.text.trim() == _pending
                        ? null
                        : _change,
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
