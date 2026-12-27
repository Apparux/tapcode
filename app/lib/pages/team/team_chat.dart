// 「团队动态」群聊樣式的畫面元件（排法在 logic/team_chat.dart，資料與操作由 team_lead.dart 給）。每一列一個元件，不放捲動：
// - [TeamChatGlanceBar]：最上方一行，幾項等你處理、幾項異常、幾人在執行，點一項就只看那一項；旁邊是 [TeamChatFilterButton]；
// - [TeamChatMessageView]：派工、回報、暫停與你的訊息；很長的先露出一兩行，點擊展開；
// - [TeamChatProcessView]：兩則訊息之間的執行紀錄與團隊通知，一行淡字、就地展開，只有一項時直接寫那一項；
// - [TeamChatSystemView]：置中一行的系統事項，點擊展開詳情；
// - [TeamChatWorkingView]：工作中的成員各一行，收著時高度固定，更新時不推動畫面；
// - [TeamChatIssueView]：還沒解除的異常，紅底的泡泡，直接在裡面處理；
// - [TeamChatWaitingView]：琥珀底的泡泡，裡面放現有的處理卡片；
// - [TeamChatEnter]：剛到的一列淡入。
// 展開狀態放在 [TeamChatFolds]：捲出畫面再回來不會收起，從別處跳來時也能先展開。
// 顏色的分工：成員色只用在頭像與名稱旁的圓點，不鋪底、不寫字；大面積的底色只有琥珀（等你決定）與危險色（失敗、受阻）。
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../logic/format.dart' show hourMinute;
import '../../logic/team.dart';
import '../../logic/team_chat.dart';
import '../../logic/team_pending.dart';
import '../../theme/theme.dart';
import '../../ui/context_menu.dart';
import '../../ui/controls.dart' show TapButton;
import '../../ui/form.dart' show cssPx;
import '../../ui/icon.dart';
import '../../ui/markdown.dart' show MarkdownView;
import '../../ui/member_avatar.dart';
import '../../ui/ui_scale.dart';
import '../session/conversation.dart' show ChatUserBubble;
import 'team_bubble.dart' show TeamClippedHint;
import 'team_member_avatar.dart' show teamSeatColor;
import 'team_tap.dart';

/// 群聊各列的展開狀態（鍵是 [TeamChatRow.key]）。沒有記下的照元件自己的預設。
class TeamChatFolds extends ChangeNotifier {
  final _open = <String, bool>{};

  /// 從別處跳來要看的那一項（執行紀錄裡的某一筆）；那一列畫出來後捲到它，用過就清掉。
  String? _part;

  bool? operator [](String key) => _open[key];

  void set(String key, bool open) {
    if (_open[key] == open) return;
    _open[key] = open;
    notifyListeners();
  }

  void reveal(String key, {String? part}) {
    _part = part;
    _open[key] = true;
    notifyListeners();
  }

  bool _takePart(String part) {
    if (_part != part) return false;
    _part = null;
    return true;
  }
}

/// 一列的展開與收起：給了 [folds] 時記在那裡，沒給時（單獨使用元件）記在自己身上。
mixin _Folding<T extends StatefulWidget> on State<T> {
  TeamChatFolds? get folds;
  String get foldKey;
  bool get openFirst => false;

  TeamChatFolds? _listened;
  bool? _own;
  bool? _drawn;

  bool get open => _drawn = folds?[foldKey] ?? _own ?? openFirst;

  void fold(bool value) {
    if (folds case final folds?) {
      folds.set(foldKey, value);
    } else {
      setState(() => _own = value);
    }
  }

  void _refold() {
    final drawn = _drawn;
    if (mounted && drawn != open) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _listened = folds?..addListener(_refold);
  }

  @override
  void didUpdateWidget(T old) {
    super.didUpdateWidget(old);
    if (identical(_listened, folds)) return;
    _listened?.removeListener(_refold);
    _listened = folds?..addListener(_refold);
  }

  @override
  void dispose() {
    _listened?.removeListener(_refold);
    super.dispose();
  }
}

/// 群聊裡的人：名稱、成員色、頭像與進入會話，照團隊摘要。
class TeamChatPeople {
  const TeamChatPeople({required this.summary, this.onOpenSession});

  final TeamSummary summary;

  /// 點頭像或名稱進入那位成員的會話；還沒啟動、已移出的成員不能點。
  final ValueChanged<String>? onOpenSession;

  Color colorOf(BuildContext context, String? sessionId) => teamSeatColor(context, sessionId ?? '', summary);

  bool _isLeader(String? sessionId) => memberOf(sessionId)?.isAnyLeadershipSeat ?? false;

  Widget avatarOf(BuildContext context, String? sessionId, double size) => MemberAvatar(
    agent: memberOf(sessionId)?.agent ?? '',
    size: size,
    isLeader: _isLeader(sessionId),
    color: colorOf(context, sessionId),
  );

  Widget dotOf(BuildContext context, String? sessionId, double size) =>
      MemberColorDot(size: size, isLeader: _isLeader(sessionId), color: colorOf(context, sessionId));

  TeamMember? memberOf(String? sessionId) => sessionId == null ? null : summary.memberBySession(sessionId);

  String nameOf(TeamChatParty party) =>
      party.you ? '你' : memberOf(party.sessionId)?.displayName ?? party.name ?? '已移出的成员';

  /// 名稱旁的說明：代理中的統籌、已經不在團隊裡的成員（名稱已經這樣寫時不重複）。
  String? tagOf(TeamChatParty party) {
    if (party.you) return null;
    final member = memberOf(party.sessionId);
    final tag = member == null
        ? '已移出'
        : member.isDeputyLeader
        ? '临时统筹'
        : null;
    return tag == null || nameOf(party).contains(tag) ? null : tag;
  }

  VoidCallback? openOf(String? sessionId) {
    final member = memberOf(sessionId);
    final open = onOpenSession;
    if (open == null || member == null || member.isStandby || member.sessionId.startsWith('pending:')) return null;
    return () => open(member.sessionId);
  }
}

/// 琥珀、危險色的淡底：跟成員色同一種線性混色。帶紫調的表面色用 oklch 混會偏向紫色，認不出是琥珀。
Color _tint(Color color, double share, Color base) => Color.lerp(base, color, share)!;

/// 執行紀錄與進行中那幾行的小頭像：再小就會退成圓點，看不出是哪一種 CLI。
double _smallAvatar(double k) => math.max(14, 15 * k);

/// 頭像與內容之間的距離；執行紀錄、進行中也照它對齊內容那一欄。
double _avatarGap(BuildContext context) => (UiScale.mobileOf(context) ? 8 : 10) * cssPx(context);

double _avatarSize(BuildContext context) => (UiScale.mobileOf(context) ? 28 : 32) * cssPx(context);

/// 收件人：成員色圓點加名稱，不鋪底色；「你」是人像圖示。
class TeamChatRecipient extends StatelessWidget {
  const TeamChatRecipient({super.key, required this.people, required this.party});

  final TeamChatPeople people;
  final TeamChatParty party;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = people.nameOf(party);
    return TeamTap(
      label: party.you ? '你' : '进入「$name」的会话',
      onTap: people.openOf(party.sessionId),
      radius: TapSizes.radiusXs * k,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * k,
        children: [
          if (party.you)
            TapIconView(TapIcon.user, size: 12 * k, color: c.mutedFg)
          else
            people.dotOf(context, party.sessionId, 7 * k),
          Flexible(
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TapText.sans(12.0, height: 18.0, weight: FontWeight.w500, color: c.fg2),
            ),
          ),
          if (people.tagOf(party) case final tag?) Text(tag, style: TapText.sans(11.0, height: 18.0, color: c.mutedFg)),
        ],
      ),
    );
  }
}

