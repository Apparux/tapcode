// 整套 Flutter 測試只編譯一次：把 test/ 底下的測試檔合成幾個入口（test/_test_all_<n>.dart）交給 flutter test。
//
// 逐檔跑時 flutter test 替每個檔各編譯一次、各開一個 flutter_tester，每個檔都要重新載入整個程式與字型；合成入口之後只編譯
// 幾次、只開幾個程序。每個檔包成一個 group，名稱是原本的檔案路徑（tool/test_all_group.dart），截圖照原本的位置找。
//
// 用法（tool/test_all.sh 會切到 app/、補上 PATH，再跑 dart tool/test_all.dart）：
//   tool/test_all.sh [--shards N] [-j K] [--durations 檔] [--per-file] [--out 資料夾] [--keep] [--from 報告] [--list]
//                    [測試檔或資料夾…] [-- flutter test 的參數…]
//   --shards N       入口分成幾份（未給時依 -j 決定：有逐檔測試且 -j >= 3 時取 -j - 1，留一條併發從一開始跑逐檔測試；
//                    其餘取 -j，且檔少時自動減少入口數，每份至少約 15 秒）
//   -j K             同時跑幾個程序（flutter test 的 -j，未給時由 [resolveDefaultJobs] 依 WEB_SLOT_HELD 與核心數推算）
//   --durations 檔   以指定的耗時表（durations.tsv，每行「毫秒\t檔案路徑」）覆寫內建權重
//   --per-file       照舊逐檔跑（flutter test 原本的跑法，對照用；不給 -j 時用 flutter test 的預設）
//   --out            結果寫到哪（預設 build/test_all）：report.json（flutter test 的 JSON 報告）、results.tsv（每一項的結果）、
//                    failures.txt（失敗的「檔案路徑 :: 測試名稱」）、durations.tsv（每個檔的耗時）
//   --keep           跑完留著產生的入口檔（找問題用；平常跑完就刪）
//   --from 報告      不跑測試，只把一份現成的 JSON 報告（flutter test --file-reporter json:報告）整理成 results.tsv 與 failures.txt
//   --list           不跑測試，列出每個檔合併（merge）還是逐檔跑（single）與原因
// 路徑都從 app/ 算起。
// 最後一行跟 flutter test 一樣是「+通過 ~略過 -失敗」。
//
// 不合併、照舊一個檔一個程序跑的（跟合併入口一起交給同一次 flutter test）：tool/test_all_exclude.txt 列的檔（合在一起時
// 結果會變，原因寫在那裡），以及 [_cannotMerge] 自動認出來的檔（--list 列出全部與原因）。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

// 不在 web-slot 排隊槽內時維持保守的 -j 2，避免開發機或未排隊執行時耗盡記憶體；
// 經 web-slot 執行時依 WEB_SLOT_HELD 與邏輯核心數自動推算：佔兩槽（both）取核心數、佔單槽（1／2）取核心數一半（均至少 2）。
const defaultJobs = 2;

/// 未指定 `-j` 時的預設併發數：
/// - `WEB_SLOT_HELD=both`（獨佔兩槽）：等於邏輯核心數（至少 [defaultJobs]）；
/// - `WEB_SLOT_HELD=1` 或 `2`（單槽，可能與另一槽並排）：邏輯核心數的一半（至少 [defaultJobs]）；
/// - 其他或未設定（開發者本機等）：維持安全的 [defaultJobs]。
int resolveDefaultJobs({int? processors, String? slotHeld}) {
  final cores = processors ?? Platform.numberOfProcessors;
  final held = (slotHeld ?? Platform.environment['WEB_SLOT_HELD'] ?? '').trim();
  if (held == 'both') return math.max(defaultJobs, cores);
  if (held == '1' || held == '2') return math.max(defaultJobs, cores ~/ 2);
  return defaultJobs;
}

const _entryPrefix = '_test_all_';
const _usage =
    '用法：tool/test_all.sh [--shards N] [-j K] [--durations 檔] [--per-file] [--out 資料夾] [--keep] [--from 報告.json] '
    '[--list] [測試檔或資料夾…] [-- flutter test 的參數…]（說明見 tool/test_all.dart 開頭）';

