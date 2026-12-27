// 檔案預覽 Markdown 純邏輯的單元測試：路徑解析、錨點規則、HTML 圖片區塊／行內解析與錯誤分類。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart' show ApiError;
import 'package:tap_code/logic/md_preview.dart';

void main() {
  group('resolveMarkdownLink 路徑與連結解析', () {
    test('相對路徑依目前 Markdown 所在資料夾解析，支援 ./、../、%20、?raw=true 與 <含空格>', () {
      final sameDir = resolveMarkdownLink('./guide.md', baseFilePath: 'docs/sub/intro.md');
      expect(sameDir.kind, MarkdownLinkKind.localPath);
      expect(sameDir.candidates, ['docs/sub/guide.md']);

      final parentDir = resolveMarkdownLink('../arch.md?raw=true', baseFilePath: 'docs/sub/intro.md');
      expect(parentDir.candidates, ['docs/arch.md']);

      final encoded = resolveMarkdownLink('my%20file%20name.md', baseFilePath: 'docs/README.md');
      expect(encoded.candidates, ['docs/my file name.md']);

      final angle = resolveMarkdownLink('<docs/my guide.md>', baseFilePath: null);
      expect(angle.candidates, ['docs/my guide.md']);
    });

    test('行號支援 #L10-L20 與 foo.dart:65，跨檔錨點支援 other.md#標題', () {
      final hashRange = resolveMarkdownLink('../src/app.dart#L10-L20', baseFilePath: 'docs/README.md');
      expect(hashRange.candidates, ['src/app.dart']);
      expect(hashRange.line, 10);
      expect(hashRange.endLine, 20);
      expect(hashRange.anchor, isNull);

      final colonLine = resolveMarkdownLink('foo.dart:65', baseFilePath: 'lib/README.md');
      expect(colonLine.candidates, ['lib/foo.dart']);
      expect(colonLine.line, 65);

      final crossAnchor = resolveMarkdownLink(
        'other.md#%E5%AE%89%E8%A3%85%E6%AD%A5%E9%AA%A4',
        baseFilePath: 'docs/a.md',
      );
      expect(crossAnchor.candidates, ['docs/other.md']);
      expect(crossAnchor.anchor, '安装步骤');
      expect(crossAnchor.line, isNull);
    });

    test('/ 開頭先當專案根目錄，再退回絕對路徑', () {
      final rootFirst = resolveMarkdownLink('/docs/api.md', baseFilePath: 'nested/dir/a.md');
      expect(rootFirst.kind, MarkdownLinkKind.localPath);
      expect(rootFirst.candidates, ['docs/api.md', '/docs/api.md']);
    });

    test('支援 Windows 反斜線與磁碟代號、file://、資料夾尾斜線與計畫預覽（無基準檔）', () {
      final win = resolveMarkdownLink(r'C:\Users\demo\app.dart:42', baseFilePath: 'docs/a.md');
      expect(win.candidates, ['C:/Users/demo/app.dart']);
      expect(win.line, 42);

      final fileUrl = resolveMarkdownLink('file:///var/tmp/demo%20doc.md#L5', baseFilePath: 'docs/a.md');
      expect(fileUrl.candidates, ['/var/tmp/demo doc.md']);
      expect(fileUrl.line, 5);

      final winFileUrl = resolveMarkdownLink('file:///C:/repo/README.md', baseFilePath: 'docs/a.md');
      expect(winFileUrl.candidates, ['C:/repo/README.md']);

      final folder = resolveMarkdownLink('../assets/', baseFilePath: 'docs/a.md');
      expect(folder.candidates, ['assets']);
      expect(folder.trailingSlash, isTrue);

      final fromPlan = resolveMarkdownLink('server/src/http.rs:12', baseFilePath: null);
      expect(fromPlan.candidates, ['server/src/http.rs']);
      expect(fromPlan.line, 12);
    });

    test('純 #標題 為同頁錨點；http(s) 為外部網址；javascript:/data: 視為無效', () {
      final anchor = resolveMarkdownLink('#快速开始', baseFilePath: 'README.md');
      expect(anchor.kind, MarkdownLinkKind.anchor);
      expect(anchor.anchor, '快速开始');

      final web = resolveMarkdownLink('https://example.com/docs', baseFilePath: 'README.md');
      expect(web.kind, MarkdownLinkKind.external);
      expect(web.url, 'https://example.com/docs');

      expect(resolveMarkdownLink('javascript:alert(1)', baseFilePath: 'README.md').kind, MarkdownLinkKind.invalid);
      expect(resolveMarkdownLink('data:text/html,<script>', baseFilePath: 'README.md').kind, MarkdownLinkKind.invalid);
    });

    test('行內程式碼開啟專案根退回時先試同層再試專案根', () {
      final inline = resolveMarkdownLink(
        'server/src/http.rs:65',
        baseFilePath: 'docs/guide.md',
        allowProjectRootFallback: true,
      );
      expect(inline.candidates, ['docs/server/src/http.rs', 'server/src/http.rs']);
      expect(inline.line, 65);
    });
  });

  group('resolveMarkdownImage 圖片來源解析', () {
    test('分辨本機路徑、/ 根路徑、http(s)、data:image 與不安全協定', () {
      final rel = resolveMarkdownImage('../assets/logo%20v2.svg?raw=true', baseFilePath: 'docs/README.md');
      expect(rel.kind, MarkdownImageKind.localPath);
      expect(rel.candidates, ['assets/logo v2.svg']);
      expect(rel.displayName, 'logo v2.svg');

      final root = resolveMarkdownImage('/assets/hero.png', baseFilePath: 'docs/README.md');
      expect(root.candidates, ['assets/hero.png', '/assets/hero.png']);

      final remote = resolveMarkdownImage('https://example.com/a/b.png', baseFilePath: 'README.md');
      expect(remote.kind, MarkdownImageKind.remoteUrl);
      expect(remote.url, 'https://example.com/a/b.png');

      final data = resolveMarkdownImage('data:image/png;base64,AAAA', baseFilePath: 'README.md');
      expect(data.kind, MarkdownImageKind.dataUri);

      expect(resolveMarkdownImage('javascript:alert(1)', baseFilePath: 'README.md').kind, MarkdownImageKind.invalid);
    });
  });

  group('GitHub 標題錨點規則', () {
    test('支援中文、英文標點與重複標題加 -1、-2', () {
      expect(githubHeadingSlug('Hello, World!'), 'hello-world');
      expect(githubHeadingSlug('快速开始（Linux & macOS）'), '快速开始linux--macos');
      final slugger = HeadingSlugger();
      expect(slugger.next('安装步骤'), '安装步骤');
      expect(slugger.next('安装步骤'), '安装步骤-1');
      expect(slugger.next('安装步骤'), '安装步骤-2');
      expect(matchHeadingAnchor('安装步骤-1', ['安装步骤', '安装步骤-1']), '安装步骤-1');
      expect(matchHeadingAnchor('Hello, World!', ['hello-world']), 'hello-world');
    });
  });

  group('HTML 圖片與對齊標記解析', () {
    test('解析 <p align="center"><img src alt width></p> 與 <a href> 包圖片', () {
      final centered = parsePreviewHtmlImageBlock(
        '<p align="center"><img src="assets/banner.png" alt="横幅" width="320" /></p>',
      );
      expect(centered, isNotNull);
      expect(centered!.centered, isTrue);
      expect(centered.items, hasLength(1));
      expect(centered.items.single.src, 'assets/banner.png');
      expect(centered.items.single.alt, '横幅');
      expect(centered.items.single.widthPx, 320);

      final linked = parsePreviewHtmlImageBlock(
        '<div align="center"><a href="docs/guide.md"><img src="badge.svg" alt="指南" width="50%"></a></div>',
      );
      expect(linked, isNotNull);
      expect(linked!.centered, isTrue);
      expect(linked.items.single.href, 'docs/guide.md');
      expect(linked.items.single.widthFraction, 0.5);
    });

    test('解析 <picture> 深淺色 <source> 與忽略不安全 javascript: 連結', () {
      final pic = parsePreviewHtmlImageBlock('''
<p align="center">
  <a href="javascript:alert(1)">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="logo-dark.svg">
      <source media="(prefers-color-scheme: light)" srcset="logo-light.svg">
      <img src="logo.svg" alt="标志" width="200">
    </picture>
  </a>
</p>
''');
      expect(pic, isNotNull);
      expect(pic!.centered, isTrue);
      final item = pic.items.single;
      expect(item.src, 'logo.svg');
      expect(item.darkSrc, 'logo-dark.svg');
      expect(item.lightSrc, 'logo-light.svg');
      expect(item.widthPx, 200);
      expect(item.href, isNull);
    });

    test('夾雜文字或 <script>／<details> 等其他 HTML 時退回純文字（回傳 null）', () {
      expect(parsePreviewHtmlImageBlock('<script>alert(1)</script>'), isNull);
      expect(parsePreviewHtmlImageBlock('<p align="center">纯文字</p>'), isNull);
      expect(parsePreviewHtmlImageBlock('<details><summary>更多</summary><img src="a.png"></details>'), isNull);
    });
  });

  group('失敗原因與資料夾輔助', () {
    test('分類找不到、太大、格式不支援、網路錯誤與資料夾', () {
      expect(classifyPreviewImageError(const ApiError('文件不存在', 404)), '找不到文件');
      expect(classifyPreviewImageError(const ApiError('文件超过 20 MB', 413)), '文件太大');
      expect(classifyPreviewImageError(const PreviewImageFailure('格式不支持')), '格式不支持');
      expect(classifyPreviewImageError(Exception('SocketException: reset')), '网络错误');
      expect(isPreviewDirectoryError(const ApiError('只能预览文件，不能预览文件夹或设备', 400)), isTrue);
      expect(ancestorFolderPaths('docs/guides/api/'), ['docs', 'docs/guides', 'docs/guides/api']);
    });
  });
}
