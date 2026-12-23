// 選擇執行機器上的項目目錄：列出最近在 CLI 裡用過的目錄與找到的 Git 倉庫，也可以一層層瀏覽；輸入路徑時（停手 0.18 秒
// 後）列出上一層裡名稱相符的子目錄。只讀目錄名稱，不讀檔案內容。對應 web/src/DirectoryPicker.tsx 與 styles.css 的
// .dir-picker、.dir-section、.dir-list、.dir-browser、.dir-empty（數字照網頁端量的：measure.mjs 的 nsess 情境加 ADD=1）。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../logic/format.dart';
import '../logic/new_session.dart';
import '../theme/theme.dart';
import '../ui/controls.dart';
import '../ui/form.dart';
import '../ui/icon.dart';
import '../ui/ui_scale.dart';
import 'session/inspector_parts.dart' show InspIconButton;

class DirectoryPicker extends StatefulWidget {
  const DirectoryPicker({
    super.key,
    required this.api,
    required this.controller,
    required this.onChange,
    required this.exclude,
    this.label = '执行主机上的目录',
  });

  /// 列哪一台的目錄（新增其他伺服器的項目時是那台）。
  final Api api;

  /// 輸入框裡的路徑（項目表單拿著）。
  final TextEditingController controller;

  /// 路徑變了：你打的字，或點了建議、補全、「选这个」。
  final ValueChanged<String> onChange;

  /// 已經加入的項目目錄，不再出現在建議裡。
  final List<String> exclude;

  /// 輸入框的名稱（可以選在哪台時寫「所选机器上的目录」）。
  final String label;

  @override
  State<DirectoryPicker> createState() => _DirectoryPickerState();
}

class _DirectoryPickerState extends State<DirectoryPicker> {
  DirSuggestions? _suggestions;

  /// 讀過的目錄（補全與逐層瀏覽共用，跟網頁端同一個查詢鍵），與正在讀的。
  final _listings = <String, DirListing>{};
  final _reading = <String>{};

  /// 輸入框裡的字是你打的（不是點了建議填進去的）：這時才補全。
  var _typed = false;

  /// 停手 0.18 秒後的輸入。
  late String _settled = widget.controller.text;
  Timer? _debounce;

