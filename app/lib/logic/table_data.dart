// 回覆與檔案預覽裡的 Markdown 表格：數字判讀、排序、挑得出圖表的欄、轉成 CSV 與重排後的原文。都是純函式，畫法在
// ui/markdown_table.dart。
//
// 判讀從嚴：同一欄的每一格（空白與「—」除外）都是認得的數字、單位相同或換算得了，才當成數字欄；有一格不確定（「约 12」
// 「<1」「3–5」、日期、版本號）整欄就照文字處理，也不提供圖表。寧可少一張圖，不畫一張錯的。
import 'dart:math' as math;

/// 資料列滿這麼多列才提供排序、圖表、複製與整頁；更小的表格一眼看得完，不添任何東西。
const tableToolsMinRows = 5;

/// 一個數字：[value] 換成同一類單位的基準（毫秒 → 秒、KB → 位元組），[family] 是哪一類，[unit] 是原本寫的單位，[factor]
/// 是它換成基準的倍數，[decimals] 是原文寫到小數第幾位。
typedef TableNumber = ({double value, String family, String unit, double factor, int decimals});

/// 單位 → （哪一類、換成基準的倍數）。只收看得懂的：「12 月」「3 号」「5 楼」這類帶字的序數不在裡面，照文字處理。
/// 「分」可能是分鐘也可能是分數、「m」可能是公尺也可能是分鐘，各自成一類，不跟時間換算。
final Map<String, (String, double)> _units = {
  '': ('', 1),
  for (final entry in _scales.entries) entry.key: ('', entry.value),
  '%': ('%', 1),
  '％': ('%', 1),
  '‰': ('%', 0.1),
  for (final unit in const ['x', 'X', '×', '倍']) unit: ('倍', 1),
  // 時間：基準是秒。
  'ns': ('s', 1e-9), '纳秒': ('s', 1e-9),
  'us': ('s', 1e-6), 'µs': ('s', 1e-6), 'μs': ('s', 1e-6), '微秒': ('s', 1e-6),
  'ms': ('s', 1e-3), '毫秒': ('s', 1e-3),
  for (final unit in const ['s', 'sec', 'secs', '秒', '秒钟', '秒鐘']) unit: ('s', 1),
  for (final unit in const ['min', 'mins', '分钟', '分鐘']) unit: ('s', 60),
  for (final unit in const ['h', 'hr', 'hrs', 'hour', 'hours', '小时', '小時']) unit: ('s', 3600),
  for (final unit in const ['d', 'day', 'days', '天']) unit: ('s', 86400),
  // 容量：基準是位元組。KB 與 KiB 混著寫的很多，一律照 1024。
  for (final unit in const ['B', 'byte', 'bytes', 'Bytes', '字节', '位元組']) unit: ('B', 1),
  for (final (index, names) in const [
    ['KB', 'kB', 'kb', 'KiB'],
    ['MB', 'mb', 'MiB'],
    ['GB', 'gb', 'GiB'],
    ['TB', 'tb', 'TiB'],
  ].indexed)
    for (final unit in names) unit: ('B', math.pow(1024, index + 1).toDouble()),
  'bps': ('bps', 1), 'Kbps': ('bps', 1e3), 'kbps': ('bps', 1e3), 'Mbps': ('bps', 1e6), 'Gbps': ('bps', 1e9),
  'Hz': ('Hz', 1), 'kHz': ('Hz', 1e3), 'MHz': ('Hz', 1e6), 'GHz': ('Hz', 1e9),
  'mm': ('米', 1e-3), 'cm': ('米', 1e-2), 'km': ('米', 1e3), '毫米': ('米', 1e-3), '厘米': ('米', 1e-2), '米': ('米', 1), //
  '千米': ('米', 1e3), '公里': ('米', 1e3),
  'mg': ('g', 1e-3),
  'g': ('g', 1),
  'kg': ('g', 1e3),
  '克': ('g', 1),
  '千克': ('g', 1e3),
  '公斤': ('g', 1e3),
  '吨': ('g', 1e6),
  'token': ('tokens', 1),
  'tokens': ('tokens', 1),
  'Token': ('tokens', 1),
  'Tokens': ('tokens', 1),
  'tok': ('tokens', 1),
  // 只跟自己比的單位。
  for (final unit in const [
    ...['个', '個', '次', '条', '條', '行', '项', '項', '人', '人次', '页', '頁', '份', '台', '臺', '步', '轮', '輪', '字', '字符'],
    ...['字元', '词', '詞', '张', '張', '件', '家', '种', '種', '位', '名', '只', '层', '層', '场', '場', '块', '塊', '篇', '笔'],
    ...['筆', '例', '列', '组', '組', '段', '句', '本', '辆', '分', '元', '美元', '港元', '欧元', '日元', '核', '线程', '星', '岁'],
    ...['文件', '用例', '度', '℃', '°C', '°F', '°', '升', 'L', 'mL', 'ml', 'm', 'px', 'pt', 'em', 'rem', 'dp', 'V', 'A', 'W'],
    ...['kW', 'kWh', 'mAh', 'dB', 'pp', '百分点', '个百分点', 'QPS', 'qps', 'TPS', 'tps', 'RPS', 'rps', 'FPS', 'fps', 'IOPS'],
    ...['RPM', 'rpm', 'TPM', 'req', 'reqs', 'ops', 'lines', 'files', 'USD', 'CNY', 'RMB', 'EUR'],
  ])
    unit: (unit, 1),
};

