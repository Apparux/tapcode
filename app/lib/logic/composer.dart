// 輸入卡的按鍵判斷、送出歷史、斜杠命令與上傳的小膠囊，跟畫面分開以便測試。
// 對應 web/src/composer.ts（逐行搬）；另外搬了跟斜杠命令有關、原本寫在元件裡的純邏輯：
// - web/src/useCommands.ts：GET /projects/{id}/commands?agent=… 的回應怎麼讀成命令（commandsFromJson）。
// - web/src/CommandSheet.tsx 的 CommandList：怎麼搜尋、分組、排序（commandGroups）。
// - web/src/AddMenu.tsx：「+」裡的常用命令（quickCommands）。
// - web/src/Composer.tsx 的 accept 與 web/src/SessionView.tsx 的 pickCommand、menuCommand、send：選了命令要放進
//   輸入卡、直接送出還是在面板裡列出，送出後要不要切到終端（pickCommand、isMenuCommand、opensTerminal）。
import 'dart:math' as math;

import 'package:flutter/services.dart' show TextEditingValue, TextRange, TextSelection;

import '../cli/index.dart';
import '../ui/icons.dart' show TapIcon;
import 'paths.dart' show fileNameOf;

/// 輸入卡上按了一個鍵要做什麼。網頁端的 `ComposerAction`。
enum ComposerAction { send, newline, none }

/// 判斷按鍵用得到的部分（照瀏覽器 KeyboardEvent 的欄位）。網頁端的 `KeyLike`。
class KeyLike {
  const KeyLike({
    required this.key,
    this.shiftKey = false,
    this.metaKey = false,
    this.ctrlKey = false,
    this.altKey = false,
    this.isComposing = false,
    this.keyCode,
  });

  final String key;
  final bool shiftKey;
  final bool metaKey;
  final bool ctrlKey;
  final bool altKey;
  final bool isComposing;
  final int? keyCode;
}

ComposerAction composerKey(KeyLike event, bool enterSends) {
  // 輸入法組字中的 Enter 用來確認候選字，絕不能送出。
  if (event.isComposing || event.keyCode == 229 || event.key == 'Process') return ComposerAction.none;
  if (event.key != 'Enter') return ComposerAction.none;
  if (event.metaKey || event.ctrlKey) return ComposerAction.send;
  if (event.shiftKey || event.altKey) return ComposerAction.newline;
  return enterSends ? ComposerAction.send : ComposerAction.newline;
}

/// 送出歷史（↑、↓ 取回送過的指令）。網頁端的 `HistoryState`。
class HistoryState {
  const HistoryState({this.entries = const [], this.index, this.stash = ''});

  final List<String> entries;

  /// 正在看的那一筆；null 是還在寫自己的草稿。
  final int? index;

  /// 開始往回翻之前的草稿（回到最新一筆之後還原）。
  final String stash;
}

HistoryState emptyHistory() => const HistoryState();

HistoryState remember(HistoryState state, String text) {
  final entries = [
    for (final entry in state.entries)
      if (entry != text) entry,
    text,
  ];
  return HistoryState(entries: entries.length > 50 ? entries.sublist(entries.length - 50) : entries);
}

/// ↑ 取較早的指令；回到最新一筆之後還原原本的草稿。[direction] 是 -1（較早）或 1（較新）。
({HistoryState state, String text})? step(HistoryState state, int direction, String draft) {
  final entries = state.entries;
  if (entries.isEmpty) return null;
  final current = state.index;
  if (current == null) {
    if (direction == 1) return null;
    final index = entries.length - 1;
    return (state: HistoryState(entries: entries, index: index, stash: draft), text: entries[index]);
  }
  final index = current + direction;
  if (index < 0) return null;
  if (index >= entries.length) {
    return (state: HistoryState(entries: entries, stash: state.stash), text: state.stash);
  }
  return (state: HistoryState(entries: entries, index: index, stash: state.stash), text: entries[index]);
}

/// 命令從哪裡來：CLI 內建的，或執行機器上 CLI 讀得到的項目命令、個人命令、技能、自訂提示。
enum CommandSource {
  builtin,
  project,
  user,
  skill,
  plugin,
  prompt;

  /// 後端寫的名稱（`project`…）；認不得的是 null。
  static CommandSource? parse(Object? name) => values.where((item) => item.name == name).firstOrNull;
}