Future<void> main(List<String> args) async {
  final options = _Options.parse(args);
  if (options == null) {
    exitCode = 64;
    return;
  }
  final app = File.fromUri(Platform.script).parent.parent;
  Directory.current = app;
  if (options.from case final from?) {
    // 只整理一份現成的 JSON 報告（例如 main 上 flutter test --file-reporter json:… 寫的），方便兩份 results.tsv 對照。
    _write(_Results.read(File(from), app), Directory(options.out)..createSync(recursive: true), null);
    return;
  }
  final files = _testFiles(options.paths);
  if (files.isEmpty) {
    stderr.writeln('找不到測試檔（*_test.dart）。');
    exitCode = 66;
    return;
  }
  if (options.list) {
    // 只列出哪些檔合併、哪些逐檔跑（與原因），不跑。
    for (final (file, reason) in _classify(files)) {
      stdout.writeln(reason == null ? 'merge\t$file' : 'single\t$file\t$reason');
    }
    return;
  }

  final out = Directory(options.out)..createSync(recursive: true);
  final report = File('${out.path}/report.json');
  if (report.existsSync()) report.deleteSync();
  _removeEntries();
  final entries = <String>[];
  final single = <String>[];
  final effectiveJobs = options.jobs ?? resolveDefaultJobs();
  if (!options.perFile) {
    final merged = <String>[];
    for (final (file, reason) in _classify(files)) {
      (reason == null ? merged : single).add(file);
    }
    final durations = _loadDurations(options.durations);
    final weights = {for (final file in files) file: _weightOf(file, durations)};
    var shardCount = options.shards ?? (single.isNotEmpty && effectiveJobs >= 3 ? effectiveJobs - 1 : effectiveJobs);
    if (options.shards == null && merged.isNotEmpty) {
      // 小量相關測試不必拆成過多入口徒增編譯時間，依總預估耗時自動減少入口數（每份至少約 15 秒）。
      final totalMs = merged.fold<int>(0, (sum, file) => sum + (weights[file] ?? 0));
      final suggested = math.max(1, (totalMs / 15000).ceil());
      shardCount = math.min(shardCount, suggested);
    }
    for (final (index, shard) in _split(merged, shardCount, weights).indexed) {
      final path = 'test/$_entryPrefix$index.dart';
      File(path).writeAsStringSync(_entry(shard, app));
      entries.add(path);
    }
    // 逐檔測試也依預估耗時由重到輕排程，讓耗時最長的逐檔測試儘早啟動，縮短尾段等待。
    single.sort((a, b) {
      final diff = (weights[b] ?? 0).compareTo(weights[a] ?? 0);
      return diff != 0 ? diff : a.compareTo(b);
    });
    stdout.writeln(
      '合併 ${merged.length} 個測試檔成 ${entries.length} 個入口，逐檔跑 ${single.length} 個，併發 -j $effectiveJobs（--list 列出各檔與原因）',
    );
  }

  final flutterArgs = [
    'test',
    if (options.jobs != null) '-j${options.jobs}' else if (!options.perFile) '-j$effectiveJobs',
    '--file-reporter',
    'json:${report.path}',
    if (options.perFile) ...options.paths else ...[...entries, ...single],
    ...options.rest,
  ];
  final watch = Stopwatch()..start();
  int code;
  final interrupt = ProcessSignal.sigint.watch().listen((_) {});
  try {
    final process = await Process.start('flutter', flutterArgs, mode: ProcessStartMode.inheritStdio);
    code = await process.exitCode;
  } finally {
    await interrupt.cancel();
    if (!options.keep) _removeEntries();
  }
  watch.stop();
  if (!report.existsSync()) {
    stderr.writeln('flutter test 沒有寫出報告（${report.path}），結束碼 $code。');
    exitCode = code == 0 ? 1 : code;
    return;
  }
  _write(_Results.read(report, app), out, watch.elapsed);
  exitCode = code;
}

void _write(_Results results, Directory out, Duration? elapsed) {
  File('${out.path}/results.tsv').writeAsStringSync(results.tsv());
  File('${out.path}/failures.txt').writeAsStringSync(results.failures.map((name) => '$name\n').join());
  File('${out.path}/durations.tsv').writeAsStringSync(results.durationsTsv());
  stdout.writeln('失敗的測試（${results.failures.length} 項）已寫到 ${out.path}/failures.txt，每一項的結果在 results.tsv。');
  stdout.writeln('${elapsed == null ? '' : '${_clock(elapsed)} '}${results.summary()}');
}

