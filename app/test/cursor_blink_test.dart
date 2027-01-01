import 'dart:io';

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoApp, CupertinoTextField;
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/ui/cursor_blink.dart';

/// 移除註解並將字串字面值內容替換為等長空白（保留換行與原始行號、括號配對），
/// 供原始碼欄位掃描精確找出建構式呼叫而不受註解或字串干擾。
String stripCommentsAndStrings(String source) {
  final out = StringBuffer();
  var i = 0;
  final n = source.length;
  while (i < n) {
    final ch = source[i];
    // 單行註解
    if (ch == '/' && i + 1 < n && source[i + 1] == '/') {
      while (i < n && source[i] != '\n') {
        out.write(' ');
        i++;
      }
      continue;
    }
    // 多行註解
    if (ch == '/' && i + 1 < n && source[i + 1] == '*') {
      out.write('  ');
      i += 2;
      while (i < n) {
        if (source[i] == '*' && i + 1 < n && source[i + 1] == '/') {
          out.write('  ');
          i += 2;
          break;
        }
        out.write(source[i] == '\n' ? '\n' : ' ');
        i++;
      }
      continue;
    }
    // 原始字串 r'''...''' / r"""...""" / r'...' / r"..."
    final isRaw = ch == 'r' && i + 1 < n && (source[i + 1] == '\'' || source[i + 1] == '"');
    if (isRaw || ch == '\'' || ch == '"') {
      if (isRaw) {
        out.write(' ');
        i++;
      }
      final quote = source[i];
      final triple = i + 2 < n && source[i + 1] == quote && source[i + 2] == quote;
      final delimLen = triple ? 3 : 1;
      out.write(' ' * delimLen);
      i += delimLen;
      while (i < n) {
        if (!isRaw && source[i] == '\\' && i + 1 < n) {
          out.write(source[i] == '\n' ? '\n' : ' ');
          i++;
          out.write(source[i] == '\n' ? '\n' : ' ');
          i++;
          continue;
        }
        if (triple) {
          if (i + 2 < n && source[i] == quote && source[i + 1] == quote && source[i + 2] == quote) {
            out.write('   ');
            i += 3;
            break;
          }
        } else if (source[i] == quote) {
          out.write(' ');
          i++;
          break;
        }
        out.write(source[i] == '\n' ? '\n' : ' ');
        i++;
      }
      continue;
    }
    out.write(ch);
    i++;
  }
  return out.toString();
}

final _fieldCtorPattern = RegExp(r'\b(CupertinoTextField(?:\.borderless)?|TextField|EditableText)\s*\(');
final _sharedArgPattern = RegExp(r'\bcursorOpacityAnimates\s*:\s*cursorOpacityAnimatesOf\s*\(');

/// 掃描單一 Dart 原始檔內所有文字輸入欄位建構式，回傳漏帶或未使用共用判斷的違規清單與總命中數。
({int count, List<String> violations}) scanFieldCursorPolicy(String path, String source) {
  final cleaned = stripCommentsAndStrings(source);
  final violations = <String>[];
  var count = 0;

  for (final match in _fieldCtorPattern.allMatches(cleaned)) {
    final start = match.start;
    // 排除方法定義或非建構呼叫（例如屬性型別後緊接括號不可能出現，但排除前綴為 `.` 的非具名呼叫）
    if (start > 0 && cleaned[start - 1] == '.') continue;
    count++;
    final openParen = cleaned.indexOf('(', match.end - 1);
    var depth = 0;
    var endParen = -1;
    for (var i = openParen; i < cleaned.length; i++) {
      final c = cleaned[i];
      if (c == '(') {
        depth++;
      } else if (c == ')') {
        depth--;
        if (depth == 0) {
          endParen = i;
          break;
        }
      }
    }
    final line = '\n'.allMatches(source.substring(0, start)).length + 1;
    if (endParen < 0) {
      violations.add('$path:$line 括號未閉合');
      continue;
    }
    // 只取此建構式最外層（depth == 1）的引數文字，避免內層子元件的參數誤充外層。
    final topLevelArgs = StringBuffer();
    depth = 0;
    for (var i = openParen + 1; i < endParen; i++) {
      final c = cleaned[i];
      if (c == '(' || c == '[' || c == '{') {
        if (depth == 0) topLevelArgs.write(c);
        depth++;
      } else if (c == ')' || c == ']' || c == '}') {
        depth--;
        if (depth == 0) topLevelArgs.write(c);
      } else if (depth == 0) {
        topLevelArgs.write(c);
      }
    }
    if (!_sharedArgPattern.hasMatch(topLevelArgs.toString())) {
      violations.add('$path:$line ${match.group(1)} 未帶入 cursorOpacityAnimates: cursorOpacityAnimatesOf(...)');
    }
  }
  return (count: count, violations: violations);
}