class SlashCommand {
  const SlashCommand({
    required this.command,
    required this.hint,
    this.source,
    this.argumentHint,
    this.insertText,
    this.interactive = false,
    this.instant = false,
    this.terminal = false,
  });

  final String command;
  final String hint;
  final CommandSource? source;
  final String? argumentHint;
  final String? insertText;

  /// 會打開 CLI 自己的互動畫面（選單、設定面板），送出後要在終端裡操作。
  final bool interactive;

  /// 選了就直接送出（不用補參數）；像 /context 的結果留在對話，只有終端看得到的另設 terminal。
  final bool instant;

  /// 結果只在終端裡，不論有沒有帶參數，送出後都切到終端。
  final bool terminal;

  SlashCommand withSource(CommandSource source) => SlashCommand(
    command: command,
    hint: hint,
    source: source,
    argumentHint: argumentHint,
    insertText: insertText,
    interactive: interactive,
    instant: instant,
    terminal: terminal,
  );
}

/// CLI 內建的斜杠命令（寫在它的適配器裡，見 lib/cli/）；終端與加進來的 CLI 沒有。
List<SlashCommand> slashCommands(String agent) => [
  for (final item in cliOf(agent)?.commands ?? const <SlashCommand>[]) item.withSource(CommandSource.builtin),
];

/// 內建命令加上 CLI 讀得到的自訂命令與技能；與內建同名的自訂命令以內建為準。
List<SlashCommand> mergeCommands(String agent, List<SlashCommand> custom) {
  final builtin = slashCommands(agent);
  final names = {for (final item in builtin) item.command};
  return [
    ...builtin,
    for (final item in custom)
      if (!names.contains(item.command)) item,
  ];
}

final _commandDraft = RegExp(r'^[/／$＄][\w:@.-]*$');
final _subcommandDraft = RegExp(r'^[/／]([\w:@.-]+) +([\w-]*)$');

/// 名稱開頭相符的排前面。第一個空格後只列出已知子命令；進入參數時不攔截輸入。
List<SlashCommand> slashMatches(List<SlashCommand> commands, String draft, [int limit = 8]) {
  final sub = _subcommandDraft.firstMatch(draft);
  if (sub != null) {
    final prefix = '/${sub[1]} ${sub[2]}'.toLowerCase();
    return commands.where((item) => item.command.startsWith(prefix) && item.command != prefix).take(limit).toList();
  }
  if (!_commandDraft.hasMatch(draft)) return [];
  final dollar = draft.startsWith(r'$') || draft.startsWith('＄');
  final word = draft.substring(1).toLowerCase();
  final typed = '${dollar ? r'$' : '/'}$word';
  if (commands.any((item) => item.command == typed)) return [];
  final available = commands.where(
    (item) =>
        !item.command.contains(' ') && (item.command.startsWith(r'$') || (!dollar && item.command.startsWith('/'))),
  );
  String name(SlashCommand item) => item.command.substring(1).toLowerCase();
  final starts = available.where(
    (item) => name(item).startsWith(word) && (name(item) != word || item.command.startsWith(r'$') && !dollar),
  );
  final contains = word.isNotEmpty
      ? available.where((item) => !name(item).startsWith(word) && name(item).contains(word))
      : const <SlashCommand>[];
  final hits = [...starts, ...contains];
  if (word.isNotEmpty) return hits.take(limit).toList();
  // 只打符號時有各來源的入口，不被最前面的內建命令把八列填滿。
  final groups = <CommandSource?>{};
  final first = hits.where((item) => groups.add(item.source)).toList();
  return [...first, ...hits.where((item) => !first.contains(item))].take(limit).toList();
}

/// 只有確定是清單裡的命令時才換全形斜線；一般訊息、路徑和參數保持原樣。
String normalizeSlashCommand(List<SlashCommand> commands, String text) {
  final draft = text.trimLeft();
  if (!draft.startsWith('／')) return text;
  final name = '/${draft.substring(1).split(RegExp(r'\s')).first}';
  if (!commands.any((item) => item.command == name)) return text;
  final index = text.length - draft.length;
  return text.replaceRange(index, index + 1, '/');
}

bool knownSlashCommand(List<SlashCommand> commands, String text) {
  final name = normalizeSlashCommand(commands, text).trimLeft().split(RegExp(r'\s')).first;
  return name.startsWith('/') && commands.any((item) => item.command == name);
}

