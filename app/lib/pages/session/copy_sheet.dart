// 複製終端輸出（web/src/CopySheet.tsx，styles.css 的 `.copy-sheet`、`.copy-text`）：把整份輸出攤平成可以選的純文字
// （最近 2000 行），捲到最後；網址畫成連結。下面「复制全部」放進剪貼簿，按了換成「已复制」1.6 秒。
// 長按終端浮出的選單裡的「复制输出」打開（手機上是從右推入的一頁，電腦上是置中的寬對話框）。
//
// 「更多操作」的「复制终端输出」直接放進剪貼簿，長按終端
// 的選單才打開這一頁；連結交給 [onLink]（會話畫面交給 platform/open_url.dart 的 openUrl，網頁端是新分頁）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../theme/theme.dart';
import '../../ui/code_tones.dart' show codeTones;
import '../../ui/controls.dart';
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/sheet.dart';
import '../../ui/ui_scale.dart';

/// 最多顯示幾行。
const copyLimit = 2000;

final _url = RegExp(
  r'https?://[^\s<>"'
  "'"
  r'`）】」]+',
);
final _urlTail = RegExp(r'[.,;:!?)\]]+$');

/// 輸出裡的網址切出來（網頁端 CopySheet 的 linkify）：一般的字是 `url == null`，網址去掉結尾的標點。
List<({String text, String? url})> linkify(String text) {
  final parts = <({String text, String? url})>[];
  var last = 0;
  for (final match in _url.allMatches(text)) {
    final url = match[0]!.replaceFirst(_urlTail, '');
    if (match.start > last) parts.add((text: text.substring(last, match.start), url: null));
    parts.add((text: url, url: url));
    last = match.start + url.length;
  }
  if (last < text.length) parts.add((text: text.substring(last), url: null));
  return parts;
}

/// 要顯示的那一段：超過 [copyLimit] 行只留最後的。
({String shown, bool clipped}) copyShown(String text) {
  final lines = text.split('\n');
  return lines.length > copyLimit
      ? (shown: lines.sublist(lines.length - copyLimit).join('\n'), clipped: true)
      : (shown: text, clipped: false);
}

Future<void> showCopySheet(BuildContext context, String text, {ValueChanged<String>? onLink}) => showSheet<void>(
  context,
  title: '复制输出',
  wide: true,
  builder: (context) => CopySheet(text: text, onLink: onLink),
);

class CopySheet extends StatefulWidget {
  const CopySheet({super.key, required this.text, this.onLink});

  final String text;
  final ValueChanged<String>? onLink;

  @override
  State<CopySheet> createState() => _CopySheetState();
}

class _CopySheetState extends State<CopySheet> {
  final _scroll = ScrollController();