  /// 正在瀏覽的目錄；null 是沒在瀏覽。
  String? _browsePath;
  String _error = '';

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_changed);
    _suggest();
  }

  @override
  void didUpdateWidget(DirectoryPicker old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_changed);
      widget.controller.addListener(_changed);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_changed);
    _debounce?.cancel();
    super.dispose();
  }

  Future<void> _suggest() async {
    DirSuggestions found;
    try {
      found = DirSuggestions.fromJson(await widget.api.get<Map<String, dynamic>>('/fs/suggest'));
    } catch (_) {
      // 讀不到就沒有建議（網頁端照樣當成空的）。
      found = const DirSuggestions();
    }
    if (mounted) setState(() => _suggestions = found);
  }

  /// 輸入變了（打字或填進去的）：停手 0.18 秒後算補全。
  void _changed() {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 180), () {
      if (!mounted) return;
      setState(() => _settled = widget.controller.text);
      final parent = completionParent(_settled);
      if (_typed && isAbsolutePath(_settled)) _list(parent);
    });
    setState(() {});
  }

  /// 讀一層目錄（讀過的不再讀）；[browse] 是逐層瀏覽的那一層，讀不到時寫原因。
  Future<void> _list(String path, {bool browse = false}) async {
    if (_listings.containsKey(path) || _reading.contains(path)) return;
    setState(() {
      _reading.add(path);
      if (browse) _error = '';
    });
    try {
      final listing = DirListing.fromJson(
        await widget.api.get<Map<String, dynamic>>('/fs/list?path=${Uri.encodeQueryComponent(path)}'),
      );
      if (!mounted) return;
      setState(() => _listings[path] = listing);
    } catch (error) {
      if (!mounted) return;
      if (browse && _browsePath == path) setState(() => _error = error.toString());
    } finally {
      if (mounted) setState(() => _reading.remove(path));
    }
  }

  void _open(String path) {
    setState(() {
      _browsePath = path;
      _error = '';
    });
    _list(path, browse: true);
  }

  /// 選了一個目錄：填進輸入框（不算你打的，不再補全）。
  void _choose(String path) {
    _typed = false;
    widget.controller.value = TextEditingValue(
      text: path,
      selection: TextSelection.collapsed(offset: path.length),
    );
    widget.onChange(path);
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final value = widget.controller.text;
    final suggestions = _suggestions;
    final completing = _typed && isAbsolutePath(_settled);
    final completions = completing
        ? completionsOf(_listings[completionParent(_settled)], settled: _settled, value: value)
        : const <DirEntry>[];
    final browsePath = _browsePath;
    final browsing = browsePath == null ? null : _listings[browsePath];
    final loading = browsePath != null && _reading.contains(browsePath);
    final shown = (suggestions ?? const DirSuggestions()).shown(widget.exclude);
    final now = DateTime.now().millisecondsSinceEpoch;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8 * k,
      children: [
        LabeledField(
          label: widget.label,
          controller: widget.controller,
          mono: true,
          placeholder: suggestions != null && suggestions.home.isNotEmpty
              ? '${suggestions.home}${pathSeparator(suggestions.home)}…'
              : '/home/you/code/site',
          onChanged: (text) {
            _typed = true;
            widget.onChange(text);
          },
        ),
        if (completions.isNotEmpty)
          Semantics(
            label: '补全',
            container: true,
            explicitChildNodes: true,
            child: Container(
              padding: EdgeInsets.all(4 * k),
              decoration: BoxDecoration(
                border: Border.all(color: c.border),
                borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final entry in completions)
                    _DirRow(
                      icon: entry.git ? TapIcon.folderGit2 : TapIcon.folder,
                      label: entry.path,
                      onTap: () => _choose(entry.path),
                      child: Text(
                        entry.path,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.mono(11.6071, height: 17.4107, color: c.fg),
                      ),
                    ),
                ],
              ),
            ),
          ),
        if (browsing != null)
          _browser(c, k, browsing, loading)
        else ...[
          if (shown.recent.isNotEmpty)
            _Section(
              title: '最近在 CLI 里用过',
              children: [
                for (final item in shown.recent)
                  _DirRow(
                    icon: TapIcon.history,
                    label: item.name,
                    selected: value == item.path,
                    onTap: () => _choose(item.path),
                    trailing: item.lastUsed == null ? null : relativeTime(item.lastUsed!, now),
                    child: _NamePath(name: item.name, path: item.path),
                  ),
              ],
            ),
          if (shown.repos.isNotEmpty)
            _Section(
              title: 'Git 仓库',
              children: [
                for (final item in shown.repos)
                  _DirRow(
                    icon: TapIcon.folderGit2,
                    label: item.name,
                    selected: value == item.path,
                    onTap: () => _choose(item.path),
                    child: _NamePath(name: item.name, path: item.path),
                  ),
              ],
            ),
          TapTextButton(
            label: '浏览目录',
            icon: TapIcon.folderOpen,
            busy: loading,
            stretch: true,
            onPressed: () =>
                _open(isAbsolutePath(value) ? value : (suggestions?.home.isNotEmpty == true ? suggestions!.home : '/')),
          ),
        ],
        if (_error.isNotEmpty) FormError(_error),
      ],
    );
  }

  /// 逐層瀏覽（`.dir-browser`）：上面一列是上一级、現在的路徑、「选这个」，底下是子目錄（最高 260，捲動）。
  Widget _browser(TapColors c, double k, DirListing browsing, bool loading) {
    final parent = browsing.parent;
    final canUp = parent != null && !loading;
    return Container(
      padding: EdgeInsets.all(6 * k),
      decoration: BoxDecoration(
        border: Border.all(color: c.border),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          Container(
            padding: EdgeInsets.fromLTRB(2 * k, 2 * k, 2 * k, 6 * k),
            decoration: BoxDecoration(
              border: Border(bottom: BorderSide(color: c.border)),
            ),
            child: Row(
              spacing: 8 * k,
              children: [
                // 上一级（`.icon-button.is-small`：26 見方、15 的箭頭，按不下時淡到 0.4）：按著時 --muted 的底、--fg 的
                // 箭頭（`.icon-button:active`），以前按著不變色。
                InspIconButton(
                  icon: TapIcon.arrowUp,
                  label: '上一级',
                  small: true,
                  onTap: canUp ? () => _open(parent) : null,
                ),
                Expanded(
                  child: Text(
                    browsing.path,
                    maxLines: 1,
                    softWrap: false,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.mono(11.1429, height: 16.7143, color: c.fg),
                  ),
                ),
                TapButton(
                  label: '选这个',
                  icon: TapIcon.check,
                  small: true,
                  iconSize: 14 * k,
                  iconStroke: 2,
                  onPressed: () => _choose(browsing.path),
                ),
              ],
            ),
          ),
          // Windows 的執行內核有好幾個磁碟時，在這裡切換；「上一级」只走到這個磁碟的根目錄。
          if (browsing.roots.length > 1)
            DriveButtons(roots: browsing.roots, current: browsing.path, onOpen: loading ? null : _open),
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: 260 * k),
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final entry in browsing.entries)
                    _DirRow(
                      icon: entry.git ? TapIcon.folderGit2 : TapIcon.folder,
                      label: entry.name,
                      onTap: () => _open(entry.path),
                      trailing: entry.git ? 'Git' : null,
                      child: Text(
                        entry.name,
                        maxLines: 1,
                        softWrap: false,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(13, height: 19.5, color: c.fg),
                      ),
                    ),
                  if (browsing.entries.isEmpty)
                    Padding(
                      padding: EdgeInsets.all(10 * k),
                      child: Text('没有子目录', style: TapText.sans(11.6071, height: 17.4107, color: c.mutedFg)),
                    ),
                ],
              ),
            ),
          ),
          if (browsing.truncated) const FormNote([('目录太多，只列出前 500 个。', false)]),
          TapTextButton(label: '收起浏览', stretch: true, onPressed: () => setState(() => _browsePath = null)),
        ],
      ),
    );
  }
}

