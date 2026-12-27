// 共享副本一鍵推送前的確認（會話的同步浮層、「推送并写回本机」提示條與副本頁共用）：列出 `git add -A` 會提交的檔（點開看
// 差異）、已有的本地提交、同一副本裡其他執行中的會話，可填提交說明，按下才提交並推送。
import 'dart:async' show unawaited;
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../logic/pool.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart';
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/metric_cards.dart' show MetricTone;
import '../../ui/sheet.dart' show showSheet;
import '../../ui/ui_scale.dart';
import 'pool_diff.dart';
import 'pool_parts.dart';

/// 打開推送確認：按下推送時回傳 true，取消或關閉時回傳 false。[target] 是推送的對象（來源的名稱或「本机」）；[message] 是
/// 提交說明，由呼叫端保管，取消或推送沒成時留著；[readDiff] 讀一個檔案的差異，只在 [PoolPushPreview.diffs] 時使用。
Future<bool> showPoolPushSheet(
  BuildContext context, {
  required PoolPushPreview preview,
  required String target,
  required TextEditingController message,
  required Future<PoolFileDiff> Function(String path) readDiff,
}) async {
  final confirmed = await showSheet<bool>(
    context,
    title: '推送前确认',
    width: 520,
    builder: (sheetContext) => PoolPushConfirm(
      preview: preview,
      target: target,
      message: message,
      readDiff: preview.diffs ? readDiff : null,
      onConfirm: () => Navigator.of(sheetContext).pop(true),
      onCancel: () => Navigator.of(sheetContext).pop(false),
    ),
  );
  return confirmed == true;
}

class PoolPushConfirm extends StatelessWidget {
  const PoolPushConfirm({
    super.key,
    required this.preview,
    required this.target,
    required this.message,
    this.readDiff,
    required this.onConfirm,
    required this.onCancel,
  });

  final PoolPushPreview preview;
  final String target;
  final TextEditingController message;