/// 訊息上方的一行：「統籌 → 前端主力 · T12 · 14:39」，後面可接標記，最右邊是操作選單。[from] 是 null（接著同一位
/// 發出的上一則）時只寫對象。
class _Header extends StatelessWidget {
  const _Header({required this.people, this.from, this.to, this.code, this.at, this.badge, this.menu = const []});

  final TeamChatPeople people;
  final TeamChatParty? from;
  final TeamChatParty? to;
  final String? code;
  final int? at;
  final Widget? badge;
  final List<MenuEntry> menu;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final muted = TapText.sans(11.0, height: 16.0, color: c.mutedFg);
    return SelectionContainer.disabled(
      child: Row(
        spacing: 6 * k,
        children: [
          Flexible(
            child: Wrap(
              spacing: 6 * k,
              runSpacing: 2 * k,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (from case final from?)
                  TeamTap(
                    label: from.you ? '你' : '进入「${people.nameOf(from)}」的会话',
                    onTap: people.openOf(from.sessionId),
                    radius: TapSizes.radiusXs * k,
                    child: Text(
                      people.nameOf(from),
                      style: TapText.sans(12.6, height: 18.0, weight: FontWeight.w600, color: c.fg),
                    ),
                  ),
                if (from case final from?)
                  if (people.tagOf(from) case final tag?) Text(tag, style: muted),
                if (to case final to?) ...[
                  TapIconView(TapIcon.arrowRight, size: 12 * k, color: c.mutedFg),
                  TeamChatRecipient(people: people, party: to),
                ],
                ?badge,
                if (code case final code? when code.isNotEmpty)
                  Text(
                    code,
                    style: TapText.mono(11.0, height: 16.0, weight: FontWeight.w600, color: c.fg2),
                  ),
                if (at case final at? when at > 0) Text(hourMinute(at), style: muted),
              ],
            ),
          ),
          if (menu.isNotEmpty) _MenuButton(menu),
        ],
      ),
    );
  }
}

/// 一則訊息的操作：「⋯」旁浮出選單。
class _MenuButton extends StatelessWidget {
  const _MenuButton(this.items);

  final List<MenuEntry> items;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return TeamTap(
      label: '更多操作',
      radius: TapSizes.radiusSm * k,
      onTap: () => _menuBelow(context, items),
      child: Padding(
        padding: EdgeInsets.all(2 * k),
        child: TapIconView(TapIcon.ellipsis, size: 14 * k, color: c.mutedFg),
      ),
    );
  }
}

void _menuBelow(BuildContext anchor, List<MenuEntry> items) {
  final k = cssPx(anchor);
  final rect = overlayRect(anchor);
  showContextMenu(anchor, x: rect.left, y: rect.bottom + 4 * k, flipY: rect.top - 4 * k, items: items);
}

/// 左邊頭像、右邊標頭與內容。[avatar] 是 false（接著同一位發出的上一則）時頭像的位置留空，內容對齊上一則。
class _Line extends StatelessWidget {
  const _Line({
    required this.people,
    required this.from,
    required this.header,
    required this.child,
    this.avatar = true,
    this.label,
  });

  final TeamChatPeople people;
  final TeamChatParty from;
  final bool avatar;
  final Widget? header;
  final Widget child;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final size = _avatarSize(context);
    final mobile = UiScale.mobileOf(context);
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: label,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: _avatarGap(context),
        children: [
          SizedBox(
            width: size,
            child: !avatar
                ? null
                : from.you
                ? Container(
                    height: size,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: TapTheme.colorsOf(context).muted,
                      borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                    ),
                    child: TapIconView(TapIcon.user, size: 16 * k, color: TapTheme.colorsOf(context).mutedFg),
                  )
                : TeamTap(
                    label: '进入会话',
                    onTap: people.openOf(from.sessionId),
                    radius: TapSizes.radiusSm * k,
                    child: people.avatarOf(context, from.sessionId, size),
                  ),
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, box) => Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 4 * k,
                children: [
                  ?header,
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: mobile ? box.maxWidth : math.min(box.maxWidth, 620 * k)),
                    child: child,
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 泡泡：左上角收小，指向頭像。
class _Bubble extends StatelessWidget {
  const _Bubble({required this.color, required this.child, this.border, this.wide = false});

  final Color color;
  final Color? border;
  final Widget child;

  /// 佔滿可用的寬度（裡面有輸入框、命令這類需要寬度的內容）。
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final radius = Radius.circular(TapSizes.radiusLg * k);
    return Container(
      width: wide ? double.infinity : null,
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 9 * k),
      decoration: BoxDecoration(
        color: color,
        border: border == null ? null : Border.all(color: border!, width: k),
        borderRadius: BorderRadius.only(
          topLeft: Radius.circular(math.min(4 * k, TapSizes.radiusLg * k)),
          topRight: radius,
          bottomLeft: radius,
          bottomRight: radius,
        ),
      ),
      child: child,
    );
  }
}

/// 展開後的文字按鈕：「查看完整日志」「查看过程」「@ 追问」。
class _TextAction extends StatelessWidget {
  const _TextAction({required this.label, required this.onTap, this.icon});

  final String label;
  final TapIcon? icon;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return TeamTap(
      label: label,
      onTap: onTap,
      radius: TapSizes.radiusXs * k,
      minSize: UiScale.touchOf(context) ? 32 : null,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 3 * k,
        children: [
          Text(
            label,
            style: TapText.sans(11.2, height: 16.0, weight: FontWeight.w500, color: c.fg2),
          ),
          if (icon case final icon?) TapIconView(icon, size: 11 * k, color: c.mutedFg),
        ],
      ),
    );
  }
}

/// 一則訊息。操作沒有給的就不畫。
class TeamChatMessageView extends StatefulWidget {
  const TeamChatMessageView({
    super.key,
    required this.row,
    required this.people,
    this.folds,
    this.meta = const [],
    this.menu = const [],
    this.onOpenProcess,
    this.onMention,
    this.below,
  });

  final TeamChatMessageRow row;
  final TeamChatPeople people;
  final TeamChatFolds? folds;

  /// 泡泡下方的一行小字：用時、改動檔案數、上下文。
  final List<String> meta;

  /// 「⋯」裡另外的操作（停止、不再处理…）；「查看过程」「@ 追问」「进入会话」由這個元件放在前面。
  final List<MenuEntry> menu;
  final VoidCallback? onOpenProcess;
  final VoidCallback? onMention;

  /// 接在泡泡裡最下面的處理區（暫停任務的重試與轉派）。
  final Widget? below;

  @override
  State<TeamChatMessageView> createState() => _TeamChatMessageViewState();
}

class _TeamChatMessageViewState extends State<TeamChatMessageView> with _Folding<TeamChatMessageView> {
  @override
  TeamChatFolds? get folds => widget.folds;
  @override
  String get foldKey => widget.row.key;

  /// 收著時露出的行數。
  static const _peekLines = 2;

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final people = widget.people;
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final from = people.nameOf(row.from);
    final to = people.nameOf(row.to);
    final body = row.kind == TeamChatMessageKind.dispatch ? (row.taskTitle ?? row.event.text) : row.event.text;
    final label = '$from对$to说：$body';

    if (row.kind == TeamChatMessageKind.user) {
      return Semantics(
        container: true,
        explicitChildNodes: true,
        label: label,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4 * k,
          children: [
            ChatUserBubble(id: 'team:${row.event.seq}', text: row.event.text, at: row.at),
            SelectionContainer.disabled(
              child: Row(
                mainAxisAlignment: MainAxisAlignment.end,
                spacing: 5 * k,
                children: [
                  Text('发给', style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
                  TeamChatRecipient(people: people, party: row.to),
                ],
              ),
            ),
          ],
        ),
      );
    }

