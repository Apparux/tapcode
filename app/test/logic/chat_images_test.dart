// 對話裡的圖（logic/chat_images.dart）：要畫哪幾張、縮圖的排法與大小。大小的預期值是網頁端量到的
// （app/tool/spec/measure.mjs 的 images 情境：手機 402 寬、電腦 1280 寬，假的 CLI 讀三張圖、上傳兩張圖）。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/chat_images.dart';
import 'package:tap_code/logic/files.dart';
import 'package:tap_code/logic/transcript.dart';

void main() {
  test('你的訊息附的圖、步驟裡工具讀到的圖、收起的過程裡的圖', () {
    expect(userImages(UserItem(key: 'u', uuid: 'a', text: '', images: 2)).map((ref) => ref.key), ['a::0', 'a::1']);
    expect(userImages(UserItem(key: 'u', text: '没有图')), isEmpty);
    final read = ToolStep(key: 's1', id: 't1', name: 'Read', summary: 'a.png')
      ..result = ResultEvent(uuid: 'r1', id: 't1', ok: true, images: 1);
    final bash = ToolStep(key: 's2', id: 't2', name: 'Bash', summary: 'ls')
      ..result = ResultEvent(uuid: 'r2', id: 't2', ok: true);
    expect(stepImages([read, bash]), [const ChatImageRef(uuid: 'r1', tool: 't1', index: 0)]);
    expect(
      foldImages([
        StepsItem(key: 'k', steps: [read, bash]),
      ]).length,
      1,
    );
  });

  test('向後端要圖的路徑：縮圖帶寬高上限，原圖不帶', () {
    const ref = ChatImageRef(uuid: 'r1', tool: 't1', index: 0);
    expect(ref.path('s 1'), '/sessions/s%201/transcript/image?uuid=r1&index=0&tool=t1&w=1280&h=480');
    expect(
      const ChatImageRef(uuid: 'u', index: 2).path('s', thumb: false),
      '/sessions/s/transcript/image?uuid=u&index=2',
    );
    // 回覆裡 Markdown 引用的本機圖：照路徑要。
    const markdown = ChatImageRef(uuid: 'b1', src: 'docs/shot 1.png');
    expect(markdown.path('s'), '/sessions/s/transcript/image?uuid=b1&src=docs%2Fshot+1.png&w=1280&h=480');
    expect(markdown.key, 'b1:src:docs/shot 1.png');
    // 網址與 data: 的圖直接讀，其他的是本機路徑。
    expect(
      [
        for (final src in ['https://a.b/c.png', 'DATA:image/png;base64,AA', 'shot.png', '~/a.png'])
          remoteImage.hasMatch(src),
      ],
      [true, true, false, false],
    );
  });

  test('工具寫入的圖片檔：成功寫入或修改的圖片，同一個檔只留最後一次，接在讀到的圖後面', () {
    ToolStep write(String id, String name, String file, {bool ok = true}) =>
        ToolStep(key: id, id: id, uuid: 'u$id', cwd: '/p', name: name, summary: file)
          ..result = ResultEvent(uuid: 'r$id', id: id, ok: ok);
    final read = ToolStep(key: 's0', id: 't0', name: 'Read', summary: 'a.png')
      ..result = ResultEvent(uuid: 'r0', id: 't0', ok: true, images: 1);
    final steps = [
      read,
      write('t1', 'Write', 'chart.svg'),
      write('t2', 'Write', 'photo.png'),
      write('t3', 'Edit', 'chart.svg'),
      write('t4', 'Write', 'notes.md'),
      write('t5', 'Write', 'broken.png', ok: false),
      ToolStep(key: 's6', id: 't6', name: 'Read', summary: 'other.png')
        ..result = ResultEvent(uuid: 'r6', id: 't6', ok: true),
    ];
    expect(writtenImages(steps).map((image) => '${image.tool}:${image.file}'), ['t2:photo.png', 't3:chart.svg']);
    final refs = stepImages(steps);
    expect(refs.map((ref) => ref.key), ['r0:t0:0', 'file:t2:photo.png', 'file:t3:chart.svg']);
    expect([refs[2].uuid, refs[2].cwd, refs[2].vector, refs[1].vector], ['ut3', '/p', true, false]);
    // Codex 的改名：照新的路徑。
    expect(writtenImages([write('t7', 'Write', 'old.txt → new.webp')]).single.file, 'new.webp');
    expect([fileKind('A.SVG'), fileKind('x.tsx'), fileKind('README')], [FileKind.image, FileKind.code, FileKind.other]);
  });

  test('排法：很扁的、很長的、一般的', () {
    expect(thumbShape(1200, 300), ThumbShape.flat);
    expect(thumbShape(144, 480), ThumbShape.tall);
    expect(thumbShape(640, 360), ThumbShape.normal);
    expect(thumbShape(0, 10), ThumbShape.normal);
  });

  // 手機：u = 13/14，縮圖列高 150u，最寬 min(78vw, 420)（402 寬是 313.56），還不知道大小時寬 110u。
  const u = 13 / 14;
  ({double width, double height, ThumbShape shape}) phone(({double width, double height})? size) =>
      thumbBox(size, base: 150 * u, maxWidth: 402 * 0.78, minWidth: 56, flatMinHeight: 32, emptyWidth: 110 * u);
  // 電腦（視窗寬 900 以上）：縮圖列高 180，最寬 420。
  ({double width, double height, ThumbShape shape}) desktop(({double width, double height}) size) =>
      thumbBox(size, base: 180, maxWidth: 420, minWidth: 56, flatMinHeight: 32, emptyWidth: 110);

  test('手機：一般的照比例、很扁的寬度頂到 78vw、很長的最窄 56（網頁端量到的）', () {
    final normal = phone((width: 640, height: 360));
    expect(normal.width, closeTo(247.6, 0.1));
    expect(normal.height, closeTo(139.3, 0.1));
    // 長截圖 300×1000 的縮圖是 144×480（後端縮到高 480 以內）。
    final tall = phone((width: 144, height: 480));
    expect([tall.width, tall.height.toStringAsFixed(1), tall.shape], [56, '139.3', ThumbShape.tall]);
    final flat = phone((width: 1200, height: 300));
    expect(flat.width, closeTo(313.5, 0.1));
    expect(flat.height, closeTo(78.4, 0.1));
    // 還不知道大小：同樣高的空格。
    final empty = phone(null);
    expect([empty.width.toStringAsFixed(1), empty.height.toStringAsFixed(1)], ['102.1', '139.3']);
  });

  test('電腦：一般的高 180、很扁的寬 420、很長的寬 56；小圖不放大、很扁又很小的不低於 32', () {
    expect(desktop((width: 640, height: 360)), (width: 320.0, height: 180.0, shape: ThumbShape.normal));
    expect(desktop((width: 1200, height: 300)), (width: 420.0, height: 105.0, shape: ThumbShape.flat));
    expect(desktop((width: 144, height: 480)), (width: 56.0, height: 180.0, shape: ThumbShape.tall));
    expect(desktop((width: 100, height: 80)), (width: 100.0, height: 80.0, shape: ThumbShape.normal));
    expect(desktop((width: 300, height: 20)).height, 32);
  });

  test('向量圖：放大不失真，高度一律是縮圖列的高，很扁的寬度一律是上限（網頁端量到的）', () {
    // 320×200 的 SVG：手機 139.3 高、222.9 寬；電腦 180 高、288 寬。
    final phoneBox = thumbBox(
      (width: 320, height: 200),
      base: 150 * u,
      maxWidth: 402 * 0.78,
      minWidth: 56,
      flatMinHeight: 32,
      emptyWidth: 110 * u,
      vector: true,
    );
    expect([phoneBox.width.toStringAsFixed(1), phoneBox.height.toStringAsFixed(1)], ['222.9', '139.3']);
    ({double width, double height, ThumbShape shape}) wide(({double width, double height}) size) =>
        thumbBox(size, base: 180, maxWidth: 420, minWidth: 56, flatMinHeight: 32, emptyWidth: 110, vector: true);
    expect(wide((width: 320, height: 200)), (width: 288.0, height: 180.0, shape: ThumbShape.normal));
    // 很小的圖示也放大到縮圖列的高；很扁的寬度頂到上限。
    expect(wide((width: 24, height: 24)), (width: 180.0, height: 180.0, shape: ThumbShape.normal));
    expect(wide((width: 100, height: 20)), (width: 420.0, height: 84.0, shape: ThumbShape.flat));
  });
}
