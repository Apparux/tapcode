// Codex 供應者管理（web/src/cli/codex/ProviderPage.tsx）：清單（正在用的那一個標「当前使用」，其他的可一鍵設為當前；
// 編輯在右邊，複製與刪除收在「⋯」裡）、建立、複製、逐欄保存與刪除確認。新增、編輯是設定裡的下一層（電腦在右邊那一欄、
// 手機推入一頁），刪除放在編輯頁的最下面，也可以從「⋯」確認後刪除。
// 原文轉換交給後端，ConfigDoc 仍負責版本比對、保存佇列與撤銷，未知的設定和註解不會被表單重寫。
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../api/api.dart';
import '../api/models.dart' show Json;
import '../logic/agent_native.dart';
import '../pages/settings/parts.dart' show CredBadge, DangerAction, IconSquare, SettingsEmptyState;
import '../pages/settings/settings.dart' show SettingsScroll, SplitLevels, closeLevel, openLevel;
import '../state/config_doc.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/context_menu.dart';
import '../ui/controls.dart';
import '../ui/form.dart' show cssPx;
import '../ui/icon.dart';
import '../ui/ui_scale.dart';
import 'codex_config.dart';
import 'codex_provider.dart';
import 'doc_parts.dart';

const _file = 'config.toml';

Future<bool> _edit(ConfigDoc doc, Api api, String action, String id, {String? source, Json? fields}) =>
    doc.write((latest) async {
      final result = await api.post<Json>('/agents/codex/files/config/edit', {
        'content': latest,
        'edit': {'type': 'provider', 'action': action, 'id': id, 'source': ?source, 'fields': ?fields},
      });
      final content = result['content'];
      if (content is! String) throw const FormatException('供应者设置的返回格式有误');
      return content;
    });

/// 刪除前的確認說明（「⋯」選單與編輯頁最下面共用）。
String _deleteConfirm(CodexProvider provider) =>
    '删除供应者「${provider.name ?? provider.id}」？此操作将从 config.toml 移除此项，对话记录保留。正在使用此供应者的设置或配置需要先更改。';

class CodexProviderPage extends StatefulWidget {
  const CodexProviderPage({
    super.key,
    required this.doc,
    required this.api,
    this.current,
    required this.onEditFile,
    this.editFileFrom,
  });

  final ConfigDoc doc;
  final Api api;
  final Json? current;
  final VoidCallback onEditFile;

  /// 從另一頁打開原文（編輯頁推入後這一頁在電腦上已收起，要用編輯頁自己的 context）；沒給時照 [onEditFile]。
  final ValueChanged<BuildContext>? editFileFrom;

  @override
  State<CodexProviderPage> createState() => _CodexProviderPageState();
}

class _CodexProviderPageState extends State<CodexProviderPage> {
  Json? _loaded;
  Json? get current => _loaded ?? widget.current;

  @override
  void initState() {
    super.initState();
    // 電腦上從編輯頁回來時這一頁是重建的：清單照後端現在的重讀一次（共用設定頁的 current 可能還沒換上）。
    unawaited(_reload());
  }

  @override
  void didUpdateWidget(CodexProviderPage old) {
    super.didUpdateWidget(old);
    if (!identical(old.current, widget.current)) _loaded = null;
  }

  Future<void> _reload() async {
    try {
      final next = await widget.api.get<Json>('/agents/codex/current');
      if (mounted) setState(() => _loaded = next);
    } on Object catch (_) {
      // 共用設定頁也會重讀 current；暫時讀取失敗時保留原有清單，保存失敗另由 ConfigDoc 顯示。
    }
  }

  void _open({String? id, String? source}) {
    AutoText.flush();
    final editFile = widget.editFileFrom;
    final onEditFile = widget.onEditFile;
    final providers = codexProviders(current);
    unawaited(
      openLevel(
        context,
        title: id != null
            ? (providers.where((item) => item.id == id).firstOrNull?.name ?? id)
            : source != null
            ? '复制供应者'
            : '新增供应者',
        back: '供应者',
        builder: (_) => CodexProviderEditor(
          doc: widget.doc,
          api: widget.api,
          id: id,
          source: source,
          initial: codexProviderDetails(current, id ?? source ?? ''),
          known: [for (final item in providers) item.id],
          onEditFile: editFile ?? (_) => onEditFile(),
        ),
      ).then((_) {
        // 手機上這一頁一直在：返回時重讀清單；電腦上回來時重建，照新的 current。
        if (mounted) unawaited(_reload());
      }),
    );
  }