void main() {
  group('shouldAnimateCursorOpacity 共用規則', () {
    test('網頁版在所有作業系統與設定下一律不啟用淡入淡出動畫', () {
      for (final platform in TargetPlatform.values) {
        for (final reduce in [false, true]) {
          for (final disable in [false, true]) {
            expect(
              shouldAnimateCursorOpacity(
                isWeb: true,
                platform: platform,
                reduceMotion: reduce,
                disableAnimations: disable,
              ),
              isFalse,
              reason: 'web on $platform (reduce=$reduce, disable=$disable)',
            );
          }
        }
      }
    });

    test('原生 Windows、Android、Linux、Fuchsia 一律不啟用淡入淡出動畫', () {
      for (final platform in [
        TargetPlatform.windows,
        TargetPlatform.android,
        TargetPlatform.linux,
        TargetPlatform.fuchsia,
      ]) {
        expect(
          shouldAnimateCursorOpacity(isWeb: false, platform: platform, reduceMotion: false, disableAnimations: false),
          isFalse,
          reason: 'native $platform',
        );
      }
    });

    test('原生 iOS 與 macOS 平常啟用淡入淡出，開啟減少動態效果或停用動畫時關閉', () {
      for (final platform in [TargetPlatform.iOS, TargetPlatform.macOS]) {
        expect(
          shouldAnimateCursorOpacity(isWeb: false, platform: platform, reduceMotion: false, disableAnimations: false),
          isTrue,
          reason: 'native $platform normal',
        );
        expect(
          shouldAnimateCursorOpacity(isWeb: false, platform: platform, reduceMotion: true, disableAnimations: false),
          isFalse,
          reason: 'native $platform reduceMotion',
        );
        expect(
          shouldAnimateCursorOpacity(isWeb: false, platform: platform, reduceMotion: false, disableAnimations: true),
          isFalse,
          reason: 'native $platform disableAnimations',
        );
      }
    });
  });

  group('cursorOpacityAnimatesOf 與元件整合', () {
    Widget buildField({
      required bool isWeb,
      TargetPlatform? platform,
      bool reduceMotion = false,
      bool disableAnimations = false,
    }) {
      return CupertinoApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(reduceMotion: reduceMotion, disableAnimations: disableAnimations),
          child: Builder(
            builder: (ctx) => CupertinoTextField(
              cursorOpacityAnimates: cursorOpacityAnimatesOf(ctx, isWeb: isWeb, platform: platform),
            ),
          ),
        ),
        home: const SizedBox.shrink(),
      );
    }

    testWidgets('原生 macOS／iOS 隨 MediaQuery.reduceMotion 與 disableAnimations 動態切換', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        await tester.pumpWidget(buildField(isWeb: false));
        expect(tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).cursorOpacityAnimates, isTrue);

        await tester.pumpWidget(buildField(isWeb: false, reduceMotion: true));
        expect(tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).cursorOpacityAnimates, isFalse);

        await tester.pumpWidget(buildField(isWeb: false, disableAnimations: true));
        expect(tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).cursorOpacityAnimates, isFalse);

        // 網頁版即使執行於 macOS／iOS 亦一律為 false
        await tester.pumpWidget(buildField(isWeb: true));
        expect(tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).cursorOpacityAnimates, isFalse);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('原生 Linux、Windows、Android 與無 MediaQuery 祖先時均安全回傳預期值', (tester) async {
      for (final platform in [TargetPlatform.linux, TargetPlatform.windows, TargetPlatform.android]) {
        await tester.pumpWidget(buildField(isWeb: false, platform: platform));
        expect(
          tester.widget<CupertinoTextField>(find.byType(CupertinoTextField)).cursorOpacityAnimates,
          isFalse,
          reason: '$platform',
        );
      }

      late bool bareMacValue;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Builder(
            builder: (ctx) {
              bareMacValue = cursorOpacityAnimatesOf(ctx, isWeb: false, platform: TargetPlatform.iOS);
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(bareMacValue, isTrue);
    });
  });

  group('全專案輸入欄位游標策略掃描', () {
    test('掃描器能抓出漏帶參數、寫死 true 或外層遺漏的新欄位', () {
      const bad1 = '''
Widget build(BuildContext context) {
  return CupertinoTextField(controller: c);
}
''';
      const bad2 = '''
Widget build(BuildContext context) {
  return CupertinoTextField.borderless(cursorOpacityAnimates: true);
}
''';
      const nestedSpoof = '''
Widget build(BuildContext context) {
  return CupertinoTextField(
    suffix: CupertinoTextField(cursorOpacityAnimates: cursorOpacityAnimatesOf(context)),
  );
}
''';
      const good = '''
// 註解裡的 CupertinoTextField(controller: c) 不算
Widget build(BuildContext context) {
  const s = 'CupertinoTextField(controller: c)';
  return CupertinoTextField(
    placeholder: s,
    cursorOpacityAnimates: cursorOpacityAnimatesOf(context),
  );
}
''';

      expect(scanFieldCursorPolicy('bad1.dart', bad1).violations, hasLength(1));
      expect(scanFieldCursorPolicy('bad2.dart', bad2).violations, hasLength(1));
      expect(scanFieldCursorPolicy('nested.dart', nestedSpoof).violations, hasLength(1));
      final ok = scanFieldCursorPolicy('good.dart', good);
      expect(ok.count, 1);
      expect(ok.violations, isEmpty);
    });

    test('lib/ 底下所有 CupertinoTextField／TextField／EditableText 均一致使用 cursorOpacityAnimatesOf', () {
      final libDir = Directory('lib').existsSync() ? Directory('lib') : Directory('app/lib');
      expect(libDir.existsSync(), isTrue, reason: '找不到 app/lib 目錄');

      var totalFields = 0;
      var filesWithFields = 0;
      final allViolations = <String>[];

      final files = libDir.listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart')).toList()
        ..sort((a, b) => a.path.compareTo(b.path));

      for (final file in files) {
        final normalized = file.path.replaceAll('\\', '/');
        if (normalized.endsWith('lib/ui/cursor_blink.dart')) continue;
        final source = file.readAsStringSync();
        final res = scanFieldCursorPolicy(normalized, source);
        if (res.count > 0) {
          filesWithFields++;
          totalFields += res.count;
        }
        allViolations.addAll(res.violations);
      }

      expect(allViolations, isEmpty, reason: allViolations.join('\n'));
      expect(totalFields, greaterThanOrEqualTo(52));
      expect(filesWithFields, greaterThanOrEqualTo(44));
    });
  });
}