/// 大數的寫法，可以單獨用（1.2k、3 万），也可以接在計數的單位前面（3 万次、12k tokens）。
const _scales = {'k': 1e3, 'K': 1e3, 'M': 1e6, '千': 1e3, '万': 1e4, '萬': 1e4, '百万': 1e6, '千万': 1e7, '亿': 1e8, '億': 1e8};

final _numberPattern = RegExp(
  r'^([+\-−－])?\s*((?:US|HK|NT|S)?\$|[¥￥€£])?\s*((?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?|\.\d+)\s*(\S.*)?$',
);

/// 每單位的寫法（12 MB/s、30 次/分钟）。
final _perPattern = RegExp(r'^(.+?)\s*/\s*(s|sec|秒|min|分|分钟|h|小时|天|日|周|月|年|次)$');

(String, double)? _unitOf(String unit) {
  final known = _units[unit];
  if (known != null) return known;
  final per = _perPattern.firstMatch(unit);
  if (per != null) {
    final base = _unitOf(per[1]!);
    if (base == null) return null;
    final time = const {'sec': 's', '秒': 's', '分钟': 'min', '分': 'min', '小时': 'h', '日': '天'}[per[2]!] ?? per[2]!;
    return ('${base.$1}/$time', base.$2);
  }
  for (final scale in const ['百万', '千万', '千', '万', '萬', '亿', '億', 'k', 'K', 'M']) {
    if (!unit.startsWith(scale)) continue;
    final rest = _units[unit.substring(scale.length).trimLeft()];
    // 只接計數的單位：「万 ms」這種寫法不認。
    if (rest != null && rest.$2 == 1 && rest.$1.isNotEmpty && rest.$1 != 's' && rest.$1 != 'B') {
      return (rest.$1, _scales[scale]!);
    }
  }
  return null;
}

/// 沒有資料的一格：空白、各種橫線、N/A。「无」可能是 0 也可能是沒有資料，不算。
bool isTableBlank(String cell) =>
    const {'', '-', '--', '—', '——', '–', '－', '/', 'n/a', 'na', 'null', '暂无'}.contains(cell.trim().toLowerCase());