  /// 設為當前：config.toml 最上層的 model_provider 換成這一個。
  void _use(String id) => unawaited(widget.doc.write((text) => withTomlTop(text, 'model_provider', id)));

  void _more(BuildContext anchor, CodexProvider provider) {
    AutoText.flush();
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      items: [
        MenuEntry(
          id: 'copy',
          label: '复制',
          icon: TapIcon.copy,
          run: () => _open(source: provider.id),
        ),
        MenuEntry(
          id: 'delete',
          label: '删除供应者',
          icon: TapIcon.trash2,
          danger: MenuDanger(confirm: _deleteConfirm(provider), action: '删除'),
          run: () async {
            await _edit(widget.doc, widget.api, 'delete', provider.id);
            if (mounted) await _reload();
          },
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.doc,
    builder: (context, _) => DocPage(
      doc: widget.doc,
      file: _file,
      note: '正在运行的会话需要重新连接后生效。高级验证与请求头保留原有设置，可在原文中维护。',
      builder: (context) {
        final k = cssPx(context);
        final providers = codexProviders(current);
        final active = tomlTop(widget.doc.file?.content ?? '', 'model_provider');
        return [
          DocSection(
            children: [
              DocField(
                label: '供应者',
                hint: 'model_provider',
                children: [
                  Choice(
                    label: '供应者',
                    value: active,
                    options: [
                      ('', '不设（OpenAI 官方）'),
                      for (final item in providers) (item.id, [item.name ?? item.id, ?item.host].join(' · ')),
                      ('openai', 'OpenAI（官方）'),
                    ],
                    onChanged: (value) =>
                        widget.doc.write((text) => withTomlTop(text, 'model_provider', value.isEmpty ? null : value)),
                  ),
                ],
              ),
            ],
          ),
          DocSection(
            title: '自定义供应者',
            subtitle: 'config.toml 中的 model_providers',
            children: [
              if (providers.isEmpty)
                const SettingsEmptyState('尚未添加自定义供应者', hint: '点击下方的「新增供应者」添加。', icon: TapIcon.server, inCard: false)
              else
                for (final item in providers)
                  DocRow(
                    child: _ProviderRow(
                      provider: item,
                      active: item.id == active,
                      onUse: () => _use(item.id),
                      onEdit: () => _open(id: item.id),
                      onMore: (anchor) => _more(anchor, item),
                    ),
                  ),
              Wrap(
                spacing: 8 * k,
                runSpacing: 8 * k,
                children: [
                  TapButton(
                    label: '新增供应者',
                    icon: TapIcon.plus,
                    iconSize: 14 * k,
                    gap: 6,
                    small: true,
                    onPressed: _open,
                  ),
                  TapButton(
                    label: '编辑 config.toml',
                    icon: TapIcon.filePen,
                    iconSize: 14 * k,
                    gap: 6,
                    small: true,
                    onPressed: widget.onEditFile,
                  ),
                ],
              ),
            ],
          ),
        ];
      },
    ),
  );
}

/// 清單的一列：名稱（正在用的標「当前使用」）、標識與地址、密鑰；右邊是「设为当前」、編輯與「⋯」。
class _ProviderRow extends StatelessWidget {
  const _ProviderRow({
    required this.provider,
    required this.active,
    required this.onUse,
    required this.onEdit,
    required this.onMore,
  });

  final CodexProvider provider;
  final bool active;
  final VoidCallback onUse;
  final VoidCallback onEdit;
  final ValueChanged<BuildContext> onMore;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final small = TapText.mono(10.6786, height: 16.0179, color: c.mutedFg);
    final square = UiScale.touchOf(context) ? 36.0 : 28 * desktopPx;
    final name = provider.name ?? provider.id;
    return Row(
      spacing: 6 * k,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 2 * k,
            children: [
              Wrap(
                spacing: 6 * k,
                runSpacing: 2 * k,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    name,
                    style: TapText.sans(12.0714, height: 18.1071, weight: FontWeight.w500, color: c.fg),
                  ),
                  if (active) const CredBadge(text: '当前使用'),
                ],
              ),
              Text(breakAnywhere([provider.id, ?provider.host].join(' · ')), style: small),
              if (provider.key != null) Text(breakAnywhere(codexKeyShown(provider.key!)), style: small),
            ],
          ),
        ),
        if (!active) TapButton(label: '设为当前', small: true, onPressed: onUse),
        IconSquare(icon: TapIcon.pencil, label: '编辑供应者 ${provider.id}', size: square, glyph: 15, onTap: onEdit),
        Builder(
          builder: (anchor) => IconSquare(
            icon: TapIcon.ellipsis,
            label: '供应者 ${provider.id} 的更多操作',
            size: square,
            glyph: 15,
            onTap: () => onMore(anchor),
          ),
        ),
      ],
    );
  }
}