  /// null 時（舊版執行內核）只列檔名。
  final Future<PoolFileDiff> Function(String path)? readDiff;
  final VoidCallback onConfirm;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final bottomInset = mobile
        ? math.max(MediaQuery.paddingOf(context).bottom, MediaQuery.viewInsetsOf(context).bottom)
        : 0.0;
    final counts = poolPushCounts(preview);
    final sensitive = preview.sensitive;
    final more = preview.total - preview.files.length;
    final body = SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(18 * k, 14 * k, 18 * k, 14 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10 * k,
        children: [
          Text(
            poolPushConfirmSummary(preview, target: target),
            style: TapText.sans(13.0, height: 19.5, color: c.fg),
          ),
          if (counts.isNotEmpty) Text(counts, style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
          if (preview.conflicted > 0)
            PoolNoticeBanner(
              tone: MetricTone.destructive,
              icon: TapIcon.circleAlert,
              body: '${preview.conflicted} 个文件有尚未解决的冲突，请先在会话或右侧栏「Git」中解决后再推送。',
            ),
          if (preview.otherSessions > 0)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.triangleAlert,
              body: '另有 ${preview.otherSessions} 个会话正在使用这个副本，它们尚未提交的改动也会一起提交。',
            ),
          if (sensitive.isNotEmpty)
            PoolNoticeBanner(
              tone: MetricTone.warning,
              icon: TapIcon.keyRound,
              body:
                  '其中 ${sensitive.length} 个文件疑似包含凭据或密钥：${sensitive.take(3).join('、')}${sensitive.length > 3 ? ' 等' : ''}。',
            ),
          // 排在清單前面：檔案多時不必捲到底才看得到。
          if (preview.commits && preview.canPush)
            LabeledField(label: '提交说明（可留空）', controller: message, placeholder: '留空时使用默认说明'),
          if (preview.files.isNotEmpty)
            Semantics(
              label: '将提交的文件',
              explicitChildNodes: true,
              child: Container(
                decoration: BoxDecoration(
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusLg * k),
                ),
                clipBehavior: Clip.antiAlias,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (index, file) in preview.files.indexed)
                      _FileRow(
                        key: ValueKey(file.path),
                        file: file,
                        first: index == 0,
                        sensitive: sensitive.contains(file.path),
                        readDiff: readDiff,
                      ),
                    if (more > 0)
                      Container(
                        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 8 * k),
                        decoration: BoxDecoration(
                          border: Border(
                            top: BorderSide(color: c.border, width: k),
                          ),
                        ),
                        child: Text('另有 $more 个文件未列出', style: TapText.sans(11.1429, height: 16.7143, color: c.mutedFg)),
                      ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
    return Column(
      mainAxisSize: mobile ? MainAxisSize.max : MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (mobile) Expanded(child: body) else Flexible(child: body),
        Container(
          padding: EdgeInsets.fromLTRB(18 * k, 12 * k, 18 * k, 12 * k + bottomInset),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border(
              top: BorderSide(color: c.border, width: k),
            ),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.end,
            spacing: 8 * k,
            children: [
              TapButton(label: '取消', onPressed: onCancel),
              TapButton(
                label: poolPushActionLabel(preview),
                primary: true,
                onPressed: preview.canPush ? onConfirm : null,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _FileRow extends StatefulWidget {
  const _FileRow({super.key, required this.file, required this.first, required this.sensitive, this.readDiff});

  final PoolChangedFile file;
  final bool first;
  final bool sensitive;
  final Future<PoolFileDiff> Function(String path)? readDiff;

  @override
  State<_FileRow> createState() => _FileRowState();
}

class _FileRowState extends State<_FileRow> {
  var _open = false;
  late final _diff = PoolDiffLoader(() => widget.readDiff!(widget.file.path));

  @override
  void dispose() {
    _diff.dispose();
    super.dispose();
  }

  void _toggle() {
    setState(() => _open = !_open);
    if (_open) unawaited(_diff.load());
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final file = widget.file;
    final expandable = widget.readDiff != null;
    final tone = switch (file.change) {
      'added' => c.success,
      'deleted' || 'conflicted' => c.destructive,
      _ => c.warning,
    };
    final row = ConstrainedBox(
      constraints: BoxConstraints(minHeight: (expandable && UiScale.touchOf(context) ? 40 : 30) * k),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 6 * k),
        child: Row(
          spacing: 10 * k,
          children: [
            SizedBox(
              width: 30 * k,
              child: Text(
                file.changeLabel,
                style: TapText.sans(11.1429, height: 16.7143, weight: FontWeight.w600, color: tone),
              ),
            ),
            // 路徑太長時折行：截斷會看不到最後面的檔名。
            Expanded(
              child: Text(file.path, style: TapText.mono(11.6, height: 17.4, color: c.fg)),
            ),
            if (widget.sensitive) TapIconView(TapIcon.keyRound, size: 13 * k, color: c.warning),
            if (expandable)
              TapIconView(_open ? TapIcon.chevronDown : TapIcon.chevronRight, size: 14 * k, color: c.mutedFg),
          ],
        ),
      ),
    );
    final label = '${file.changeLabel}：${file.path}${widget.sensitive ? '，疑似包含凭据' : ''}';
    return Container(
      decoration: BoxDecoration(
        border: widget.first
            ? null
            : Border(
                top: BorderSide(color: c.border, width: k),
              ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (expandable)
            FocusTap(
              onTap: _toggle,
              radius: 0,
              unit: k,
              child: Semantics(
                container: true,
                button: true,
                expanded: _open,
                label: '$label，查看差异',
                excludeSemantics: true,
                onTap: _toggle,
                child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: _toggle, child: row),
              ),
            )
          else
            Semantics(container: true, label: label, excludeSemantics: true, child: row),
          if (_open)
            Padding(
              padding: EdgeInsets.fromLTRB(12 * k, 2 * k, 12 * k, 10 * k),
              child: PoolDiffBody(loader: _diff, same: '没有内容差异（空文件或仅权限变化）。'),
            ),
        ],
      ),
    );
  }
}