/// 一格的字判讀成數字；認不得（或不確定）就是 null。
TableNumber? parseTableNumber(String cell) {
  final match = _numberPattern.firstMatch(cell.trim().replaceAll('\u00a0', ' '));
  if (match == null) return null;
  final digits = match[3]!.replaceAll(',', '');
  // 「007」「0123」是代號，不是數字。
  if (digits.length > 1 && digits.startsWith('0') && !digits.startsWith('0.')) return null;
  var value = double.tryParse(digits.startsWith('.') ? '0$digits' : digits);
  if (value == null || !value.isFinite) return null;
  final unit = (match[4] ?? '').trim();
  final found = _unitOf(unit);
  if (found == null) return null;
  var family = found.$1;
  final currency = match[2];
  if (currency != null) {
    // 貨幣後面只接得了大數的寫法（$1.2M、¥3 万）。
    if (family.isNotEmpty) return null;
    family = currency == '￥' ? '¥' : currency;
  }
  if (match[1] != null && match[1] != '+') value = -value;
  final point = digits.indexOf('.');
  return (
    value: value * found.$2,
    family: family,
    unit: unit,
    factor: found.$2,
    decimals: point < 0 ? 0 : digits.length - point - 1,
  );
}

/// 一欄都是數字時的內容：每一列換成基準之後的值（沒有資料是 null）。
class TableNumbers {
  const TableNumbers({
    required this.values,
    required this.family,
    required this.unit,
    required this.factor,
    required this.decimals,
  });

  final List<double?> values;
  final String family;

  /// 整欄寫的都是同一個單位時就是它；混著寫（800 ms、1.2 s）時是 null。
  final String? unit;
  final double factor;
  final int decimals;
}

/// 代號、日期與版本這類欄：就算每一格都是數字，也不拿來畫圖；排序照文字裡的數字段比（3.9 在 3.11 前面）。
final _codeHeader = RegExp(
  r'^(#|no\.?|id|rank|index|序号|序號|编号|編號|排名|名次|行号|行號)$|版本|version|日期|年份|端口|\bport\b|\bid\b|工号|学号|邮编|电话|哈希|\bhash\b',
  caseSensitive: false,
);

/// 只數第幾列的欄（「#」「序号」）。
final _indexHeader = RegExp(r'^(#|no\.?|index|序号|序號|编号|編號)$', caseSensitive: false);

/// 表頭最後的括號（「耗时 (ms)」）。
final _headerUnit = RegExp(r'[(（]\s*([^()（）]+?)\s*[)）]\s*$');

/// 一欄：表頭、每一格的字（不含表頭），與判讀出來的數字。
class TableColumnData {
  TableColumnData(this.header, this.cells);

  final String header;
  final List<String> cells;

  bool get _isCode => _codeHeader.hasMatch(header.trim());

  /// 整欄都是數字時的內容；有一格不確定就是 null。
  late final TableNumbers? numbers = _isCode ? null : _read();

  TableNumbers? _read() {
    final parsed = <TableNumber?>[];
    String? family;
    for (final cell in cells) {
      if (isTableBlank(cell)) {
        parsed.add(null);
        continue;
      }
      final number = parseTableNumber(cell);
      if (number == null) return null;
      parsed.add(number);
      // 沒寫單位的 0 跟哪一種單位都不衝突（「0」「12 ms」）。
      if (number.value == 0 && number.unit.isEmpty) continue;
      family ??= number.family;
      if (family != number.family) return null;
    }
    final filled = [for (final number in parsed) ?number];
    if (filled.isEmpty) return null;
    final units = {
      for (final number in filled)
        if (number.value != 0 || number.unit.isNotEmpty) number.unit,
    };
    var unit = units.length > 1 ? null : units.firstOrNull ?? '';
    var kind = family ?? '';
    var factor = 1.0;
    var scale = 1.0;
    if (unit != null && unit.isNotEmpty) {
      factor = filled.firstWhere((number) => number.unit == unit).factor;
    } else if (unit == '' && kind.isEmpty) {
      // 單位寫在表頭：「耗时 (ms)」底下的 12 就是 12 毫秒。
      final written = _headerUnit.firstMatch(header)?[1];
      final found = written == null ? null : _unitOf(written);
      if (found != null) (unit, kind, factor, scale) = (written, found.$1, found.$2, found.$2);
    }
    return TableNumbers(
      values: [for (final number in parsed) number == null ? null : number.value * scale],
      family: kind,
      unit: unit,
      factor: factor,
      decimals: filled.fold(0, (most, number) => math.max(most, number.decimals)),
    );
  }