class _Options {
  _Options({
    required this.shards,
    required this.jobs,
    required this.durations,
    required this.perFile,
    required this.out,
    required this.keep,
    required this.from,
    required this.list,
    required this.paths,
    required this.rest,
  });

  final int? shards;
  final int? jobs;
  final String? durations;
  final bool perFile;
  final String out;
  final bool keep;
  final String? from;
  final bool list;
  final List<String> paths;
  final List<String> rest;

  static _Options? parse(List<String> args) {
    int? shards;
    int? jobs;
    String? durations;
    var perFile = false;
    var out = 'build/test_all';
    var keep = false;
    String? from;
    var list = false;
    final paths = <String>[];
    final rest = <String>[];
    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      String value() {
        if (i + 1 >= args.length) throw FormatException('$arg 後面要接一個值');
        return args[++i];
      }

      try {
        switch (arg) {
          case '--':
            rest.addAll(args.skip(i + 1));
            i = args.length;
          case '--shards':
            shards = int.parse(value());
          case '-j' || '--concurrency':
            jobs = int.parse(value());
          case _ when arg.startsWith('-j') && int.tryParse(arg.substring(2)) != null:
            jobs = int.parse(arg.substring(2));
          case '--durations':
            durations = value();
          case '--per-file':
            perFile = true;
          case '--out':
            out = value();
          case '--keep':
            keep = true;
          case '--from':
            from = value();
          case '--list':
            list = true;
          case '-h' || '--help':
            stdout.writeln(_usage);
            exit(0);
          case _ when arg.startsWith('-'):
            throw FormatException('不認得的參數 $arg（給 flutter test 的參數放在 -- 後面）');
          default:
            paths.add(arg);
        }
      } on FormatException catch (error) {
        stderr.writeln(error.message);
        return null;
      }
    }
    if ((shards != null && shards < 1) || (jobs != null && jobs < 1)) {
      stderr.writeln('--shards、-j 要是正整數');
      return null;
    }
    return _Options(
      shards: shards,
      jobs: jobs,
      durations: durations,
      perFile: perFile,
      out: out,
      keep: keep,
      from: from,
      list: list,
      paths: paths,
      rest: rest,
    );
  }
}

/// test/ 底下（或給的檔、資料夾裡）的 *_test.dart，路徑從 app/ 算起、排好順序。
List<String> _testFiles(List<String> paths) {
  final found = <String>{};
  for (final path in paths.isEmpty ? ['test'] : paths) {
    if (FileSystemEntity.isDirectorySync(path)) {
      for (final entity in Directory(path).listSync(recursive: true, followLinks: false)) {
        if (entity is File && entity.path.endsWith('_test.dart')) found.add(_relative(entity.path));
      }
    } else if (File(path).existsSync()) {
      found.add(_relative(path));
    } else {
      stderr.writeln('找不到 $path');
    }
  }
  return found.toList()..sort();
}

String _relative(String path) {
  final absolute = File(path).absolute.uri.normalizePath().path;
  final base = Directory.current.absolute.uri.path;
  return absolute.startsWith(base) ? absolute.substring(base.length) : absolute;
}

/// 每個檔要不要合併：不合併的附上原因。
List<(String, String?)> _classify(List<String> files) {
  final excluded = _excludeList();
  final clocks = _clockNames();
  return [for (final file in files) (file, excluded[file] ?? _cannotMerge(file, clocks))];
}

/// tool/test_all_exclude.txt：一行一個檔（從 app/ 算起），# 之後是說明。
Map<String, String> _excludeList() {
  final file = File('tool/test_all_exclude.txt');
  if (!file.existsSync()) return {};
  final list = <String, String>{};
  for (final line in file.readAsLinesSync()) {
    final path = line.split('#').first.trim();
    if (path.isNotEmpty) list[path] = '列在 tool/test_all_exclude.txt';
  }
  return list;
}

final _topLevelNow = RegExp(r'^(?:final|var|late final)(?: \w+)? (\w+) = DateTime\.now\(\)', multiLine: true);

/// 測試共用的檔（test/ 底下不是 *_test.dart 的）在最外層記下現在時間的變數。以前 pages_fakes.dart 的 pagesNow 就是，
/// 已統一改讀 test_now.dart 的 testNow；若日後仍有直接用 DateTime.now() 的測試檔，將自動退回逐檔跑。
Set<String> _clockNames() => {
  for (final entity in Directory('test').listSync(recursive: true))
    if (entity is File && entity.path.endsWith('.dart') && !entity.path.endsWith('_test.dart'))
      for (final match in _topLevelNow.allMatches(entity.readAsStringSync())) match.group(1)!,
};

