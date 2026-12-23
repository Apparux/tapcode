// 預覽標注寫成給 CLI 的話（lib/logic/preview_feedback.dart）與草稿存在這台裝置（lib/state/feedback_drafts.dart）：網頁端
// web/src/previewFeedback.test.ts、annotate/marks.test.ts（markLabel）、annotate/pageErrors.test.ts（errorLines）、
// feedbackDrafts.test.ts 的案例搬過來，預期值不改；另外加上 App 這邊的寫法（JavaScript 的數字、存回的檔、截圖）。
import 'dart:convert';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/preview_feedback.dart';
import 'package:tap_code/platform/platform.dart' show LocalFile;
import 'package:tap_code/state/feedback_drafts.dart';

Pick pick(int index, String selector, String text, String note) => Pick(
  index: index,
  selector: selector,
  tag: selector.split(RegExp(r'[.#\s>]')).first,
  text: text,
  rect: MarkBox(24, 80 * index, 342, 40),
  styles: const {'fontSize': '28px'},
  note: note,
);

class _File implements LocalFile {
  _File([this.text]);

  String? text;

  @override
  String? read() => text;

  @override
  void write(String text) => this.text = text;
}

void main() {
  group('預覽標注寫成給 CLI 的話', () {
    test('頁面網址、視口、截圖引用與每一處的選擇器、文字、位置', () {
      final text = feedbackText(
        FeedbackDraft(
          note: '这两个元素间距太大，移动端缩小一半',
          page: const PreviewPage('http://localhost:5173/login', 390, 844),
          picks: [pick(1, 'h1.title', '欢迎登录', ''), pick(2, 'form > button.primary', '登录', '再大一点')],
          phone: true,
        ),
        '@.tap-code/uploads/preview-1a2b3c.png',
      );
      expect(
        text,
        [
          '界面反馈：这两个元素间距太大，移动端缩小一半',
          '页面：http://localhost:5173/login（视口 390×844，手机尺寸）',
          '截图：@.tap-code/uploads/preview-1a2b3c.png（红框编号对应下面 2 处）',
          '1. h1.title「欢迎登录」（位置 24,80，342×40，字号 28px）',
          '2. form > button.primary「登录」：再大一点（位置 24,160，342×40，字号 28px）',
        ].join('\n'),
      );
    });

    test('框出的一塊、手繪的地方寫成在哪個元素裡、裡面有什麼字', () {
      final text = feedbackText(
        const FeedbackDraft(
          note: '',
          page: PreviewPage('http://localhost:5173/', 1280, 800),
          picks: [
            Pick(
              index: 1,
              kind: BridgeTool.region,
              selector: 'main > section.hero',
              tag: 'section',
              text: '欢迎回来 立即开始',
              rect: MarkBox(10, 20, 300, 120),
              page: MarkBox(10, 420, 300, 120),
              note: '这一块太挤',
            ),
            Pick(
              index: 2,
              kind: BridgeTool.draw,
              selector: '',
              rect: MarkBox(400, 30, 80, 40),
              path: [400, 30, 480, 70],
            ),
          ],
          phone: false,
        ),
        null,
      );
      expect(
        text,
        [
          '界面反馈：见下面标出的地方',
          '页面：http://localhost:5173/（视口 1280×800）',
          '1. 框出的一块，在 main > section.hero 里，里面有「欢迎回来 立即开始」：这一块太挤（位置 10,20，300×120）',
          '2. 画出的地方（位置 400,30，80×40）',
        ].join('\n'),
      );
    });

    test('勾了附上頁面報錯時接在最後；只有報錯也能送', () {
      const draft = FeedbackDraft(
        note: '',
        page: null,
        picks: [],
        phone: false,
        errors: [PageError(PageErrorKind.request, 'GET /api/user → 500')],
      );
      expect(feedbackText(draft, null), ['界面反馈：见下面标出的地方', '页面报错（1 条）：', '- 请求失败：GET /api/user → 500'].join('\n'));
      expect(feedbackReady(draft, shot: false), isTrue);
    });

    test('標注的是 HTML 產出檔時寫檔案的路徑，不寫一次性的預覽網址', () {
      final text = feedbackText(
        const FeedbackDraft(
          note: '标题太小',
          page: PreviewPage('https://tap.example.com/api/v1/preview/abc/report.html', 800, 600),
          picks: [],
          phone: false,
          file: 'docs/report.html',
        ),
        null,
      );
      expect(text, ['界面反馈：标题太小', '文件：docs/report.html（视口 800×600）'].join('\n'));
    });

    test('沒寫說明也沒點東西、沒截圖時不能送', () {
      const empty = FeedbackDraft(note: ' ', page: null, picks: [], phone: false);
      expect(feedbackReady(empty, shot: false), isFalse);
      expect(feedbackReady(empty, shot: true), isTrue);
      expect(feedbackText(empty, null), '界面反馈：见下面标出的地方');
    });

    test('標注的是 Tap-Code 自己的畫面時寫是哪個畫面；數字照 JavaScript 寫（整數不帶小數點）', () {
      final text = feedbackText(
        FeedbackDraft(
          note: '',
          page: const PreviewPage('https://tap.example.com/', 402.0, 874.5),
          picks: [
            Pick(index: 1, selector: 'button.send', text: '', rect: const MarkBox(12.0, 30.5, 40, 40), note: '  '),
          ],
          phone: false,
          screen: '会话 · 对话',
        ),
        null,
      );
      expect(text, ['界面反馈：见下面标出的地方', '画面：会话 · 对话（视口 402×874.5）', '1. button.send（位置 12,30.5，40×40）'].join('\n'));
    });
  });

  group('記號寫成一句', () {
    Pick mark({BridgeTool? kind, String selector = 'button.primary', String text = '登录'}) =>
        Pick(index: 1, kind: kind, selector: selector, tag: 'button', text: text, rect: const MarkBox(0, 0, 10, 10));

    test('元素寫選擇器與字；框、筆跡寫是什麼、在哪個元素裡、裡面有什麼字', () {
      expect(markLabel(mark()), 'button.primary「登录」');
      expect(markLabel(mark(kind: BridgeTool.region, selector: 'main', text: '欢迎')), '框出的一块，在 main 里，里面有「欢迎」');
      expect(markLabel(mark(kind: BridgeTool.draw, selector: '', text: '')), '画出的地方');
    });

    test('標注腳本傳回的描述讀得回來，送回去畫的時候不帶說明與找不找得到', () {
      final read = Pick.of({
        'index': 3,
        'kind': 'draw',
        'selector': 'body > main',
        'tag': 'main',
        'text': '',
        'rect': {'x': 1, 'y': 2, 'width': 30, 'height': 40},
        'styles': {'fontSize': '14px', 'bad': 3},
        'page': {'x': 1, 'y': 202, 'width': 30, 'height': 40},
        'path': [1, 202, 31, 242],
      })!;
      expect(read.shown, BridgeTool.draw);
      expect(read.styles, {'fontSize': '14px'});
      final sent = read.copyWith(note: '这里', live: true).toMark();
      expect(sent.containsKey('note'), isFalse);
      expect(sent.containsKey('live'), isFalse);
      expect(sent['path'], [1, 202, 31, 242]);
      expect(Pick.of({'index': 1}), isNull, reason: '沒有位置的不算');
    });

    test('自動照的截圖照記號的位置比，說明改了不必重照', () {
      final a = [pick(1, 'h1', '', ''), pick(2, 'p', '', '')];
      final b = [pick(1, 'h1', '', '改了'), pick(2, 'p', '', '')];
      expect(markSignature(a), 'element:24,80,342,40|element:24,160,342,40');
      expect(markSignature(a), markSignature(b));
    });
  });

  group('送出的那段話裡的報錯', () {
    test('寫幾條、每條是什麼、連著出現幾次；太多時只列最近的', () {
      const list = [
        PageError(PageErrorKind.error, 'TypeError: x is undefined（App.tsx:12:5）'),
        PageError(PageErrorKind.request, 'GET /api/user → 500', 3),
      ];
      expect(errorLines(list), [
        '页面报错（2 条）：',
        '- 报错：TypeError: x is undefined（App.tsx:12:5）',
        '- 请求失败：GET /api/user → 500（3 次）',
      ]);
      expect(errorLines(list, 1), ['页面报错（最近 1 条，一共 2 条）：', '- 请求失败：GET /api/user → 500（3 次）']);
      expect(errorLines(const []), isEmpty);
    });

    test('標注腳本傳回的報錯讀得回來，讀不懂的跳過', () {
      expect(
        PageError.listOf([
          {'kind': 'console', 'text': 'boom', 'count': 2},
          {'kind': 'nope', 'text': 'x'},
          'bad',
        ]),
        const [PageError(PageErrorKind.console, 'boom', 2)],
      );
    });
  });

  test('手機那一條：已標幾處、做個記號、連接中，後面接自己的截圖與報錯', () {
    expect(feedbackBarText(picks: 0, ready: false, ownShot: false, errors: 0), (count: '连接中…', more: ''));
    expect(feedbackBarText(picks: 0, ready: true, ownShot: false, errors: 0), (count: '做个记号', more: ''));
    expect(feedbackBarText(picks: 2, ready: true, ownShot: true, errors: 3), (count: '已标 2 处', more: '1 张截图 · 3 条报错'));
  });

  test('草稿的鍵：開發伺服器預覽照會話與連接埠，HTML 檔照會話與路徑', () {
    expect(devDraftKey('s1', 5173), 's1:5173');
    expect(fileDraftKey('s1', 'docs/a.html'), 'file:s1:docs/a.html');
  });

  group('標注草稿存在這台裝置', () {
    Future<LocalFile> Function(String) files(Map<String, _File> store) =>
        (name) async => store.putIfAbsent(name, _File.new);

    test('說明與點的元素重新打開後讀得回來（找不找得到要重新在頁面上找）', () async {
      final store = <String, _File>{};
      final first = FeedbackDrafts.files(files(store));
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(1000)), () async {
        await first.load();
        first.put(
          's1:5199',
          FeedbackDraftData(note: '间距太大', picks: [pick(1, '#api', 'api: pong', '字太小').copyWith(live: true)]),
        );
      });
      final again = FeedbackDrafts.files(files(store));
      final saved = await withClock(
        Clock.fixed(DateTime.fromMillisecondsSinceEpoch(2000)),
        () => again.read('s1:5199'),
      );
      expect(saved.note, '间距太大');
      expect(saved.picks, hasLength(1));
      expect(saved.picks.first.selector, '#api');
      expect(saved.picks.first.note, '字太小');
      expect(saved.picks.first.live, isNull);
      expect(again.peek('s2:5199'), isNull);
    });

    test('空的不存；清掉之後讀不到；放太久的自動清掉', () async {
      final store = <String, _File>{};
      final drafts = FeedbackDrafts.files(files(store));
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(1000)), () async {
        await drafts.load();
        drafts.put('a', const FeedbackDraftData(note: '   '));
        expect((jsonDecode(store['feedback-drafts.json']!.text!) as Map)['texts'], isEmpty);
        drafts.put('a', const FeedbackDraftData(note: '要改'));
        drafts.drop('a');
        drafts.put('old', const FeedbackDraftData(note: '旧的'));
      });
      final ttl = feedbackDraftTtl.inMilliseconds;
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(1000 + ttl)), () async {
        drafts.put('new', const FeedbackDraftData(note: '新的'));
      });
      final later = FeedbackDrafts.files(files(store));
      await withClock(Clock.fixed(DateTime.fromMillisecondsSinceEpoch(2000 + ttl)), () => later.load());
      expect(later.peek('a'), isNull);
      expect(later.peek('old'), isNull);
      expect(later.peek('new')?.note, '新的');
    });

    test('截圖另外存一個檔，讀回來時沒有「自動照的」記號；送出後連同截圖清掉', () async {
      final store = <String, _File>{};
      final drafts = FeedbackDrafts.files(files(store));
      await drafts.load();
      final bytes = Uint8List.fromList([1, 2, 3]);
      drafts.put('k', FeedbackDraftData(shot: FeedbackShot(bytes, auto: 'element:1,2,3,4')));
      await pumpEventQueue();
      final shotFile = store.entries.firstWhere((entry) => entry.key.startsWith('feedback-shot-')).value;
      expect(base64Decode(shotFile.text!), [1, 2, 3]);
      final again = FeedbackDrafts.files(files(store));
      final read = await again.read('k');
      expect(read.shot?.bytes, [1, 2, 3]);
      expect(read.shot?.auto, isNull);
      again.drop('k');
      await pumpEventQueue();
      expect(shotFile.text, isEmpty);
      expect(
        await FeedbackDrafts.files(files(store)).read('k'),
        isA<FeedbackDraftData>().having((d) => d.shot, 'shot', isNull),
      );
    });
  });
}