  /// 畫得成圖表：至少兩個數字，沒有負值（共用的圖表一律從 0 起）。
  bool get chartable {
    final values = numbers?.values;
    if (values == null) return false;
    var count = 0;
    for (final value in values) {
      if (value == null) continue;
      if (value < 0) return false;
      count++;
    }
    return count >= 2;
  }
}

/// 一次排序：哪一欄、是不是降序。null 是原本的順序。
typedef TableSort = ({int column, bool descending});

/// 點了 [column] 的表頭之後的排序：升序 → 降序 → 還原。點另一欄從升序開始。
TableSort? nextTableSort(TableSort? current, int column) => switch (current) {
  null => (column: column, descending: false),
  (column: final at, descending: _) when at != column => (column: column, descending: false),
  (column: _, descending: false) => (column: column, descending: true),
  _ => null,
};

/// 最後幾列的「合计」「平均」：排序時留在最後，也不畫進圖表（混在一起比，其他各項都會縮成一小截）。
final _summaryLabel = RegExp(
  r'^(合计|合計|总计|總計|总和|總和|小计|小計|平均|平均值|均值|汇总|匯總|total|sum|average|avg\.?|mean|overall)\s*[:：]?$',
  caseSensitive: false,
);

/// 一張表的資料：各欄的字。[rows] 不含表頭；比表頭短的列補空白。
class TableData {
  TableData(List<String> header, List<List<String>> rows)
    : rowCount = rows.length,
      columns = [
        for (final (c, name) in header.indexed)
          TableColumnData(name, [for (final row in rows) c < row.length ? row[c] : '']),
      ];

  final int rowCount;
  final List<TableColumnData> columns;

  /// 從第幾列起是合計（沒有時等於 [rowCount]）。
  late final int bodyCount = () {
    if (columns.isEmpty) return rowCount;
    var at = rowCount;
    while (at > 0 && _summaryLabel.hasMatch(columns.first.cells[at - 1].trim())) {
      at--;
    }
    return at < 2 ? rowCount : at;
  }();

  /// 圖表的名稱用哪一欄：第一欄；第一欄只是「#」「序号」、第二欄是文字時用第二欄。
  late final int labelColumn =
      columns.length > 1 && _indexHeader.hasMatch(columns.first.header.trim()) && columns[1].numbers == null ? 1 : 0;

  /// 畫得成圖表的欄（不含當作名稱的那一欄）。空的就不提供圖表。
  late final List<int> chartColumns = [
    for (final (c, column) in columns.indexed)
      if (c != labelColumn && column.chartable) c,
  ];

  /// 名稱像時間序列（日期、月份、星期、第幾周…）：圖表先畫折線，不然先畫長條。
  late final bool timeline =
      bodyCount >= 3 && columns[labelColumn].cells.take(bodyCount).every((label) => _timeLabel.hasMatch(label.trim()));

  /// 照 [sort] 排好的列（原本是第幾列）。沒有資料的排最後，不管升序降序；一樣大的照原本的先後。
  List<int> order(TableSort? sort) {
    final all = List.generate(rowCount, (row) => row);
    if (sort == null || sort.column >= columns.length) return all;
    final column = columns[sort.column];
    final compare = _comparator(column, descending: sort.descending);
    final body = all.sublist(0, bodyCount)
      ..sort((a, b) {
        final by = compare(a, b);
        return by != 0 ? by : a - b;
      });
    return [...body, ...all.sublist(bodyCount)];
  }