final _libraryAnnotation = RegExp(r'^@(TestOn|Tags|Timeout|Skip|OnPlatform|Retry)\b', multiLine: true);
final _plainMain = RegExp(r'^void main\(\) \{', multiLine: true);

/// 直接讀現在時間：DateTime.now()；只取時區（.timeZoneOffset，幾分鐘內不會變）的不算。
final _readsNow = RegExp(r'DateTime\.now\(\)(?!\.timeZoneOffset)');

/// 整行的註解（裡面提到 DateTime.now() 不算讀現在時間）。
final _commentLine = RegExp(r'^[ \t]*//.*$', multiLine: true);

/// 不能包進 group 的檔傳回原因：整個檔的設定（@Timeout 之類）要照 package:test 讀檔的方式生效，
/// main 帶參數或是 async 的不能在 group 裡同步宣告完。
/// 拿掉 HttpOverrides（連真的測試伺服器）的檔也分開跑：App 的 Api 共用一個 http.Client（static final），
/// 在哪一個檔第一次用到就固定是真的連線還是 binding 的假回應，合在一起時後面的檔會拿到不對的那一種。
/// 直接取現在時間的檔也分開跑：合在一起時所有檔的 main 在一開始就宣告完，宣告時（main、group 的本體、頂層的 final
/// 第一次被讀到時，或共用檔第一次用到時，[clocks]）記下的時間到真的跑那一項時已經過去幾分鐘，「刚刚」變成「3分钟前」。
/// 從原始碼分不出 DateTime.now() 是宣告時還是測試裡讀的，只要直接寫就逐檔跑；改讀 test/test_now.dart 的 testNow
/// （每一項開始前取，宣告時讀到就丟錯誤，逐檔跑時也一樣）的檔可以合併。
String? _cannotMerge(String path, Set<String> clocks) {
  final source = File(path).readAsStringSync();
  if (_libraryAnnotation.hasMatch(source)) return '檔案開頭有測試設定的註解';
  if (!_plainMain.hasMatch(source)) return 'main 不是 void main() {';
  if (source.contains('HttpOverrides.global')) return '更改 HttpOverrides.global';
  if (_readsNow.hasMatch(source.replaceAll(_commentLine, ''))) return '取現在時間（DateTime.now()，改讀 testNow 才能合併）';
  for (final name in clocks) {
    if (RegExp('\\b$name\\b').hasMatch(source)) return '用到共用檔記下的現在時間（$name）';
  }
  return null;
}

/// 載入耗時權重：以內建實測表 [_knownDurationMs] 為底，若指定 `--durations` 則覆寫其內列出的檔案。
Map<String, int> _loadDurations(String? path) {
  final map = Map<String, int>.of(_knownDurationMs);
  if (path == null) return map;
  final file = File(path);
  if (!file.existsSync()) {
    stderr.writeln('找不到耗時表 $path，改用內建權重。');
    return map;
  }
  final List<String> lines;
  try {
    lines = file.readAsLinesSync();
  } on FileSystemException catch (error) {
    stderr.writeln('讀不到耗時表 $path（${error.message}），改用內建權重。');
    return map;
  }
  for (final line in lines) {
    final parts = line.split('\t');
    if (parts.length < 2) continue;
    final ms = int.tryParse(parts[0].trim());
    final name = parts[1].trim();
    if (ms != null && ms > 0 && name.isNotEmpty) map[name] = ms;
  }
  return map;
}

/// 估計單一測試檔的執行權重（毫秒）：優先採用實測耗時；未列於表中的新檔區分元件測試與純邏輯測試，
/// 避免大型純邏輯測試（實際不到 0.2 秒）被當成重型測試而造成各入口失衡。
int _weightOf(String path, Map<String, int> durations) {
  final known = durations[path];
  if (known != null) return known;
  final file = File(path);
  final size = file.lengthSync();
  final source = file.readAsStringSync();
  final isWidget = source.contains('testWidgets(') || source.contains('WidgetTester');
  if (!isWidget) return (size ~/ 300).clamp(20, 300);
  return (250 + size ~/ 35).clamp(200, 4000);
}

