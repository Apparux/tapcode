// 設定 → 通知 → 通知渠道。對應 web/src/NotifyChannels.tsx：一個渠道一列（圖示、名稱、
// 類型、主機與最近一次發送），最後一列「添加通知渠道」。點進去是那個渠道的一頁（改了就存、可以撤銷；啟用、發送測試通知、
// 刪除），添加是同一個面板先填類型與網址，加好之後換成那個渠道的一頁（標題換成名稱）。接口與文字在
// lib/logic/notify_channels.dart，清單存在設定的控制器（第一層的摘要共用），後端在 server/src/channels.rs。
import 'dart:async';

import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';

import '../../api/api.dart';
import '../../logic/notify_channels.dart';
import '../../state/workspace.dart' show ServerSpace;
import '../../theme/theme.dart';
import '../../ui/agent_pages.dart' show SaveState, StatusLine;
import '../../ui/context_menu.dart';
import '../../ui/controls.dart';
import '../../ui/css_lines.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart';
import 'parts.dart';
import 'server_settings.dart' show CredScroll, InlineActions;
import 'settings.dart';

const _note =
    '所有设备的 Tap-Code 页面均不在前台时，执行内核将等你确认、提问与一轮完成的通知发送至已启用的渠道，内容包含会话名称与摘要；额度用量达到 80%、95% 或重置时，无论页面是否在前台均会发送提醒。渠道保存在服务器上，所有设备共用。';

/// 「通知渠道」那一段：清單與「添加通知渠道」。開著時每 10 秒重讀，看得到最近一次的結果。
class NotifyChannels extends StatefulWidget {
  const NotifyChannels({super.key});

  @override
  State<NotifyChannels> createState() => _NotifyChannelsState();
}

class _NotifyChannelsState extends State<NotifyChannels> {
  late final SettingsController _controller = SettingsScope.read(context);
  ServerSpace get _local => _controller.local;
  Timer? _poll;
  var _subscribed = false;

  @override
  void initState() {
    super.initState();
    _local.listen(_onEvent);
    _local.onReady(_resubscribe);
    if (_local.wsChannels) {
      _subscribe();
    } else {
      if (_controller.notifyChannels == null) unawaited(_controller.loadChannels());
      _poll = Timer.periodic(const Duration(seconds: 10), (_) => unawaited(_controller.loadChannels()));
    }
  }

  @override
  void dispose() {
    _local.unlisten(_onEvent);
    _local.offReady(_resubscribe);
    if (_subscribed) {
      _subscribed = false;
      _local.send(const {'type': 'channels', 'on': false});
    }
    _poll?.cancel();
    super.dispose();
  }

  void _subscribe() {
    _subscribed = true;
    _local.send(const {'type': 'channels', 'on': true});
  }

  void _resubscribe() {
    if (_subscribed && _local.wsChannels) _subscribe();
  }

  void _onEvent(Map<String, dynamic> message) {
    if (!mounted || message['type'] != 'channels' || message['channels'] is! List) return;
    _poll?.cancel();
    _poll = null;
    _controller.applyChannels([
      for (final item in message['channels'] as List)
        if (item is Map) NotifyChannel.fromJson(item.cast<String, dynamic>()),
    ]);
  }