    final blocked = row.kind == TeamChatMessageKind.blocked;
    final dispatch = row.kind == TeamChatMessageKind.dispatch;
    final member = dispatch ? row.to.sessionId : row.from.sessionId;
    final menu = <MenuEntry>[
      if (widget.onOpenProcess case final open?) MenuEntry(id: 'process', label: '查看过程', run: open),
      if (widget.onMention case final mention?) MenuEntry(id: 'mention', label: '@ 追问', run: mention),
      if (people.openOf(member) case final open?) MenuEntry(id: 'open', label: '进入会话', run: open),
      ...widget.menu,
    ];
    final footer = [
      // 合併的那幾則沒有標頭：任務編號寫在這裡，不然分不出是哪一項。
      if (row.merged && !dispatch) ?row.taskCode,
      ...widget.meta,
      ?row.files,
    ];
    return _Line(
      people: people,
      from: row.from,
      avatar: !row.merged && !row.sameSender,
      label: label,
      header: row.merged
          ? null
          : _Header(
              people: people,
              from: row.sameSender ? null : row.from,
              to: row.to,
              // 派工的編號寫在每一件的泡泡裡：連續幾件併在同一個標頭下，標頭寫了只會是第一件的。
              code: dispatch ? null : row.taskCode,
              at: row.at,
              badge: blocked ? _Badge(label: '任务已暂停', color: c.destructive) : null,
              menu: menu,
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 3 * k,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4 * k,
            children: [
              Flexible(
                child: LayoutBuilder(
                  builder: (context, box) => _bubble(context, c, k, box.maxWidth, blocked: blocked, dispatch: dispatch),
                ),
              ),
              if (row.merged && menu.isNotEmpty) _MenuButton(menu),
            ],
          ),
          if (footer.isNotEmpty)
            SelectionContainer.disabled(
              child: Text(footer.join(' · '), style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
            ),
        ],
      ),
    );
  }

  /// 派工只有細框、回報是中性底色：兩者都不用成員色，回報看起來比派工重。很長的先露出一兩行，點泡泡展開；
  /// 已結束的任務，派工只露出標題。展開後只有右上角的箭頭能收起，裡面的字可以選取。
  Widget _bubble(
    BuildContext context,
    TapColors c,
    double k,
    double maxWidth, {
    required bool blocked,
    required bool dispatch,
  }) {
    final row = widget.row;
    final full = (dispatch ? row.event.taskPrompt : row.event.text)?.trim() ?? '';
    final style = dispatch
        ? TapText.sans(12.2, height: 18.0, color: c.fg2)
        : TapText.sans(13.0, height: 19.5, color: c.fg);
    final lines = !dispatch ? _peekLines : (row.settled ? 0 : 1);
    final peek = teamChatPeek(full, lines);
    final painter = TextPainter(
      text: TextSpan(text: peek.text, style: DefaultTextStyle.of(context).style.merge(style)),
      maxLines: math.max(1, lines),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
      // 扣掉泡泡左右的內距與箭頭的位置。
    )..layout(maxWidth: math.max(40 * k, maxWidth - 42 * k));
    final long = painter.didExceedMaxLines || peek.more || full.length > 600;
    painter.dispose();
    final open = this.open;
    void toggle() => fold(!open);
    final body = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 3 * k,
      children: [
        if (dispatch) _title(c),
        if (full.isNotEmpty)
          if (long && !open) ...[
            if (lines > 0) Text(peek.text, maxLines: lines, overflow: TextOverflow.ellipsis, style: style),
          ] else
            MarkdownView(
              full,
              fontSize: dispatch ? 12.2 : 13.0,
              lineHeight: 1.5,
              compact: true,
              live: false,
              color: dispatch ? c.fg2 : c.fg,
              codeBlockTools: true,
              shrinkWrap: true,
            ),
        if (row.event.clipped ||
            row.event.payload['truncated'] == true ||
            (dispatch && (open || !long) && row.event.payload['promptTruncated'] == true))
          TeamClippedHint(onOpen: widget.people.openOf(dispatch ? row.to.sessionId : row.from.sessionId)),
        ?widget.below,
      ],
    );
    final bubble = _Bubble(
      color: blocked ? _tint(c.destructive, 0.08, c.surface) : (dispatch ? c.sessionBg : c.muted),
      border: blocked ? _tint(c.destructive, 0.3, c.border) : (dispatch ? c.border : null),
      child: !long
          ? body
          : Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6 * k,
              children: [
                Flexible(child: body),
                open
                    ? TeamTap(
                        label: '收起全文',
                        onTap: toggle,
                        radius: TapSizes.radiusXs * k,
                        child: _chevron(c, k, open: true),
                      )
                    : _chevron(c, k, open: false),
              ],
            ),
    );
    if (!long || open) return bubble;
    return TeamTap(label: '展开全文', onTap: toggle, radius: TapSizes.radiusLg * k, child: bubble);
  }

  Widget _chevron(TapColors c, double k, {required bool open}) => Padding(
    padding: EdgeInsets.only(top: 3 * k),
    child: TapIconView(open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 12 * k, color: c.mutedFg),
  );

  /// 派工的第一行：編號與標題。
  Widget _title(TapColors c) => Text.rich(
    TextSpan(
      children: [
        if (widget.row.taskCode case final code? when code.isNotEmpty)
          TextSpan(
            text: '$code  ',
            style: TapText.mono(12.0, height: 19.5, weight: FontWeight.w600, color: c.fg2),
          ),
        TextSpan(text: widget.row.taskTitle ?? widget.row.event.text),
      ],
      style: TapText.sans(13.0, height: 19.5, weight: FontWeight.w600, color: c.fg),
    ),
  );
}

/// 標頭上的狀態標記（「等你批准」「任务已暂停」）：跟概況列同一種寫法，狀態色只用在圓點與淡底，字用一般文字色。
/// 琥珀色的字放在琥珀淡底上，淺色模式的對比只有 2.1:1。
class _Badge extends StatelessWidget {
  const _Badge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 6 * k, vertical: 1 * k),
      decoration: BoxDecoration(
        color: _tint(color, 0.18, c.surface),
        borderRadius: BorderRadius.circular(TapSizes.radiusXs * k),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4 * k,
        children: [
          Container(
            width: 6 * k,
            height: 6 * k,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          Text(
            label,
            style: TapText.sans(11.0, height: 16.0, weight: FontWeight.w600, color: c.fg),
          ),
        ],
      ),
    );
  }
}

/// 執行紀錄：一行淡字「7 项执行记录 · 前端主力、后端成员」，對齊訊息的內容，點擊就地展開；只有一項時直接寫成員與那一項。
class TeamChatProcessView extends StatefulWidget {
  const TeamChatProcessView({
    super.key,
    required this.row,
    required this.people,
    this.folds,
    this.noticeOf,
    this.initialOpen = false,
  });

  final TeamChatProcessRow row;
  final TeamChatPeople people;
  final TeamChatFolds? folds;

  /// 團隊通知的內容（條目與原文）。
  final Widget Function(BuildContext context, TeamChatNotice notice)? noticeOf;
  final bool initialOpen;

  @override
  State<TeamChatProcessView> createState() => _TeamChatProcessViewState();
}