/// 依預估執行時間分成 [count] 份（最重的先放進目前最輕的那一份），每一份內照路徑排、各份依總重由重到輕排：
/// 檔案沒變時每次的分法與順序完全一致。
List<List<String>> _split(List<String> files, int count, Map<String, int> weights) {
  final n = math.min(count, files.length);
  final shards = [for (var i = 0; i < n; i++) <String>[]];
  final totals = List.filled(n, 0);
  final ranked = [for (final file in files) (file, weights[file] ?? 0)]
    ..sort((a, b) => b.$2 != a.$2 ? b.$2.compareTo(a.$2) : a.$1.compareTo(b.$1));
  for (final (file, weight) in ranked) {
    var lightest = 0;
    for (var i = 1; i < n; i++) {
      if (totals[i] < totals[lightest]) lightest = i;
    }
    shards[lightest].add(file);
    totals[lightest] += weight;
  }
  final ordered = [
    for (var i = 0; i < n; i++)
      if (shards[i].isNotEmpty) (shards[i]..sort(), totals[i]),
  ]..sort((a, b) => b.$2 != a.$2 ? b.$2.compareTo(a.$2) : a.$1.first.compareTo(b.$1.first));
  return [for (final (shard, _) in ordered) shard];
}

/// 實測耗時表（毫秒，僅收錄 >= 1000ms 的重型測試檔；供冷啟動無快取時也能均勻分組與排程）。
/// 若日後測試分布大幅變動，可跑完一次整套後從 build/test_all/durations.tsv 更新此表。
const _knownDurationMs = <String, int>{
  'test/account_switch_test.dart': 5382,
  'test/actions_sheet_test.dart': 2831,
  'test/add_project_page_test.dart': 7073,
  'test/addon_field_test.dart': 2091,
  'test/agent_accounts_test.dart': 8037,
  'test/agent_pages_test.dart': 7532,
  'test/agent_profiles_test.dart': 7594,
  'test/agent_sub3_test.dart': 5142,
  'test/agy_adapter_test.dart': 2634,
  'test/agy_auto_mode_test.dart': 4142,
  'test/agy_screen_approval_test.dart': 14292,
  'test/agy_screen_choices_test.dart': 5595,
  'test/agy_screen_test.dart': 1341,
  'test/android_back_test.dart': 2768,
  'test/android_client_test.dart': 1173,
  'test/app_link_open_test.dart': 3048,
  'test/app_shot_test.dart': 1066,
  'test/app_toasts_test.dart': 1100,
  'test/approval_test.dart': 2746,
  'test/approval_wide_test.dart': 1228,
  'test/ask_lead_markdown_test.dart': 3154,
  'test/automations_test.dart': 3962,
  'test/mobile_footer_fast_options_test.dart': 1041,
  'test/context_settings_popover_test.dart': 9276,
  'test/chat_images_test.dart': 15164,
  'test/chat_search_test.dart': 7136,
  'test/cli_menu_controller_test.dart': 3898,
  'test/client_release_test.dart': 9531,
  'test/code_editor_test.dart': 4633,
  'test/code_editor_typing_test.dart': 13349,
  'test/codex_provider_page_test.dart': 1892,
  'test/compare_sheet_test.dart': 2092,
  'test/composer_clear_test.dart': 14023,
  'test/composer_history_test.dart': 3191,
  'test/composer_pills_test.dart': 1954,
  'test/composer_test.dart': 3181,
  'test/connection_guidance_test.dart': 15185,
  'test/control_arrive_test.dart': 12556,
  'test/conversation_details_test.dart': 1274,
  'test/conversation_selection_coordinates_test.dart': 6746,
  'test/conversation_test.dart': 5442,
  'test/desktop_layout_test.dart': 3041,
  'test/desktop_px_test.dart': 1013,
  'test/dev_preview_session_test.dart': 3832,
  'test/dev_preview_test.dart': 1367,
  'test/direct_server_test.dart': 5179,
  'test/direct_settings_test.dart': 3092,
  'test/dispatch_test.dart': 2513,
  'test/draft_store_test.dart': 1129,
  'test/drop_files_test.dart': 8111,
  'test/edit_step_test.dart': 2998,
  'test/events_test.dart': 3882,
  'test/file_download_test.dart': 8727,
  'test/file_frame_test.dart': 2484,
  'test/file_image_test.dart': 10547,
  'test/float_portal_test.dart': 2134,
  'test/gap_note_test.dart': 5170,
  'test/goal_test.dart': 3169,
  'test/hidden_sessions_test.dart': 1188,
  'test/image_markup_test.dart': 2300,
  'test/image_viewer_close_test.dart': 4886,
  'test/image_viewer_keys_test.dart': 6519,
  'test/image_viewer_test.dart': 3325,
  'test/inspector_screen_test.dart': 3140,
  'test/inspector_test.dart': 14359,
  'test/key_focus_more_test.dart': 2252,
  'test/key_focus_screens_test.dart': 2695,
  'test/keyboard_close_test.dart': 1232,
  'test/lang_convert_composer_test.dart': 3952,
  'test/link_pill_test.dart': 3595,
  'test/local_service_test.dart': 5357,
  'test/logic/team_session_test.dart': 1116,
  'test/mac_paste_drop_test.dart': 13947,
  'test/mac_titlebar_test.dart': 6864,
  'test/machine_sheet_test.dart': 1355,
  'test/markdown_plugins_test.dart': 1165,
  'test/markdown_test.dart': 1534,
  'test/member_system_messages_test.dart': 3325,
  'test/memory_guard_session_test.dart': 6819,
  'test/memory_guard_test.dart': 2437,
  'test/memory_page_test.dart': 2740,
  'test/mention_menu_test.dart': 1452,
  'test/message_origin_test.dart': 2095,
  'test/mobile_composer_space_test.dart': 1730,
  'test/nearby_connect_test.dart': 5267,
  'test/new_draft_test.dart': 12807,
  'test/new_session_test.dart': 4289,
  'test/notify_channels_test.dart': 3953,
  'test/option_menu_desktop_test.dart': 1899,
  'test/option_menu_test.dart': 4498,
  'test/overview_panel_test.dart': 2951,
  'test/pairing_resume_test.dart': 1249,
  'test/parser_page_test.dart': 2877,
  'test/paste_upload_test.dart': 5468,
  'test/pet_jump_overlap_test.dart': 5866,
  'test/plugin_market_test.dart': 5059,
  'test/plugins/code_highlight_test.dart': 1609,
  'test/plugins/lang_convert_test.dart': 1925,
  'test/pool_page_test.dart': 4972,
  'test/preview_feedback_test.dart': 4074,
  'test/qr_scan_test.dart': 2525,
  'test/queue_list_and_leader_send_test.dart': 5394,
  'test/queue_panel_test.dart': 1352,
  'test/quote_bar_test.dart': 1904,
  'test/reconnect_test.dart': 1167,
  'test/remove_project_test.dart': 2320,
  'test/search_sheet_test.dart': 1148,
  'test/self_annotate_session_test.dart': 3550,
  'test/self_annotate_test.dart': 9889,
  'test/service_targets_test.dart': 5285,
  'test/session_chrome_test.dart': 14742,
  'test/session_directory_test.dart': 1017,
  'test/session_keys_test.dart': 3279,
  'test/session_manage_test.dart': 3110,
  'test/session_requests_test.dart': 1853,
  'test/session_tabs_test.dart': 3665,
  'test/session_terminal_test.dart': 1419,
  'test/session_turn_actions_test.dart': 8728,
  'test/session_waiting_test.dart': 5072,
  'test/settings_agent_test.dart': 1755,
  'test/settings_parity_test.dart': 7785,
  'test/settings_test.dart': 28002,
  'test/share_image_test.dart': 5097,
  'test/shell_link_test.dart': 2600,
  'test/sidebar_context_menu_test.dart': 3352,
  'test/sidebar_menu_test.dart': 8253,
  'test/sidebar_rest_test.dart': 4183,
  'test/sidebar_reveal_test.dart': 5997,
  'test/sidebar_test.dart': 5306,
  'test/socket_closure_test.dart': 5067,
  'test/status_branch_shortcut_test.dart': 8726,
  'test/status_more_test.dart': 2384,
  'test/status_plugins_desktop_test.dart': 1352,
  'test/status_pop_test.dart': 1620,
  'test/status_row_fold_test.dart': 4513,
  'test/status_row_test.dart': 1303,
  'test/steer_bubble_test.dart': 1189,
  'test/stream_control_test.dart': 5946,
  'test/stream_test.dart': 5650,
  'test/subagent_preview_test.dart': 5917,
  'test/swipe_lock_test.dart': 1034,
  'test/takeover_layout_test.dart': 24483,
  'test/tap_app_touch_test.dart': 10952,
  'test/team_dashboard_blocks_test.dart': 3544,
  'test/team_dashboard_test.dart': 9657,
  'test/team_flow_test.dart': 9344,
  'test/team_lang_convert_test.dart': 4129,
  'test/team_leader_leave_test.dart': 6206,
  'test/team_member_detail_test.dart': 2132,
  'test/team_member_pending_test.dart': 3483,
  'test/team_page_test.dart': 39096,
  'test/team_review_leader_interview_test.dart': 1950,
  'test/team_rules_test.dart': 2927,
  'test/team_session_screen_test.dart': 33548,
  'test/team_sessions_apart_test.dart': 4495,
  'test/team_status_unlock_test.dart': 6048,
  'test/team_vacation_handoff_ui_test.dart': 1355,
  'test/team_watchdog_test.dart': 3963,
  'test/team_member_process_test.dart': 700,
  'test/terminal_focus_test.dart': 2379,
  'test/terminal_keybar_test.dart': 3407,
  'test/terminal_keyboard_grid_test.dart': 9573,
  'test/terminal_mobile_motion_test.dart': 1111,
  'test/terminal_mouse_test.dart': 1812,
  'test/terminal_queue_test.dart': 19707,
  'test/terminal_reader_keyboard_test.dart': 1517,
  'test/terminal_replay_test.dart': 4898,
  'test/terminal_scroll_region_test.dart': 2001,
  'test/terminal_touch_test.dart': 1085,
  'test/terminal_typing_test.dart': 1421,
  'test/terminal_view_test.dart': 2896,
  'test/text_layout_selection_test.dart': 1085,
  'test/theme_app_test.dart': 3138,
  'test/theme_css_screens_test.dart': 21708,
  'test/theme_draft_test.dart': 2961,
  'test/theme_fonts_test.dart': 3237,
  'test/theme_glass_test.dart': 7253,
  'test/theme_pack_test.dart': 9345,
  'test/theme_paint_test.dart': 1456,
  'test/theme_sizes_test.dart': 7439,
  'test/theme_store_test.dart': 6765,
  'test/title_swipe_test.dart': 1670,
  'test/toast_test.dart': 1361,
  'test/transport_test.dart': 8156,
  'test/turn_more_test.dart': 1940,
  'test/turn_outline_test.dart': 4651,
  'test/turn_pick_test.dart': 2249,
  'test/turn_rail_test.dart': 2861,
  'test/unsent_note_test.dart': 12256,
  'test/usage_sheet_test.dart': 1450,
  'test/user_bubble_hover_actions_test.dart': 2164,
  'test/view_prefs_test.dart': 1359,
  'test/work_dock_test.dart': 4755,
  'test/worktree_sheets_test.dart': 1318,
  'test/ws_push_feeds_test.dart': 7562,
};

