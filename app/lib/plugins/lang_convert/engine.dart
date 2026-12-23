// 簡體 → 繁體（臺灣用語）的轉換引擎：語言轉換插件的 Dart 實作。
// 搬自 plugins/default/lang-convert/src/zhtw/engine.ts，演算法、字典與規則都一致，轉出來逐字相同
// （test/plugins/lang_convert_engine_test.dart 搬了網頁端的案例，預期值不改）；字典與規則由 app/tool/zhtw.mjs 從插件
// 產生成 assets/zhtw/zhtw.json（見 load.dart）。
//
// 演算法跟 opencc-js 的 s2twp 一樣，字典也是同一份，但每一段都記下從哪段原文轉來、為什麼這樣轉、還能換成什麼，給轉換
// 預覽點選用。在那之上多做了四件事：
// 1. 閘門：只轉真的是簡體的地方。以分句判斷：含簡體專用字的句子才轉；同一句混著繁體時，繁體字和緊鄰它的簡繁共用字
//    （干、台、后、里⋯）不動。已經是繁體的字，不會被「臺灣用語」再改一次。
// 2. 覆寫：個人詞庫 > 新增用語、兩可用語與例外 > OpenCC。比對的是簡體原文。新增用語若會切斷 OpenCC 認得的詞組（「合并
//    发送」裡的「并发」），就不套用。
// 3. OpenCC：分詞 → 簡轉繁 → 臺灣用語；臺灣用語依規則拿掉錯的、把兩可的改成可選。
// 4. 寫法：日常寫「台」，正式寫「臺」；正式寫法另外套用 TW_PHRASES_FORMAL。
// 標點不在這裡處理（見 punctuation.dart）。
import 'dart:async';

import 'punctuation.dart' show codePoints;

enum ZhTwStyle { everyday, formal }

/// 可以點選的原因：臺灣用語、日常／正式寫法、多義字、個人詞庫。
enum PieceReason { term, style, char, personal }

/// 轉換結果的一段。
class Piece {
  const Piece({required this.source, required this.text, this.options, this.reason, this.chosen = false});

  /// 原文。
  final String source;

  /// 轉換結果。
  final String text;

  /// 能換的寫法，第一個是引擎的預設；沒有就不能點選。
  final List<String>? options;
  final PieceReason? reason;

  /// 用了這則草稿點選過的寫法。
  final bool chosen;
}

class ConvertOptions {
  const ConvertOptions({
    this.style = ZhTwStyle.everyday,
    this.assumeSimplified,
    this.choices = const {},
    this.personal = const {},
  });

  final ZhTwStyle style;

  /// 整則草稿大致是簡體（見 [ZhTwEngine.leansSimplified]）。這時連簡繁同形的片段（「保存」「刷新」）也照簡體轉；否則
  /// 只轉含簡體專用字的地方，繁體原樣保留。
  final bool? assumeSimplified;

  /// 這則草稿點選過的寫法：原文 → 寫法。
  final Map<String, String> choices;

  /// 個人詞庫：簡體原文 → 寫法。
  final Map<String, String> personal;
}

/// 引擎用到的字典與規則（assets/zhtw/zhtw.json，由 app/tool/zhtw.mjs 從插件產生）。
class ZhTwData {
  ZhTwData.fromJson(Map<String, dynamic> json)
    : dicts = (json['dicts'] as Map).cast<String, String>(),
      twPhrasesDropped = _strings(json['rules']['TW_PHRASES_DROPPED']),
      twPhrasesOptional = _strings(json['rules']['TW_PHRASES_OPTIONAL']),
      twPhrasesFormal = _strings(json['rules']['TW_PHRASES_FORMAL']),
      addedTerms = _pairs(json['rules']['ADDED_TERMS']),
      optionalTerms = _pairs(json['rules']['OPTIONAL_TERMS']),
      notAtClauseEnd = _strings(json['rules']['NOT_AT_CLAUSE_END']),
      guards = _strings(json['rules']['GUARDS']),
      charPreferences = {
        for (final MapEntry(:key, :value) in (json['rules']['CHAR_PREFERENCES'] as Map).entries)
          key as String: ((value as List)[0] as String, value[1] as String),
      },
      taiwanMdRequired = _terms(json['rules']['TAIWAN_MD_REQUIRED']),
      taiwanMdSuggested = _terms(json['rules']['TAIWAN_MD_SUGGESTED']),
      taiwanMdExcluded = _strings(json['rules']['TAIWAN_MD_EXCLUDED']),
      candidates = {
        for (final MapEntry(:key, :value) in (json['candidates'] as Map).entries) key as String: _strings(value),
      };

  final Map<String, String> dicts;
  final List<String> twPhrasesDropped;
  final List<String> twPhrasesOptional;
  final List<String> twPhrasesFormal;
  final List<(String, String)> addedTerms;
  final List<(String, String)> optionalTerms;
  final List<String> notAtClauseEnd;
  final List<String> guards;
  final Map<String, (String, String)> charPreferences;

