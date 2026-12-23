// 搬自 web/src/composer.test.ts：同一批案例、同樣的預期值（全部 14 項），另加 web/src/pillDoc.test.ts 裡用到
// spacedRefs 的那一條。網頁端沒有測試的部分（useCommands.ts 的讀法、CommandSheet.tsx 的搜尋與分組、AddMenu.tsx
// 的常用命令、SessionView.tsx 選了命令之後做什麼）照網頁端的程式另寫在最後一組。
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/cli/claude_commands.dart';
import 'package:tap_code/cli/index.dart';
import 'package:tap_code/logic/composer.dart';
import 'package:tap_code/ui/icons.dart';

KeyLike key({
  String key = 'Enter',
  bool shiftKey = false,
  bool metaKey = false,
  bool ctrlKey = false,
  bool altKey = false,
  bool isComposing = false,
  int? keyCode,
}) => KeyLike(
  key: key,
  shiftKey: shiftKey,
  metaKey: metaKey,
  ctrlKey: ctrlKey,
  altKey: altKey,
  isComposing: isComposing,
  keyCode: keyCode,
);

List<String> names(List<SlashCommand> list) => [for (final item in list) item.command];

/// 測試裡的「檔案」：名稱與 MIME 類型（網頁端的 File）。
typedef FakeFile = ({String name, String type});