String _entry(List<String> files, Directory app) {
  final buffer = StringBuffer()
    ..writeln('// 由 tool/test_all.dart 產生，跑完就刪；不要手改、不要提交。')
    ..writeln("import '../tool/test_all_group.dart';")
    ..writeln();
  for (final (index, file) in files.indexed) {
    buffer.writeln("import '${file.substring('test/'.length)}' as t$index;");
  }
  buffer
    ..writeln()
    ..writeln('void main() {');
  for (final (index, file) in files.indexed) {
    final uri = File('${app.path}/$file').absolute.uri;
    buffer.writeln("  testFile('$file', '$uri', t$index.main);");
  }
  buffer.writeln('}');
  return buffer.toString();
}

void _removeEntries() {
  for (final entity in Directory('test').listSync()) {
    final name = entity.uri.pathSegments.last;
    if (entity is File && name.startsWith(_entryPrefix) && name.endsWith('.dart')) entity.deleteSync();
  }
}

String _clock(Duration elapsed) =>
    '${elapsed.inMinutes.toString().padLeft(2, '0')}:${(elapsed.inSeconds % 60).toString().padLeft(2, '0')}';

/// 讀 flutter test 的 JSON 報告（https://dart.dev/go/test-docs/json_reporter.md），名稱換成「檔案路徑 :: 測試名稱」：
/// 逐檔跑的照套件的路徑，合併入口裡的照最外層 group 的名稱（就是原本的檔案路徑）。
class _Results {
  _Results(this.outcomes, this.durations);