class _TeamChatProcessViewState extends State<TeamChatProcessView> with _Folding<TeamChatProcessView> {
  @override
  TeamChatFolds? get folds => widget.folds;
  @override
  String get foldKey => widget.row.key;
  @override
  bool get openFirst => widget.initialOpen;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final open = this.open;
    final row = widget.row;
    final people = widget.people;
    final names = [for (final id in row.sessionIds) people.nameOf((you: false, sessionId: id, name: null))].join('、');
    final single = row.steps.length == 1 && row.notices.isEmpty ? row.steps.single : null;
    final onlyNotice = row.steps.isEmpty && row.notices.length == 1 ? row.notices.single : null;
    final what = single != null
        ? (single.event.isReply || single.event.isConclusion
              ? teamChatPeek(single.event.text, 1).text
              : teamWorkLogText(single.event).split('\n').first)
        : onlyNotice != null
        ? ['团队通知', if (onlyNotice.label.isNotEmpty) onlyNotice.label].join(' · ')
        : [
            if (row.steps.isNotEmpty) '${row.steps.length} 项执行记录',
            if (row.notices.isNotEmpty) '${row.notices.length} 条团队通知',
          ].join(' · ');
    final radius = TapSizes.radiusSm * k;
    final muted = TapText.sans(11.4, height: 17.0, color: c.mutedFg);
    return Padding(
      padding: EdgeInsets.only(left: _avatarSize(context) + _avatarGap(context)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4 * k,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: TeamTap(
              label: [what, if (names.isNotEmpty) names, open ? '收起' : '展开'].join('，'),
              onTap: () => fold(!open),
              radius: radius,
              minSize: UiScale.touchOf(context) ? 32 : null,
              child: Padding(
                padding: EdgeInsets.symmetric(vertical: 2 * k),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 5 * k,
                  children: [
                    if (single != null) ...[
                      people.dotOf(context, single.sessionId, 7 * k),
                      ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: 110 * k),
                        child: Text(
                          names,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: muted.copyWith(fontWeight: FontWeight.w500, color: c.fg2),
                        ),
                      ),
                    ],
                    if (onlyNotice?.issue ?? false)
                      TapIconView(TapIcon.circleAlert, size: 12 * k, color: c.destructive),
                    Flexible(
                      child: Text(
                        single == null && names.isNotEmpty ? '$what · $names' : what,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: muted,
                      ),
                    ),
                    if (onlyNotice != null) Text(hourMinute(onlyNotice.at), style: muted),
                    TapIconView(open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 11 * k, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
          if (open)
            if (onlyNotice != null)
              ?widget.noticeOf?.call(context, onlyNotice)
            else
              Container(
                decoration: BoxDecoration(
                  color: c.panelBg,
                  border: Border.all(color: c.border, width: k),
                  borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
                ),
                child: _OverflowScroll(
                  maxHeight: (mobile ? 260 : 320) * k,
                  fade: c.panelBg,
                  padding: EdgeInsets.fromLTRB(12 * k, 6 * k, 12 * k, 6 * k),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 4 * k,
                    children: _entries(context, c, k),
                  ),
                ),
              ),
        ],
      ),
    );
  }

  /// 紀錄與通知照時間排在一起。
  List<Widget> _entries(BuildContext context, TapColors c, double k) {
    final row = widget.row;
    final entries = <({int at, String part, Widget child})>[
      for (final step in row.steps)
        (at: step.event.createdAt, part: 'step:${step.event.seq}', child: _step(context, c, k, step)),
      for (final notice in row.notices)
        if (widget.noticeOf?.call(context, notice) case final child?)
          (at: notice.at, part: 'notice:${notice.key}', child: child),
    ];
    final order = [for (final (index, entry) in entries.indexed) (index, entry)]
      ..sort((a, b) => a.$2.at != b.$2.at ? a.$2.at.compareTo(b.$2.at) : a.$1.compareTo(b.$1));
    return [
      for (final (_, entry) in order)
        Builder(
          key: ValueKey(entry.part),
          builder: (inner) {
            // 從別處跳來要看的就是這一項：這個框自己會捲，展開之後捲到它。
            if (widget.folds?._takePart(entry.part) ?? false) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (inner.mounted) unawaited(Scrollable.of(inner).position.ensureVisible(inner.findRenderObject()!));
              });
            }
            return entry.child;
          },
        ),
    ];
  }

  Widget _step(BuildContext context, TapColors c, double k, TeamChatStep step) {
    final people = widget.people;
    final reply = step.event.isReply || step.event.isConclusion;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 1 * k,
      children: [
        SelectionContainer.disabled(
          child: Row(
            spacing: 6 * k,
            children: [
              people.avatarOf(context, step.sessionId, _smallAvatar(k)),
              Flexible(
                child: Text(
                  people.nameOf((you: false, sessionId: step.sessionId, name: null)),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TapText.sans(11.4, height: 15.0, weight: FontWeight.w600, color: c.fg),
                ),
              ),
              if (step.card?.taskCode case final code?)
                Text(
                  code,
                  style: TapText.mono(10.6, height: 15.0, weight: FontWeight.w600, color: c.fg2),
                ),
              Text(hourMinute(step.event.createdAt), style: TapText.sans(10.8, height: 15.0, color: c.mutedFg)),
            ],
          ),
        ),
        Padding(
          padding: EdgeInsets.only(left: 21 * k),
          child: reply
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 3 * k,
                  children: [
                    MarkdownView(
                      step.event.text,
                      fontSize: 12.4,
                      lineHeight: 1.4,
                      compact: true,
                      live: false,
                      color: c.fg,
                      codeBlockTools: true,
                    ),
                    if (teamFilesLabel(step.event) case final files?)
                      Text(files, style: TapText.sans(11.0, height: 15.0, color: c.mutedFg)),
                    if (step.event.clipped || step.event.payload['truncated'] == true)
                      TeamClippedHint(onOpen: people.openOf(step.sessionId)),
                  ],
                )
              : Text(teamWorkLogText(step.event), style: TapText.sans(12.0, height: 17.0, color: c.fg2)),
        ),
      ],
    );
  }
}

/// 有最高高度的內容：放不下時一直顯示捲軸，底部漸隱，看得出下面還有（標題寫的項數才對得上看到的）。
class _OverflowScroll extends StatefulWidget {
  const _OverflowScroll({required this.maxHeight, required this.fade, required this.padding, required this.child});

  final double maxHeight;
  final Color fade;
  final EdgeInsets padding;
  final Widget child;

  @override
  State<_OverflowScroll> createState() => _OverflowScrollState();
}

