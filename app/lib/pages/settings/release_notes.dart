// 共用的更新日誌排版元件：
// 供「设置 → 执行内核」「设置 → 客户端／网页客户端」與 iOS 開發版「应用内签名更新」引用同一份實作，
// 呈現版本標題、發佈日期、項目符號、行內 Markdown（粗體、行內程式碼、僅限 https 的連結、感謝貢獻者 @帳號）、
// 「中文／English」語言切換，以及長說明的高度限制與收合控制。
import 'package:flutter/gestures.dart' show TapGestureRecognizer;
import 'package:flutter/widgets.dart';

import '../../logic/release_notes_links.dart';
import '../../logic/update.dart'
    show ReleaseNoteSection, channelName, hasBilingualReleaseNotes, parseReleaseSections, versionWithKind;
import '../../platform/open_url.dart' show openUrl;
import '../../theme/color_mix.dart' show colorMix;
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad;
import '../../ui/form.dart' show cssPx, lineStrut;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart' show FocusTap;
import 'parts.dart' show SettingRow, SettingsEntry, SettingsSection, SettingsSeg, setX;

/// 一條更新記錄：第一行是主要語言（簡體中文或單語），接著的續行（舊版雙行英文）以次要色寫在下方；
/// 支援行內 `**粗體**`、`` `程式碼` ``、`[文字](https://…)` 與感謝語後的 `@帳號` 連結，不解析 HTML、不載入圖片。
Widget buildReleaseNoteItemText(String text, TextStyle style, Color secondary) =>
    ReleaseNoteText(text: text, style: style, secondary: secondary);

class ReleaseNoteText extends StatefulWidget {
  const ReleaseNoteText({super.key, required this.text, required this.style, required this.secondary});

  final String text;
  final TextStyle style;
  final Color secondary;

  @override
  State<ReleaseNoteText> createState() => _ReleaseNoteTextState();
}

class _ReleaseNoteTextState extends State<ReleaseNoteText> {
  final _recognizers = <TapGestureRecognizer>[];
  late List<ReleaseNoteInlineSpan> _firstParts;
  List<ReleaseNoteInlineSpan>? _restParts;
  var _hasRichFormatting = false;

  @override
  void initState() {
    super.initState();
    _rebuildSegments();
  }

  @override
  void didUpdateWidget(ReleaseNoteText old) {
    super.didUpdateWidget(old);
    if (old.text != widget.text) _rebuildSegments();
  }

  @override
  void dispose() {
    _disposeRecognizers();
    super.dispose();
  }

  void _disposeRecognizers() {
    for (final recognizer in _recognizers) {
      recognizer.dispose();
    }
    _recognizers.clear();
  }

  void _rebuildSegments() {
    _disposeRecognizers();
    final cut = widget.text.indexOf('\n');
    if (cut < 0) {
      _firstParts = parseReleaseNoteInline(widget.text);
      _restParts = null;
    } else {
      _firstParts = parseReleaseNoteInline(widget.text.substring(0, cut));
      _restParts = [
        (text: '\n', bold: false, code: false, url: null),
        ...parseReleaseNoteInline(widget.text.substring(cut + 1)),
      ];
    }

    var rich = false;
    void bind(List<ReleaseNoteInlineSpan> parts) {
      for (final part in parts) {
        if (part.bold || part.code || part.url != null) rich = true;
        final url = part.url;
        if (url == null) continue;
        _recognizers.add(
          TapGestureRecognizer()
            ..onTap = () {
              if (mounted) openUrl(context, url);
            },
        );
      }
    }

    bind(_firstParts);
    if (_restParts != null) bind(_restParts!);
    // 若影像語法 `![alt](url)` 或非 https 連結 `[label](http://...)` 被淨化，文字與原文不同，亦走 TextSpan 輸出淨化後純文字。
    if (!rich && _restParts == null) {
      final joined = _firstParts.map((p) => p.text).join();
      if (joined != widget.text) rich = true;
    }
    _hasRichFormatting = rich;
  }

