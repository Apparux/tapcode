// 設定 → Agent 裡各 CLI 自己的設定頁（`<id>_pages.dart`）共用的零件。對應 web/src/AgentPages.tsx 的 DocPage、Field（電腦上
// 左邊名稱、右邊輸入的兩欄）、Choice（網頁端的 `<select>`）與 agents.css 的 `.doc-page`、`.doc-subhead`、`.profile-field`、
// `.profile-hint`、`.setting-select`。數字照網頁端量的（app/tool/spec/agent-sub2.mjs，手機 402×874 與電腦 1280×860）。

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../state/config_doc.dart';
import '../theme/theme.dart';
import '../ui/agent_pages.dart';
import '../ui/form.dart' show cssPx;
import '../ui/tap_select.dart';

/// 小頁面（AgentPages.tsx 的 DocPage，`.doc-page`）：頂上的狀態，下面一張卡片放欄位（[DocFieldCard]），最下面說明；
/// [builder] 給的全是 [DocSection] 時一段一張卡片（性質不同的設定分開放，例如模型與模型對應）。讀不到、讀不懂時卡片換成原因。
class DocPage extends StatelessWidget {
  const DocPage({
    super.key,
    required this.doc,
    required this.file,
    this.json = false,
    this.note,
    required this.builder,
  });

  final ConfigDoc doc;

  /// 頂上那一行寫的檔名（settings.json、config.toml）。
  final String file;
  final bool json;
  final String? note;

  /// 卡片裡的欄位（設定檔讀到了才叫）。
  final List<Widget> Function(BuildContext context) builder;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SaveStatus(doc: doc, file: file, gap: 12 * k),
        DocGate(
          doc: doc,
          json: json,
          builder: (context) => Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              switch (builder(context)) {
                final items when items.isNotEmpty && items.every((item) => item is DocSection) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 18 * k,
                  children: items,
                ),
                final items => DocFieldCard(children: items),
              },
              if (note != null)
                Padding(
                  padding: EdgeInsets.only(top: 10 * k),
                  child: DocNote(note!),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 小頁面裡的一段：標題（與「设置」各頁的小標題同一種字）寫在卡片上面、[subtitle] 寫在標題下面，欄位放在一張
/// [DocFieldCard] 裡，[note] 寫在卡片下面。
class DocSection extends StatelessWidget {
  const DocSection({super.key, this.title, this.subtitle, this.note, required this.children});

  final String? title;
  final String? subtitle;
  final String? note;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final k = cssPx(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (title != null) DocSectionTitle(title!, subtitle: subtitle),
        DocFieldCard(children: children),
        if (note != null)
          Padding(
            padding: EdgeInsets.only(top: 7 * k),
            child: DocNote(note!),
          ),
      ],
    );
  }
}

/// 卡片上面的小標題（與 [SettingsSection] 的標題同一種字、左右對齊卡片裡的字），[subtitle] 是標題下面一行灰字。
class DocSectionTitle extends StatelessWidget {
  const DocSectionTitle(this.text, {super.key, this.subtitle});

  final String text;
  final String? subtitle;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return Padding(
      padding: EdgeInsets.fromLTRB((setX + 1) * k, 0, (setX + 1) * k, 7 * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 2 * k,
        children: [
          Semantics(header: true, child: Text(text, style: settingsTitleStyle(c))),
          if (subtitle != null) Text(subtitle!, style: TapText.sans(10.8, height: 15.8, color: c.mutedFg)),
        ],
      ),
    );
  }
}