class CodexProviderEditor extends StatefulWidget {
  const CodexProviderEditor({
    super.key,
    required this.doc,
    required this.api,
    this.id,
    this.source,
    this.initial,
    this.known = const [],
    this.onEditFile,
  });

  final ConfigDoc doc;
  final Api api;
  final String? id;
  final String? source;
  final CodexProviderDetails? initial;
  final List<String> known;

  /// 打開原文（帶這一頁的 context）。
  final ValueChanged<BuildContext>? onEditFile;

  @override
  State<CodexProviderEditor> createState() => _CodexProviderEditorState();
}

class _CodexProviderEditorState extends State<CodexProviderEditor> {
  late String? _id = widget.id;
  late String _draftId = widget.source == null
      ? ''
      : '${widget.source!.length > 59 ? widget.source!.substring(0, 59) : widget.source!}-copy';
  late CodexProviderDetails _provider = widget.initial ?? const CodexProviderDetails(id: '');
  String? _auth;
  var _busy = false;
  var _deleting = false;
  String? _deleteError;
  var _read = 0;
  late String? _seenContent = widget.doc.file?.content;

  @override
  void initState() {
    super.initState();
    widget.doc.addListener(_changed);
    if (_id != null) unawaited(_reload());
  }

  @override
  void dispose() {
    widget.doc.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    final content = widget.doc.file?.content;
    if (!widget.doc.saving && mounted && content != _seenContent) {
      _seenContent = content;
      unawaited(_reload());
    }
  }

  Future<void> _reload() async {
    final id = _id;
    if (id == null) return;
    final read = ++_read;
    try {
      final current = await widget.api.get<Json>('/agents/codex/current');
      final next = codexProviderDetails(current, id);
      if (!mounted || read != _read) return;
      if (next != null) {
        setState(() => _provider = next);
      } else if (current['providers'] is List && widget.id == null) {
        setState(() => _id = null);
      }
    } on Object catch (_) {
      // 初值來自父層已讀取的 current；暫時無法重讀時仍可編輯，保存衝突由 ConfigDoc 處理。
    }
  }