  /// 選字區的焦點：點了才拿（選字的快捷鍵），不在 Tab 的順序裡（網頁端對話區不是 Tab 停得到的地方，不然 Tab 多停一次、看不到停在哪）。
  final _selectionFocus = FocusNode(debugLabel: '输出选字', skipTraversal: true);
  final _taps = <TapGestureRecognizer>[];
  var _copied = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    // 打開時捲到最後（最新的輸出）。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    _selectionFocus.dispose();
    _timer?.cancel();
    for (final tap in _taps) {
      tap.dispose();
    }
    super.dispose();
  }

  TapGestureRecognizer _tap(String url) {
    final tap = TapGestureRecognizer()..onTap = () => widget.onLink?.call(url);
    _taps.add(tap);
    return tap;
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copied = true);
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final px = UiScale.touchOf(context) ? 1.0 : desktopPx;
    final (:shown, :clipped) = copyShown(widget.text);
    final media = MediaQuery.of(context);
    // `.copy-text` 最高 min(56vh, 可見高度 − 240)，最矮 160（最矮的優先）。
    final visible = media.size.height - media.viewInsets.bottom;
    final limit = math.max(160 * px, math.min(media.size.height * 0.56, visible - 240 * px));
    for (final tap in _taps) {
      tap.dispose();
    }
    _taps.clear();
    // 統一採代碼塊配色（codeBg / codeBorder / codeFg）與主題連結色，與對話命令框保持一致。
    final fg = c.codeFg;
    final link = c.link;
    final style = TapText.mono(11.1429, height: 11.1429 * 1.55, color: fg);
    return SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(20 * px, 0, 20 * px, 20 * px),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12 * px,
        children: [
          // 標題列在網頁端的 `.sheet-body` 裡面，跟說明隔 `.copy-sheet .sheet-body` 的 gap 12；`.sheet-note` 自己再留上內距
          // 12（字在 52 + 12 + 12 = 76）。
          Padding(
            padding: EdgeInsets.only(top: 24 * px),
            child: Text(
              '${clipped ? '显示最近 $copyLimit 行。' : ''}长按或拖动即可选取部分文字。',
              style: TapText.sans(11.1429, height: 11.1429 * 1.6, color: c.mutedFg),
            ),
          ),
          Container(
            constraints: BoxConstraints(minHeight: 160 * px, maxHeight: limit),
            decoration: BoxDecoration(
              color: c.codeBg,
              border: Border.all(color: c.codeBorder, width: px),
              borderRadius: BorderRadius.circular(TapSizes.radiusMd),
            ),
            child: SingleChildScrollView(
              controller: _scroll,
              padding: EdgeInsets.symmetric(horizontal: 14 * px, vertical: 12 * px),
              child: SelectionArea(
                focusNode: _selectionFocus,
                child: Text.rich(
                  TextSpan(
                    children: shown.isEmpty
                        ? [const TextSpan(text: '暂无输出')]
                        : [
                            for (final part in linkify(shown))
                              part.url == null
                                  ? TextSpan(text: part.text)
                                  : TextSpan(
                                      text: part.text,
                                      style: TextStyle(
                                        color: link,
                                        decoration: TextDecoration.underline,
                                        decorationColor: link.withValues(alpha: 0.45),
                                      ),
                                      recognizer: _tap(part.url!),
                                    ),
                          ],
                  ),
                  style: style,
                ),
              ),
            ),
          ),
          TapButton(
            label: _copied ? '已复制' : '复制全部',
            icon: _copied ? TapIcon.check : TapIcon.copy,
            iconSize: 16,
            iconStroke: _copied ? 2 : 1.75,
            primary: true,
            block: true,
            onPressed: shown.isEmpty ? null : () => _copy(shown),
          ),
        ],
      ),
    );
  }
}

// ── 對話模式分段複製（段落 / 代碼塊 / 表格一鍵複製與純文本 / Markdown 切換） ──

/// 分段複製切片類型。
enum ChatCopyBlockKind { heading, paragraph, code, table, list, quote }

/// 助手回覆切分出的單個可複製區塊。
class ChatCopyBlock {
  const ChatCopyBlock({required this.kind, required this.markdown, required this.plain, this.language});

  final ChatCopyBlockKind kind;
  final String markdown;
  final String plain;
  final String? language;

  String get kindLabel => switch (kind) {
    ChatCopyBlockKind.code => (language != null && language!.isNotEmpty) ? '代码 · $language' : '代码块',
    ChatCopyBlockKind.table => '表格',
    ChatCopyBlockKind.heading => '标题',
    ChatCopyBlockKind.quote => '引用',
    ChatCopyBlockKind.list => '列表',
    ChatCopyBlockKind.paragraph => '段落',
  };
}

final _fenceOpenRe = RegExp(r'^\s{0,3}(`{3,}|~{3,})(.*)$');
final _headingRe = RegExp(r'^\s{0,3}(#{1,6})\s+(.*)$');
final _tableSepRe = RegExp(r'^\s*\|?(?:\s*:?-+:?\s*\|)+\s*:?-+:?\s*\|?\s*$');
final _listLineRe = RegExp(r'^\s*(?:[-*+]|\d+[.)])\s+');
final _quoteLineRe = RegExp(r'^\s*>\s?');