  int Function(int a, int b) _comparator(TableColumnData column, {required bool descending}) {
    final sign = descending ? -1 : 1;
    final numbers = column.numbers;
    if (numbers != null) {
      return (a, b) {
        final (x, y) = (numbers.values[a], numbers.values[b]);
        if (x == null || y == null) return (x == null ? 1 : 0) - (y == null ? 1 : 0);
        return sign * x.compareTo(y);
      };
    }
    // 數字與文字混著的欄：認得的數字（同一類單位）照大小排在前面，其餘的字接在後面，沒有資料的最後。
    final parsed = column._isCode ? const <TableNumber?>[] : [for (final cell in column.cells) parseTableNumber(cell)];
    final families = {
      for (final number in parsed)
        if (number != null) number.family,
    };
    TableNumber? number(int row) => families.length == 1 ? parsed[row] : null;
    int rank(int row) => isTableBlank(column.cells[row])
        ? 2
        : number(row) != null
        ? 0
        : 1;
    return (a, b) {
      final (x, y) = (rank(a), rank(b));
      if (x != y) return x - y;
      if (x == 2) return 0;
      return sign *
          (x == 0
              ? number(a)!.value.compareTo(number(b)!.value)
              : compareNatural(column.cells[a].trim(), column.cells[b].trim()));
    };
  }

  /// 轉成 CSV（RFC 4180 的跳脫：有逗號、引號、換行的格子加引號，裡面的引號寫兩次）。
  String csv(List<int> order) {
    final out = [
      [for (final column in columns) column.header],
      for (final row in order) [for (final column in columns) column.cells[row]],
    ];
    return out.map((row) => row.map(csvField).join(',')).join('\n');
  }
}

String csvField(String value) =>
    value.contains(RegExp('[,"\r\n]')) || value != value.trim() ? '"${value.replaceAll('"', '""')}"' : value;

/// 表格的原文照 [order] 重排：[source] 是原文的每一行（表頭、分隔列、資料列），每一行照抄，不重新排版。
String reorderTableSource(List<String> source, List<int> order) =>
    [...source.take(2), for (final row in order) source[row + 2]].map((line) => line.trimRight()).join('\n');

final _timeLabel = RegExp(
  r'^(\d{4}\s*[-/.年]\s*\d{1,2}(\s*[-/.月]\s*\d{1,2}\s*[日号]?|\s*月)?([ T]\d{1,2}:\d{2}(:\d{2})?)?'
  r'|\d{4}\s*年?|\d{1,2}\s*[-/]\s*\d{1,2}|\d{1,2}\s*月(\s*\d{1,2}\s*[日号])?|\d{1,2}\s*[日号]|\d{1,2}:\d{2}(:\d{2})?'
  r'|(\d{1,2}|[一二三四五六七八九十]{1,2})\s*月份?'
  r'|(\d{4}\s*)?Q[1-4]|第\s*[\d一二三四五六七八九十]+\s*(天|日|周|週|月|季度|季|年|轮|輪|次|步)|(周|週|星期|礼拜)[一二三四五六日天]'
  r'|(Mon|Tue|Wed|Thu|Fri|Sat|Sun|Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\.?)$',
  caseSensitive: false,
);