  /// Taiwan.md 用語庫：預設換的、只在預覽可選的，與不採用的鍵。
  final List<(String, List<String>)> taiwanMdRequired;
  final List<(String, List<String>)> taiwanMdSuggested;
  final List<String> taiwanMdExcluded;

  /// 多義字的候選（單字預設之外還能寫成什麼）。
  final Map<String, List<String>> candidates;

  static List<String> _strings(Object? list) => [for (final item in list as List) item as String];
  static List<(String, String)> _pairs(Object? list) => [
    for (final item in list as List) ((item as List)[0] as String, item[1] as String),
  ];
  static List<(String, List<String>)> _terms(Object? list) => [
    for (final item in list as List) ((item as List)[0] as String, _strings(item[1])),
  ];
}

/// 剛好一個字（code point）：詞是一個字一個字接起來比的，空字串、好幾個字的格子對不上任何詞。
bool _oneChar(String? ch) => ch != null && (ch.length == 1 || (ch.length == 2 && ch.runes.first > 0xffff));

/// 以字（code point）為單位找最長的相符詞。整個詞當鍵放進一個 Map，另記每個開頭的字最長的詞有幾個字；找的時候從一個字
/// 開始逐字加長、每次查一次 Map（結果跟一層一個字的字典樹一樣，記憶體少很多）。
class Trie<T extends Object> {
  final _words = <String, T>{};

  /// 開頭的字 → 以它開頭最長的詞有幾個字。
  final _reach = <String, int>{};

  void set(String key, T value) {
    var length = 0;
    var first = '';
    for (final rune in key.runes) {
      if (length == 0) first = String.fromCharCode(rune);
      length++;
    }
    if (length == 0) return;
    _words[key] = value;
    if ((_reach[first] ?? 0) < length) _reach[first] = length;
  }

  ({int end, T value})? longest(List<String> chars, int start, [int? limit]) => _longest(chars, start, limit, 1);

  /// 只找兩字以上的詞組（與只放詞組字典的獨立 Trie 等價，省去重複建立五萬筆詞組索引）。
  ({int end, T value})? longestPhrase(List<String> chars, int start, [int? limit]) => _longest(chars, start, limit, 2);

  ({int end, T value})? _longest(List<String> chars, int start, int? limit, int minLength) {
    final max = limit ?? chars.length;
    if (start >= max || start >= chars.length) return null;
    final first = chars[start];
    if (!_oneChar(first)) return null;
    final reach = _reach[first] ?? 0;
    if (reach < minLength) return null;
    final end = max < start + reach ? max : start + reach;
    ({int end, T value})? best;
    final key = StringBuffer();
    for (var i = start; i < end; i++) {
      final ch = chars[i];
      if (!_oneChar(ch)) break;
      key.write(ch);
      if (i - start + 1 < minLength) continue;
      final value = _words[key.toString()];
      if (value != null) best = (end: i + 1, value: value);
    }
    return best;
  }
}

/// 一本字典（"原 換|原 換"）的項目。
List<(String, String)> _entries(String dict) {
  if (dict.isEmpty) return const [];
  return [
    for (final line in dict.split('|'))
      if (line.indexOf(' ') case final space when space > 0) (line.substring(0, space), line.substring(space + 1)),
  ];
}

/// 建引擎時每處理這麼多筆就看一下時間，做超過 8 毫秒就把主執行緒讓出來（手機上打字不會頓一下）。
const _step = 200;

/// 第二階段（臺灣用語、異體字）的一條規則。
enum _TwKind { term, optional, formal, variant }

typedef _TwRule = ({String out, _TwKind kind});

/// 覆寫：新增用語、兩可用語、例外、個人詞庫。
enum _OverrideKind { added, optional, guard, personal, taiwanMd, taiwanMdSuggested }

typedef _Override = ({_OverrideKind kind, String? out, List<String> more});

/// 第一階段（簡轉繁）的一段。
class _StageOne {
  _StageOne(this.from, this.to, this.out, {required this.phrase});

  final int from;
  final int to;
  final List<String> out;

  /// 由兩字以上的詞組決定的（多義字已經有語境）。
  final bool phrase;

  /// 輸出裡「台」字的位置（日常寫「台」、正式寫「臺」）。
  final tai = <int>[];
}

/// 同形異義字：簡繁都有這個字，但簡體裡另有一個意思、繁體寫成別的字（面／麵、干／幹、里／裡、后／後、只／隻）。詞組把它
/// 換掉，就是簡體的證據。么／麼、着／著、于／於、几／幾 也是。
const _telltale = {
  '么', '着', '于', '几', '面', '干', '里', '后', '只', '系', '松', '冲', '谷', '斗', '范', '余', '制', //
  '复', '征', '志', '卷', '台', '板', '姜', '朴', '舍', '尸', '游', '凶', '郁', '签', '蒙', '胡', '须',
};