String _stripInlineMarkdown(String source) => source
    .replaceAllMapped(RegExp(r'!\[([^\]]*)\]\([^)]*\)'), (m) => m[1]!)
    .replaceAllMapped(RegExp(r'\[([^\]]+)\]\([^)]*\)'), (m) => m[1]!)
    .replaceAllMapped(RegExp(r'`([^`]+)`'), (m) => m[1]!)
    .replaceAllMapped(RegExp(r'\*\*([^*]+)\*\*'), (m) => m[1]!)
    .replaceAllMapped(RegExp(r'__([^_]+)__'), (m) => m[1]!)
    .replaceAllMapped(RegExp(r'~~([^~]+)~~'), (m) => m[1]!)
    .replaceAllMapped(RegExp(r'(?<!\*)\*([^*]+)\*(?!\*)'), (m) => m[1]!);

String _tablePlain(List<String> lines) {
  final rows = <String>[];
  for (var i = 0; i < lines.length; i++) {
    if (i == 1 && _tableSepRe.hasMatch(lines[i])) continue;
    final trimmed = lines[i].trim().replaceFirst(RegExp(r'^\|'), '').replaceFirst(RegExp(r'\|$'), '');
    final cells = trimmed.split('|').map((cell) => _stripInlineMarkdown(cell.trim())).join('\t');
    rows.add(cells);
  }
  return rows.join('\n');
}

/// 將助手回覆 Markdown 依段落、代碼塊、表格、標題、清單與引用切分為獨立區塊。
List<ChatCopyBlock> splitCopyBlocks(String markdown) {
  final normalized = markdown.replaceAll('\r\n', '\n').trim();
  if (normalized.isEmpty) return const [];
  final lines = normalized.split('\n');
  final blocks = <ChatCopyBlock>[];
  var i = 0;
  while (i < lines.length) {
    final line = lines[i];
    if (line.trim().isEmpty) {
      i++;
      continue;
    }
    // 圍欄代碼塊。
    final fence = _fenceOpenRe.firstMatch(line);
    if (fence != null) {
      final marker = fence[1]!;
      final char = marker[0];
      final minLen = marker.length;
      final lang = (fence[2] ?? '').trim().split(RegExp(r'\s+')).firstOrNull;
      final raw = <String>[line];
      final inner = <String>[];
      i++;
      final closeRe = RegExp('^\\s{0,3}${RegExp.escape(char)}{$minLen,}\\s*\$');
      while (i < lines.length) {
        final next = lines[i];
        raw.add(next);
        i++;
        if (closeRe.hasMatch(next)) break;
        inner.add(next);
      }
      blocks.add(
        ChatCopyBlock(
          kind: ChatCopyBlockKind.code,
          markdown: raw.join('\n'),
          plain: inner.join('\n'),
          language: lang != null && lang.isNotEmpty ? lang : null,
        ),
      );
      continue;
    }
    // 標題。
    final heading = _headingRe.firstMatch(line);
    if (heading != null) {
      blocks.add(
        ChatCopyBlock(
          kind: ChatCopyBlockKind.heading,
          markdown: line.trim(),
          plain: _stripInlineMarkdown(heading[2]!.trim()),
        ),
      );
      i++;
      continue;
    }
    // 表格（首行含 `|` 且次行為分隔線）。
    if (line.contains('|') && i + 1 < lines.length && _tableSepRe.hasMatch(lines[i + 1])) {
      final tableLines = <String>[line, lines[i + 1]];
      i += 2;
      while (i < lines.length && lines[i].trim().isNotEmpty && lines[i].contains('|')) {
        tableLines.add(lines[i]);
        i++;
      }
      blocks.add(
        ChatCopyBlock(kind: ChatCopyBlockKind.table, markdown: tableLines.join('\n'), plain: _tablePlain(tableLines)),
      );
      continue;
    }
    // 引用塊。
    if (_quoteLineRe.hasMatch(line)) {
      final raw = <String>[];
      final plain = <String>[];
      while (i < lines.length && _quoteLineRe.hasMatch(lines[i])) {
        raw.add(lines[i]);
        plain.add(_stripInlineMarkdown(lines[i].replaceFirst(_quoteLineRe, '')));
        i++;
      }
      blocks.add(ChatCopyBlock(kind: ChatCopyBlockKind.quote, markdown: raw.join('\n'), plain: plain.join('\n')));
      continue;
    }
    // 清單塊。
    if (_listLineRe.hasMatch(line)) {
      final raw = <String>[];
      final plain = <String>[];
      while (i < lines.length &&
          lines[i].trim().isNotEmpty &&
          (_listLineRe.hasMatch(lines[i]) || lines[i].startsWith('  ') || lines[i].startsWith('\t'))) {
        raw.add(lines[i]);
        plain.add(_stripInlineMarkdown(lines[i]));
        i++;
      }
      blocks.add(ChatCopyBlock(kind: ChatCopyBlockKind.list, markdown: raw.join('\n'), plain: plain.join('\n')));
      continue;
    }
    // 一般段落。
    final raw = <String>[];
    while (i < lines.length) {
      final cur = lines[i];
      if (cur.trim().isEmpty) break;
      if (_fenceOpenRe.hasMatch(cur) || _headingRe.hasMatch(cur) || _quoteLineRe.hasMatch(cur)) break;
      if (cur.contains('|') && i + 1 < lines.length && _tableSepRe.hasMatch(lines[i + 1])) break;
      if (raw.isNotEmpty && _listLineRe.hasMatch(cur)) break;
      raw.add(cur);
      i++;
    }
    final md = raw.join('\n');
    blocks.add(
      ChatCopyBlock(kind: ChatCopyBlockKind.paragraph, markdown: md, plain: raw.map(_stripInlineMarkdown).join('\n')),
    );
  }
  return blocks;
}