class _OverflowScrollState extends State<_OverflowScroll> {
  final _scroll = ScrollController();
  var _more = false;

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  bool _update(ScrollMetrics metrics) {
    final more = metrics.extentAfter > 1;
    if (more != _more && mounted) setState(() => _more = more);
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: Stack(
        children: [
          NotificationListener<ScrollMetricsNotification>(
            onNotification: (note) => _update(note.metrics),
            child: NotificationListener<ScrollUpdateNotification>(
              onNotification: (note) => _update(note.metrics),
              child: RawScrollbar(
                controller: _scroll,
                thumbVisibility: true,
                thickness: 3 * k,
                radius: Radius.circular(2 * k),
                crossAxisMargin: 2 * k,
                thumbColor: c.borderStrong,
                child: SingleChildScrollView(controller: _scroll, padding: widget.padding, child: widget.child),
              ),
            ),
          ),
          if (_more)
            Positioned(
              left: 0,
              right: 8 * k,
              bottom: 0,
              height: 28 * k,
              child: IgnorePointer(
                child: DecoratedBox(
                  key: const ValueKey('team-chat-more'),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [widget.fade.withValues(alpha: 0), widget.fade],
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

/// 系統事項的圖示、文字與顏色由使用的頁面照事件給（驗證、批次、休假、看守…各有自己的資料）。
typedef TeamChatSystemLine = ({TapIcon icon, String text, bool danger});

/// 驗證結果寫項目名稱、結果與用時；失敗時寫出是哪一項。其他事項照事件的字。
TeamChatSystemLine teamChatSystemLine(TeamEvent event) {
  if (event.kind == 'verify') {
    final job = event.verifyJob;
    final took = job.active || job.durationMs <= 0 ? '' : ' · 用时 ${verifyDurationText(job.durationMs)}';
    return (
      icon: switch (job.status) {
        'failed' => TapIcon.circleX,
        'passed' => TapIcon.circleCheck,
        _ => TapIcon.circleDashed,
      },
      text: job.failed ? '验证失败：${job.name}$took' : '验证「${job.name}」${verifyStatusLabel(job.status)}$took',
      danger: job.failed,
    );
  }
  return (
    icon: switch (event.kind) {
      'batch_update' => TapIcon.gitMerge,
      'team_watchdog' => TapIcon.triangleAlert,
      'recovery' => TapIcon.rotateCw,
      'task_cancelled' => TapIcon.circleX,
      _ => TapIcon.info,
    },
    text: teamWorkLogText(event).split('\n').first,
    danger: event.kind == 'team_watchdog' && !event.watchdogResolved,
  );
}

/// 置中一行的系統事項；有 [detail] 時可以點開，內容是現有的卡片。
class TeamChatSystemView extends StatefulWidget {
  const TeamChatSystemView({super.key, required this.row, this.folds, this.detail, this.initialOpen = false});

  final TeamChatSystemRow row;
  final TeamChatFolds? folds;
  final WidgetBuilder? detail;
  final bool initialOpen;

  @override
  State<TeamChatSystemView> createState() => _TeamChatSystemViewState();
}

class _TeamChatSystemViewState extends State<TeamChatSystemView> with _Folding<TeamChatSystemView> {
  @override
  TeamChatFolds? get folds => widget.folds;
  @override
  String get foldKey => widget.row.key;
  @override
  bool get openFirst => widget.initialOpen;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final open = this.open;
    final line = teamChatSystemLine(widget.row.event);
    final detail = widget.detail;
    final color = line.danger ? c.destructive : c.mutedFg;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6 * k,
      children: [
        Center(
          child: TeamTap(
            label: detail == null ? line.text : '${line.text}，${open ? '收起' : '展开'}详情',
            onTap: detail == null ? null : () => fold(!open),
            radius: TapSizes.radiusPill,
            minSize: UiScale.touchOf(context) ? 32 : null,
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 9 * k, vertical: 2.5 * k),
              decoration: line.danger
                  ? BoxDecoration(
                      color: _tint(c.destructive, 0.1, c.surface),
                      borderRadius: BorderRadius.circular(TapSizes.radiusPill),
                    )
                  : null,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 5 * k,
                children: [
                  TapIconView(line.icon, size: 12 * k, color: color),
                  Flexible(
                    child: Text(
                      line.text,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TapText.sans(
                        11.4,
                        height: 16.0,
                        weight: line.danger ? FontWeight.w600 : FontWeight.w400,
                        // 紅字放在紅色淡底上，淺色模式不足 4.5:1：狀態色只留在圖示與淡底。
                        color: line.danger ? c.fg : c.mutedFg,
                      ),
                    ),
                  ),
                  Text(hourMinute(widget.row.at), style: TapText.sans(11.0, height: 16.0, color: c.mutedFg)),
                  if (detail != null)
                    TapIconView(open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 11 * k, color: c.mutedFg),
                ],
              ),
            ),
          ),
        ),
        if (open && detail != null) detail(context),
      ],
    );
  }
}

/// 驗證展開後的內容：結束碼、要求者與日誌的最後幾行（後端存的摘要），以及到「验证」分頁看完整日誌。
class TeamChatVerifyDetail extends StatelessWidget {
  const TeamChatVerifyDetail({super.key, required this.job, required this.summary, required this.onOpen});

  final TeamVerifyJob job;
  final TeamSummary summary;
  final ValueChanged<String> onOpen;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final facts = [
      if (job.exitCode case final code? when job.failed) '退出码 $code',
      '要求者：${verifyRequestersText(job, summary)}',
    ];
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 9 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: job.failed ? _tint(c.destructive, 0.3, c.border) : c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 6 * k,
        children: [
          Row(
            spacing: 10 * k,
            children: [
              Expanded(
                child: Text(facts.join(' · '), style: TapText.sans(11.4, height: 16.0, color: c.mutedFg)),
              ),
              _TextAction(label: '查看完整日志', icon: TapIcon.chevronRight, onTap: () => onOpen(job.jobId)),
            ],
          ),
          if (job.tail.trim().isNotEmpty)
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: 160 * k),
              child: SingleChildScrollView(
                reverse: true,
                child: Text(job.tail.trim(), style: TapText.mono(11.2, height: 16.5, color: c.fg2)),
              ),
            ),
        ],
      ),
    );
  }
}

/// 系統事項展開後的全文。
class TeamChatSystemText extends StatelessWidget {
  const TeamChatSystemText({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 12 * k, vertical: 9 * k),
      decoration: BoxDecoration(
        color: c.panelBg,
        border: Border.all(color: c.border, width: k),
        borderRadius: BorderRadius.circular(TapSizes.radiusMd * k),
      ),
      child: Text(text, style: TapText.sans(12.0, height: 18.0, color: c.fg2)),
    );
  }
}

/// 日期分隔。
class TeamChatDayView extends StatelessWidget {
  const TeamChatDayView({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final line = Expanded(
      child: Container(height: k, color: c.border),
    );
    return SelectionContainer.disabled(
      child: Semantics(
        header: true,
        child: Row(
          spacing: 10 * k,
          children: [
            line,
            Text(
              label,
              style: TapText.sans(11.2, height: 16.0, weight: FontWeight.w500, color: c.mutedFg),
            ),
            line,
          ],
        ),
      ),
    );
  }
}

/// 日期分隔的文字：今天、昨天，其他寫月日，不是今年的加年份。
String teamChatDayLabel(int at, {required int now}) {
  final date = DateTime.fromMillisecondsSinceEpoch(at);
  final today = DateTime.fromMillisecondsSinceEpoch(now);
  bool same(DateTime other) => date.year == other.year && date.month == other.month && date.day == other.day;
  if (same(today)) return '今天';
  if (same(DateTime(today.year, today.month, today.day - 1))) return '昨天';
  return date.year == today.year ? '${date.month}月${date.day}日' : '${date.year}年${date.month}月${date.day}日';
}

/// 工作中的成員一行：任務名稱是主角，編號與目前的命令用淡字（手機上不寫命令，名稱與編號另起一行）。收著時高度固定，
/// 命令換了、時間更新都不推動畫面；點擊展開完整命令、最新進度與操作。
class TeamChatWorkingView extends StatefulWidget {
  const TeamChatWorkingView({
    super.key,
    required this.row,
    required this.people,
    required this.elapsed,
    this.folds,
    this.status,
    this.onOpenProcess,
    this.onMention,
    this.onStop,
    this.onCancel,
  });

  final TeamChatWorkingRow row;
  final TeamChatPeople people;

  /// 已進行的時間（「12 分」）。
  final String elapsed;
  final TeamChatFolds? folds;

  /// 展開後的上下文與額度圖示（點了看詳情）。
  final Widget? status;
  final VoidCallback? onOpenProcess;
  final VoidCallback? onMention;
  final VoidCallback? onStop;
  final VoidCallback? onCancel;