  Future<void> _create() async {
    AutoText.flush();
    final id = _draftId.trim();
    final error = codexProviderIdError(id, widget.known);
    if (error != null) return;
    setState(() => _busy = true);
    final ok = await _edit(
      widget.doc,
      widget.api,
      widget.source == null ? 'create' : 'copy',
      id,
      source: widget.source,
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      if (ok) {
        _id = id;
        _auth = null;
      }
    });
    if (ok) await _reload();
  }

  Future<void> _save(Json fields) async {
    final id = _id;
    if (id == null) return;
    final ok = await _edit(widget.doc, widget.api, 'update', id, fields: fields);
    if (!mounted) return;
    if (ok) {
      if (fields.containsKey('envKey')) setState(() => _auth = null);
      await _reload();
    }
  }

  Future<void> _delete() async {
    final id = _id;
    if (id == null || _deleting) return;
    setState(() {
      _deleting = true;
      _deleteError = null;
    });
    final ok = await _edit(widget.doc, widget.api, 'delete', id);
    if (!mounted) return;
    if (ok) {
      closeLevel(context);
      return;
    }
    setState(() {
      _deleting = false;
      _deleteError = widget.doc.error;
    });
  }

  void _chooseAuth(String auth) {
    setState(() => _auth = auth);
    if (auth == 'none' || auth == 'openai') unawaited(_save(codexProviderAuthFields(auth)));
  }

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final id = _id;
    final provider = _provider;
    final auth = _auth ?? provider.auth;
    final pending = auth != provider.auth;
    final idError = codexProviderIdError(_draftId, widget.known);
    final editFile = widget.onEditFile;
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SaveStatus(doc: widget.doc, file: _file, gap: 12 * k),
        DocFieldCard(
          children: [
            if (id == null) ...[
              DocField(
                label: '标识名称',
                hint: _draftId.isEmpty ? '字母、数字、下划线或连字符，最长 64 个字符。' : idError ?? '创建后不能更改标识名称；需要其他名称时可复制。',
                children: [
                  AutoText(
                    label: '标识名称',
                    value: _draftId,
                    maxLength: 64,
                    onChanged: (value) => setState(() => _draftId = value.trim()),
                    onCommit: (value) => setState(() => _draftId = value),
                  ),
                ],
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TapButton(
                  label: '创建供应者',
                  small: true,
                  busy: _busy,
                  onPressed: _busy || idError != null ? null : _create,
                ),
              ),
            ] else ...[
              DocField(label: '标识名称', children: [DocVar(id)]),
              DocField(
                label: '显示名称',
                children: [
                  AutoText(
                    label: '显示名称',
                    value: provider.name,
                    mono: false,
                    maxLength: 80,
                    onCommit: (value) => _save({'name': value}),
                  ),
                ],
              ),
              DocField(
                label: 'API 地址',
                hint: '包含完整的 HTTP 或 HTTPS 地址，例如 https://api.example.com/v1。',
                children: [
                  AutoText(
                    label: 'API 地址',
                    value: provider.baseUrl,
                    placeholder: 'https://api.example.com/v1',
                    onCommit: (value) => _save({'baseUrl': value}),
                  ),
                ],
              ),
              DocField(
                label: '验证方式',
                hint: provider.authManaged
                    ? '此供应者使用高级验证，请在原文中维护。'
                    : pending && (auth == 'env' || auth == 'token')
                    ? '填写后保存新的验证方式。'
                    : null,
                children: [
                  if (provider.authManaged)
                    const DocHint('高级验证（在原文中维护）')
                  else
                    Choice(
                      label: '验证方式',
                      value: auth,
                      options: const [('none', '无需密钥'), ('env', '环境变量'), ('token', '直接填写'), ('openai', 'OpenAI 登录')],
                      onChanged: _chooseAuth,
                    ),
                  if (provider.authManaged && provider.authNote.isNotEmpty) DocHint(provider.authNote),
                ],
              ),
              if (!provider.authManaged && (auth == 'env' || auth == 'token'))
                DocField(
                  label: auth == 'env' ? '环境变量名称' : '密钥',
                  hint: auth == 'env' ? '填写存放密钥的变量名称；变量值可在多组配置的环境变量中设置。' : '密钥保存至 config.toml。',
                  children: [
                    AutoText(
                      key: ValueKey(auth),
                      label: auth == 'env' ? '环境变量名称' : '密钥',
                      value: auth == 'env' ? provider.envKey : provider.bearerToken,
                      placeholder: auth == 'env' ? 'PROXY_API_KEY' : null,
                      secret: auth == 'token',
                      onCommit: (value) {
                        if (value.isNotEmpty) unawaited(_save(codexProviderAuthFields(auth, value)));
                      },
                    ),
                  ],
                ),
              DocHint('协议：${provider.protocol}'),
              if (editFile != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: TapButton(
                    label: '编辑 config.toml',
                    icon: TapIcon.filePen,
                    iconSize: 14 * k,
                    gap: 6,
                    small: true,
                    onPressed: () => editFile(context),
                  ),
                ),
            ],
          ],
        ),
        Padding(
          padding: EdgeInsets.only(top: 10 * k),
          child: DocNote(id == null ? '创建后可编辑显示名称、API 地址与验证方式。' : '正在运行的会话需要重新连接后生效。高级验证与请求头保留原有设置，可在原文中维护。'),
        ),
        if (id != null)
          Padding(
            padding: EdgeInsets.only(top: 16 * k),
            child: DangerAction(
              label: '删除供应者',
              confirm: _deleteConfirm((
                id: id,
                name: provider.name.isEmpty ? null : provider.name,
                host: null,
                key: null,
              )),
              busy: _deleting,
              error: _deleteError,
              onConfirm: () => unawaited(_delete()),
            ),
          ),
      ],
    );
    // 電腦上右邊那一欄自己會捲；手機上這一頁自己捲。
    return SplitLevels.of(context) != null ? body : SettingsScroll(child: body);
  }
}