/// OpenCC 一律轉換、臺灣繁體也不單獨寫的字（推薦、一萬、確定、別管）；着：臺灣一律寫 著。
const _simplifiedInTaiwan = {'着', '荐', '万', '别', '厂', '叶', '广', '确', '种', '适', '价', '党', '帘', '柜', '腊', '苹', '蜡', '虫'};

/// 單獨出現時預設幾乎不會錯的多義字，不標示（里 → 裡、后 → 後、个 → 個⋯）。
const _quietChars = {'里', '后', '个', '么', '着', '于'};

final _han = RegExp(r'\p{Script=Han}', unicode: true);

const _clauseEnd = {'，', '。', '！', '？', '；', '：', '、', '\n', ',', '.', '!', '?', ';', ':'};

/// 從字典的 STCharacters（「简 繁1 繁2|…」）建出「繁 → 简」單字對照（供對話搜尋共用）。
Map<String, String> foldingFrom(String stCharacters) {
  final map = <String, String>{};
  for (final entry in stCharacters.split('|')) {
    final parts = entry.split(' ');
    if (parts.length < 2) continue;
    final simplified = parts[0];
    final traditional = parts[1];
    if (simplified.isNotEmpty &&
        traditional.isNotEmpty &&
        traditional != simplified &&
        traditional.length == simplified.length &&
        !map.containsKey(traditional)) {
      map[traditional] = simplified;
    }
  }
  return map;
}

/// 轉換引擎（網頁端的 ZhTwEngine）。
class ZhTwEngine {
  ZhTwEngine._(
    this._convertRun,
    this._finish,
    this._isSimplifiedChar,
    this._traditionalOnly,
    this.folding,
  );

  final List<Piece> Function(String text, ConvertOptions options) _convertRun;
  final List<Piece> Function(List<Piece> pieces, Map<String, String> choices) _finish;
  final bool Function(String ch) _isSimplifiedChar;
  final Set<String> _traditionalOnly;

  /// 由同一份 `STCharacters` 抽出的單字「繁 → 简」對照表，避免搜尋再讀一次 `zhtw.json`。
  final Map<String, String> folding;

  List<Piece> pieces(String text, [ConvertOptions options = const ConvertOptions()]) =>
      _finish(_convertRun(text, options), options.choices);

  /// 轉換後的文字（等於 [pieces] 接起來）。
  String convert(String text, [ConvertOptions options = const ConvertOptions()]) =>
      pieces(text, options).map((piece) => piece.text).join();

  /// 有沒有簡體專用字。
  bool hasSimplified(String text) => codePoints(text).any(_isSimplifiedChar);

  /// 簡體專用字比繁體專用字多：整則草稿大致是簡體。
  bool leansSimplified(String text) {
    var balance = 0;
    for (final ch in codePoints(text)) {
      if (_isSimplifiedChar(ch)) {
        balance++;
      } else if (_traditionalOnly.contains(ch)) {
        balance--;
      }
    }
    return balance > 0;
  }
}