  @override
  State<TeamChatWorkingView> createState() => _TeamChatWorkingViewState();
}

class _TeamChatWorkingViewState extends State<TeamChatWorkingView> with _Folding<TeamChatWorkingView> {
  @override
  TeamChatFolds? get folds => widget.folds;
  @override
  String get foldKey => widget.row.key;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final mobile = UiScale.mobileOf(context);
    final open = this.open;
    final row = widget.row;
    final member = row.member;
    final people = widget.people;
    final command = member.activity?.text.trim() ?? '';
    final progress = row.card.task?.latestProgress?.text.trim() ?? '';
    final code = row.card.taskCode;
    // 你直接發的訊息沒有任務名稱：寫那則訊息的第一行。
    final title = switch (row.card.taskTitle?.trim()) {
      final text? when text.isNotEmpty => text,
      _ => switch (teamChatPeek(row.card.anchor?.text ?? '', 1).text) {
        '' => '正在处理',
        final text => text,
      },
    };
    final size = _avatarSize(context);
    final small = _smallAvatar(k) + 5 * k;
    final gap = _avatarGap(context);
    final muted = TapText.sans(11.0, height: 17.0, color: c.mutedFg);
    final strong = TapText.sans(12.2, height: 17.0, weight: FontWeight.w600, color: c.fg);
    final faint = TapText.mono(11.0, height: 17.0, color: c.mutedFg);
    final line = Row(
      spacing: 6 * k,
      children: [
        if (mobile)
          Expanded(
            child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: strong),
          )
        else
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              spacing: 6 * k,
              children: [
                ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: 120 * k),
                  child: Text(
                    member.displayName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(12.2, height: 17.0, color: c.fg2),
                  ),
                ),
                // 併成一段：放不下時先省略最後面的命令，再省略編號，任務名稱留到最後。
                Expanded(
                  child: Text.rich(
                    TextSpan(
                      children: [
                        TextSpan(text: title, style: strong),
                        if (code != null) TextSpan(text: '  $code', style: faint),
                        if (command.isNotEmpty) TextSpan(text: '   ${command.split('\n').first}', style: faint),
                      ],
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        Text(widget.elapsed, style: muted),
        TapIconView(open ? TapIcon.chevronUp : TapIcon.chevronDown, size: 12 * k, color: c.mutedFg),
      ],
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TeamTap(
            label:
                '${member.displayName}正在执行：${code == null ? '' : '$code '}$title，已进行 ${widget.elapsed}，'
                '${open ? '收起' : '展开'}',
            onTap: () => fold(!open),
            radius: TapSizes.radiusSm * k,
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: 3 * k),
              child: Row(
                crossAxisAlignment: mobile ? CrossAxisAlignment.start : CrossAxisAlignment.center,
                spacing: gap,
                children: [
                  SizedBox(
                    width: size,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        people.avatarOf(context, member.sessionId, small),
                        // 綠點是工作中的狀態，疊在頭像右下角。
                        Positioned(
                          right: (size - small) / 2 - 2 * k,
                          bottom: 0,
                          child: Container(
                            width: 6 * k,
                            height: 6 * k,
                            decoration: BoxDecoration(color: c.success, shape: BoxShape.circle),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Expanded(
                    child: mobile
                        ? Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              line,
                              Text(
                                [member.displayName, ?code].join(' · '),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: muted,
                              ),
                            ],
                          )
                        : line,
                  ),
                ],
              ),
            ),
          ),
          if (open)
            Padding(
              padding: EdgeInsets.fromLTRB(size + gap, 3 * k, 0, 4 * k),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 5 * k,
                children: [
                  if (progress.isNotEmpty)
                    Text('最新进度：$progress', style: TapText.sans(12.0, height: 18.0, color: c.fg2)),
                  if (command.isNotEmpty)
                    Container(
                      constraints: BoxConstraints(maxHeight: 160 * k),
                      padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 5 * k),
                      decoration: BoxDecoration(
                        color: c.muted,
                        borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                      ),
                      child: SingleChildScrollView(
                        child: Text(command, style: TapText.mono(11.4, height: 17.0, color: c.fg)),
                      ),
                    ),
                  if (member.activity?.truncated ?? false) TeamClippedHint(onOpen: people.openOf(member.sessionId)),
                  Wrap(
                    spacing: 12 * k,
                    runSpacing: 2 * k,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ?widget.status,
                      if (widget.onOpenProcess case final open?) _TextAction(label: '查看过程', onTap: open),
                      if (people.openOf(member.sessionId) case final open?) _TextAction(label: '进入会话', onTap: open),
                      if (widget.onMention case final mention?) _TextAction(label: '@ 追问', onTap: mention),
                      if (widget.onStop case final stop?) _TextAction(label: '停止', onTap: stop),
                      if (widget.onCancel case final cancel?) _TextAction(label: '不再处理', onTap: cancel),
                    ],
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 暫停任務的處理：重試、轉派、不再处理（放在暫停那一則的泡泡裡，或恢復紀錄展開後）。
class TeamChatRecovery extends StatelessWidget {
  const TeamChatRecovery({
    super.key,
    required this.taskId,
    required this.taskAction,
    required this.onRetry,
    required this.onReassign,
    this.onCancel,
  });

  final String taskId;

  /// 這項任務正在處理的動作（`retry`、`reassign`、`cancel`）：那一顆轉圈，其他的按不下。
  final String? taskAction;
  final ValueChanged<String> onRetry;
  final void Function(BuildContext anchor, String taskId) onReassign;

  /// 後端沒有取消接口時是 null，不放「不再处理」。
  final ValueChanged<String>? onCancel;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    final acting = taskAction != null;
    return Padding(
      padding: EdgeInsets.only(top: 4 * k),
      child: Wrap(
        spacing: 8 * k,
        runSpacing: 6 * k,
        children: [
          TapButton(
            label: '重试此任务',
            small: true,
            primary: true,
            busy: taskAction == 'retry',
            onPressed: acting ? null : () => onRetry(taskId),
          ),
          Builder(
            builder: (anchor) => TapButton(
              label: '转派给其他成员',
              small: true,
              busy: taskAction == 'reassign',
              onPressed: acting ? null : () => onReassign(anchor, taskId),
            ),
          ),
          if (onCancel case final cancel?)
            TapButton(
              label: '不再处理',
              small: true,
              busy: taskAction == 'cancel',
              onPressed: acting ? null : () => cancel(taskId),
            ),
        ],
      ),
    );
  }
}

/// 還沒解除的異常：紅底的泡泡，第一行是任務名稱，[child] 是說明與操作（看守的重新發送、提醒、轉派，或額度用完時的轉派）。
class TeamChatIssueView extends StatelessWidget {
  const TeamChatIssueView({
    super.key,
    required this.row,
    required this.people,
    required this.child,
    this.onOpenProcess,
    this.onMention,
  });

  final TeamChatIssueRow row;
  final TeamChatPeople people;
  final Widget child;
  final VoidCallback? onOpenProcess;
  final VoidCallback? onMention;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final from = (you: false, sessionId: row.sessionId, name: null);
    final badge = switch (row.item?.kind) {
      null => '额度已用完',
      TeamPendingKind.pausedTask => '任务已暂停',
      TeamPendingKind.leaderUnavailable => '无法接收通知',
      _ => '看守异常',
    };
    final title = row.taskTitle?.trim() ?? '';
    return _Line(
      people: people,
      from: from,
      label: '${people.nameOf(from)}，$badge：${title.isEmpty ? row.item?.summary ?? '' : title}',
      header: _Header(
        people: people,
        from: from,
        code: row.taskCode,
        at: row.at,
        badge: _Badge(label: badge, color: c.destructive),
        menu: [
          if (onOpenProcess case final open?) MenuEntry(id: 'process', label: '查看过程', run: open),
          if (onMention case final mention?) MenuEntry(id: 'mention', label: '@ 追问', run: mention),
          if (people.openOf(row.sessionId) case final open?) MenuEntry(id: 'open', label: '进入会话', run: open),
        ],
      ),
      child: _Bubble(
        color: _tint(c.destructive, 0.08, c.surface),
        border: _tint(c.destructive, 0.3, c.border),
        wide: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 4 * k,
          children: [
            if (title.isNotEmpty)
              Text(
                title,
                style: TapText.sans(13.0, height: 19.5, weight: FontWeight.w600, color: c.fg),
              ),
            child,
          ],
        ),
      ),
    );
  }
}

/// 額度用完、手上還有任務：寫明狀況，可以轉派給其他成員。
class TeamChatQuotaBody extends StatelessWidget {
  const TeamChatQuotaBody({super.key, required this.taskAction, required this.onReassign});