/// 讀 GET /projects/{id}/commands?agent=… 的回應（`{ commands: [{ name, description?, argumentHint?, source }] }`），
/// 成為自訂命令；再交給 [mergeCommands] 跟內建的合在一起。網頁端 useCommands.ts 的 queryFn。
/// 只有適配器的 CLI 才問（`hasTranscript(agent)`）；讀不到自訂命令時仍可使用內建命令。
List<SlashCommand> commandsFromJson(Map<String, dynamic> json) => [
  for (final item in json['commands'] is List ? json['commands'] as List : const [])
    if (item is Map && item['name'] is String)
      SlashCommand(
        command: item['name'] as String,
        hint: item['description'] is String ? item['description'] as String : '',
        argumentHint: item['argumentHint'] is String ? item['argumentHint'] as String : null,
        insertText: item['insertText'] is String ? item['insertText'] as String : null,
        source: CommandSource.parse(item['source']),
      ),
];

/// 命令清單的一組（「内置命令」…）。
typedef CommandGroup = ({CommandSource source, String label, List<SlashCommand> items});

/// 命令清單分組的順序與標題。網頁端 CommandSheet.tsx 的 `GROUPS`。
const commandGroupLabels = <(CommandSource, String)>[
  (CommandSource.builtin, '内置命令'),
  (CommandSource.project, '项目命令'),
  (CommandSource.user, '个人命令'),
  (CommandSource.skill, '技能'),
  (CommandSource.plugin, '插件'),
  (CommandSource.prompt, '自定义提示'),
];

/// 搜尋與分組的命令清單（命令面板與「+」選單裡的「斜杠命令」那一層共用）：每個詞都要出現在命令或說明裡
/// （不分大小寫，開頭的 `/` 不算），照來源分組、組內照原本的順序，沒有命令的組不列。全部都沒有時清單是空的，
/// 畫面寫「没有匹配的命令」。網頁端 CommandSheet.tsx 的 CommandList。
List<CommandGroup> commandGroups(List<SlashCommand> commands, String query) {
  final words = query
      .trim()
      .toLowerCase()
      .replaceFirst(RegExp(r'^\/'), '')
      .split(RegExp(r'\s+'))
      .where((word) => word.isNotEmpty)
      .toList();
  final matches = commands.where((item) {
    final haystack = '${item.command} ${item.hint}'.toLowerCase();
    return words.every(haystack.contains);
  }).toList();
  return [
    for (final (source, label) in commandGroupLabels)
      (
        source: source,
        label: label,
        items: [
          for (final item in matches)
            if ((item.source ?? CommandSource.builtin) == source) item,
        ],
      ),
  ].where((group) => group.items.isNotEmpty).toList();
}

/// 命令清單裡一列右邊的「终端」標記與它的提示；不用切到終端的命令沒有（null）。網頁端 CommandList 的 `<em>`。
String? terminalTagTitle(SlashCommand item) {
  if (item.interactive) return '会打开 CLI 自己的菜单，在终端里操作';
  if (item.terminal) return '结果显示在终端里，发送后切换到终端';
  return null;
}

/// 「+」裡的常用命令（寫在 CLI 的適配器裡）：CLI 沒有的命令不列。網頁端 AddMenu.tsx 的 `quick`。
List<({SlashCommand item, String label, TapIcon icon})> quickCommands(String agent, List<SlashCommand> commands) => [
  for (final quick in cliOf(agent)?.quick ?? const <QuickCommand>[])
    if (commands.where((entry) => entry.command == quick.command).firstOrNull case final item?)
      (item: item, label: quick.label, icon: quick.icon),
];

/// 選了一個斜杠命令之後做什麼。
enum CommandPick {
  /// 一般的選擇選單：在面板裡列出、由 Tap-Code 替你選（照原字送出命令，`send` 會走 CLI 選單）。
  menu,

  /// 直接送出：會打開 CLI 畫面的命令送出後切到終端（見 [opensTerminal]），只印出結果的（/context）留在原畫面。
  run,

  /// 放進輸入卡補參數：草稿換成 [insertedCommand]。
  insert,
}