/// 磁碟一列（Windows 的執行內核有好幾個磁碟時）：每個磁碟一個小按鈕（`D:`），正在瀏覽的那個亮著；點正在瀏覽的
/// 磁碟回到它的根目錄。「上一级」只走到磁碟的根目錄，換磁碟靠這一列。
class DriveButtons extends StatelessWidget {
  const DriveButtons({super.key, required this.roots, required this.current, required this.onOpen});

  /// 磁碟根目錄（`C:\`、`D:\`），照後端給的順序。
  final List<String> roots;

  /// 正在瀏覽的路徑。
  final String current;

  /// 點了某個磁碟；讀取中時是 null（按不下）。
  final ValueChanged<String>? onOpen;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final drive = driveOf(current);
    final open = onOpen;
    return Semantics(
      label: '磁盘',
      container: true,
      explicitChildNodes: true,
      child: Padding(
        padding: EdgeInsets.fromLTRB(2 * k, 2 * k, 2 * k, 4 * k),
        child: Wrap(
          spacing: 6 * k,
          runSpacing: 6 * k,
          children: [
            for (final root in roots)
              TapButton(
                label: driveOf(root) ?? root,
                icon: TapIcon.hardDrive,
                small: true,
                iconSize: 14 * k,
                on: drive != null && driveOf(root) == drive,
                onPressed: open == null ? null : () => open(root),
              ),
          ],
        ),
      ),
    );
  }
}

/// 一段建議（`.dir-section`）：小標（上下各 4）與底下的清單。
class _Section extends StatelessWidget {
  const _Section({required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Semantics(
      label: title,
      container: true,
      explicitChildNodes: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: EdgeInsets.symmetric(vertical: 4 * k),
            child: ExcludeSemantics(
              child: Text(
                title,
                style: TapText.sans(10.6786, height: 16.0179, weight: FontWeight.w500, color: c.mutedFg),
              ),
            ),
          ),
          ...children,
        ],
      ),
    );
  }
}

/// 目錄名（粗）與底下一行等寬字的路徑，放不下時省略。
class _NamePath extends StatelessWidget {
  const _NamePath({required this.name, required this.path});

  final String name;
  final String path;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          name,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: TapText.sans(12.5357, height: 18.8036, weight: FontWeight.w500, color: c.fg),
        ),
        Text(
          path,
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: TapText.mono(10.6786, height: 16.0179, color: c.mutedFg),
        ),
      ],
    );
  }
}

/// 清單的一列（`.dir-list button`）：灰色圖示、內容、靠右的小字；至少一列高（`--row`），選中的是灰底加一圈框。
class _DirRow extends StatefulWidget {
  const _DirRow({
    required this.icon,
    required this.label,
    required this.onTap,
    required this.child,
    this.trailing,
    this.selected = false,
  });

  final TapIcon icon;
  final String label;
  final VoidCallback onTap;
  final Widget child;
  final String? trailing;
  final bool selected;

  @override
  State<_DirRow> createState() => _DirRowState();
}

class _DirRowState extends State<_DirRow> {
  var _hover = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final lit = widget.selected || (_hover && !UiScale.touchOf(context));
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.label,
      excludeSemantics: true,
      onTap: widget.onTap,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Container(
            constraints: BoxConstraints(minHeight: rowOf(context)),
            padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 4 * k),
            decoration: BoxDecoration(
              color: lit ? c.muted : null,
              borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
            ),
            // 選中：框內一圈 1（inset 0 0 0 1px），畫在上面，不推動內容。
            foregroundDecoration: widget.selected
                ? BoxDecoration(
                    border: Border.all(color: c.borderStrong),
                    borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                  )
                : null,
            child: Row(
              spacing: 10 * k,
              children: [
                TapIconView(widget.icon, size: 15 * k, color: c.mutedFg),
                Expanded(child: widget.child),
                if (widget.trailing != null)
                  Text(widget.trailing!, style: TapText.sans(10.6786, height: 16.0179, color: c.mutedFg)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