void main() {
  test('MCP 子命令只在空格後提示，登入留在草稿，送出後顯示 CLI 的結果', () {
    final codex = mergeCommands('codex', []);
    List<String> names(String draft) => slashMatches(codex, draft).map((item) => item.command).toList();
    expect(names('/mc'), ['/mcp']);
    expect(names('/mcp'), isEmpty);
    expect(names('／mcp '), ['/mcp verbose', '/mcp login']);
    expect(pickCommand(slashMatches(codex, '/mcp v').single, canInput: true), CommandPick.run);
    final login = slashMatches(codex, '/mcp lo').single;
    expect(pickCommand(login, canInput: true), CommandPick.insert);
    expect(insertedCommand(login), '/mcp login ');
    expect(names('/mcp login dev'), isEmpty);
    expect(opensTerminal(codex, '/mcp verbose'), isTrue);
    expect(opensTerminal(codex, '/mcp login dev'), isTrue);
    expect(opensTerminal(codex, '/mcp', enter: false), isFalse);
    final claude = slashCommands('claude');
    expect(slashMatches(claude, '/mcp '), isEmpty);
    expect(slashMatches(claude, '/skills'), isEmpty);
    expect(opensTerminal(claude, '/plugin'), isTrue);
    expect(opensTerminal(codex, '/plugins'), isTrue);
  });
  group('输入卡按键', () {
    test('输入法组字时的回车永远不发送', () {
      expect(composerKey(key(isComposing: true), true), ComposerAction.none);
      expect(composerKey(key(keyCode: 229), true), ComposerAction.none);
      expect(composerKey(key(key: 'Process'), true), ComposerAction.none);
    });
    test('按设备偏好决定回车发送或换行', () {
      expect(composerKey(key(), true), ComposerAction.send);
      expect(composerKey(key(), false), ComposerAction.newline);
      expect(composerKey(key(shiftKey: true), true), ComposerAction.newline);
      expect(composerKey(key(metaKey: true), false), ComposerAction.send);
      expect(composerKey(key(ctrlKey: true), false), ComposerAction.send);
      expect(composerKey(key(key: 'a'), true), ComposerAction.none);
    });
  });

  group('发送历史', () {
    test('↑ 依序取回较早的指令，回到最新后还原草稿', () {
      var state = remember(remember(emptyHistory(), '第一条'), '第二条');
      final first = step(state, -1, '正在写');
      expect(first?.text, '第二条');
      state = first!.state;
      final second = step(state, -1, '第二条');
      expect(second?.text, '第一条');
      expect(step(second!.state, -1, '第一条'), isNull);
      final back = step(second.state, 1, '第一条');
      expect(back?.text, '第二条');
      final restored = step(back!.state, 1, '第二条');
      expect(restored?.text, '正在写');
      expect(restored?.state.index, isNull);
    });
    test('重复的指令只保留最新一份，最多 50 条', () {
      var state = emptyHistory();
      for (var index = 0; index < 60; index++) {
        state = remember(state, '第 $index 条');
      }
      state = remember(state, '第 30 条');
      expect(state.entries, hasLength(50));
      expect(state.entries.last, '第 30 条');
      expect(state.entries.where((entry) => entry == '第 30 条'), hasLength(1));
    });
    test('没有历史时不拦截方向键', () {
      expect(step(emptyHistory(), -1, ''), isNull);
      expect(step(remember(emptyHistory(), 'a'), 1, ''), isNull);
    });
  });

  group('斜杠命令提示', () {
    final claude = mergeCommands('claude', const [
      SlashCommand(command: '/deploy', hint: '部署预览', source: CommandSource.project),
      SlashCommand(command: '/clear', hint: '自定义的 clear', source: CommandSource.user),
    ]);
    test('只在输入命令名时提示，按 CLI 区分，名称开头相符的排前面', () {
      expect(names(slashMatches(claude, '/co')), ['/compact', '/context', '/config']);
      expect(names(slashMatches(claude, '/view')), ['/review', '/security-review']);
      expect(names(slashMatches(mergeCommands('codex', []), '/per')), ['/permissions']);
      expect(slashMatches(claude, '/compact'), isEmpty);
      expect(slashMatches(claude, '/compact now'), isEmpty);
      expect(slashMatches(mergeCommands('shell', []), '/'), isEmpty);
      expect(slashMatches(claude, '修复 /co'), isEmpty);
    });
    test('/btw 先补问题再送（不是选了就送），送出后切到终端看回答', () {
      expect(names(slashMatches(claude, '/bt')), ['/btw']);
      final btw = claude.firstWhere((item) => item.command == '/btw');
      expect(btw.argumentHint, '<问题>');
      expect(btw.terminal, isTrue);
      expect(btw.interactive, isFalse);
      expect(btw.instant, isFalse);
    });
    test('自定义命令一起提示，与内置同名时以内置为准', () {
      expect(names(slashMatches(claude, '/dep')), ['/deploy']);
      expect(claude.where((item) => item.command == '/clear'), hasLength(1));
      expect(claude.firstWhere((item) => item.command == '/clear').source, CommandSource.builtin);
    });
    test('斜线清单同时保留技能与插件入口，填入 CLI 接受的原生语法', () {
      final commands = mergeCommands('codex', const [
        SlashCommand(command: r'$build', hint: '项目技能', source: CommandSource.skill),
        SlashCommand(
          command: r'$tools@store',
          hint: '已启用插件',
          source: CommandSource.plugin,
          insertText: '[@tools](plugin://tools@store)',
        ),
      ]);
      expect(names(slashMatches(commands, '/')).take(3), ['/model', r'$build', r'$tools@store']);
      expect(names(slashMatches(commands, '／build')), [r'$build']);
      expect(names(slashMatches(commands, r'$to')), [r'$tools@store']);
      expect(insertedCommand(slashMatches(commands, '/to').single), '[@tools](plugin://tools@store) ');
      expect(slashMatches(commands, '/tmp/project'), isEmpty);
      expect(normalizeSlashCommand(commands, '／model'), '/model');
      expect(normalizeSlashCommand(commands, '／tmp/project'), '／tmp/project');
    });
  });

  group('輸入框的附件', () {
    const draft = '看这张 @.tap-code/uploads/image-1a2b3c.png 和日志 .tap-code/uploads/build-9f8e7d.log 再改';

    test('找出草稿裡的上傳引用，分出圖片', () {
      expect(
        [for (final pill in pillsOf(draft)) (pill.ref, pill.path, pill.name, pill.image)],
        [
          ('@.tap-code/uploads/image-1a2b3c.png', '.tap-code/uploads/image-1a2b3c.png', 'image-1a2b3c.png', true),
          ('.tap-code/uploads/build-9f8e7d.log', '.tap-code/uploads/build-9f8e7d.log', 'build-9f8e7d.log', false),
        ],
      );
      expect(pillsOf('docs/.tap-code/uploads/x.png 不算'), isEmpty);
    });

    test('拿掉、換掉引用，其他文字不動', () {
      expect(withoutRef(draft, '@.tap-code/uploads/image-1a2b3c.png'), '看这张 和日志 .tap-code/uploads/build-9f8e7d.log 再改');
      expect(withoutRef('@.tap-code/uploads/a.png ', '@.tap-code/uploads/a.png'), '');
      expect(
        replaceRef(draft, '@.tap-code/uploads/image-1a2b3c.png', '@.tap-code/uploads/image-标注-0a0b0c.png'),
        '看这张 @.tap-code/uploads/image-标注-0a0b0c.png 和日志 .tap-code/uploads/build-9f8e7d.log 再改',
      );
      // 同名開頭的其他引用不受影響。
      expect(withoutRef('@.tap-code/uploads/a.png2 x', '@.tap-code/uploads/a.png'), '@.tap-code/uploads/a.png2 x');
    });

    test('小膠囊：每個引用在草稿裡的位置，圖片照順序寫「图片 N」，檔案寫原本的檔名', () {
      const text =
          '比较 @.tap-code/uploads/a-1a2b3c.png 和 @.tap-code/uploads/b-4d5e6f.jpeg，再看 @.tap-code/uploads/a-1a2b3c.png\n.tap-code/uploads/build-9f8e7d.log';
      final pills = pillsOf(text);
      expect([for (final pill in pills) pill.label], ['图片 1', '图片 2', '图片 1', 'build.log']);
      for (final pill in pills) {
        expect(text.substring(pill.from, pill.to), pill.ref);
      }
      expect(pills[3].ref, '.tap-code/uploads/build-9f8e7d.log');
      expect(pillsOf('docs/.tap-code/uploads/x.png 不算'), isEmpty);
    });

    test('小膠囊可以緊貼著文字：前面不接路徑的字，後面到副檔名為止', () {
      const text = '比较@.tap-code/uploads/a-1a2b3c.png和.tap-code/uploads/b-4d5e6f.png。';
      expect(
        [for (final pill in pillsOf(text)) text.substring(pill.from, pill.to)],
        ['@.tap-code/uploads/a-1a2b3c.png', '.tap-code/uploads/b-4d5e6f.png'],
      );
      expect(pillsOf('docs/.tap-code/uploads/x-1a2b3c.png'), isEmpty);
      expect(pillsOf('@.tap-code/uploads/x-1a2b3c.png.bak'), isEmpty);
      // 在小膠囊前面緊貼著打英文：帶 @ 的照樣認得（重新整理後還原的草稿），路徑裡的不算。
      const glued = 'Q@.tap-code/uploads/y-0a0b0c.png';
      expect(
        [for (final pill in pillsOf(glued)) glued.substring(pill.from, pill.to)],
        ['@.tap-code/uploads/y-0a0b0c.png'],
      );
      expect(spacedRefs(glued), 'Q @.tap-code/uploads/y-0a0b0c.png');
      expect(pillsOf('docs/@.tap-code/uploads/z-0d0e0f.png'), isEmpty);
      expect(pillsOf('Q.tap-code/uploads/z-0d0e0f.png'), isEmpty);
    });

    test('送出前：上傳引用前後補上空白，CLI 才認得出檔案', () {
      expect(
        spacedRefs('比较@.tap-code/uploads/a-1a2b3c.png和@.tap-code/uploads/b-4d5e6f.png，好吗'),
        '比较 @.tap-code/uploads/a-1a2b3c.png 和 @.tap-code/uploads/b-4d5e6f.png ，好吗',
      );
      const plain = '看 @.tap-code/uploads/a-1a2b3c.png\n下一行';
      expect(spacedRefs(plain), plain);
    });

    // 搬自 web/src/pillDoc.test.ts 的「小膠囊後面緊貼著英文」：那裡前面的案例已經認過這張圖（照原字找）。
    test('認過的引用後面緊貼著英文：照原字找到結尾，送出前補上空白', () {
      const a = '@.tap-code/uploads/a-1a2b3c.png';
      pillsOf(a);
      expect(spacedRefs('look${a}here'), 'look $a here');
    });

    test('原本的檔名：拿掉後端加的標記（6、12 或 32 個十六進位字）', () {
      expect(uploadName('.tap-code/uploads/截图-2026-1a2b3c.png'), '截图-2026.png');
      expect(uploadName('.tap-code/uploads/notes-0123456789ab'), 'notes');
      expect(uploadName('.tap-code/uploads/report-final.pdf'), 'report-final.pdf');
    });

    test('粘貼：有文字又只有圖片時貼文字（Word、Excel），其他有檔案就上傳', () {
      const FakeFile image = (name: 'image.png', type: 'image/png');
      const FakeFile log = (name: 'a.log', type: 'text/plain');
      String mime(FakeFile file) => file.type;
      expect(pastedFiles([image], '', mime), [image]);
      expect(pastedFiles([image], '表格里的文字', mime), isEmpty);
      expect(pastedFiles([log], 'a.log', mime), [log]);
      expect(pastedFiles(<FakeFile>[], '文字', mime), isEmpty);
    });

    test('剪貼簿類型組合：Finder 檔案與圖片檔、Safari 圖片、Chrome 圖片、Word 富文字與資料夾提示', () {
      const png = (name: 'shot.png', type: 'image/png', dir: false);
      const jpg = (name: 'photo.jpg', type: 'image/jpeg', dir: false);
      const tiffConverted = (name: 'image.png', type: 'image/png', dir: false);
      const log = (name: 'notes.log', type: 'text/plain', dir: false);
      const json = (name: 'data.json', type: 'application/json', dir: false);
      const folder = (name: 'docs', type: '', dir: true);
      String mime(({String name, String type, bool dir}) f) => f.type;
      bool isDir(({String name, String type, bool dir}) f) => f.dir;

      // 純文字
      expect(
        pastedFiles(
          const <({String name, String type, bool dir})>[],
          'plain words',
          mime,
          types: const ['public.utf8-plain-text'],
        ),
        isEmpty,
      );
      // 只有 PNG（系統截圖）
      expect(pastedFiles([png], '', mime, types: const ['public.png']), [png]);
      // 只有 TIFF（預覽拷貝整張圖）
      expect(pastedFiles([tiffConverted], '', mime, types: const ['public.tiff']), [tiffConverted]);
      // TIFF + 網址（Safari 拷貝圖像）
      expect(
        pastedFiles(
          [tiffConverted],
          'https://example.com/pic/cat.png',
          mime,
          types: const ['public.tiff', 'public.url', 'public.url-name', 'public.utf8-plain-text'],
        ),
        [tiffConverted],
      );
      // PNG + HTML（Chrome 拷貝圖片，無純文字）
      expect(pastedFiles([png], '', mime, types: const ['public.png', 'public.html']), [png]);
      // PNG + HTML + 單一圖片網址
      expect(
        pastedFiles(
          [png],
          'https://example.com/pic/cat.png',
          mime,
          types: const ['public.png', 'public.html', 'public.utf8-plain-text'],
        ),
        [png],
      );
      // Finder 單檔、多檔、單張圖片檔、多張圖片檔、圖片加非圖片（帶 public.file-url 與檔名文字）
      const finderTypes = ['public.file-url', 'public.utf8-plain-text', 'public.tiff'];
      expect(pastedFiles([log], 'notes.log', mime, types: finderTypes), [log]);
      expect(pastedFiles([log, json], 'notes.log\rdata.json', mime, types: finderTypes), [log, json]);
      expect(pastedFiles([png], 'shot.png', mime, types: finderTypes), [png]);
      expect(pastedFiles([png, jpg], 'shot.png\rphoto.jpg', mime, types: finderTypes), [png, jpg]);
      expect(pastedFiles([png, log], 'shot.png\rnotes.log', mime, types: finderTypes), [png, log]);
      // Finder 資料夾與資料夾加檔案
      expect(pastedFiles([folder], 'docs', mime, types: finderTypes, isDirectory: isDir), [folder]);
      expect(pastedFiles([folder, log], 'docs\rnotes.log', mime, types: finderTypes, isDirectory: isDir), [
        folder,
        log,
      ]);
      // Word / Excel 式的富文字（RTF 或 HTML）+ 圖片 + 非網址純文字 → 貼純文字
      expect(
        pastedFiles(
          [tiffConverted],
          '表格里的文字',
          mime,
          types: const ['public.rtf', 'public.utf8-plain-text', 'public.tiff'],
        ),
        isEmpty,
      );
      expect(pastedFiles([png], '第一格\t第二格', mime, types: const ['text/html', 'text/plain']), isEmpty);
      // Excel / Word / Numbers 複製內容為「單一網址」的儲存格或段落（帶 RTF + HTML + 預覽圖 + 單一網址，無網址類型）→ 貼純文字
      expect(
        pastedFiles(
          [tiffConverted],
          'https://example.com/report',
          mime,
          types: const ['public.rtf', 'public.html', 'public.utf8-plain-text', 'public.tiff'],
        ),
        isEmpty,
      );
      expect(
        pastedFiles(
          [png],
          'https://example.com/doc',
          mime,
          types: const ['com.apple.flat-rtfd', 'public.utf8-plain-text', 'public.png'],
        ),
        isEmpty,
      );
      // 網頁版 Chrome 貼上 Excel 單一網址儲存格（files 帶 PNG，types 有 text/plain、text/html、text/rtf）→ 貼純文字
      expect(
        pastedFiles(
          [png],
          'https://example.com/sheet',
          mime,
          types: const ['text/plain', 'text/html', 'text/rtf', 'Files'],
        ),
        isEmpty,
      );
      // 明確帶有網址類型（public.url、text/uri-list）時仍當圖片上傳
      expect(
        pastedFiles(
          [tiffConverted],
          'https://example.com/pic/cat.png',
          mime,
          types: const ['public.tiff', 'public.url', 'public.rtf', 'public.utf8-plain-text'],
        ),
        [tiffConverted],
      );
      // 團隊工作樹退路登記的絕對路徑引用：即使先登記過同名相對路徑，也不會從斜線處把絕對路徑拆開。
      noteUploadPath('.tap-code/uploads/diagram-1a2b3c.png');
      const wtPath = '/srv/web-app/.tap-code/worktrees/fe/.tap-code/uploads/diagram-1a2b3c.png';
      noteUploadPath(wtPath);
      final wtPills = pillsOf('请看@$wtPath这里');
      expect(wtPills, hasLength(1));
      expect(wtPills.single.path, wtPath);
      expect(wtPills.single.label, '图片 1');
      expect(spacedRefs('请看@$wtPath这里'), '请看 @$wtPath 这里');
      expect(spacedRefs(wtPath), wtPath);
      // 資料夾提示文字
      expect(folderUploadNotice(hasRegularFiles: false), '不支持上传文件夹');
      expect(folderUploadNotice(hasRegularFiles: true), '已跳过文件夹（不支持上传文件夹）');
      expect(folderUploadNotice(hasRegularFiles: true, lastError: 'big.mov：文件太大'), 'big.mov：文件太大；已跳过文件夹（不支持上传文件夹）');
    });

    test('stagedUploadPath：路徑剝離、中日韓與特殊字元清理、副檔名規範化、碰撞重試及 pillsOf 識別', () {
      final path1 = stagedUploadPath('../dir/sub\\我的 截图 (1).PNG', random: math.Random(7));
      expect(path1, matches(RegExp(r'^\.tap-code/uploads/我的-截图-1-[0-9a-f]{12}\.png$')));
      expect(uploadName(path1), '我的-截图-1.png');

      // 與 existing 碰撞時自動重取不同標記。
      final path2 = stagedUploadPath('../dir/sub\\我的 截图 (1).PNG', random: math.Random(7), existing: {path1});
      expect(path2, isNot(path1));
      expect(path2, matches(RegExp(r'^\.tap-code/uploads/我的-截图-1-[0-9a-f]{12}\.png$')));

      // 點開頭隱藏檔、空白與純符號退回預設檔名。
      expect(
        stagedUploadPath('.env', random: math.Random(1)),
        matches(RegExp(r'^\.tap-code/uploads/env-[0-9a-f]{12}$')),
      );
      expect(
        stagedUploadPath('   ', random: math.Random(1)),
        matches(RegExp(r'^\.tap-code/uploads/file-[0-9a-f]{12}$')),
      );
      expect(
        stagedUploadPath('---...', random: math.Random(1)),
        matches(RegExp(r'^\.tap-code/uploads/file-[0-9a-f]{12}$')),
      );

      // 超過 8 字元或非 ASCII 英數的副檔名併入主檔名，不拆成副檔名。
      expect(
        stagedUploadPath('archive.tar_gz_extra', random: math.Random(2)),
        matches(RegExp(r'^\.tap-code/uploads/archive\.tar_gz_extra-[0-9a-f]{12}$')),
      );
      expect(
        stagedUploadPath('笔记.中文', random: math.Random(2)),
        matches(RegExp(r'^\.tap-code/uploads/笔记\.中文-[0-9a-f]{12}$')),
      );

      // 主檔名上限 60 個字元。
      final longPath = stagedUploadPath('${'测' * 80}.md', random: math.Random(3));
      expect(longPath, matches(RegExp('^\\.tap-code/uploads/${'测' * 60}-[0-9a-f]{12}\\.md\$')));

      // 產生的虛擬路徑（帶 @ 與不帶 @）皆可直接被 pillsOf 與 spacedRefs 識別。
      final docPath = stagedUploadPath('design-spec.pdf', random: math.Random(5));
      final draftText = '请对比@$path1与$docPath内容';
      final pills = pillsOf(draftText);
      expect(
        [for (final p in pills) (p.path, p.image, p.label)],
        [(path1, true, '图片 1'), (docPath, false, 'design-spec.pdf')],
      );
      expect(spacedRefs(draftText), '请对比 @$path1 与 $docPath 内容');
    });

    test('uploadMimeOf：依副檔名識別常見上傳類型', () {
      expect(uploadMimeOf('shot.PNG'), 'image/png');
      expect(uploadMimeOf('photo.jpg'), 'image/jpeg');
      expect(uploadMimeOf('photo.JPEG'), 'image/jpeg');
      expect(uploadMimeOf('anim.gif'), 'image/gif');
      expect(uploadMimeOf('banner.webp'), 'image/webp');
      expect(uploadMimeOf('spec.pdf'), 'application/pdf');
      expect(uploadMimeOf('notes.md'), 'text/plain');
      expect(uploadMimeOf('build.log'), 'text/plain');
      expect(uploadMimeOf('config.json'), 'application/json');
      expect(uploadMimeOf('archive.bin'), isNull);
      expect(uploadMimeOf('Makefile'), isNull);
      expect(uploadMimeOf('trailing.'), isNull);
    });
  });

  // 網頁端沒有測試的：照網頁端的程式寫預期值。
  group('斜杠命令：读取、清单、选择', () {
    test('读取 /projects/{id}/commands：没有说明的写空字符串，认不得的来源是 null', () {
      final custom = commandsFromJson({
        'commands': [
          {'name': '/deploy', 'description': '部署预览', 'argumentHint': '<env>', 'source': 'project'},
          {'name': '/local', 'source': 'skill'},
          {'name': '/odd', 'source': 'elsewhere'},
          {'description': '没有名称的不算', 'source': 'user'},
        ],
      });
      expect(names(custom), ['/deploy', '/local', '/odd']);
      expect(custom[0].hint, '部署预览');
      expect(custom[0].argumentHint, '<env>');
      expect(custom[0].source, CommandSource.project);
      expect(custom[1].hint, '');
      expect(custom[1].argumentHint, isNull);
      expect(custom[1].source, CommandSource.skill);
      expect(custom[2].source, isNull);
      expect(commandsFromJson({}), isEmpty);
    });

    test('内置命令都带来源 builtin，终端与加进来的 CLI 没有', () {
      expect(slashCommands('claude').every((item) => item.source == CommandSource.builtin), isTrue);
      expect(names(slashCommands('codex')).first, '/model');
      expect(slashCommands('shell'), isEmpty);
      expect(slashCommands('gemini'), isEmpty);
    });

    test('命令清单：每个词都要出现在命令或说明里，按来源分组，空的组不列', () {
      final commands = mergeCommands('claude', const [
        SlashCommand(command: '/deploy', hint: '部署预览', source: CommandSource.project),
        SlashCommand(command: '/notes', hint: '整理笔记', source: CommandSource.user),
        SlashCommand(command: '/review-pr', hint: '审查 PR', source: CommandSource.skill),
      ]);
      final all = commandGroups(commands, '');
      expect([for (final group in all) group.label], ['内置命令', '项目命令', '个人命令', '技能']);
      expect(all.first.items, hasLength(claudeCommands.length));
      // 開頭的「/」不算、不分大小寫、組內照原本的順序。
      final review = commandGroups(commands, ' /REVIEW ');
      expect(
        [for (final group in review) '${group.source.name}: ${names(group.items).join(' ')}'],
        ['builtin: /review /security-review', 'skill: /review-pr'],
      );
      // 說明裡的字也算；幾個詞都要有。
      expect(names(commandGroups(commands, '审查 安全').single.items), ['/security-review']);
      expect(commandGroups(commands, '没有这个'), isEmpty);
    });

    test('命令清单的「终端」标记', () {
      final claude = slashCommands('claude');
      SlashCommand of(String name) => claude.firstWhere((item) => item.command == name);
      expect(terminalTagTitle(of('/model')), '会打开 CLI 自己的菜单，在终端里操作');
      expect(terminalTagTitle(of('/btw')), '结果显示在终端里，发送后切换到终端');
      expect(terminalTagTitle(of('/context')), isNull);
      expect(terminalTagTitle(of('/compact')), isNull);
    });

    test('「+」的常用命令：照适配器的顺序，CLI 没有的命令不列', () {
      final claude = quickCommands('claude', mergeCommands('claude', []));
      expect(
        [for (final quick in claude) (quick.item.command, quick.label, quick.icon)],
        [
          ('/compact', '压缩上下文', TapIcon.minimize2),
          ('/clear', '清空对话', TapIcon.eraser),
          ('/context', '上下文明细', TapIcon.gauge),
          ('/rewind', '回退到之前', TapIcon.undo2),
          ('/resume', '恢复历史对话', TapIcon.history),
          ('/review', '审查改动', TapIcon.scanSearch),
        ],
      );
      expect(claude.first.item.hint, '压缩上下文，可附加保留重点');
      final codex = quickCommands('codex', mergeCommands('codex', []));
      expect(
        [for (final quick in codex) quick.item.command],
        ['/compact', '/new', '/status', '/diff', '/review', '/init'],
      );
      expect(
        [for (final quick in codex) quick.icon],
        [
          TapIcon.minimize2,
          TapIcon.squarePen,
          TapIcon.activity,
          TapIcon.fileDiff,
          TapIcon.scanSearch,
          TapIcon.filePlus2,
        ],
      );
      expect(
        quickCommands('claude', [
          for (final item in mergeCommands('claude', []))
            if (item.command != '/clear') item,
        ]).length,
        5,
      );
      expect(quickCommands('shell', []), isEmpty);
    });

    test('选了命令：选择菜单列在面板里，打开 CLI 画面或只印结果的直接送出，其余放进输入卡', () {
      final claude = slashCommands('claude');
      SlashCommand of(String name) => claude.firstWhere((item) => item.command == name);
      bool menu(String name) => isMenuCommand('claude', name, panel: true);
      expect(pickCommand(of('/model'), canInput: true, menu: menu('/model')), CommandPick.menu);
      expect(pickCommand(of('/config'), canInput: true, menu: menu('/config')), CommandPick.run);
      expect(pickCommand(of('/context'), canInput: true, menu: menu('/context')), CommandPick.run);
      expect(pickCommand(of('/compact'), canInput: true, menu: menu('/compact')), CommandPick.insert);
      expect(pickCommand(of('/btw'), canInput: true, menu: menu('/btw')), CommandPick.insert);
      // 不能輸入時一律放進輸入卡。
      expect(pickCommand(of('/model'), canInput: false, menu: true), CommandPick.insert);
      expect(pickCommand(of('/context'), canInput: false), CommandPick.insert);
      // 輸入卡上的提示不經面板：/model 也是直接送出（送出時再認出選單命令）。
      expect(pickCommand(of('/model'), canInput: true), CommandPick.run);
      expect(insertedCommand(of('/compact')), '/compact ');
    });

    test('选择菜单的命令：照适配器，看对话视图或触控时才在面板里列出', () {
      expect(isMenuCommand('claude', ' /model ', panel: true), isTrue);
      expect(isMenuCommand('claude', '/model', panel: false), isFalse);
      expect(isMenuCommand('claude', '/model opus', panel: true), isFalse);
      expect(isMenuCommand('claude', '/permissions', panel: true), isFalse);
      expect(isMenuCommand('codex', '/permissions', panel: true), isTrue);
      expect(isMenuCommand('shell', '/model', panel: true), isFalse);
      expect(cliOf('codex')!.menus.map((menu) => menu.chip), [MenuChip.model, MenuChip.mode]);
      expect(cliOf('claude')!.context, (command: '/context', label: '在终端看 /context 明细'));
      expect(cliOf('codex')!.context, (command: '/status', label: '在终端看 /status'));
    });

    test('送出后切到终端：不带参数的交互命令、结果只在终端里的命令', () {
      final commands = mergeCommands('claude', []);
      expect(opensTerminal(commands, '/config'), isTrue);
      expect(opensTerminal(commands, ' /config '), isTrue);
      expect(opensTerminal(commands, '/model opus'), isFalse);
      expect(opensTerminal(commands, '/btw 这是什么'), isTrue);
      expect(opensTerminal(commands, '/context'), isFalse);
      expect(opensTerminal(commands, '修复这个'), isFalse);
      expect(opensTerminal(commands, '/config', enter: false), isFalse);
    });
  });
}