/// 選了一個斜杠命令（命令面板、「+」的常用命令、輸入卡上的提示）：一般的選擇選單列在面板裡；其他會打開
/// CLI 畫面的命令直接送出並切到終端操作；只印出結果的命令（/context）直接送出、留在原畫面；其餘放進輸入卡
/// 補參數。[menu] 是 [isMenuCommand] 的結果；輸入卡上的提示（網頁端 Composer.tsx 的 accept）不經面板，傳 false：
/// 送出時 `send` 照樣會認出選單命令。網頁端 SessionView.tsx 的 pickCommand。
CommandPick pickCommand(SlashCommand item, {required bool canInput, bool menu = false}) {
  if (item.interactive && canInput && menu) return CommandPick.menu;
  if ((item.interactive || item.instant) && canInput) return CommandPick.run;
  return CommandPick.insert;
}

/// 放進輸入卡的字：命令加一個空白，接著補參數。
String insertedCommand(SlashCommand item) => '${item.insertText ?? item.command} ';

/// 打開一般選擇選單的命令（寫在 CLI 的適配器裡）：在面板裡列出、由 Tap-Code 替你選。[panel] 是網頁端的
/// `chat || touch`（正在看對話視圖，或是觸控的裝置）。網頁端 SessionView.tsx 的 menuCommand。
bool isMenuCommand(String agent, String text, {required bool panel}) =>
    (cliOf(agent)?.menus ?? const <CliMenuCommand>[]).any((menu) => menu.command == text.trim()) && panel;

/// 送出（要按回車的）之後要不要切到終端：會打開 CLI 互動畫面的命令（/model、/config…，不帶參數時）要在
/// 終端裡操作；結果只在終端畫面裡的命令（/btw 的回答）帶著參數送出後也切到終端。切到終端的不算在工作
/// （打開選單不是在工作）。網頁端 SessionView.tsx 的 send 裡的 `menu`。
bool opensTerminal(List<SlashCommand> commands, String text, {bool enter = true}) {
  final trimmed = text.trim();
  final name = trimmed.split(RegExp(r'\s'))[0];
  final bare = trimmed == name;
  return enter && commands.any((item) => item.command == name && ((bare && item.interactive) || item.terminal));
}

/// 草稿裡的一個上傳引用（「+」、粘貼或拖進來的檔案）。
class Attachment {
  const Attachment({required this.ref, required this.path, required this.name, required this.image});

  /// 草稿裡的原字：Claude Code 是 `@.tap-code/uploads/…`，Codex 與終端是路徑本身。
  final String ref;

  /// 相對專案目錄的路徑。
  final String path;
  final String name;
  final bool image;
}

/// 上傳引用：`@`（Claude Code 的引用）加上 `.tap-code/uploads/` 裡的檔名（後端在原本的檔名後面加 `-` 與
/// 6～32 個十六進位字的標記，再接副檔名）。前面不能接著路徑的字（`docs/.tap-code/…` 不算；帶 `@` 的前面
/// 可以緊貼著英文字母，例如在小膠囊前面打的字），後面到副檔名為止：輸入框裡小膠囊可以緊貼著中文
/// （「比较图片 1和…」），草稿裡就是「比较@….png和」。
final _uploadRef = RegExp(
  r'((?<![./\\-])@|(?<![\w./\\@-]))(\.tap-code[\/\\]uploads[\/\\][^\s\\/]+?-[0-9a-f]{6,32}(?:\.[A-Za-z0-9]{1,8})?)(?![\w-]|\.\w)',
);
final _absUploadToken = RegExp(r'(?<!\S)@?(?:[A-Za-z]:[\\/]|/)\S+');
final _absUploadDir = RegExp(r'[\\/]\.tap-code[\\/]uploads[\\/]');
final _hasUploadDir = RegExp(r'\.tap-code[\\/]uploads[\\/]');
final _imageFile = RegExp(r'\.(png|jpe?g|gif|webp)$', caseSensitive: false);

/// 這個頁面裡認出來過的上傳檔案（路徑）：小膠囊後面直接打英文字母或數字（拼音輸入法組字時也是）、前面
/// 接著字、或團隊模式使用絕對路徑引用時，正則判斷不出引用範圍，照原字找（路徑裡有隨機的標記，不會撞到別的字）。
final _knownPaths = <String>{};

/// 登記一條已知的上傳檔案路徑（例如團隊模式指向工作樹的絕對路徑），使草稿中的引用可識別為小膠囊並轉換間距。
void noteUploadPath(String path) {
  if (path.isNotEmpty) _knownPaths.add(path);
}

typedef _RefAt = ({String ref, String path, int from, int to});