  final String? taskAction;
  final void Function(BuildContext anchor)? onReassign;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 6 * k,
      children: [
        Text('该成员的额度已用完，这项任务尚未完成。可以等待额度恢复，或转派给其他成员。', style: TapText.sans(12.0, height: 18.0, color: c.fg2)),
        if (onReassign case final reassign?)
          Builder(
            builder: (anchor) => TapButton(
              label: '转派给其他成员',
              small: true,
              busy: taskAction == 'reassign',
              onPressed: taskAction != null ? null : () => reassign(anchor),
            ),
          ),
      ],
    );
  }
}

/// 等你處理的一項（審批、提問、啟動時的信任確認、終端裡的選單）：琥珀底的泡泡，[child] 是現有的處理卡片，直接在這裡處理。
/// 同時有好幾項時只展開最早的一項，其餘（[initialOpen] 是 false）先露出一行，不把剛發生的事擠出畫面。
class TeamChatWaitingView extends StatefulWidget {
  const TeamChatWaitingView({
    super.key,
    required this.row,
    required this.people,
    required this.child,
    this.folds,
    this.initialOpen = true,
  });

  final TeamChatWaitingRow row;
  final TeamChatPeople people;
  final Widget child;
  final TeamChatFolds? folds;
  final bool initialOpen;

  @override
  State<TeamChatWaitingView> createState() => _TeamChatWaitingViewState();
}

class _TeamChatWaitingViewState extends State<TeamChatWaitingView> with _Folding<TeamChatWaitingView> {
  /// 前一項剛處理完、輪到這一項展開：隔一下才展開，連點時不會按到下一項的「允许」。
  Timer? _settle;

  @override
  TeamChatFolds? get folds => widget.folds;
  @override
  String get foldKey => widget.row.key;
  @override
  bool get openFirst => widget.initialOpen && _settle == null;

  @override
  void didUpdateWidget(TeamChatWaitingView old) {
    super.didUpdateWidget(old);
    if (widget.initialOpen && !old.initialOpen) {
      _settle = Timer(const Duration(milliseconds: 280), () {
        if (mounted) setState(() => _settle = null);
      });
    }
  }

  @override
  void dispose() {
    _settle?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final open = this.open;
    final people = widget.people;
    final item = widget.row.item;
    final event = item.event;
    final from = (you: false, sessionId: item.sessionId, name: item.memberName);
    final badge = switch (item.kind) {
      TeamPendingKind.startupTrust || TeamPendingKind.startupHooks => '等你确认',
      TeamPendingKind.startupChoice || TeamPendingKind.terminalWaiting => '等你选择',
      _ when event?.approvalQuestions.isNotEmpty ?? false => '等你回答',
      _ => '等你批准',
    };
    final asked = event?.approvalQuestions.firstOrNull?.question ?? event?.approvalSummary ?? event?.approvalTool ?? '';
    final what = asked.trim().isEmpty ? item.summary : asked;
    final bubble = _Bubble(
      color: _tint(c.warning, 0.12, c.surface),
      border: _tint(c.warning, 0.4, c.border),
      wide: true,
      child: open
          ? widget.child
          : Row(
              spacing: 8 * k,
              children: [
                Expanded(
                  child: Text(
                    what,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TapText.sans(12.6, height: 18.0, weight: FontWeight.w500, color: c.fg),
                  ),
                ),
                Text(
                  '展开处理',
                  style: TapText.sans(11.4, height: 18.0, weight: FontWeight.w600, color: c.fg2),
                ),
                TapIconView(TapIcon.chevronDown, size: 12 * k, color: c.mutedFg),
              ],
            ),
    );
    return _Line(
      people: people,
      from: from,
      label: '${people.nameOf(from)}$badge：$what',
      // 標記已經寫了「等你批准」：標頭不再寫「→ 你」。
      header: _Header(
        people: people,
        from: from,
        code: item.taskCode,
        at: widget.row.at,
        badge: _Badge(label: badge, color: c.warning),
      ),
      child: open
          ? bubble
          : TeamTap(label: '展开处理：$what', onTap: () => fold(true), radius: TapSizes.radiusLg * k, child: bubble),
    );
  }
}

/// 一次信任同一個資料夾的好幾位成員（只看等你處理的項目時放在最後一則之後）。
class TeamChatTrustAll extends StatefulWidget {
  const TeamChatTrustAll({super.key, required this.count, required this.path, required this.onTrust});

  final int count;
  final String path;
  final Future<void> Function() onTrust;

  @override
  State<TeamChatTrustAll> createState() => _TeamChatTrustAllState();
}

class _TeamChatTrustAllState extends State<TeamChatTrustAll> {
  var _busy = false;

  Future<void> _run() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.onTrust();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Row(
      spacing: 10 * k,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${widget.count} 位成员在等待信任同一个文件夹',
                style: TapText.sans(12.4, height: 18.0, weight: FontWeight.w600, color: c.fg),
              ),
              Text(
                widget.path,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TapText.mono(11.0, height: 16.0, color: c.mutedFg),
              ),
            ],
          ),
        ),
        // 自成一個讀屏節點：不然整行併成一顆按鈕，念出來的名稱是左邊的說明。
        Semantics(
          container: true,
          child: TapButton(
            label: '全部信任（${widget.count}）',
            small: true,
            primary: true,
            busy: _busy,
            onPressed: _busy ? null : () => unawaited(_run()),
          ),
        ),
      ],
    );
  }
}

/// 最上面的「读取更早的动态」。
class TeamChatOlder extends StatelessWidget {
  const TeamChatOlder({super.key, required this.label, required this.busy, required this.onTap});

  final String label;
  final bool busy;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Center(
    child: TapButton(label: label, small: true, busy: busy, onPressed: busy ? null : onTap),
  );
}

/// 最上方一行：打開頁面先看到幾項等你處理、幾項異常、幾人在執行。點一項就只看那一項，再點一次還原；都沒有時不佔位置。
/// 正在看的那一項變成 0 時仍留著，才能還原。
class TeamChatGlanceBar extends StatelessWidget {
  const TeamChatGlanceBar({
    super.key,
    required this.glance,
    required this.focus,
    required this.onFocus,
    this.leaderWaiting = 0,
  });

  final TeamChatGlance glance;
  final TeamChatFocus? focus;
  final ValueChanged<TeamChatFocus?> onFocus;

  /// 統籌自己在等你處理的項數：卡片由會話頁畫在清單下面，項數照樣算進來。
  final int leaderWaiting;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    Widget? item(TeamChatFocus value, int count, String unit, Color color, {bool filled = false}) {
      final active = focus == value;
      if (count == 0 && !active) return null;
      final text = '$count $unit';
      return TeamTap(
        key: ValueKey('team-chat-glance:${value.name}'),
        label: active ? '$text，正在只看这一项，点击还原' : '$text，点击只看这一项',
        selected: active,
        onTap: () => onFocus(active ? null : value),
        radius: TapSizes.radiusPill,
        minSize: touch ? 32 : null,
        child: Container(
          padding: EdgeInsets.symmetric(horizontal: 8 * k, vertical: 1.5 * k),
          decoration: BoxDecoration(
            color: filled ? _tint(color, 0.16, c.surface) : (active ? c.muted : null),
            // 外框一直佔著位置，選中時只換顏色，不推動旁邊的項目。
            border: Border.all(color: active ? c.fg2 : const Color(0x00000000), width: k),
            borderRadius: BorderRadius.circular(TapSizes.radiusPill),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 5 * k,
            children: [
              Container(
                width: 6 * k,
                height: 6 * k,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              ),
              Text(
                text,
                style: TapText.sans(
                  11.6,
                  height: 16.0,
                  weight: filled || active ? FontWeight.w600 : FontWeight.w400,
                  color: filled || active ? c.fg : c.fg2,
                ),
              ),
              if (active) TapIconView(TapIcon.x, size: 10 * k, color: c.fg2),
            ],
          ),
        ),
      );
    }