  @override
  Widget build(BuildContext context) {
    final rest = _restParts;
    if (!_hasRichFormatting) {
      if (rest == null) return Text(widget.text, style: widget.style);
      final cut = widget.text.indexOf('\n');
      return Text.rich(
        TextSpan(
          text: widget.text.substring(0, cut),
          style: widget.style,
          children: [
            TextSpan(
              text: widget.text.substring(cut),
              style: widget.style.copyWith(color: widget.secondary),
            ),
          ],
        ),
      );
    }

    final c = TapTheme.colorsOf(context);
    final linkColor = c.link;
    final baseFontSize = widget.style.fontSize ?? 11.8;
    final baseLinePx = (widget.style.height ?? 1.5) * baseFontSize;
    var linkIndex = 0;

    List<InlineSpan> spansOf(List<ReleaseNoteInlineSpan> parts, TextStyle base, {required bool isPrimary}) => [
      for (final part in parts)
        () {
          var spanStyle = base;
          if (part.code) {
            spanStyle = TapText.mono(
              baseFontSize * 0.9,
              height: baseLinePx,
              weight: part.bold ? FontWeight.w600 : FontWeight.w400,
              color: isPrimary ? c.fg : widget.secondary,
            ).copyWith(backgroundColor: c.inlineCodeBg);
          } else if (part.bold) {
            spanStyle = base.copyWith(
              fontWeight: tapWeight(FontWeight.w600),
              color: isPrimary ? c.fg : widget.secondary,
            );
          }
          if (part.url != null) {
            return TextSpan(
              text: part.text,
              style: spanStyle.copyWith(
                color: linkColor,
                decoration: TextDecoration.underline,
                decorationColor: linkColor,
              ),
              recognizer: _recognizers[linkIndex++],
            );
          }
          return TextSpan(text: part.text, style: spanStyle);
        }(),
    ];

    final hasCode = _firstParts.any((p) => p.code) || (rest?.any((p) => p.code) ?? false);
    final children = <InlineSpan>[
      ...spansOf(_firstParts, widget.style, isPrimary: true),
      if (rest != null) ...spansOf(rest, widget.style.copyWith(color: widget.secondary), isPrimary: false),
    ];
    return Text.rich(
      TextSpan(style: widget.style, children: children),
      strutStyle: hasCode ? lineStrut(baseFontSize, widget.style.height ?? 1.54) : null,
    );
  }
}

/// 獨立的「更新日志（Release Notes）」設定區塊：按版本分段瀏覽最新與歷史變更說明。
class ReleaseNotesSection extends StatefulWidget {
  const ReleaseNotesSection({
    super.key,
    this.title = '更新日志',
    this.collapsible = false,
    this.checkButtonLabel = '检查更新',
    required this.defaultReleasePageUrl,
    this.releasePageUrl,
    required this.sections,
    required this.installedVersion,
    required this.latestVersion,
    required this.hasNewer,
    required this.channel,
    this.lang = 'zh',
    this.onLangChanged,
  });

  final String title;
  final bool collapsible;
  final String checkButtonLabel;
  final String defaultReleasePageUrl;
  final String? releasePageUrl;
  final List<ReleaseNoteSection> sections;
  final String? installedVersion;
  final String? latestVersion;
  final bool hasNewer;
  final String channel;
  final String lang;
  final ValueChanged<String>? onLangChanged;

  @override
  State<ReleaseNotesSection> createState() => _ReleaseNotesSectionState();
}

class _ReleaseNotesSectionState extends State<ReleaseNotesSection> {
  static const _initialLimit = 1;
  var _expanded = false;
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final total = widget.sections.length;
    final visible = _expanded || total <= _initialLimit
        ? widget.sections
        : widget.sections.take(_initialLimit).toList();
    final hiddenCount = total - visible.length;
    final pageUrl = widget.releasePageUrl ?? widget.defaultReleasePageUrl;
    final note = total > 0
        ? '${channelName(widget.channel)}最近 $total 个版本的发布说明'
        : '点击「${widget.checkButtonLabel}」后即可获取该频道的更新日志。';

    final bodyChildren = <Widget>[
      if (widget.onLangChanged != null)
        SettingRow(
          title: '显示语言',
          trailing: SettingsSeg<String>(
            label: '${widget.title}语言',
            value: widget.lang,
            options: const [('zh', '中文'), ('en', 'English')],
            onChanged: widget.onLangChanged,
          ),
        ),
      if (visible.isEmpty)
        Padding(
          padding: EdgeInsets.symmetric(horizontal: setX * k, vertical: 14 * k),
          child: Text(
            '暂无可显示的更新日志，请点击上方「${widget.checkButtonLabel}」获取最新版本说明。',
            style: TapText.sans(12.0714, height: 18.5, color: c.mutedFg),
          ),
        )
      else ...[
        for (final (index, section) in visible.indexed)
          ReleaseNoteEntry(
            section: section,
            channel: widget.channel,
            isCurrent: widget.installedVersion != null && section.version == widget.installedVersion,
            isLatestNewer: widget.hasNewer && index == 0 && section.version == widget.latestVersion,
          ),
        if (total > _initialLimit)
          SettingsEntry(
            title: _expanded ? '收起较早版本' : '展开其余 $hiddenCount 个历史版本',
            icon: _expanded ? TapIcon.chevronUp : TapIcon.chevronDown,
            onTap: () => setState(() => _expanded = !_expanded),
          ),
      ],
      SettingsEntry(title: '在 GitHub 查看全部发布说明', icon: TapIcon.externalLink, onTap: () => openUrl(context, pageUrl)),
    ];