  /// 「檔案路徑 :: 測試名稱」→ pass、skip、fail。同名的測試各算一項，名稱後面加 #2、#3。
  final Map<String, String> outcomes;

  /// 檔案路徑 → 那個檔所有測試加起來的毫秒數。
  final Map<String, int> durations;

  static _Results read(File report, Directory app) {
    final suites = <int, String>{};
    final groups = <int, ({int suite, String name, int? parent})>{};
    final tests = <int, ({String file, String name, int start})>{};
    final outcomes = <String, String>{};
    final durations = <String, int>{};
    for (final line in report.readAsLinesSync()) {
      if (!line.startsWith('{')) continue;
      final event = jsonDecode(line) as Map<String, Object?>;
      switch (event['type']) {
        case 'suite':
          final suite = event['suite'] as Map<String, Object?>;
          suites[suite['id'] as int] = _relative(suite['path'] as String? ?? '');
        case 'group':
          final group = event['group'] as Map<String, Object?>;
          groups[group['id'] as int] = (
            suite: group['suiteID'] as int,
            name: group['name'] as String? ?? '',
            parent: group['parentID'] as int?,
          );
        case 'testStart':
          final test = event['test'] as Map<String, Object?>;
          final suite = suites[test['suiteID'] as int] ?? '';
          var file = suite;
          var name = test['name'] as String;
          if (_isEntry(suite)) {
            // 合併入口：最外層 group（根 group 底下那一層）的名稱是原本的檔案路徑。
            final ids = (test['groupIDs'] as List).cast<int>();
            final top = ids.map((id) => groups[id]).where((group) => group != null && group.parent != null).firstOrNull;
            if (top != null) {
              file = top.name;
              name = name.startsWith('${top.name} ') ? name.substring(top.name.length + 1) : name;
            }
          }
          name = name.replaceAll(app.absolute.path.endsWith('/') ? app.absolute.path : '${app.absolute.path}/', '');
          tests[test['id'] as int] = (file: file, name: name, start: event['time'] as int);
        case 'testDone':
          final test = tests[event['testID'] as int];
          if (test == null) continue;
          final hidden = event['hidden'] == true;
          final skipped = event['skipped'] == true;
          final result = event['result'] as String;
          // 載入（編譯、開程序）的時間不算：逐檔跑時那是排隊等編譯的時間。
          if (!test.name.startsWith('loading ')) {
            durations[test.file] = (durations[test.file] ?? 0) + (event['time'] as int) - test.start;
          }
          if (hidden && result == 'success') continue;
          final outcome = result != 'success'
              ? 'fail'
              : skipped
              ? 'skip'
              : 'pass';
          var key = '${test.file} :: ${test.name}';
          for (var n = 2; outcomes.containsKey(key); n++) {
            key = '${test.file} :: ${test.name} #$n';
          }
          outcomes[key] = outcome;
      }
    }
    return _Results(outcomes, durations);
  }

  static bool _isEntry(String path) => path.startsWith('test/$_entryPrefix');

  List<String> get failures => [
    for (final MapEntry(:key, :value) in outcomes.entries)
      if (value == 'fail') key,
  ]..sort();

  String tsv() {
    final keys = outcomes.keys.toList()..sort();
    return keys.map((key) => '${outcomes[key]}\t$key\n').join();
  }

  String durationsTsv() {
    final files = durations.keys.toList()..sort((a, b) => durations[b]!.compareTo(durations[a]!));
    return files.map((file) => '${durations[file]}\t$file\n').join();
  }

  /// 跟 flutter test 的最後一行同樣的寫法。
  String summary() {
    final passed = outcomes.values.where((value) => value == 'pass').length;
    final skipped = outcomes.values.where((value) => value == 'skip').length;
    final failed = outcomes.values.where((value) => value == 'fail').length;
    final counts = ['+$passed', if (skipped > 0) '~$skipped', if (failed > 0) '-$failed'].join(' ');
    final message = failed > 0
        ? 'Some tests failed.'
        : passed == 0 && skipped == 0
        ? 'No tests ran.'
        : passed == 0
        ? 'All tests skipped.'
        : 'All tests passed!';
    return '$counts: $message';
  }
}