/// 小頁面放欄位的卡片：外框與「设置」各頁的卡片相同（[CardFrame]），相鄰兩個 [DocField]（或清單的 [DocRow]）之間一條
/// 接缝（從字的左緣畫到右邊），其他東西（加入列、錯誤）之間照舊隔 16。
class DocFieldCard extends StatelessWidget {
  const DocFieldCard({super.key, required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    return CardFrame(
      padding: EdgeInsets.symmetric(vertical: setX * k),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, child) in children.indexed) ...[
            if (index > 0)
              if (_seamed(child) && _seamed(children[index - 1]))
                Padding(
                  padding: EdgeInsets.only(left: setX * k, top: 12 * k, bottom: 12 * k),
                  child: Container(height: k, color: c.border),
                )
              else
                SizedBox(height: 16 * k),
            Padding(
              padding: EdgeInsets.symmetric(horizontal: setX * k),
              child: child,
            ),
          ],
        ],
      ),
    );
  }
}

bool _seamed(Widget child) => child is DocField || child is DocRow;

/// 卡片裡清單的一列（供應者這類）：相鄰兩列之間與欄位一樣畫一條接缝。
class DocRow extends StatelessWidget {
  const DocRow({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => child;
}

/// 欄位底下的小字（`.profile-var`）：等寬、11×縮放、灰（背後是哪個鍵、說明）。
class DocVar extends StatelessWidget {
  const DocVar(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TapText.mono(10.2143, height: 15.3214, color: TapTheme.colorsOf(context).mutedFg));
}

/// 欄位底下的一句說明（`.profile-hint`）：內文字、12×縮放、行高 1.5、灰。
class DocHint extends StatelessWidget {
  const DocHint(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) =>
      Text(text, style: TapText.sans(11.1429, height: 16.7143, color: TapTheme.colorsOf(context).mutedFg));
}

/// 視窗夠寬（網頁端的 `@media (max-width: 520px)` 以外）：欄位排成兩欄、環境變數一列排開。
bool docWide(BuildContext context) => MediaQuery.sizeOf(context).width / cssPx(context) > 520;

/// 一個欄位（AgentPages.tsx 的 Field，`.profile-field` 裡一個 `.profile-connection`）：手機上（寬度不超過 520）名稱在上、
/// 輸入在下；再寬就是兩欄，左邊名稱（6.5em）、右邊輸入。名稱靠上，與右邊第一個控制項的字同高（右邊疊了好幾個控制項
/// 時不懸在中間）。輸入那一欄裡的東西間隔 4，最下面是小字 [hint]。
class DocField extends StatelessWidget {
  const DocField({super.key, required this.label, this.hint, required this.children});

  final String label;
  final String? hint;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = TapTheme.colorsOf(context);
    final k = cssPx(context);
    final name = ExcludeSemantics(
      child: Text(label, style: TapText.sans(12.0714, height: 18.1071, color: c.fg2)),
    );
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 4 * k,
      children: [...children, if (hint != null) DocVar(hint!)],
    );
    if (!docWide(context)) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 4 * k, children: [name, body]);
    }
    // 名稱那一行與控制項（電腦 34 高）的字置中對齊。
    // 字的行高不跟著 k 縮放（電腦上整個畫面另外放大），控制項的高才乘 k。
    final top = math.max(0.0, (tapSelectHeight(context) - 18.1071) / 2);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 12 * k,
      children: [
        Padding(
          padding: EdgeInsets.only(top: top),
          child: SizedBox(width: 6.5 * 13, child: name),
        ),
        Expanded(child: body),
      ],
    );
  }
}

/// 下拉選單（AgentPages.tsx 的 Choice）：共用的 [TapSelect]，選了馬上存。設定檔裡寫了清單上沒有的值照樣列出來（排在最前面，
/// 下面寫「当前文件值」），不會被改掉。電腦上照最長的那一項（180 到 260 寬）；手機上欄位排在名稱下面時撐滿。
class Choice extends StatelessWidget {
  const Choice({super.key, required this.label, required this.value, required this.options, required this.onChanged});

  final String label;
  final String value;
  final List<(String, String)> options;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final custom = !options.any((option) => option.$1 == value);
    return TapSelect<String>(
      label: label,
      value: value,
      options: [if (custom) (value, value), ...options],
      notes: {if (custom) value: '当前文件值'},
      fill: !docWide(context),
      beforeOpen: AutoText.flush,
      onChanged: onChanged,
    );
  }
}