    final items = [
      ?item(TeamChatFocus.waiting, glance.waiting.length + leaderWaiting, '项等你处理', c.warning, filled: true),
      ?item(TeamChatFocus.failed, glance.failed.length, '项异常', c.destructive, filled: true),
      ?item(TeamChatFocus.working, glance.working.length, '人正在执行', c.success),
    ];
    if (items.isEmpty) return const SizedBox.shrink();
    return SelectionContainer.disabled(
      child: Row(mainAxisSize: MainAxisSize.min, spacing: 6 * k, children: items),
    );
  }
}

/// 「筛选」：按鈕旁浮出選單，選一位成員或團隊通知；選中後按鈕寫正在看的是什麼，右邊的叉還原。
class TeamChatFilterButton extends StatelessWidget {
  const TeamChatFilterButton({
    super.key,
    required this.people,
    required this.members,
    required this.member,
    required this.focus,
    this.noted = false,
    required this.onMember,
    required this.onFocus,
  });

  final TeamChatPeople people;
  final List<TeamMember> members;

  /// 正在只看的成員、或只看的哪一種；概況列的三項不寫在這裡。
  final String? member;
  final TeamChatFocus? focus;

  /// 有沒有失敗的驗證或額度用完的成員：沒有時不放那一項。
  final bool noted;
  final ValueChanged<String?> onMember;
  final ValueChanged<TeamChatFocus?> onFocus;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final touch = UiScale.touchOf(context);
    final chosen = people.memberOf(member);
    final name = switch (focus) {
      TeamChatFocus.noted => '验证失败与额度用完',
      TeamChatFocus.notices => '团队通知',
      TeamChatFocus.issueNotices => '异常通知',
      _ => chosen?.displayName,
    };
    final active = name != null;
    void clear() => member != null ? onMember(null) : onFocus(null);
    String? hint(bool current, [String? other]) => current ? '当前' : other;
    return SelectionContainer.disabled(
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Builder(
            builder: (anchor) => TeamTap(
              key: const ValueKey('team-chat-filter'),
              label: active ? '只看「$name」，更改筛选' : '筛选',
              selected: active,
              radius: TapSizes.radiusSm * k,
              minSize: touch ? 36 : null,
              onTap: () => _menuBelow(anchor, [
                MenuEntry(id: '__none__', label: '全部动态', hint: hint(!active), run: active ? clear : () {}),
                if (noted || focus == TeamChatFocus.noted)
                  MenuEntry(
                    id: '__noted__',
                    label: '验证失败与额度用完',
                    hint: hint(focus == TeamChatFocus.noted),
                    run: () => onFocus(TeamChatFocus.noted),
                  ),
                MenuEntry(
                  id: '__notices__',
                  label: '团队通知',
                  hint: hint(focus == TeamChatFocus.notices),
                  run: () => onFocus(TeamChatFocus.notices),
                ),
                MenuEntry(
                  id: '__issues__',
                  label: '团队通知（仅异常）',
                  hint: hint(focus == TeamChatFocus.issueNotices),
                  run: () => onFocus(TeamChatFocus.issueNotices),
                ),
                for (final item in members)
                  MenuEntry(
                    id: item.sessionId,
                    label: item.displayName,
                    hint: hint(member == item.sessionId, item.taskCode),
                    run: () => onMember(item.sessionId),
                  ),
              ]),
              child: Container(
                padding: EdgeInsets.symmetric(horizontal: 7 * k, vertical: 3 * k),
                decoration: BoxDecoration(
                  color: active ? c.muted : null,
                  borderRadius: BorderRadius.circular(TapSizes.radiusSm * k),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 5 * k,
                  children: [
                    if (chosen != null) people.dotOf(context, chosen.sessionId, 7 * k),
                    ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: 120 * k),
                      child: Text(
                        name ?? '筛选',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TapText.sans(
                          11.4,
                          height: 16.0,
                          weight: active ? FontWeight.w600 : FontWeight.w400,
                          color: active ? c.fg : c.fg2,
                        ),
                      ),
                    ),
                    TapIconView(TapIcon.chevronDown, size: 11 * k, color: c.mutedFg),
                  ],
                ),
              ),
            ),
          ),
          if (active)
            TeamTap(
              label: '取消筛选',
              radius: TapSizes.radiusSm * k,
              minSize: touch ? 36 : null,
              onTap: clear,
              child: Padding(
                padding: EdgeInsets.all(4 * k),
                child: TapIconView(TapIcon.x, size: 11 * k, color: c.fg2),
              ),
            ),
        ],
      ),
    );
  }
}

/// 剛到的一列：淡入並上移一點，看得出是新的。[fresh] 由使用的頁面判斷（打開頁面後才到的才是），捲動時重建的舊列、
/// 系統設定減少動態效果時直接顯示。只改透明度與位移，不影響版面高度。
class TeamChatEnter extends StatelessWidget {
  const TeamChatEnter({super.key, required this.fresh, required this.child});

  final bool fresh;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final still = !fresh || MediaQuery.disableAnimationsOf(context);
    final k = cssPx(context);
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: still ? 1 : 0, end: 1),
      duration: still ? Duration.zero : TapMotion.normal,
      curve: TapMotion.ease,
      child: child,
      builder: (context, value, child) => Opacity(
        opacity: value.clamp(0, 1).toDouble(),
        child: Transform.translate(offset: Offset(0, (1 - value) * 6 * k), child: child),
      ),
    );
  }
}

/// 執行紀錄裡的一筆（全文）：審批寫決定與工具，其他照事件的字。
String teamWorkLogText(TeamEvent event) {
  if (event.kind == 'approval') {
    final decision = switch (event.approvalDecision) {
      'allow' => '已允许',
      'allowSession' || 'allow_session' => '已在本会话允许同类操作',
      'deny' => '已拒绝',
      'answer' => '已回答',
      'terminal' => '已改为在终端中处理',
      'uncertain' => '结果未确认，待在终端确认',
      _ => '已处理',
    };
    final what = [?event.approvalTool, ?event.approvalSummary].join(' ');
    final note = event.approvalDecisionMessage;
    return [decision, if (what.isNotEmpty) what, if (note != null && note.isNotEmpty) '说明：$note'].join(' · ');
  }
  if (event.isWatchdog) {
    final raw = event.text.trim();
    if (event.watchdogResolved) {
      if (raw.isEmpty) return '异常已解除';
      return raw.contains('解除') ? raw : '$raw · 已解除';
    }
    if (raw.isNotEmpty) return raw;
    if (event.watchdogAttention case final att?) return attentionSummaryText(att);
    return '需要关注';
  }
  if (event.isTaskProgress) {
    final text = event.text.trim();
    return text.isNotEmpty ? '进度：$text' : '已汇报进度';
  }
  final text = event.text.trim();
  if (text.isNotEmpty) return text;
  return switch (event.kind) {
    'task_done' => '任务已完成',
    'task_blocked' => '任务已暂停',
    'task_cancelled' => '任务已取消',
    'recovery' => '任务等待恢复',
    _ => event.kind,
  };
}
