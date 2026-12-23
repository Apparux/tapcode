// 團隊通知：以獨立卡片樣式區分成員彙報與一般工具步驟，避免視覺混淆。
// 統籌收到的成員進展是團隊自動送的，不是統籌的步驟，也不是你的訊息：畫成一張有標頭的卡片——標頭是薄染底的一條，
// 左邊鈴鐺圖示、「团队通知」與「团队发送」，右邊「原文」；下面一條進展一列（結果的圖示、成員、任務代號與標題，
// 下一行是結果與結論），點一列跳到那張成員卡片。附帶的團隊規則、角色說明等段落預設收起，點擊該行展開看內容。
// 步驟列沒有外框、也沒有標頭，兩者靠形狀區分，不靠顏色。
// 跟你的訊息一起送的附加內容收在泡泡下面一行（「团队附带：…」），點開是同一張卡片。
// 卡片只在「团队动态」顯示，「对话」裡那一則換成一行小字（[TeamNoticeLine]），點了換過去定位到卡片。
import 'package:clock/clock.dart';
import 'package:flutter/widgets.dart';
import 'package:material_ui/material_ui.dart' show SelectionArea;

import '../../logic/format.dart' as format show clock;
import '../../logic/team_session.dart';
import '../../theme/theme.dart';
import '../../ui/controls.dart' show TouchHitPad;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/key_focus.dart';
import '../../ui/markdown.dart' show MarkdownView;
import '../../ui/no_select_tap.dart';
import '../../ui/press_fill.dart';
import '../../ui/ui_scale.dart';
import 'team_lead.dart' show TeamLeadScope;
import 'team_tap.dart';

/// 卡片上的一列：一條進展，加上任務的標題（照團隊的任務補上）與要跳到的卡片鍵（沒有時不能點）。
typedef TeamNoticeEntry = ({TeamNoticeItem item, String? title, String? key});

/// 團隊通知的卡片（只有通知的那一則，以及泡泡下面點開的附加內容）。
class TeamNoticeCard extends StatefulWidget {
  const TeamNoticeCard({
    super.key,
    required this.label,
    required this.source,
    required this.entries,
    required this.text,
    required this.onReveal,
    this.title = '团队通知',
    this.openText = false,
    this.initialOpen,
    this.markdown = false,
    this.onFile,
    this.onMention,
  });

  /// 讀屏時唸的整句（[LeaderPrompt.label]）。
  final String label;
  final String title;

  /// 標頭右邊的說明灰小字：「团队发送」「团队随你的消息发送」。
  final String source;
  final List<TeamNoticeEntry> entries;

  /// 原文全文。
  final String text;

  /// 一開始就展開原文（附加內容只有說明、沒有進展時，原文就是要看的內容）。
  final bool openText;

  /// 顯式指定原文是否預設展開；未給時照 [openText] 與 [entries] 是否為空決定。
  final bool? initialOpen;

  /// 後端已標明原文保留原始換行與縮排（跳過舊紀錄推測規則，直接交由 `MarkdownView` 渲染）。
  final bool markdown;

  /// 跳到對話裡的那張卡片（`insert:<鍵>`）。
  final ValueChanged<String> onReveal;

  /// 點擊原文內的檔案路徑或連結時打開預覽。
  final ValueChanged<String>? onFile;

  /// 點擊單條進展右側「@ 追问」以 `@成员` 帶入輸入框追問（未給時自動嘗試由 [TeamLeadScope] 接上）。
  final ValueChanged<TeamNoticeItem>? onMention;

  @override
  State<TeamNoticeCard> createState() => _TeamNoticeCardState();
}