/// 建好引擎：字典有五萬多筆，一次建完要一兩百毫秒（手機更久）。[pause] 時每做大約 8 毫秒就把主執行緒讓出來，畫面與輸入
/// 照常反應（網頁端的 createEngineAsync）；測試不必讓。
Future<ZhTwEngine> buildZhTwEngine(ZhTwData d, {bool pause = true}) async {
  final watch = Stopwatch()..start();
  var count = 0;
  Future<void> tick() async {
    if (++count % _step != 0 || !pause || watch.elapsedMilliseconds <= 8) return;
    await Future<void>.delayed(Duration.zero);
    watch.reset();
  }

  final dicts = d.dicts;
  String dict(String name) => dicts[name] ?? '';
  final compat = {for (final (source, target) in _entries(dict('CJK_Compatibility_Ideographs'))) source: target};
  final folding = foldingFrom(dict('STCharacters'));

  // 同一本字典只切一次：分詞與簡轉繁共用同一棵 stageOne 字典樹。
  final entriesByDict = <String, List<(String, String)>>{};
  List<(String, String)> split(String name) => entriesByDict[name] ??= _entries(dict(name));

  // 簡體專用字：STCharacters 的鍵，且不曾出現在任何轉換結果裡（干、台、后、里 這些繁體也用的字不算）。繁體專用字：只
  // 出現在轉換結果、本身不是鍵的字。臺灣的寫法（TWVariants 等的結果）也算繁體。
  final traditionalChars = <String>{};
  final stCharacters = split('STCharacters');
  for (final name in ['STCharacters', 'STPhrases', 'TWVariants', 'TWVariantsPhrases', 'TWPhrases']) {
    for (final (_, target) in split(name)) {
      traditionalChars.addAll(codePoints(target));
      await tick();
    }
  }
  final stKeys = {for (final (key, _) in stCharacters) key};
  final simplifiedOnly = {
    for (final key in stKeys)
      if (!traditionalChars.contains(key)) key,
  };
  final traditionalOnly = <String>{};
  for (final (_, target) in stCharacters) {
    for (final ch in codePoints(target)) {
      if (!stKeys.contains(ch)) traditionalOnly.add(ch);
    }
  }

  /// 跟 opencc-js 的字典群組一樣：同一個鍵，排在前面的字典優先。
  Future<void> loadGroup<T extends Object>(
    Trie<T> trie,
    List<String> names,
    T? Function(String source, String target, int index) value,
  ) async {
    for (var index = names.length - 1; index >= 0; index--) {
      for (final (source, target) in split(names[index])) {
        final v = value(source, target, index);
        if (v != null) trie.set(source, v);
        await tick();
      }
    }
  }

  final singleCharPhrases = <String>{};
  for (final name in const ['STPhrases', 'STPhrases_GeneratedFromRegionalPhrases']) {
    for (final (source, _) in split(name)) {
      if (_oneChar(source)) singleCharPhrases.add(source);
    }
  }
  final stageOne = Trie<String>();
  await loadGroup(stageOne, [
    'STPhrases',
    'STPhrases_GeneratedFromRegionalPhrases',
    'STCharacters',
  ], (source, target, index) => index == 2 && !_oneChar(source) ? null : target);
  final dropped = d.twPhrasesDropped.toSet();
  final optional = d.twPhrasesOptional.toSet();
  final formal = d.twPhrasesFormal.toSet();
  final stageTwo = Trie<_TwRule>();
  await loadGroup<_TwRule>(stageTwo, ['TWPhrases', 'TWVariantsPhrases', 'TWVariants'], (source, target, index) {
    if (index > 0) return (out: target, kind: _TwKind.variant);
    if (dropped.contains(source)) return null;
    return (
      out: target,
      kind: optional.contains(source)
          ? _TwKind.optional
          : formal.contains(source)
          ? _TwKind.formal
          : _TwKind.term,
    );
  });
  final variants = Trie<String>();
  await loadGroup(variants, ['TWVariantsPhrases', 'TWVariants'], (_, target, _) => target);
  entriesByDict.clear();

  final notAtEnd = d.notAtClauseEnd.toSet();
  // 優先順序：規則（有語料根據）> Taiwan.md > OpenCC。同一個鍵後放的覆蓋先放的，所以 Taiwan.md 先放。
  final overrides = Trie<_Override>();
  final excluded = d.taiwanMdExcluded.toSet();
  for (final (key, words) in d.taiwanMdSuggested) {
    if (!excluded.contains(key)) {
      overrides.set(key, (kind: _OverrideKind.taiwanMdSuggested, out: words.first, more: words.sublist(1)));
    }
  }
  for (final (key, words) in d.taiwanMdRequired) {
    if (!excluded.contains(key)) {
      overrides.set(key, (kind: _OverrideKind.taiwanMd, out: words.first, more: words.sublist(1)));
    }
  }
  for (final key in d.guards) {
    overrides.set(key, (kind: _OverrideKind.guard, out: null, more: const []));
  }
  for (final (key, out) in d.optionalTerms) {
    overrides.set(key, (kind: _OverrideKind.optional, out: out, more: const []));
  }
  for (final (key, out) in d.addedTerms) {
    overrides.set(key, (kind: _OverrideKind.added, out: out, more: const []));
  }
  final charPreferences = d.charPreferences;
  final candidateMap = d.candidates;

  return _createZhTwEngine(
    compat: compat,
    folding: folding,
    stKeys: stKeys,
    traditionalChars: traditionalChars,
    simplifiedOnly: simplifiedOnly,
    traditionalOnly: traditionalOnly,
    singleCharPhrases: singleCharPhrases.isEmpty ? const {} : singleCharPhrases,
    stageOne: stageOne,
    stageTwo: stageTwo,
    variants: variants,
    notAtEnd: notAtEnd,
    overrides: overrides,
    charPreferences: charPreferences,
    candidateMap: candidateMap,
  );
}