    if (widget.collapsible) {
      return SettingsSection(
        children: [
          SettingsEntry(
            title: widget.title,
            meta: [if (total > 0) '${channelName(widget.channel)} · $total 个版本'],
            icon: _open ? TapIcon.chevronUp : TapIcon.chevronDown,
            onTap: () => setState(() => _open = !_open),
          ),
          if (_open) ...bodyChildren,
        ],
      );
    }

    return SettingsSection(title: widget.title, note: note, children: bodyChildren);
  }
}

/// 單一版本的更新日誌條目：顯示版本號、狀態標籤、發佈日期與項目符號清單。
class ReleaseNoteEntry extends StatelessWidget {
  const ReleaseNoteEntry({
    super.key,
    required this.section,
    required this.channel,
    required this.isCurrent,
    required this.isLatestNewer,
    this.padding,
    this.showHeader = true,
  });

  final ReleaseNoteSection section;
  final String channel;
  final bool isCurrent;
  final bool isLatestNewer;
  final EdgeInsetsGeometry? padding;
  final bool showHeader;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final itemStyle = TapText.sans(11.8, height: 18.2, color: c.fg2);
    return Padding(
      padding: padding ?? EdgeInsets.fromLTRB(setX * k, 12 * k, setX * k, 12 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showHeader) ...[
            Row(
              spacing: 6 * k,
              children: [
                Expanded(
                  child: Row(
                    spacing: 6 * k,
                    children: [
                      Flexible(
                        child: Text(
                          section.version.isNotEmpty
                              ? versionWithKind(section.version, channel: channel)
                              : section.heading,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.mono(12.2, height: 18.0, weight: FontWeight.w600, color: c.fg),
                        ),
                      ),
                      if (isCurrent)
                        VersionBadge(label: '当前版本', color: c.brand, bg: c.brandSoft)
                      else if (isLatestNewer)
                        VersionBadge(label: '新版本', color: c.success, bg: colorMix(c.success, 0.14, c.bg)),
                    ],
                  ),
                ),
                if (section.date case final date? when date.isNotEmpty)
                  Text(date, style: TapText.sans(11.1429, height: 16.5, color: c.mutedFg)),
              ],
            ),
            SizedBox(height: 6 * k),
          ],
          for (final (idx, item) in section.items.indexed)
            Padding(
              padding: EdgeInsets.only(top: idx > 0 ? 3.5 * k : 0),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SizedBox(
                    width: 13 * k,
                    child: Text('•', style: itemStyle.copyWith(color: c.mutedFg)),
                  ),
                  Expanded(
                    child: ReleaseNoteText(text: item, style: itemStyle, secondary: c.mutedFg),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class VersionBadge extends StatelessWidget {
  const VersionBadge({super.key, required this.label, required this.color, required this.bg});

  final String label;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1.5 * k),
      decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(TapSizes.radiusPill)),
      child: Text(
        label,
        style: TapText.sans(10.2, height: 14.0, weight: FontWeight.w500, color: color),
      ),
    );
  }
}

/// 嵌於更新卡片內的緊湊版更新日誌：
/// 共用 [ReleaseNoteEntry] 呈現日期、項目符號與行內 Markdown；具備英文段落時提供「中文／English」切換；
/// 條目或篇幅較長時預設收合，避免將卡片下方的「更新」「安装」按鈕推離畫面。
class EmbeddedReleaseNotes extends StatefulWidget {
  const EmbeddedReleaseNotes({
    super.key,
    required this.notes,
    required this.fallbackVersion,
    required this.channel,
    required this.lang,
    this.onLangChanged,
  });

  final String notes;
  final String fallbackVersion;
  final String channel;
  final String lang;
  final ValueChanged<String>? onLangChanged;

  @override
  State<EmbeddedReleaseNotes> createState() => _EmbeddedReleaseNotesState();
}

class _EmbeddedReleaseNotesState extends State<EmbeddedReleaseNotes> {
  static const _collapsedMaxItems = 4;
  static const _collapsedMaxVisibleChars = 260;
  var _expanded = false;