/// 草稿裡每個上傳引用的位置（照先後）：認出來過的照原字找（前面的 @ 算在引用裡），其他的照正則。
List<_RefAt> _refsAt(String draft, {bool forComparison = false}) {
  final found = <_RefAt>[];
  bool taken(int from, int to) => found.any((item) => from < item.to && to > item.from);
  for (final path in _knownPaths) {
    final relative = !path.startsWith('/') && !path.startsWith(r'\') && !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(path);
    for (var at = draft.indexOf(path); at >= 0; at = draft.indexOf(path, at + path.length)) {
      if (relative && at > 0 && (draft[at - 1] == '/' || draft[at - 1] == r'\')) continue;
      final from = at > 0 && draft[at - 1] == '@' ? at - 1 : at;
      final to = at + path.length;
      found.removeWhere((r) => from <= r.from && r.to <= to);
      if (!taken(from, to)) found.add((ref: draft.substring(from, to), path: path, from: from, to: to));
    }
  }
  // 重開頁面後絕對路徑可能尚未登記。只對含絕對 uploads 片段的獨立詞，沿用相同規則辨識 uploads 後綴（相容 Windows 磁碟機與反斜線路徑）。
  if (forComparison && _absUploadDir.hasMatch(draft)) {
    for (final token in _absUploadToken.allMatches(draft)) {
      final word = token[0]!;
      var offset = 0;
      for (final m in _absUploadDir.allMatches(word)) {
        offset = m.start + 1;
      }
      if (offset == 0) continue;
      final suffix = _uploadRef.matchAsPrefix(word.substring(offset));
      if (suffix == null) continue;
      final end = token.start + offset + suffix.end;
      if (found.any((r) => r.from == token.start && r.to >= end)) continue;
      found.removeWhere((r) => token.start <= r.from && r.to <= end);
      final ref = draft.substring(token.start, end);
      found.add((ref: ref, path: ref.startsWith('@') ? ref.substring(1) : ref, from: token.start, to: end));
    }
  }
  for (final match in _uploadRef.allMatches(draft)) {
    final from = match.start;
    final path = match.group(2)!;
    final ref = (match.group(1) ?? '') + path;
    if (taken(from, from + ref.length)) continue;
    if (!forComparison) _knownPaths.add(path);
    found.add((ref: ref, path: path, from: from, to: from + ref.length));
  }
  return found..sort((a, b) => a.from - b.from);
}

/// 比對傳送與紀錄時才拆開附件；草稿及顯示文字維持原樣。
({String text, List<String> paths}) splitUploadRefs(String text) {
  if (!_hasUploadDir.hasMatch(text)) return (text: text, paths: const []);
  final refs = _refsAt(text, forComparison: true);
  final body = StringBuffer();
  final paths = <String>[];
  var end = 0;
  for (final ref in refs) {
    body.write(text.substring(end, ref.from));
    paths.add(fileNameOf(ref.path));
    end = ref.to;
  }
  body.write(text.substring(end));
  return (text: body.toString(), paths: paths);
}

/// 輸入框裡畫成小膠囊的一個上傳引用：在草稿裡的位置與膠囊上寫的字。
class Pill extends Attachment {
  const Pill({
    required super.ref,
    required super.path,
    required super.name,
    required super.image,
    required this.from,
    required this.to,
    required this.label,
  });

  final int from;
  final int to;

  /// 圖片照第一次出現的順序寫「图片 1」，其他檔案寫原本的檔名。
  final String label;
}

/// 原本的檔名：拿掉後端存檔時在名稱後面加的標記（`-1a2b3c`）。
String uploadName(String path) {
  final name = fileNameOf(path);
  final stripped = name.replaceFirst(RegExp(r'-[0-9a-f]{6,32}(?=(\.[^.]+)?$)'), '');
  return stripped.isEmpty ? name : stripped;
}

/// 草稿裡每個上傳引用的位置（同一個檔案出現兩次就有兩顆）：輸入框把這幾段畫成小膠囊（縮圖或檔案
/// 圖示加名稱），游標跳過、退格一次刪掉整個引用；草稿裡存的、送出的仍是路徑本身。
List<Pill> pillsOf(String draft) => pillsFor([for (final item in _refsAt(draft)) (ref: item.ref, from: item.from)]);

/// 一串引用（照先後）的小膠囊：圖片照第一次出現的順序寫「图片 N」，其他檔案寫原本的檔名。
List<Pill> pillsFor(List<({String ref, int from})> refs) {
  final images = <String, int>{};
  return [
    for (final (:ref, :from) in refs)
      () {
        final path = ref.replaceFirst(RegExp(r'^@'), '');
        final image = _imageFile.hasMatch(path);
        if (image && !images.containsKey(path)) images[path] = images.length + 1;
        return Pill(
          ref: ref,
          path: path,
          name: fileNameOf(path),
          image: image,
          from: from,
          to: from + ref.length,
          label: image ? '图片 ${images[path]}' : uploadName(path),
        );
      }(),
  ];
}

final _endsWithSpace = RegExp(r'\s$');
final _space = RegExp(r'\s');

/// 送出前：上傳引用前後都要有空白，CLI 才認得出是檔案（輸入框裡小膠囊可以緊貼著字，草稿就會是
/// 「比较@….png和」）。
String spacedRefs(String text) {
  var spaced = '';
  var at = 0;
  for (final (ref: _, path: _, :from, :to) in _refsAt(text)) {
    spaced += text.substring(at, from);
    if (spaced.isNotEmpty && !_endsWithSpace.hasMatch(spaced)) spaced += ' ';
    spaced += text.substring(from, to);
    if (to < text.length && !_space.hasMatch(text[to])) spaced += ' ';
    at = to;
  }
  return spaced + text.substring(at);
}

/// 引用前後的邊界：跟 [_uploadRef] 一樣，前面不接路徑的字、後面不接檔名的字。
String _refPattern(String ref) => '(?<![\\w./-])${RegExp.escape(ref)}(?![\\w-]|\\.\\w)';

/// 拿掉草稿裡的某個引用（連同它後面的一個空白），其餘文字不動。
String withoutRef(String draft, String ref) => draft.replaceAll(RegExp('${_refPattern(ref)}[^\\S\\n]?'), '');

/// 拿掉草稿裡的一段（點了「移除」的那一個小膠囊），連同它後面的一個空白。
String withoutRange(String draft, int from, int to) =>
    draft.substring(0, from) + draft.substring(to).replaceFirst(RegExp(r'^[^\S\n]'), '');

/// 把草稿裡的某個引用換成另一個（標注後的圖換掉原圖）。
String replaceRef(String draft, String from, String to) {
  var replaced = '';
  var at = 0;
  for (final item in _refsAt(draft)) {
    if (item.ref != from) continue;
    replaced += draft.substring(at, item.from) + to;
    at = item.to;
  }
  return replaced + draft.substring(at);
}

/// 把需保留的前段草稿（送出失敗的原文，或編輯排隊訊息前的原草稿）放回目前草稿之前：
/// 若期間未輸入實質內容（空白或換行皆視為未輸入），直接還原 [prefix]；
/// 若已輸入新字，將 [prefix] 接在新字前面並以換行分隔，避免覆蓋剛輸入的內容。
String prependDraft(String prefix, String current) {
  if (current.trim().isEmpty) return prefix;
  return '$prefix\n$current';
}

/// 將 [prefix] 放回 [current] 之前並保留進行中的輸入法組字與游標選取範圍：
/// - 期間未輸入實質內容且無組字時，直接還原 [prefix] 並將游標移至最後；
/// - 期間已輸入新字或正在拼音／注音組字中，將 [prefix] 加換行接在前面，並把原本的 selection 與 composing
///   各往後位移 `prefix.length + 1`，避免網路回應時機打斷組字或讓游標跳到最後。
TextEditingValue prependDraftValue(TextEditingValue current, String prefix) {
  final composing = current.composing;
  final hasComposing = composing.isValid && !composing.isCollapsed;
  if (!hasComposing && current.text.trim().isEmpty) {
    return TextEditingValue(
      text: prefix,
      selection: TextSelection.collapsed(offset: prefix.length),
    );
  }
  final shift = prefix.length + 1;
  final nextText = '$prefix\n${current.text}';
  final selection = current.selection;
  final nextSelection = selection.isValid
      ? selection.copyWith(
          baseOffset: (selection.baseOffset + shift).clamp(0, nextText.length),
          extentOffset: (selection.extentOffset + shift).clamp(0, nextText.length),
        )
      : TextSelection.collapsed(offset: nextText.length);
  final nextComposing = hasComposing
      ? TextRange(
          start: (composing.start + shift).clamp(0, nextText.length),
          end: (composing.end + shift).clamp(0, nextText.length),
        )
      : TextRange.empty;
  return TextEditingValue(text: nextText, selection: nextSelection, composing: nextComposing);
}

/// 剪貼簿類型清單是否包含本機檔案 URL（例如 Finder 拷貝檔案與圖片檔附帶的 `public.file-url`，Windows 檔案總管的 `CF_HDROP`）。
bool hasClipboardFileUrl(Iterable<String> types) {
  for (final raw in types) {
    final lower = raw.toLowerCase();
    if (lower == 'public.file-url' || lower == 'nsfilenamespboardtype' || lower == 'cf_hdrop') return true;
  }
  return false;
}

/// 剪貼簿類型清單是否包含 RTF 富文字格式（Word、Excel、Numbers 複製儲存格或段落時會寫入，即使內容僅為一個網址亦帶有 RTF）。
bool hasClipboardRtf(Iterable<String> types) {
  for (final raw in types) {
    final lower = raw.toLowerCase();
    if (lower == 'public.rtf' ||
        lower == 'public.rtfd' ||
        lower == 'com.apple.flat-rtfd' ||
        lower == 'text/rtf' ||
        lower == 'application/rtf' ||
        lower.contains('rich text') ||
        lower.contains('rtfd')) {
      return true;
    }
  }
  return false;
}

/// 剪貼簿類型清單是否包含明確的網址類型（Safari「拷貝圖像」時會連同圖片資料寫入 `public.url` 等網址類型，Windows 上是
/// `UniformResourceLocatorW`）。
bool hasClipboardUrlType(Iterable<String> types) {
  for (final raw in types) {
    final lower = raw.toLowerCase();
    if (lower == 'public.url' ||
        lower == 'text/uri-list' ||
        lower == 'uniformresourcelocator' ||
        lower == 'uniformresourcelocatorw' ||
        lower == 'weburlswithtitlespboardtype' ||
        lower == 'apple web urls with titles pasteboard type') {
      return true;
    }
  }
  return false;
}

/// 剪貼簿類型清單是否包含富文字格式（RTF、RTFD、HTML；Word、Excel 等複製文字或表格時會連同預覽圖一起寫入；Windows 上是
/// `Rich Text Format`、`HTML Format`）。
bool hasClipboardRichText(Iterable<String> types) {
  if (hasClipboardRtf(types)) return true;
  for (final raw in types) {
    final lower = raw.toLowerCase();
    if (lower == 'public.html' || lower == 'text/html' || lower == 'html format' || lower.contains('apple html')) {
      return true;
    }
  }
  return false;
}

/// 純文字內容是否僅為單一網址（例如 Safari「拷貝圖像」時除圖片資料外會一併附帶圖片網址純文字）。
bool isSinglePasteUrl(String text) {
  final trimmed = text.trim();
  if (trimmed.isEmpty || RegExp(r'\s').hasMatch(trimmed)) return false;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasScheme) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'http' || scheme == 'https') return uri.host.isNotEmpty;
  return scheme == 'data' || scheme == 'blob' || scheme == 'file';
}

/// 貼上的內容是否當成檔案上傳（與 `macos/Runner/AppDelegate.swift` 的 `PasteFiles.shouldReadFiles`、
/// `ios/Runner/AppDelegate.swift` 的 `PasteFiles.upload` 及 `windows/runner/clipboard_files.cpp` 的 `ShouldReadImage`
/// 共用同一套規則，改規則要一起改）：
/// - 剪貼簿帶有檔案 URL（Finder 拷貝的單檔、多檔、圖片檔、資料夾）時一律當檔案處理，不看附帶的檔名文字；
/// - 含有資料夾或非圖片檔案時一律當檔案處理；
/// - 僅有圖片資料時：
///   - 純文字為空（系統截圖、預覽拷貝圖片、Chrome 拷貝圖片 PNG+HTML）時當圖片上傳；
///   - 純文字僅為單一網址，且剪貼簿不含 RTF 類型（`public.rtf`、`text/rtf`、`com.apple.flat-rtfd` 等）或明確帶有網址類型
///     （`public.url`、`text/uri-list`，如 Safari 拷貝圖像）時當圖片上傳；若帶有 RTF 且無網址類型（如 Excel、Word、Numbers
///     複製內容為單一網址的儲存格或段落，附帶預覽圖）則貼純文字；
///   - 同時帶有富文字（RTF、HTML）與純文字（Word、Excel 複製文字或表格附帶預覽圖）時貼純文字；無富文字時當圖片上傳。
/// 未提供 [types] 時（舊版原生殼相容），僅有圖片且附非網址純文字時維持貼純文字。
List<T> pastedFiles<T>(
  List<T> files,
  String text,
  String Function(T file) mimeOf, {
  Iterable<String>? types,
  bool Function(T file)? isDirectory,
}) {
  if (files.isEmpty) return [];
  final typeList = types?.toList();
  if (typeList != null && hasClipboardFileUrl(typeList)) return files;
  final allImages = files.every((file) => !(isDirectory?.call(file) ?? false) && mimeOf(file).startsWith('image/'));
  if (!allImages) return files;
  final trimmed = text.trim();
  if (trimmed.isEmpty) return files;
  if (isSinglePasteUrl(trimmed) && (typeList == null || !hasClipboardRtf(typeList) || hasClipboardUrlType(typeList))) {
    return files;
  }
  if (typeList == null) return [];
  if (hasClipboardRichText(typeList)) return [];
  return files;
}

/// 貼上或拖入資料夾時的提示文字：僅有資料夾時提示不支援上傳資料夾；與檔案一起時上傳檔案並提示已略過資料夾。
String folderUploadNotice({required bool hasRegularFiles, String? lastError}) {
  if (!hasRegularFiles) return '不支持上传文件夹';
  const skipped = '已跳过文件夹（不支持上传文件夹）';
  if (lastError == null || lastError.isEmpty) return skipped;
  return '$lastError；$skipped';
}

final _safeStemChar = RegExp(r'^[\p{L}\p{N}_.-]$', unicode: true);
final _asciiAlnumExt = RegExp(r'^[A-Za-z0-9]{1,8}$');

/// 新會話尚未建立時為記憶體暫存附件產生的虛擬相對路徑（與後端 `server/src/uploads.rs` 的 `split` 同規則）：
/// 去除路徑分隔符、分離 1–8 字元的小寫 ASCII 英數副檔名、保留字母／數字（含中日韓文字）與 `-_.`、其餘字元摺疊為 `-`、
/// 去除首尾 `-` 與 `.`、上限 60 個字元（空時退回 `file`），並接 12 位小寫十六進位標記（與 [existing] 碰撞時重取）。
String stagedUploadPath(String rawName, {math.Random? random, Set<String> existing = const {}}) {
  final base = rawName.split(RegExp(r'[\\/]')).last;
  final dot = base.lastIndexOf('.');
  String rawStem;
  String? ext;
  if (dot > 0) {
    final candidate = base.substring(dot + 1);
    if (_asciiAlnumExt.hasMatch(candidate)) {
      rawStem = base.substring(0, dot);
      ext = candidate.toLowerCase();
    } else {
      rawStem = base;
    }
  } else {
    rawStem = base;
  }
  final clean = StringBuffer();
  var endsWithDash = false;
  for (final rune in rawStem.runes) {
    final ch = String.fromCharCode(rune);
    if (_safeStemChar.hasMatch(ch)) {
      clean.write(ch);
      endsWithDash = rune == 0x2d;
    } else if (!endsWithDash) {
      clean.write('-');
      endsWithDash = true;
    }
  }
  final trimmed = clean.toString().replaceAll(RegExp(r'^[-.]+|[-.]+$'), '');
  final stemRunes = trimmed.runes.take(60);
  final stem = stemRunes.isEmpty ? 'file' : String.fromCharCodes(stemRunes);
  final source = random ?? math.Random.secure();
  while (true) {
    final tag = [for (var i = 0; i < 6; i++) source.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
    final path = '.tap-code/uploads/$stem-$tag${ext != null ? '.$ext' : ''}';
    if (!existing.contains(path)) return path;
  }
}

/// 依副檔名推斷常見上傳檔案的 MIME 類型；未知類型傳回 null。
String? uploadMimeOf(String name) {
  final dot = name.lastIndexOf('.');
  if (dot < 0 || dot == name.length - 1) return null;
  return switch (name.substring(dot + 1).toLowerCase()) {
    'png' => 'image/png',
    'jpg' || 'jpeg' => 'image/jpeg',
    'gif' => 'image/gif',
    'webp' => 'image/webp',
    'pdf' => 'application/pdf',
    'txt' || 'md' || 'log' => 'text/plain',
    'json' => 'application/json',
    _ => null,
  };
}