/// 打開對話模式的「分段复制」面板：按段落、代碼塊、表格切片一鍵複製，並支援頂部「纯文本 / Markdown」切換與「复制全部」。
Future<void> showChatCopySheet(BuildContext context, {required String markdown, String? title}) => showSheet<void>(
  context,
  title: title ?? '分段复制',
  wide: true,
  height: 640,
  builder: (context) => ChatCopySheet(markdown: markdown),
);

class ChatCopySheet extends StatefulWidget {
  const ChatCopySheet({super.key, required this.markdown});

  final String markdown;

  @override
  State<ChatCopySheet> createState() => _ChatCopySheetState();
}

class _ChatCopySheetState extends State<ChatCopySheet> {
  late List<ChatCopyBlock> _blocks = splitCopyBlocks(widget.markdown);
  var _asMarkdown = false;
  int? _copiedBlock;
  var _copiedAll = false;
  Timer? _blockTimer;
  Timer? _allTimer;
  final _expanded = <int>{};
  final _selectionFocus = FocusNode(debugLabel: '分段复制选字', skipTraversal: true);

  @override
  void didUpdateWidget(ChatCopySheet old) {
    super.didUpdateWidget(old);
    if (old.markdown != widget.markdown) {
      _blocks = splitCopyBlocks(widget.markdown);
      _expanded.clear();
    }
  }

  @override
  void dispose() {
    _blockTimer?.cancel();
    _allTimer?.cancel();
    _selectionFocus.dispose();
    super.dispose();
  }

  String _contentOf(ChatCopyBlock block) => _asMarkdown ? block.markdown : block.plain;

  String _allContent() => _asMarkdown ? widget.markdown : _blocks.map((b) => b.plain).join('\n\n');