  static int _visibleCharLength(String raw) =>
      parseReleaseNoteInline(raw).fold<int>(0, (sum, part) => sum + part.text.length);

  @override
  void didUpdateWidget(EmbeddedReleaseNotes oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fallbackVersion != widget.fallbackVersion) {
      _expanded = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final bilingual = hasBilingualReleaseNotes(widget.notes);
    final effectiveLang = widget.lang == 'en' ? 'en' : 'zh';
    final sections = parseReleaseSections(
      widget.notes,
      fallbackVersion: widget.fallbackVersion,
      lang: bilingual ? effectiveLang : null,
    );
    if (sections.isEmpty) return const SizedBox.shrink();

    final totalItems = sections.fold<int>(0, (sum, s) => sum + s.items.length);
    final totalChars = sections.fold<int>(
      0,
      (sum, s) => sum + s.items.fold<int>(0, (a, b) => a + _visibleCharLength(b)),
    );
    final needsFold = totalItems > _collapsedMaxItems || totalChars > _collapsedMaxVisibleChars;

    final visibleSections = <ReleaseNoteSection>[];
    if (_expanded || !needsFold) {
      visibleSections.addAll(sections);
    } else {
      var remainingItems = _collapsedMaxItems;
      for (final sec in sections) {
        if (remainingItems <= 0) break;
        final kept = sec.items.take(remainingItems).toList();
        remainingItems -= kept.length;
        if (kept.isNotEmpty) {
          visibleSections.add((version: sec.version, date: sec.date, heading: sec.heading, items: kept));
        }
      }
    }

    final singleDate = sections.length == 1 ? sections.first.date : null;
    final showTopBar = bilingual || (singleDate != null && singleDate.isNotEmpty);
    final showEntryHeaders = sections.length > 1;

    Widget entriesColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        for (final sec in visibleSections)
          ReleaseNoteEntry(
            section: sec,
            channel: widget.channel,
            isCurrent: false,
            isLatestNewer: false,
            padding: EdgeInsets.zero,
            showHeader: showEntryHeaders,
          ),
      ],
    );

    if (!_expanded && needsFold) {
      entriesColumn = ClipRect(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: 112 * k),
          child: SingleChildScrollView(physics: const NeverScrollableScrollPhysics(), child: entriesColumn),
        ),
      );
    } else if (_expanded && totalChars > 800) {
      entriesColumn = ConstrainedBox(
        constraints: BoxConstraints(maxHeight: 240 * k),
        child: SingleChildScrollView(child: entriesColumn),
      );
    }

    return Padding(
      padding: EdgeInsets.only(top: 3 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          if (showTopBar)
            Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Text(
                    singleDate != null && singleDate.isNotEmpty ? '更新日志 · $singleDate' : '更新日志',
                    style: TapText.sans(11.1429, height: 16.5, weight: FontWeight.w500, color: c.mutedFg),
                  ),
                ),
                if (bilingual && widget.onLangChanged != null)
                  SettingsSeg<String>(
                    label: '更新日志语言',
                    value: effectiveLang,
                    options: const [('zh', '中文'), ('en', 'English')],
                    onChanged: widget.onLangChanged,
                  ),
              ],
            ),
          entriesColumn,
          if (needsFold)
            Align(
              alignment: Alignment.centerLeft,
              child: TouchHitPad(
                minWidth: 36,
                minHeight: 30,
                child: FocusTap(
                  onTap: () => setState(() => _expanded = !_expanded),
                  radius: TapSizes.radiusSm * k,
                  unit: k,
                  child: Semantics(
                    container: true,
                    button: true,
                    expanded: _expanded,
                    label: _expanded
                        ? '收起更新说明'
                        : (totalItems > _collapsedMaxItems ? '展开全部更新说明（共 $totalItems 项）' : '展开全部更新说明'),
                    excludeSemantics: true,
                    onTap: () => setState(() => _expanded = !_expanded),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: () => setState(() => _expanded = !_expanded),
                      child: Padding(
                        padding: EdgeInsets.symmetric(vertical: 2 * k),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 4 * k,
                          children: [
                            Text(
                              _expanded
                                  ? '收起更新说明'
                                  : (totalItems > _collapsedMaxItems ? '展开全部更新说明（共 $totalItems 项）' : '展开全部更新说明'),
                              style: TapText.sans(11.1429, height: 16.5, weight: FontWeight.w500, color: c.brand),
                            ),
                            TapIconView(
                              _expanded ? TapIcon.chevronUp : TapIcon.chevronDown,
                              size: 12 * k,
                              color: c.brand,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