/// 獨立於 [buildZhTwEngine] 的閉包作用域：確保暫態的 [ZhTwData]（含 1.1 MB 原始字典字串與規則陣列）不會被執行期閉包
/// Context 隱式捕獲，建完即可由 GC 回收。
ZhTwEngine _createZhTwEngine({
  required Map<String, String> compat,
  required Map<String, String> folding,
  required Set<String> stKeys,
  required Set<String> traditionalChars,
  required Set<String> simplifiedOnly,
  required Set<String> traditionalOnly,
  required Set<String> singleCharPhrases,
  required Trie<String> stageOne,
  required Trie<_TwRule> stageTwo,
  required Trie<String> variants,
  required Set<String> notAtEnd,
  required Trie<_Override> overrides,
  required Map<String, (String, String)> charPreferences,
  required Map<String, List<String>> candidateMap,
}) {
  /// 簡繁共用、但在簡體裡另有對應的字（干、台、后、里⋯）。
  bool shared(String ch) => stKeys.contains(ch) && traditionalChars.contains(ch) && !_simplifiedInTaiwan.contains(ch);

  /// 出現就算簡體的字（不看所在的詞）。
  bool isSimplifiedChar(String ch) => simplifiedOnly.contains(ch) || _simplifiedInTaiwan.contains(ch);

  int? longestSegmentEnd(List<String> chars, int start) {
    final hit = stageOne.longestPhrase(chars, start);
    if (hit != null) return hit.end;
    if (singleCharPhrases.isNotEmpty && start < chars.length && singleCharPhrases.contains(chars[start])) {
      return start + 1;
    }
    return null;
  }

  Map<String, String>? personalSource;
  Trie<_Override>? personalTrie;
  Trie<_Override>? personalOverrides(Map<String, String> personal) {
    if (personal.isEmpty) return null;
    if (!identical(personal, personalSource)) {
      personalSource = personal;
      personalTrie = Trie<_Override>();
      for (final MapEntry(:key, :value) in personal.entries) {
        if (key.isNotEmpty) personalTrie!.set(key, (kind: _OverrideKind.personal, out: value, more: const []));
      }
    }
    return personalTrie;
  }

  /// 用字典樹整段替換（給異體字用）。
  String replaceAll(Trie<String> trie, List<String> chars) {
    final out = StringBuffer();
    for (var i = 0; i < chars.length;) {
      final hit = trie.longest(chars, i);
      if (hit != null) {
        out.write(hit.value);
        i = hit.end;
      } else {
        out.write(chars[i]);
        i++;
      }
    }
    return out.toString();
  }

  /// OpenCC 的分詞：字典裡的詞各成一段，其餘連續的字合成一段。
  List<(int, int)> segment(List<String> chars) {
    final segments = <(int, int)>[];
    var unmatched = -1;
    for (var i = 0; i < chars.length;) {
      final end = longestSegmentEnd(chars, i);
      if (end != null) {
        if (unmatched >= 0) {
          segments.add((unmatched, i));
          unmatched = -1;
        }
        segments.add((i, end));
        i = end;
      } else {
        if (unmatched < 0) unmatched = i;
        i++;
      }
    }
    if (unmatched >= 0) segments.add((unmatched, chars.length));
    return segments;
  }

  /// 第一階段：簡轉繁，加上字形偏好；記下 OpenCC 選了「臺」的地方。
  List<_StageOne> stageOneOf(List<String> norm) {
    final parts = <_StageOne>[];
    for (var i = 0; i < norm.length;) {
      final hit = stageOne.longest(norm, i);
      final to = hit != null ? hit.end : i + 1;
      final out = hit != null ? codePoints(hit.value) : [norm[i]];
      final part = _StageOne(i, to, out, phrase: to - i > 1);
      if (out.length == to - i) {
        for (var k = 0; k < out.length; k++) {
          final source = norm[i + k];
          final preference = charPreferences[source];
          if (preference != null && out[k] == preference.$1) out[k] = preference.$2;
          if (source == '台' && out[k] == '臺') part.tai.add(k);
        }
      }
      parts.add(part);
      i = to;
    }
    return parts;
  }

  /// 第一階段輸出裡，由原文「台」轉成「臺」的位置。
  Set<int> taiPositions(List<_StageOne> parts) {
    final positions = <int>{};
    var offset = 0;
    for (final part in parts) {
      for (final k in part.tai) {
        positions.add(offset + k);
      }
      offset += part.out.length;
    }
    return positions;
  }

  /// 「台」的寫法：臺灣用語套完之後還是「臺」、由原文「台」轉來的字，日常寫「台」。chunk 與第一階段輸出逐字對應（從
  /// from 開始）；回傳可選的位置。
  List<int> styleTai(List<String> chunk, int from, Set<int> taiAt, ZhTwStyle style) {
    final positions = <int>[];
    for (var k = 0; k < chunk.length; k++) {
      if (chunk[k] == '臺' && taiAt.contains(from + k)) {
        positions.add(k);
        if (style == ZhTwStyle.everyday) chunk[k] = '台';
      }
    }
    return positions;
  }

  /// 只轉字形（含「台」的寫法），不換臺灣用語：「保留原詞」的寫法。
  String scriptOf(List<String> chars, ZhTwStyle style) {
    final norm = [for (final c in chars) compat[c] ?? c];
    final out = StringBuffer();
    for (final (s, e) in segment(norm)) {
      final one = stageOneOf(norm.sublist(s, e));
      final flat = [for (final part in one) ...part.out];
      final script = codePoints(replaceAll(variants, flat));
      if (script.length == flat.length) styleTai(script, 0, taiPositions(one), style);
      out.write(script.join());
    }
    return out.toString();
  }

  /// OpenCC 的三個階段（分詞、簡轉繁、臺灣用語），每段記下可換的寫法。
  List<Piece> openccPieces(List<String> chars, ZhTwStyle style) {
    final norm = [for (final c in chars) compat[c] ?? c];
    final pieces = <Piece>[];
    for (final (s, e) in segment(norm)) {
      final segNorm = norm.sublist(s, e);
      final segSource = chars.sublist(s, e);
      final one = stageOneOf(segNorm);
      final taiAt = taiPositions(one);
      final flat = <String>[];
      final owner = <int>[];
      for (final (index, part) in one.indexed) {
        for (final ch in part.out) {
          flat.add(ch);
          owner.add(index);
        }
      }

      // 第二階段：臺灣用語與異體字。一個詞若只蓋到第一階段某段的一部分，跟相鄰的詞併成同一段，原文與結果才對得起來。
      final tokens = <({int a, int b, _TwRule? rule})>[];
      for (var k = 0; k < flat.length;) {
        final hit = stageTwo.longest(flat, k);
        if (hit != null) {
          tokens.add((a: k, b: hit.end, rule: hit.value));
          k = hit.end;
        } else {
          tokens.add((a: k, b: k + 1, rule: null));
          k++;
        }
      }
      final groups = <List<({int a, int b, _TwRule? rule})>>[];
      for (final token in tokens) {
        final last = groups.isEmpty ? null : groups.last;
        final lastToken = last?.last;
        if (lastToken != null && owner[lastToken.b - 1] == owner[token.a]) {
          last!.add(token);
        } else {
          groups.add([token]);
        }
      }

      for (final group in groups) {
        final first = owner[group.first.a];
        final last = owner[group.last.b - 1];
        final source = segSource.sublist(one[first].from, one[last].to).join();
        var text = '';
        var other = '';
        PieceReason? reason;
        // 「台」可選的位置（在 text 裡，以字計）。
        final taiChoices = <int>[];
        var textLength = 0;
        for (final token in group) {
          final raw = flat.sublist(token.a, token.b);
          final scriptChars = codePoints(replaceAll(variants, raw));
          if (scriptChars.length == raw.length) styleTai(scriptChars, token.a, taiAt, style);
          final script = scriptChars.join();
          final rule = token.rule;
          String piece;
          if (rule == null || rule.kind == _TwKind.variant) {
            final plainChars = rule != null ? codePoints(rule.out) : [...raw];
            if (plainChars.length == raw.length) {
              for (final k in styleTai(plainChars, token.a, taiAt, style)) {
                taiChoices.add(textLength + k);
              }
            }
            piece = plainChars.join();
            other += piece;
          } else if (rule.kind == _TwKind.term) {
            piece = rule.out;
            other += script;
            reason ??= PieceReason.term;
          } else if (rule.kind == _TwKind.optional) {
            piece = script;
            other += rule.out;
            reason ??= PieceReason.term;
          } else {
            final formalWord = style == ZhTwStyle.formal;
            piece = formalWord ? rule.out : script;
            other += formalWord ? script : rule.out;
            reason ??= PieceReason.style;
          }
          text += piece;
          textLength += codePoints(piece).length;
        }

        if (reason != null) {
          pieces.add(Piece(source: source, text: text, options: [text, other], reason: reason));
          continue;
        }
        // 「台」的寫法：只讓那個字可以點選（OpenCC 的分詞可能把它跟後面的字切成一段：这台电脑 → 台電／腦）。
        if (taiChoices.isNotEmpty) {
          final sourceChars = codePoints(source);
          final textChars = codePoints(text);
          if (sourceChars.length != textChars.length) {
            final swapped = [
              for (final (k, ch) in textChars.indexed) taiChoices.contains(k) ? (ch == '台' ? '臺' : '台') : ch,
            ].join();
            pieces.add(Piece(source: source, text: text, options: [text, swapped], reason: PieceReason.style));
            continue;
          }
          var plainSource = '';
          var plainText = '';
          void flushPlain() {
            if (plainText.isNotEmpty) pieces.add(Piece(source: plainSource, text: plainText));
            plainSource = plainText = '';
          }

          for (final (k, ch) in textChars.indexed) {
            if (taiChoices.contains(k)) {
              flushPlain();
              pieces.add(
                Piece(
                  source: sourceChars[k],
                  text: ch,
                  options: [ch, ch == '台' ? '臺' : '台'],
                  reason: PieceReason.style,
                ),
              );
            } else {
              plainSource += sourceChars[k];
              plainText += ch;
            }
          }
          flushPlain();
          continue;
        }
        // 多義字：由單字預設決定（沒有詞組的語境）、而且真的換了字，才列出候選。了、只、面 這些預設不換的字太常見，
        // 每個都標會滿畫面都是。
        final owners = one.sublist(first, last + 1);
        final only = owners.length == 1 ? owners.first : null;
        final char = only != null && !only.phrase && only.to - only.from == 1 ? segNorm[only.from] : '';
        final candidates = char.isNotEmpty && !_quietChars.contains(char) ? candidateMap[char] : null;
        if (candidates != null && text != char && candidates.contains(text)) {
          final options = [
            text,
            for (final candidate in candidates)
              if (candidate != text) candidate,
          ];
          pieces.add(Piece(source: source, text: text, options: options, reason: PieceReason.char));
          continue;
        }
        pieces.add(Piece(source: source, text: text));
      }
    }
    return pieces;
  }

  /// OpenCC 認得的詞組的邊界：新增用語不能從詞組中間切開。
  List<(int, int)> phraseSpans(List<String> chars) {
    final norm = [for (final c in chars) compat[c] ?? c];
    final spans = <(int, int)>[];
    for (var i = 0; i < norm.length;) {
      final hit = stageOne.longestPhrase(norm, i);
      if (hit != null && hit.end - i > 1) {
        spans.add((i, hit.end));
        i = hit.end;
      } else {
        i++;
      }
    }
    return spans;
  }

  /// 轉一段（確定要轉的）簡體：覆寫優先，其餘交給 OpenCC。
  List<Piece> convertSpan(List<String> chars, ConvertOptions options) {
    final style = options.style;
    final personal = personalOverrides(options.personal);
    final spans = phraseSpans(chars);
    bool cuts(int from, int to) => spans.any(((int, int) span) {
      final (a, b) = span;
      return (a < from && from < b) || (a < to && to < b);
    });
    final pieces = <Piece>[];
    var gap = 0;
    void flush(int end) {
      if (end > gap) pieces.addAll(openccPieces(chars.sublist(gap, end), style));
    }

    for (var i = 0; i < chars.length;) {
      final mine = personal?.longest(chars, i);
      var rule = overrides.longest(chars, i);
      if (rule != null && rule.value.kind != _OverrideKind.guard && cuts(i, rule.end)) rule = null;
      if (rule != null &&
          notAtEnd.contains(chars.sublist(i, rule.end).join()) &&
          !_han.hasMatch(rule.end < chars.length ? chars[rule.end] : '')) {
        rule = (end: rule.end, value: (kind: _OverrideKind.guard, out: null, more: const <String>[]));
      }
      final hit = mine != null && (rule == null || mine.end >= rule.end) ? mine : rule;
      if (hit == null) {
        i++;
        continue;
      }
      flush(i);
      final sourceChars = chars.sublist(i, hit.end);
      final source = sourceChars.join();
      final script = scriptOf(sourceChars, style);
      final kind = hit.value.kind;
      final out = hit.value.out ?? script;
      final more = hit.value.more;
      if (kind == _OverrideKind.guard) {
        pieces.add(Piece(source: source, text: script));
      } else if (kind == _OverrideKind.optional) {
        pieces.add(Piece(source: source, text: script, options: [script, out, ...more], reason: PieceReason.term));
      } else if (kind == _OverrideKind.added) {
        pieces.add(Piece(source: source, text: out, options: [out, ...more, script], reason: PieceReason.term));
      } else if (kind == _OverrideKind.taiwanMd || kind == _OverrideKind.taiwanMdSuggested) {
        // Taiwan.md 不讓 OpenCC 已經做到的在地化退步：先看沒有它時的結果。必換的：結果已經一樣就交給 OpenCC；建議的：
        // 預設維持那個結果，Taiwan.md 的說法只放進選項。
        final opencc = openccPieces(sourceChars, style);
        final base = opencc.map((piece) => piece.text).join();
        final theirs = [out, ...more];
        if (theirs.contains(base)) {
          pieces.addAll(opencc);
        } else if (kind == _OverrideKind.taiwanMd) {
          pieces.add(Piece(source: source, text: out, options: [out, ...more, base], reason: PieceReason.term));
        } else {
          pieces.add(Piece(source: source, text: base, options: [base, ...theirs], reason: PieceReason.term));
        }
      } else {
        // 個人詞庫：另一種寫法是沒有個人詞庫時的結果。
        final base = convertSpan(sourceChars, ConvertOptions(style: style)).map((piece) => piece.text).join();
        final options = base == out ? [out, script] : [out, base];
        pieces.add(
          Piece(
            source: source,
            text: out,
            options: options[0] == options[1] ? null : options,
            reason: PieceReason.personal,
          ),
        );
      }
      i = hit.end;
      gap = i;
    }
    flush(chars.length);
    return pieces;
  }

  /// 簡體的證據有幾個：簡體專用字，加上把「同形異義字」換掉的詞組（方便面、干活、里面）。了解／瞭解、占用／佔用這種
  /// 臺灣兩種都寫的異體不算，否則你自己打的繁體會被當成簡體改掉。
  int simplifiedEvidence(List<String> chars) {
    var count = 0;
    for (var i = 0; i < chars.length;) {
      if (simplifiedOnly.contains(chars[i])) {
        count++;
        i++;
        continue;
      }
      final hit = stageOne.longest(chars, i);
      if (hit != null && hit.end - i > 1) {
        final out = codePoints(replaceAll(variants, codePoints(hit.value)));
        var evidence = false;
        // 詞裡有簡體專用字（出租车、几个的「车」「个」不在詞首，也要算）。
        for (var k = i + 1; k < hit.end; k++) {
          if (simplifiedOnly.contains(chars[k])) evidence = true;
        }
        if (!evidence && out.length == hit.end - i) {
          for (var k = 0; k < out.length; k++) {
            final ch = chars[i + k];
            if ((_telltale.contains(ch) || _simplifiedInTaiwan.contains(ch)) && out[k] != ch) evidence = true;
          }
        }
        if (evidence) count++;
        i = hit.end;
        continue;
      }
      // 不在保留它的詞（草荐、荐居）裡，就是簡體。
      if (_simplifiedInTaiwan.contains(chars[i])) count++;
      i++;
    }
    return count;
  }

  /// 分句判斷要不要轉；同一句混著繁體時，只轉簡體的部分。
  List<Piece> convertRun(String text, ConvertOptions options) {
    final chars = codePoints(text);
    final simplifiedCount = simplifiedEvidence(chars);
    final traditionalCount = chars.where(traditionalOnly.contains).length;
    final mostlySimplified = options.assumeSimplified ?? simplifiedCount > traditionalCount;
    if (simplifiedCount == 0 && options.assumeSimplified != true) return [Piece(source: text, text: text)];

    final pieces = <Piece>[];
    void keep(int from, int to) {
      if (to > from) {
        final s = chars.sublist(from, to).join();
        pieces.add(Piece(source: s, text: s));
      }
    }

    var start = 0;
    for (var i = 0; i <= chars.length; i++) {
      if (i < chars.length && !_clauseEnd.contains(chars[i])) continue;
      final end = i + 1 < chars.length ? i + 1 : chars.length;
      final clause = chars.sublist(start, end);
      final hasS = simplifiedEvidence(clause) > 0;
      final hasT = clause.any(traditionalOnly.contains);
      if (hasS && hasT) {
        // 混著寫：繁體字與緊鄰它的共用字不動，其餘含簡體的片段才轉。
        bool traditional(int k) => k >= 0 && k < clause.length && traditionalOnly.contains(clause[k]);
        final fixed = [
          for (var k = 0; k < clause.length; k++)
            traditionalOnly.contains(clause[k]) || (shared(clause[k]) && (traditional(k - 1) || traditional(k + 1))),
        ];
        var runStart = 0;
        for (var k = 0; k <= clause.length; k++) {
          if (k < clause.length && fixed[k] == fixed[runStart]) continue;
          final run = clause.sublist(runStart, k);
          if (!fixed[runStart] && simplifiedEvidence(run) > 0) {
            pieces.addAll(convertSpan(run, options));
          } else {
            keep(start + runStart, start + k);
          }
          runStart = k;
        }
      } else if (hasS || (!hasT && mostlySimplified)) {
        pieces.addAll(convertSpan(clause, options));
      } else {
        keep(start, end);
      }
      start = end;
    }
    return pieces;
  }

  /// 套用這則草稿點選過的寫法，並把相鄰的純文字段併起來。
  List<Piece> finish(List<Piece> pieces, Map<String, String> choices) {
    final out = <Piece>[];
    for (final piece in pieces) {
      // 選項都一樣（新增用語恰好等於只轉字形的結果）就不必點選。
      var p = piece.options != null && piece.options!.toSet().length < 2
          ? Piece(source: piece.source, text: piece.text)
          : piece;
      final chosen = choices[piece.source];
      if (chosen != null && (p.options?.contains(chosen) ?? false) && chosen != p.text) {
        p = Piece(source: p.source, text: chosen, options: p.options, reason: p.reason, chosen: true);
      }
      final prev = out.isEmpty ? null : out.last;
      if (prev != null && prev.options == null && p.options == null) {
        out[out.length - 1] = Piece(source: prev.source + p.source, text: prev.text + p.text);
      } else {
        out.add(p);
      }
    }
    return out;
  }

  return ZhTwEngine._(convertRun, finish, isSimplifiedChar, traditionalOnly, folding);
}