  Future<void> _copyBlock(int index) async {
    if (index < 0 || index >= _blocks.length) return;
    await Clipboard.setData(ClipboardData(text: _contentOf(_blocks[index])));
    if (!mounted) return;
    setState(() => _copiedBlock = index);
    _blockTimer?.cancel();
    _blockTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted && _copiedBlock == index) setState(() => _copiedBlock = null);
    });
  }

  Future<void> _copyAll() async {
    final text = _allContent();
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    setState(() => _copiedAll = true);
    _allTimer?.cancel();
    _allTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) setState(() => _copiedAll = false);
    });
  }

  Widget _modeSegment(TapTheme theme, TapColors c, bool touch, double px) {
    Widget tab(String label, bool markdownMode) {
      final selected = _asMarkdown == markdownMode;
      return TouchHitPad(
        minHeight: touch ? 38 : 0,
        child: FocusTap(
          onTap: () => setState(() => _asMarkdown = markdownMode),
          radius: innerRadius(TapSizes.radiusSm, 2) * px,
          unit: px,
          child: Semantics(
            container: true,
            button: true,
            inMutuallyExclusiveGroup: true,
            checked: selected,
            label: label,
            onTap: () => setState(() => _asMarkdown = markdownMode),
            excludeSemantics: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => setState(() => _asMarkdown = markdownMode),
              child: Container(
                height: touch ? 34 : 28 * px,
                padding: EdgeInsets.symmetric(horizontal: touch ? 14 : 11 * px),
                alignment: Alignment.center,
                decoration: selected
                    ? BoxDecoration(
                        color: theme.dark ? c.borderStrong : c.panelBg,
                        borderRadius: BorderRadius.circular(innerRadius(TapSizes.radiusSm, 2) * px),
                      ).shadowed(theme.shadows.cardShadow, theme.shadows.cardInset)
                    : null,
                child: Text(
                  label,
                  style: TapText.sans(
                    12.0,
                    weight: selected ? FontWeight.w500 : FontWeight.w400,
                    color: selected ? c.fg : c.mutedFg,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: EdgeInsets.all(2 * px),
      decoration: BoxDecoration(color: c.muted, borderRadius: BorderRadius.circular(TapSizes.radiusSm * px)),
      child: Row(mainAxisSize: MainAxisSize.min, spacing: 2 * px, children: [tab('纯文本', false), tab('Markdown', true)]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = TapTheme.of(context);
    final c = theme.colors;
    final touch = UiScale.touchOf(context);
    final px = touch ? 1.0 : desktopPx;
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    final blocks = _blocks;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(16 * px, 12 * px, 16 * px, 10 * px),
          child: Row(
            spacing: 10 * px,
            children: [
              _modeSegment(theme, c, touch, px),
              const Spacer(),
              Text(
                '共 ${blocks.length} 段',
                style: TapText.sans(
                  11.5,
                  color: c.mutedFg,
                ).copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
              ),
            ],
          ),
        ),
        Container(height: px, color: c.border),
        Expanded(
          child: blocks.isEmpty
              ? Center(
                  child: Text('暂无可复制内容', style: TapText.sans(12.5, color: c.mutedFg)),
                )
              : SelectionArea(
                  focusNode: _selectionFocus,
                  child: ListView.separated(
                    padding: EdgeInsets.fromLTRB(16 * px, 12 * px, 16 * px, 12 * px),
                    itemCount: blocks.length,
                    separatorBuilder: (_, _) => SizedBox(height: 10 * px),
                    itemBuilder: (context, index) => _buildBlockCard(context, c, touch, px, blocks[index], index),
                  ),
                ),
        ),
        Container(
          padding: EdgeInsets.fromLTRB(16 * px, 10 * px, 16 * px, math.max(14 * px, safeBottom + 8 * px)),
          decoration: BoxDecoration(
            color: c.panelBg,
            border: Border(
              top: BorderSide(color: c.border, width: px),
            ),
          ),
          child: TapButton(
            label: _copiedAll ? '已复制' : '复制全部',
            icon: _copiedAll ? TapIcon.check : TapIcon.copy,
            iconSize: 16,
            iconStroke: _copiedAll ? 2 : 1.75,
            primary: true,
            block: true,
            onPressed: blocks.isEmpty ? null : _copyAll,
          ),
        ),
      ],
    );
  }

  Widget _buildBlockCard(BuildContext context, TapColors c, bool touch, double px, ChatCopyBlock block, int index) {
    final isCode = block.kind == ChatCopyBlockKind.code;
    final isMono = isCode || block.kind == ChatCopyBlockKind.table;
    final text = _contentOf(block);
    final lineCount = '\n'.allMatches(text).length + 1;
    final collapsible = lineCount > 10 || text.length > 480;
    final expanded = !collapsible || _expanded.contains(index);
    final copied = _copiedBlock == index;
    final code = codeTones(c, dark: TapTheme.of(context).dark);
    final bg = isCode ? code.codeBg : c.surface;
    final border = isCode ? code.codeBorder : c.border;
    final fg = isCode ? code.codeFg : c.fg;
    final bodyStyle = isMono
        ? TapText.mono(11.6, height: 11.6 * 1.55, color: fg)
        : TapText.sans(12.8, height: 12.8 * 1.55, color: fg);
    return Container(
      decoration: BoxDecoration(
        color: bg,
        border: Border.all(color: border, width: px),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * px),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: EdgeInsets.fromLTRB(12 * px, 6 * px, 8 * px, 6 * px),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(color: border, width: px),
              ),
            ),
            child: Row(
              spacing: 8 * px,
              children: [
                TapIconView(
                  switch (block.kind) {
                    ChatCopyBlockKind.code => TapIcon.codeXml,
                    ChatCopyBlockKind.table => TapIcon.columns3,
                    ChatCopyBlockKind.heading => TapIcon.typeIcon,
                    ChatCopyBlockKind.quote => TapIcon.textQuote,
                    ChatCopyBlockKind.list => TapIcon.listChecks,
                    ChatCopyBlockKind.paragraph => TapIcon.fileText,
                  },
                  size: 13 * px,
                  color: c.mutedFg,
                ),
                Expanded(
                  child: Text(
                    block.kindLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(11.2, weight: FontWeight.w500, color: c.mutedFg),
                  ),
                ),
                TouchHitPad(
                  minWidth: touch ? 64 : 0,
                  minHeight: touch ? 40 : 0,
                  child: FocusTap(
                    onTap: () => _copyBlock(index),
                    radius: TapSizes.radiusSm * px,
                    unit: px,
                    child: Semantics(
                      container: true,
                      button: true,
                      label: copied ? '已复制${block.kindLabel}' : '复制${block.kindLabel}',
                      onTap: () => _copyBlock(index),
                      excludeSemantics: true,
                      child: GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _copyBlock(index),
                        child: Container(
                          height: touch ? 32 : 26 * px,
                          padding: EdgeInsets.symmetric(horizontal: 10 * px),
                          decoration: BoxDecoration(
                            color: copied ? c.brandSoft : c.muted,
                            borderRadius: BorderRadius.circular(TapSizes.radiusSm * px),
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 4 * px,
                            children: [
                              TapIconView(
                                copied ? TapIcon.check : TapIcon.copy,
                                size: 13 * px,
                                stroke: copied ? 2 : 1.75,
                                color: copied ? c.brand : c.fg2,
                              ),
                              Text(
                                copied ? '已复制' : '复制',
                                style: TapText.sans(11.5, weight: FontWeight.w500, color: copied ? c.brand : c.fg2),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: EdgeInsets.fromLTRB(12 * px, 10 * px, 12 * px, collapsible ? 6 * px : 10 * px),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  text,
                  maxLines: expanded ? null : 8,
                  overflow: expanded ? null : TextOverflow.ellipsis,
                  style: bodyStyle,
                ),
                if (collapsible)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: TouchHitPad(
                      minHeight: touch ? 36 : 0,
                      child: FocusTap(
                        onTap: () => setState(() {
                          if (!_expanded.remove(index)) _expanded.add(index);
                        }),
                        radius: TapSizes.radiusXs * px,
                        unit: px,
                        child: Semantics(
                          container: true,
                          button: true,
                          label: expanded ? '收起完整内容' : '展开全部内容',
                          onTap: () => setState(() {
                            if (!_expanded.remove(index)) _expanded.add(index);
                          }),
                          excludeSemantics: true,
                          child: GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTap: () => setState(() {
                              if (!_expanded.remove(index)) _expanded.add(index);
                            }),
                            child: Padding(
                              padding: EdgeInsets.only(top: 6 * px, bottom: 2 * px),
                              child: Text(
                                expanded ? '收起' : '展开完整内容（共 $lineCount 行）',
                                style: TapText.sans(11.4, weight: FontWeight.w500, color: c.brand),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