/// 照一般人的習慣比文字：連續的數字當成一個數（「2 月」在「10 月」前面、3.9 在 3.11 前面），其餘不分大小寫照字比。
int compareNatural(String a, String b) {
  final (x, y) = (a.toLowerCase(), b.toLowerCase());
  var (i, j) = (0, 0);
  while (i < x.length && j < y.length) {
    if (_digit(x, i) && _digit(y, j)) {
      final (from, to) = (i, j);
      while (i < x.length && _digit(x, i)) {
        i++;
      }
      while (j < y.length && _digit(y, j)) {
        j++;
      }
      // 位數可能很長（雜湊、編號），去掉前面的 0 之後先比長度再比字。
      final p = x.substring(from, i).replaceFirst(_leadingZeros, '');
      final q = y.substring(to, j).replaceFirst(_leadingZeros, '');
      final by = p.length != q.length ? p.length - q.length : p.compareTo(q);
      if (by != 0) return by;
      continue;
    }
    final by = x.codeUnitAt(i) - y.codeUnitAt(j);
    if (by != 0) return by;
    i++;
    j++;
  }
  final by = (x.length - i) - (y.length - j);
  return by != 0 ? by : a.compareTo(b);
}

final _leadingZeros = RegExp(r'^0+(?=\d)');

bool _digit(String text, int at) {
  final unit = text.codeUnitAt(at);
  return unit >= 0x30 && unit <= 0x39;
}

/// 圖表的刻度用什麼單位寫：[factor] 是它換成基準的倍數。
class TableScale {
  const TableScale({required this.family, required this.unit, required this.factor, required this.decimals});

  final String family;
  final String unit;
  final double factor;
  final int decimals;

  /// [numbers] 畫在同一張圖上時的單位（要同一類）：寫法都一樣就照原本的；混著寫時，時間與容量挑最大值用得上的那一級，
  /// 其他的照基準寫。
  factory TableScale.of(List<TableNumbers> numbers) {
    final first = numbers.first;
    final decimals = numbers.fold(0, (most, each) => math.max(most, each.decimals));
    final unit = first.unit;
    if (unit != null && numbers.every((each) => each.unit == unit)) {
      return TableScale(family: first.family, unit: unit, factor: first.factor, decimals: decimals);
    }
    var most = 0.0;
    for (final each in numbers) {
      for (final value in each.values) {
        if (value != null) most = math.max(most, value);
      }
    }
    final steps = _steps[first.family];
    if (steps == null) {
      final plain = first.family.isEmpty || _currencies.contains(first.family) ? '' : first.family;
      return TableScale(family: first.family, unit: plain, factor: 1, decimals: decimals);
    }
    final best = steps.lastWhere((step) => step.$2 <= most, orElse: () => steps.first);
    return TableScale(family: first.family, unit: best.$1, factor: best.$2, decimals: math.max(1, decimals));
  }

  static const _steps = {
    's': [('µs', 1e-6), ('ms', 1e-3), ('s', 1.0), ('min', 60.0), ('h', 3600.0)],
    'B': [('B', 1.0), ('KB', 1024.0), ('MB', 1048576.0), ('GB', 1073741824.0), ('TB', 1099511627776.0)],
  };

  static const _currencies = {r'$', r'US$', r'HK$', r'NT$', r'S$', '¥', '€', '£'};

  /// 基準的值換成這個單位的數。
  double shown(double value) => value / factor;

  /// 這個單位的數寫成字（刻度、讀數）：千分位、最多三位小數，後面接單位。
  String write(double shown) {
    // 刻度是上限的一半，位數可能比資料多一位。
    final digits = shown.abs() >= 1000
        ? math.min(2, decimals)
        : math.min(3, math.max(decimals, shown.abs() < 10 ? 2 : 1));
    var text = shown.toStringAsFixed(digits);
    if (text.contains('.')) text = text.replaceFirst(RegExp(r'\.?0+$'), '');
    final point = text.indexOf('.');
    final whole = point < 0 ? text : text.substring(0, point);
    text = whole.replaceAllMapped(RegExp(r'\B(?=(\d{3})+$)'), (_) => ',') + (point < 0 ? '' : text.substring(point));
    final money = _currencies.contains(family) ? family : '';
    final gap =
        unit.isEmpty || const {'%', '％', '‰', 'x', 'X', '×', '℃', '°C', '°F', '°', 'k', 'K', 'M'}.contains(unit);
    return '$money$text${gap ? '' : ' '}$unit';
  }
}