  Future<void> _open(String? id, String title) {
    final controller = SettingsScope.read(context);
    final live = ValueNotifier(title);
    return showSheet<void>(
      context,
      title: title,
      liveTitle: live,
      builder: (_) => SettingsScope(
        controller: controller,
        child: _ChannelSheet(initial: id, title: live),
      ),
    ).whenComplete(live.dispose);
  }

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final list = controller.notifyChannels;
    final error = controller.channelsError;
    final now = clock.now().millisecondsSinceEpoch;
    return SettingsSection(
      title: '通知渠道',
      note: _note,
      children: [
        if (list == null && error == null)
          const SettingsLoading(rows: 2, inCard: true)
        else if (list == null)
          SettingsEmpty('读取失败：$error')
        else
          for (final channel in list)
            SettingsEntry(
              key: ValueKey(channel.id),
              icon: channel.kind == 'bark' ? TapIcon.bellRing : TapIcon.webhook,
              title: channel.name,
              meta: channelMeta(channel, now),
              label: [channel.name, ...channelMeta(channel, now)].join('，'),
              onTap: () => _open(channel.id, channel.name),
            ),
        SettingsEntry(icon: TapIcon.plus, title: '添加通知渠道', add: true, onTap: () => _open(null, '添加通知渠道')),
      ],
    );
  }
}

/// 一個面板：添加（[initial] 是 null），加好之後就是那個渠道的一頁（同一個面板換內容，標題照 [title] 換成名稱）。
class _ChannelSheet extends StatefulWidget {
  const _ChannelSheet({required this.initial, required this.title});

  final String? initial;
  final ValueNotifier<String> title;

  @override
  State<_ChannelSheet> createState() => _ChannelSheetState();
}

class _ChannelSheetState extends State<_ChannelSheet> {
  late String? _id = widget.initial;

  @override
  Widget build(BuildContext context) {
    final controller = SettingsScope.of(context);
    final id = _id;
    final channel = id == null ? null : controller.notifyChannels?.where((item) => item.id == id).firstOrNull;
    if (channel != null && widget.title.value != channel.name) {
      // 名稱存好了：標題跟著換（畫完這一格再換，不在畫的時候通知）。收起之後（還在播退出的動畫）不再換：標題的
      // ValueNotifier 在面板收起時就放掉了。
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && (ModalRoute.of(context)?.isActive ?? false)) widget.title.value = channel.name;
      });
    }
    return CredScroll(
      children: [
        if (id == null)
          _AddForm(
            onAdded: (added) {
              controller.putChannel(added);
              widget.title.value = added.name;
              setState(() => _id = added.id);
            },
          )
        else if (channel != null)
          _ChannelPage(key: ValueKey(channel.id), channel: channel)
        else if (controller.notifyChannels == null)
          const SettingsLoading()
        else
          const SettingsEmpty('此通知渠道已删除。', inCard: false),
      ],
    );
  }
}

/// 一頁裡的東西（`.cred-sheet` 的子項，外面的 [CredScroll] 已經留了上面的 16）：間隔 18。
class _Stack extends StatelessWidget {
  const _Stack({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 18 * cssPx(context), children: children);
}

/// 灰色的說明（`.server-connect-lead`）：13×縮放、行高 1.6。
class _Lead extends StatelessWidget {
  const _Lead(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    return CssLines(
      lineHeight: 19.3143,
      child: Text(text, style: TapText.sans(12.0714, height: 19.3143, color: c.mutedFg)),
    );
  }
}

/// 欄位底下的說明（`.channel-hint`）：12×縮放、行高 1.5、說明灰。
class _Hint extends StatelessWidget {
  const _Hint(this.text);

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TapText.sans(11.1429, height: 16.7143, color: TapTheme.colorsOf(context).mutedFg));
}

/// 有名稱的一塊（`.input-label`）：名稱、內容、底下的說明，間隔 6。
class _Labeled extends StatelessWidget {
  const _Labeled({required this.label, required this.child, this.hint});

  final String label;
  final Widget child;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        ExcludeSemantics(
          child: Text(
            label,
            style: TapText.sans(11.6071, height: 17.4107, weight: FontWeight.w500, color: c.fg2),
          ),
        ),
        child,
        if (hint != null) _Hint(hint!),
      ],
    );
  }
}

/// 輸入框底下接一行說明（網頁端說明寫在同一個 `.input-label` 裡，跟框隔 6）。
class _FieldWithHint extends StatelessWidget {
  const _FieldWithHint({required this.field, this.hint});