class _TeamNoticeCardState extends State<TeamNoticeCard> {
  late var _open = widget.initialOpen ?? (widget.openText || widget.entries.isEmpty);

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    final radius = TapSizes.radiusMd;
    return Semantics(
      container: true,
      label: widget.label,
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: c.surface,
          border: Border.all(color: c.borderStrong),
          borderRadius: BorderRadius.circular(radius),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(c),
            for (final (index, entry) in widget.entries.indexed) ...[
              if (index > 0) Container(height: 1, margin: const EdgeInsets.only(left: 34), color: c.border),
              _TeamNoticeLine(
                key: ValueKey('notice-line:$index:${entry.item.kind}'),
                entry: entry,
                onReveal: widget.onReveal,
                onMention: widget.onMention,
                onFile: widget.onFile,
              ),
            ],
            if (_open)
              Container(
                constraints: BoxConstraints(maxHeight: mobile ? 260 : 320),
                margin: const EdgeInsets.fromLTRB(10, 2, 10, 10),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: c.bg,
                  border: Border.all(color: c.border),
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm),
                ),
                // 照 team_member_progress 與 scroll_selection 說明：外包 SelectionContainer.disabled 阻斷外層對話選取容器，
                // 避免內層 SingleChildScrollView 掛載 Flutter 內建 _ScrollableSelectionHandler 在電腦版 UiScale 縮放下產生捲動選取偏移；
                // 內層固定自帶 SelectionArea 支援精準選取與複製。
                child: SelectionContainer.disabled(
                  child: SingleChildScrollView(
                    child: SelectionArea(
                      child: MarkdownView(
                        formatNoticeMarkdown(widget.text, markdown: widget.markdown),
                        fontSize: 12.0,
                        lineHeight: 1.5,
                        compact: true,
                        live: false,
                        color: c.fg2,
                        codeBlockTools: widget.title != '验证结果',
                        onFile: widget.onFile,
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// 標頭：薄染底的一條，跟下面的進展隔一條接縫。
  Widget _header(TapColors c) {
    final hasBody = _open || widget.entries.isNotEmpty;
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 7, 8, 7),
      decoration: BoxDecoration(
        color: c.muted,
        border: hasBody ? Border(bottom: BorderSide(color: c.border)) : null,
      ),
      child: Row(
        spacing: 8,
        children: [
          Container(
            width: 20,
            height: 20,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: c.brandSoft, borderRadius: BorderRadius.circular(5)),
            child: TapIconView(TapIcon.bellRing, size: 12, color: c.brand),
          ),
          Expanded(
            child: Semantics(
              container: true,
              child: Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: widget.title,
                      style: TapText.sans(12.5, height: 17.0, weight: FontWeight.w600, color: c.fg),
                    ),
                    const TextSpan(text: '  '),
                    TextSpan(
                      text: widget.source,
                      style: TapText.sans(11.0, height: 17.0, color: c.mutedFg),
                    ),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          NoSelectTap(
            onTap: () => setState(() => _open = !_open),
            child: Semantics(
              container: true,
              button: true,
              label: _open ? '收起原文' : '展开原文',
              excludeSemantics: true,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 3,
                  children: [
                    Text('原文', style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
                    TapIconView(_open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 11, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 一條進展或附帶段落：
/// - 附帶說明（[TeamNoticeItem.content] 非空且無跳轉卡片鍵）：預設收起，點擊或鍵盤切換展開該段內容（規則逐條呈現），再點收起；
/// - 成員進展／看守／評價／驗證：結果圖示、成員、任務代號與標題、兩行結果摘要；能跳到卡片時整列可點、右邊箭頭。
class _TeamNoticeLine extends StatefulWidget {
  const _TeamNoticeLine({super.key, required this.entry, required this.onReveal, this.onMention, this.onFile});

  final TeamNoticeEntry entry;
  final ValueChanged<String> onReveal;
  final ValueChanged<TeamNoticeItem>? onMention;
  final ValueChanged<String>? onFile;

  @override
  State<_TeamNoticeLine> createState() => _TeamNoticeLineState();
}

class _TeamNoticeLineState extends State<_TeamNoticeLine> {
  var _expanded = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final touch = UiScale.touchOf(context);
    final mobile = UiScale.mobileOf(context);
    final k = cssPx(context);
    final entry = widget.entry;
    final item = entry.item;

    // 附帶的團隊說明／團隊規則／角色說明／續段等可展開列：預設收起，點擊或鍵盤展開該段內容。
    final sectionContent = item.content;
    if (sectionContent != null && sectionContent.isNotEmpty && entry.key == null) {
      void toggle() => setState(() => _expanded = !_expanded);
      final headerRow = Container(
        constraints: BoxConstraints(minHeight: touch ? 36 : 0),
        padding: const EdgeInsets.fromLTRB(12, 7, 10, 7),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          spacing: 8,
          children: [
            TapIconView(TapIcon.fileText, size: 14, color: _expanded ? c.brand : c.mutedFg),
            Expanded(
              child: Text(
                item.result,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.sans(12.0, height: 17.0, weight: FontWeight.w600, color: _expanded ? c.fg : c.fg2),
              ),
            ),
            TapIconView(_expanded ? TapIcon.chevronUp : TapIcon.chevronDown, size: 12, color: c.mutedFg),
          ],
        ),
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          FocusTap(
            onTap: toggle,
            radius: TapSizes.radiusSm * k,
            unit: k,
            child: Semantics(
              container: true,
              button: true,
              expanded: _expanded,
              label: item.result,
              hint: _expanded ? '收起内容' : '展开内容',
              excludeSemantics: true,
              child: PressFill(onTap: toggle, radius: TapSizes.radiusSm, excludeFromSemantics: true, child: headerRow),
            ),
          ),
          if (_expanded)
            Container(
              constraints: BoxConstraints(maxHeight: mobile ? 240 : 300),
              margin: const EdgeInsets.fromLTRB(12, 0, 10, 8),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: c.bg,
                border: Border.all(color: c.border),
                borderRadius: BorderRadius.circular(TapSizes.radiusSm),
              ),
              child: SelectionContainer.disabled(
                child: SingleChildScrollView(
                  child: SelectionArea(
                    child: MarkdownView(
                      formatTeamSectionMarkdown(sectionContent),
                      fontSize: 12.0,
                      lineHeight: 1.5,
                      compact: true,
                      live: false,
                      color: c.fg2,
                      onFile: widget.onFile,
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    }

    final lead = widget.onMention == null ? TeamLeadScope.read(context) : null;
    final mentionableMember = () {
      if (item.member.isEmpty) return false;
      if (widget.onMention != null) return true;
      final team = lead?.summary;
      if (team == null) return false;
      final byId = item.sessionId == null ? null : team.memberBySession(item.sessionId!);
      final matched = byId ?? team.activeMembers.where((m) => m.displayName == item.member).firstOrNull;
      return matched != null && !matched.isLeadershipSeat;
    }();
    VoidCallback? triggerMention = mentionableMember
        ? () {
            if (widget.onMention case final custom?) {
              custom(item);
            } else {
              lead?.mentionNoticeItem(item);
            }
          }
        : null;
    final (icon, color) = switch (item.tone) {
      TeamNoticeTone.done => (TapIcon.circleCheck, c.fg2),
      TeamNoticeTone.passed => (TapIcon.circleCheck, c.success),
      TeamNoticeTone.failed => (TapIcon.circleAlert, c.destructive),
      TeamNoticeTone.stopped => (TapIcon.circleX, c.mutedFg),
      TeamNoticeTone.info => (TapIcon.fileText, c.mutedFg),
      TeamNoticeTone.away => (TapIcon.calendarClock, c.mutedFg),
      TeamNoticeTone.back => (TapIcon.calendarClock, c.success),
      TeamNoticeTone.review => (TapIcon.star, c.brand),
    };
    final title = entry.title ?? item.taskTitle;
    final head = [
      if (item.member.isNotEmpty)
        TextSpan(
          text: item.member,
          style: TapText.sans(12.5, height: 18.0, weight: FontWeight.w600, color: c.fg),
        ),
      if (item.taskCode case final code? when code.isNotEmpty) ...[
        const TextSpan(text: '  '),
        TextSpan(
          text: code,
          style: TapText.mono(11.0, height: 18.0, color: c.mutedFg),
        ),
      ],
      if (title case final title? when title.isNotEmpty) ...[
        const TextSpan(text: ' '),
        TextSpan(
          text: title,
          style: TapText.sans(12.5, height: 18.0, color: c.fg2),
        ),
      ],
    ];
    final detailSpans = item.detail == null ? const <TeamNoticeSpan>[] : summarizeNoticeDetail(item.detail!);
    final baseDetailStyle = TapText.sans(12.0, height: 17.0, color: c.mutedFg);
    final boldDetailStyle = TapText.sans(12.0, height: 17.0, weight: FontWeight.w500, color: c.fg2);
    final codeDetailStyle = TapText.mono(11.2, height: 17.0, color: c.fg2).copyWith(backgroundColor: c.inlineCodeBg);
    final result = TextSpan(
      children: [
        TextSpan(
          text: item.result,
          style: TapText.sans(12.0, height: 17.0, weight: FontWeight.w600, color: color),
        ),
        if (detailSpans.isNotEmpty) ...[
          TextSpan(text: ' · ', style: baseDetailStyle),
          for (final span in detailSpans)
            TextSpan(
              text: span.text,
              style: switch (span.style) {
                TeamNoticeSpanStyle.plain => baseDetailStyle,
                TeamNoticeSpanStyle.bold => boldDetailStyle,
                TeamNoticeSpanStyle.code => codeDetailStyle,
              },
            ),
        ],
      ],
    );
    final key = entry.key;
    final mentionBtn = triggerMention == null
        ? null
        : TouchHitPad(
            enabled: touch,
            minWidth: 36,
            minHeight: 36,
            child: Semantics(
              container: true,
              button: true,
              label: '@${item.member} 追问',
              excludeSemantics: true,
              child: PressFill(
                onTap: triggerMention,
                radius: TapSizes.radiusSm,
                excludeFromSemantics: true,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
                  child: Text(
                    '@ 追问',
                    style: TapText.sans(10.6, height: 14.0, weight: FontWeight.w500, color: c.brand),
                  ),
                ),
              ),
            ),
          );
    final plainDetail = detailSpans.map((span) => span.text).join();
    final spoken = [
      [item.member, ?item.taskCode, ?title].where((part) => part.isNotEmpty).join(' '),
      [item.result, if (plainDetail.isNotEmpty) plainDetail].join(' · '),
    ].where((part) => part.isNotEmpty).join('，');
    final leadRow = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 8,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: TapIconView(icon, size: 14, color: color),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 1,
            children: [
              if (head.isNotEmpty) Text.rich(TextSpan(children: head), maxLines: 1, overflow: TextOverflow.ellipsis),
              Text.rich(result, maxLines: 2, overflow: TextOverflow.ellipsis),
            ],
          ),
        ),
        if (key != null)
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: TapIconView(TapIcon.chevronRight, size: 13, color: c.mutedFg),
          ),
      ],
    );
    final mainTap = key == null
        ? Semantics(container: true, label: spoken, excludeSemantics: true, child: leadRow)
        : NoSelectTap(
            onTap: () => widget.onReveal('insert:$key'),
            child: Semantics(button: true, label: spoken, excludeSemantics: true, child: leadRow),
          );
    if (mentionBtn == null) {
      return Padding(padding: const EdgeInsets.fromLTRB(12, 7, 10, 7), child: mainTap);
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 7, 8, 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        spacing: 4,
        children: [
          Expanded(child: mainTap),
          mentionBtn,
        ],
      ),
    );
  }
}

/// 將附帶說明小標格式化為不含產品名的氣泡下方一行文字（例如「团队附带：团队规则」「团队附带：角色说明更新与 2 条成员进展」）。
String teamPrefaceTriggerText(String label) {
  if (label == '附带内容（续）') return '团队附带：附加内容（续）';
  if (label.startsWith('附带')) {
    final rest = label.substring(2).trimLeft();
    return rest.isEmpty ? '团队附带说明' : '团队附带：$rest';
  }
  return '团队 · $label';
}

/// 你的訊息前面自動接上的附加內容：泡泡下面一行「团队附带：…」，點了展開同一種卡片（可逐段展開的附帶內容、進展清單與原文）。
class TeamPrefaceNote extends StatefulWidget {
  const TeamPrefaceNote({
    super.key,
    required this.label,
    required this.text,
    required this.entries,
    required this.onReveal,
    this.source = '团队随你的消息发送',
    this.markdown = false,
    this.onFile,
    this.onMention,
  });

  final String label;
  final String text;
  final List<TeamNoticeEntry> entries;
  final ValueChanged<String> onReveal;
  final String source;
  final bool markdown;
  final ValueChanged<String>? onFile;
  final ValueChanged<TeamNoticeItem>? onMention;

  @override
  State<TeamPrefaceNote> createState() => _TeamPrefaceNoteState();
}

class _TeamPrefaceNoteState extends State<TeamPrefaceNote> {
  var _open = false;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final mobile = UiScale.mobileOf(context);
    final touch = UiScale.touchOf(context);
    final k = cssPx(context);
    final progress = widget.entries.any(
      (entry) =>
          !const {
            'briefing',
            'rules',
            'rules_updated',
            'role',
            'role_updated',
            'resource',
            'private_review',
            'continued',
          }.contains(entry.item.kind) ||
          entry.item.member.isNotEmpty,
    );
    final hasExpandableSections = widget.entries.any(
      (entry) => entry.item.content != null && entry.item.content!.isNotEmpty,
    );
    final triggerText = teamPrefaceTriggerText(widget.label);
    void toggle() => setState(() => _open = !_open);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      spacing: 6,
      children: [
        FocusTap(
          onTap: toggle,
          radius: TapSizes.radiusSm * k,
          unit: k,
          child: Semantics(
            container: true,
            button: true,
            expanded: _open,
            label: _open ? '收起$triggerText' : '展开$triggerText',
            excludeSemantics: true,
            child: TouchHitPad(
              enabled: touch,
              minHeight: 36,
              child: NoSelectTap(
                onTap: toggle,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 4,
                    children: [
                      TapIconView(TapIcon.bellRing, size: 11, color: c.brand),
                      Flexible(
                        child: Text(
                          triggerText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TapText.sans(10.8, height: 15.0, color: c.mutedFg),
                        ),
                      ),
                      TapIconView(_open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 11, color: c.mutedFg),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        if (_open)
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: mobile ? double.infinity : 560),
            child: SizedBox(
              width: double.infinity,
              child: TeamNoticeCard(
                label: triggerText,
                title: progress ? '团队通知' : '附带说明',
                source: widget.source,
                entries: widget.entries,
                text: widget.text,
                openText: !progress && !hasExpandableSections,
                markdown: widget.markdown,
                onReveal: widget.onReveal,
                onFile: widget.onFile,
                onMention: widget.onMention,
              ),
            ),
          ),
      ],
    );
  }
}

/// 「对话」裡 Tap-Code 送來的那一則（進展通知、看守、驗證結果、評價請求、休假，以及跟著它們的說明）：卡片在「团队动态」，
/// 這裡只寫一行小字「收到团队通知：2 条成员进展 14:05」，靠右放在提問的位置，下面照常接著統籌的回覆。點擊（或用
/// 鍵盤移到後按 Enter、空白鍵）換到「团队动态」並定位到那張卡片；觸控時至少 36 高。
class TeamNoticeLine extends StatelessWidget {
  const TeamNoticeLine({super.key, required this.label, required this.onTap, this.at});

  /// 通知的名稱（[leaderNoticeLineLabel]）；空字串時只寫「收到团队通知」。
  final String label;

  /// 送達的時間（毫秒）：今天只寫時刻，其他日子加上月/日；沒有時不寫。
  final int? at;

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final text = leaderNoticeLineText(label);
    final time = at == null ? null : format.clock(at!, clock.now().millisecondsSinceEpoch);
    final style = TapText.sans(10.8, height: 15.0, color: c.mutedFg);
    return Align(
      alignment: Alignment.centerRight,
      child: TeamTap(
        label: [text, ?time, '查看团队动态中的这条通知'].join('，'),
        radius: 6,
        minSize: UiScale.touchOf(context) ? 36 : null,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              TapIconView(TapIcon.bellRing, size: 11, color: c.brand),
              Flexible(
                child: Text(text, maxLines: 2, overflow: TextOverflow.ellipsis, style: style),
              ),
              if (time != null) Text(time, style: style.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
              TapIconView(TapIcon.chevronRight, size: 11, color: c.mutedFg),
            ],
          ),
        ),
      ),
    );
  }
}