  final Widget field;
  final String? hint;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 6 * cssPx(context),
    children: [field, if (hint != null) _Hint(hint!)],
  );
}

/// 格式的下拉選單（`.channel-select`，跟 `.input-label input` 同一種框）：點了在框下方浮出選單（網頁端是 `<select>`，
/// iPhone 上也是從原處浮出的選單）。
class _FormatSelect extends StatelessWidget {
  const _FormatSelect({required this.value, required this.onChanged});

  final String value;
  final ValueChanged<String> onChanged;

  void _pick(BuildContext anchor) {
    final rect = overlayRect(anchor);
    showContextMenu(
      anchor,
      x: rect.left,
      y: rect.bottom + 4,
      flipY: rect.top - 4,
      dropdown: true,
      items: [
        for (final (format, text) in formatOptions)
          MenuEntry(
            id: format,
            label: text,
            icon: format == value ? TapIcon.check : null,
            run: () => onChanged(format),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final text = formatOptions.firstWhere((item) => item.$1 == value, orElse: () => formatOptions.first).$2;
    return Builder(
      builder: (context) => FocusTap(
        onTap: () => _pick(context),
        radius: TapSizes.radiusSm * k,
        unit: k,
        child: Semantics(
          container: true,
          button: true,
          label: '格式',
          value: text,
          excludeSemantics: true,
          onTap: () => _pick(context),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => _pick(context),
            child: Container(
              height: 38 * k,
              padding: EdgeInsets.symmetric(horizontal: 12 * k),
              decoration: BoxDecoration(
                color: c.bg,
                border: Border.all(color: c.border, width: k),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      text,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(13, height: 19.5, color: c.fg),
                    ),
                  ),
                  TapIconView(TapIcon.chevronDown, size: 14 * k, color: c.mutedFg),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AddForm extends StatefulWidget {
  const _AddForm({required this.onAdded});

  final ValueChanged<NotifyChannel> onAdded;

  @override
  State<_AddForm> createState() => _AddFormState();
}

class _AddFormState extends State<_AddForm> {
  var _kind = 'bark';
  var _format = 'json';
  final _url = TextEditingController();
  final _secret = TextEditingController();
  final _name = TextEditingController();
  var _busy = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _url.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _url.dispose();
    _secret.dispose();
    _name.dispose();
    super.dispose();
  }

  bool get _webhook => _kind == 'webhook';

  Future<void> _add() async {
    if (_url.text.trim().isEmpty || _busy) return;
    final api = SettingsScope.read(context).localApi;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final added = await api.post<Map<String, dynamic>>('/push/channels', {
        'kind': _kind,
        if (_webhook) 'format': _format,
        'url': _url.text.trim(),
        if (_webhook && signs(_format) && _secret.text.trim().isNotEmpty) 'secret': _secret.text.trim(),
        if (_name.text.trim().isNotEmpty) 'name': _name.text.trim(),
      });
      if (!mounted) return;
      widget.onAdded(NotifyChannel.fromJson(added));
    } catch (failure) {
      if (mounted) setState(() => _error = '$failure');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ready = _url.text.trim().isNotEmpty && !_busy;
    final format = _webhook ? _format : null;
    return _Stack(
      children: [
        const _Lead('通知内容包含会话名称与摘要，Bark 与群机器人的服务器可以读取。'),
        _Labeled(
          label: '类型',
          hint: kindHint(_kind),
          child: SettingsSeg<String>(
            label: '类型',
            value: _kind,
            stretch: true,
            options: kindOptions,
            onChanged: (kind) => setState(() => _kind = kind),
          ),
        ),
        if (_webhook)
          _Labeled(
            label: '格式',
            child: _FormatSelect(value: _format, onChanged: (next) => setState(() => _format = next)),
          ),
        _FieldWithHint(
          hint: urlHint(_kind, format),
          field: LabeledField(
            label: '网址',
            controller: _url,
            mono: true,
            keyboard: TextInputType.url,
            placeholder: urlPlaceholder(_kind, format),
            onSubmitted: (_) => unawaited(_add()),
          ),
        ),
        if (_webhook && signs(_format))
          _FieldWithHint(
            hint: secretHint(_format),
            field: LabeledField(label: secretLabel(_format), controller: _secret, mono: true, placeholder: '未设置时留空'),
          ),
        LabeledField(
          label: '名称',
          controller: _name,
          maxLength: 40,
          placeholder: defaultName(_kind, format),
          onSubmitted: (_) => unawaited(_add()),
        ),
        if (_error case final error?) FormError(error),
        InlineActions(
          children: [
            TapButton(
              label: _busy ? '正在添加…' : '添加',
              primary: true,
              busy: _busy,
              onPressed: ready ? () => unawaited(_add()) : null,
            ),
          ],
        ),
      ],
    );
  }
}

/// 存檔的狀態（頂上那一行）：正在保存、已保存（6 秒，可以撤銷：把改之前的值存回去）、存不進去的原因。
sealed class _Status {
  const _Status();
}

class _Saving extends _Status {
  const _Saving();
}

class _Saved extends _Status {
  const _Saved(this.undo);

  final Map<String, Object?>? undo;
}

class _Failed extends _Status {
  const _Failed(this.text);

  final String text;
}

class _ChannelPage extends StatefulWidget {
  const _ChannelPage({super.key, required this.channel});

  final NotifyChannel channel;

  @override
  State<_ChannelPage> createState() => _ChannelPageState();
}

class _ChannelPageState extends State<_ChannelPage> {
  late final SettingsController _controller = SettingsScope.read(context);
  late final Api _api = _controller.localApi;
  late final _url = TextEditingController(text: widget.channel.url);
  late final _secret = TextEditingController(text: widget.channel.secret ?? '');
  late final _name = TextEditingController(text: widget.channel.name);
  _Status? _status;
  Timer? _fade;
  var _queue = Future<void>.value();
  String? _tested;
  var _testing = false;
  var _removing = false;
  var _removed = false;
  String? _removeError;

  /// 已排隊送出的最新欄位值（避免 `onTapOutside`、失焦與離頁 flush 重複送出同一個 PATCH）。
  final _queuedValues = <String, String>{};

  /// 存好的最新一份（排隊的存檔照它算撤銷的值）。
  late NotifyChannel _latest = widget.channel;

  @override
  void didUpdateWidget(_ChannelPage old) {
    super.didUpdateWidget(old);
    _latest = widget.channel;
    // 存好的值換了：沒在打字的欄位跟著換（網頁端的 BlurInput）。
    void follow(TextEditingController field, String value) {
      if (field.text != value && !_editing.contains(field)) field.text = value;
    }

    follow(_url, widget.channel.url);
    follow(_secret, widget.channel.secret ?? '');
    follow(_name, widget.channel.name);
  }

  /// 正在打字的欄位（失焦時才存，不被存好的值蓋掉）。
  final _editing = <TextEditingController>{};

  @override
  void dispose() {
    _flushFields(unmounting: true);
    _fade?.cancel();
    _url.dispose();
    _secret.dispose();
    _name.dispose();
    super.dispose();
  }

  void _show(_Status? status) {
    if (!mounted) return;
    _fade?.cancel();
    setState(() => _status = status);
    if (status is _Saved) {
      _fade = Timer(const Duration(seconds: 6), () {
        if (mounted) setState(() => _status = null);
      });
    }
  }

  /// 一次存一項（排隊）：存好的那一份放回清單；[undoable] 時記下改之前的值。
  Future<void> _save(Map<String, Object?> patch, {bool undoable = true}) {
    for (final entry in patch.entries) {
      if (entry.value is String) _queuedValues[entry.key] = entry.value! as String;
    }
    _queue = _queue.then((_) async {
      final before = _latest;
      final undo = <String, Object?>{
        for (final key in patch.keys)
          key: switch (key) {
            'name' => before.name,
            'url' => before.url,
            'format' => before.format,
            'secret' => before.secret ?? '',
            'enabled' => before.enabled,
            _ => null,
          },
      };
      _show(const _Saving());
      try {
        final saved = NotifyChannel.fromJson(
          await _api.patch<Map<String, dynamic>>('/push/channels/${Uri.encodeComponent(before.id)}', patch),
        );
        _latest = saved;
        for (final key in patch.keys) {
          if (patch[key] is String && _queuedValues[key] == patch[key]) {
            _queuedValues.remove(key);
          }
        }
        _controller.putChannel(saved);
        _show(_Saved(undoable ? undo : null));
      } catch (failure) {
        for (final key in patch.keys) {
          if (patch[key] is String && _queuedValues[key] == patch[key]) {
            _queuedValues.remove(key);
          }
        }
        _show(_Failed('保存失败：$failure'));
      }
    });
    return _queue;
  }

  void _commitField(TextEditingController field, String key, String Function() current, {bool unmounting = false}) {
    if (_removed) return;
    final text = field.text.trim();
    final baseline = _queuedValues[key] ?? current();
    if (text == baseline) return;
    if (key == 'url' && text.isEmpty) {
      if (!unmounting) field.text = current();
      return;
    }
    unawaited(_save({key: text}));
  }

  /// 立即提交所有尚未失焦的欄位變更並回傳保存佇列。
  Future<void> _flushFields({bool unmounting = false}) {
    if (!_removed) {
      _commitField(_url, 'url', () => _latest.url, unmounting: unmounting);
      if (_latest.kind == 'webhook' && signs(_latest.format)) {
        _commitField(_secret, 'secret', () => _latest.secret ?? '', unmounting: unmounting);
      }
      _commitField(_name, 'name', () => _latest.name, unmounting: unmounting);
    }
    return _queue;
  }

  Future<void> _test() async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _testing = true;
      _tested = '正在发送…';
    });
    await _flushFields();
    if (!mounted) return;
    if (_status is _Failed) {
      setState(() {
        _testing = false;
        _tested = '请先修正并保存配置后再测试';
      });
      return;
    }
    try {
      final result = await _api.post<Map<String, dynamic>>(
        '/push/channels/${Uri.encodeComponent(_latest.id)}/test',
        const {},
      );
      _tested = testText(ok: result['ok'] == true, reason: result['reason'] as String?);
    } catch (failure) {
      _tested = '发送失败：$failure';
    }
    if (!mounted) return;
    setState(() => _testing = false);
    unawaited(_controller.loadChannels());
  }

  Future<void> _remove() async {
    setState(() {
      _removing = true;
      _removeError = null;
    });
    final navigator = Navigator.of(context);
    try {
      await _api.delete<Object?>('/push/channels/${Uri.encodeComponent(widget.channel.id)}');
      _removed = true;
      _controller.putChannel(widget.channel, removed: true);
      navigator.pop();
    } catch (failure) {
      if (mounted) {
        setState(() {
          _removing = false;
          _removeError = '$failure';
        });
      }
    }
  }

  /// 打字的欄位：拿到焦點時記著，點擊外部或離開焦點時有改才存（網址空的不存，改回原來的）。
  Widget _blur(TextEditingController field, String key, String Function() current, Widget child) => TapRegion(
    onTapOutside: (_) {
      if (!_editing.contains(field)) return;
      _editing.remove(field);
      FocusManager.instance.primaryFocus?.unfocus();
      _commitField(field, key, current);
    },
    child: Focus(
      canRequestFocus: false,
      skipTraversal: true,
      includeSemantics: false,
      onFocusChange: (focused) {
        if (focused) {
          _editing.add(field);
          return;
        }
        _editing.remove(field);
        _commitField(field, key, current);
      },
      child: child,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final channel = widget.channel;
    final webhook = channel.kind == 'webhook';
    final failed = channel.last != null && !channel.last!.ok;
    final status = _status;
    final undo = status is _Saved ? status.undo : null;
    return _Stack(
      children: [
        switch (status) {
          _Saving() => const StatusLine(state: SaveState.saving, text: '正在保存…', inset: false),
          _Failed(:final text) => StatusLine(state: SaveState.error, text: text, inset: false),
          _Saved() => StatusLine(
            state: SaveState.ok,
            text: '已保存',
            inset: false,
            onUndo: undo == null ? null : () => unawaited(_save(undo, undoable: false)),
          ),
          null => const StatusLine(state: SaveState.idle, text: '更改自动保存', inset: false),
        },
        CredFacts(
          rows: [
            ('类型', channel.kind == 'bark' ? 'Bark（iPhone 锁屏推送）' : 'Webhook'),
            (
              '最近一次发送',
              failed
                  // 原因常常有好幾行：照網頁端的小數行高佔高（SkParagraph 一行取整數，三行就多 0.6）。
                  ? CssLines(
                      lineHeight: 18.8036,
                      child: Text(
                        lastDetail(channel.last, clock.now().millisecondsSinceEpoch),
                        style: TapText.sans(12.5357, height: 18.8036, color: c.destructive),
                      ),
                    )
                  : lastDetail(channel.last, clock.now().millisecondsSinceEpoch),
            ),
          ],
        ),
        SettingsCard(
          children: [
            SettingSwitch(
              title: '启用',
              note: channel.enabled ? '满足条件时发送通知' : '已停用，不发送通知',
              value: channel.enabled,
              onChanged: (enabled) => unawaited(_save({'enabled': enabled})),
            ),
            SettingRow(
              title: '测试通知',
              note: _tested ?? '发送一条测试通知至此渠道',
              trailing: TapButton(label: '发送', small: true, onPressed: _testing ? null : () => unawaited(_test())),
            ),
          ],
        ),
        if (webhook)
          _Labeled(
            label: '格式',
            child: _FormatSelect(
              value: channel.format ?? 'json',
              onChanged: (format) {
                if (format != (channel.format ?? 'json')) unawaited(_save({'format': format}));
              },
            ),
          ),
        _FieldWithHint(
          hint: urlHint(channel.kind, channel.format),
          field: _blur(
            _url,
            'url',
            () => _latest.url,
            LabeledField(
              label: '网址',
              controller: _url,
              mono: true,
              keyboard: TextInputType.url,
              placeholder: urlPlaceholder(channel.kind, channel.format),
              onSubmitted: (_) => FocusManager.instance.primaryFocus?.unfocus(),
            ),
          ),
        ),
        if (webhook && signs(channel.format))
          _FieldWithHint(
            hint: secretHint(channel.format),
            field: _blur(
              _secret,
              'secret',
              () => _latest.secret ?? '',
              LabeledField(
                label: secretLabel(channel.format),
                controller: _secret,
                mono: true,
                placeholder: '未设置时留空',
                onSubmitted: (_) => FocusManager.instance.primaryFocus?.unfocus(),
              ),
            ),
          ),
        _blur(
          _name,
          'name',
          () => _latest.name,
          LabeledField(
            label: '名称',
            controller: _name,
            maxLength: 40,
            placeholder: defaultName(channel.kind, channel.format),
            onSubmitted: (_) => FocusManager.instance.primaryFocus?.unfocus(),
          ),
        ),
        DangerAction(
          label: '删除此渠道',
          confirm: '删除后不再向「${channel.name}」发送通知，接收端本身的设置不受影响。',
          busy: _removing,
          error: _removeError,
          onConfirm: () => unawaited(_remove()),
        ),
      ],
    );
  }
}
