// 程式碼編輯器照檔名選的語言（logic/editor_language.dart）：預期值照網頁端 @codemirror/language-data 6.5.2 的
// LanguageDescription.matchFilename，換成「代码高亮」插件的名稱。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/editor_language.dart';

void main() {
  test('設定檔：JSON、TOML、Markdown、YAML', () {
    expect(editorLanguageOf('settings.json'), 'json');
    expect(editorLanguageOf('settings.local.json'), 'json');
    expect(editorLanguageOf('config.toml'), 'ini');
    expect(editorLanguageOf('CLAUDE.md'), 'markdown');
    expect(editorLanguageOf('AGENTS.md'), 'markdown');
    expect(editorLanguageOf('docker-compose.yml'), 'yaml');
  });

  test('專案裡的檔：照路徑的副檔名，大小寫照原樣比', () {
    expect(editorLanguageOf('src/login.ts'), 'typescript');
    expect(editorLanguageOf('src/App.tsx'), 'typescript');
    expect(editorLanguageOf('scripts/run.sh'), 'bash');
    expect(editorLanguageOf('server/src/main.rs'), 'rust');
    expect(editorLanguageOf('web/index.html'), 'xml');
    expect(editorLanguageOf('Cargo.lock'), isNull);
    expect(editorLanguageOf('NOTES.MD'), isNull);
    expect(editorLanguageOf('model.R'), 'r');
  });

  test('檔名的規則對整段名稱比：專案根目錄的 Dockerfile 認得，子目錄裡的不認得（跟網頁端一樣）', () {
    expect(editorLanguageOf('Dockerfile'), 'dockerfile');
    expect(editorLanguageOf('docker/Dockerfile'), isNull);
    expect(editorLanguageOf('etc/nginx.conf'), 'nginx');
    expect(editorLanguageOf('Gemfile'), 'ruby');
    expect(editorLanguageOf('CMakeLists.txt'), isNull);
  });

  test('網頁端認得、插件沒有的語言照純文字（.m 是 Mathematica、.less、.groovy）', () {
    expect(editorLanguageOf('main.m'), isNull);
    expect(editorLanguageOf('main.mm'), 'objectivec');
    expect(editorLanguageOf('style.less'), isNull);
    expect(editorLanguageOf('.bashrc'), isNull);
    expect(editorLanguageOf('.env'), isNull);
  });

  test('檔名認不出來時照設定檔的格式', () {
    expect(editorLanguageOf('settings', format: 'json'), 'json');
    expect(editorLanguageOf('config', format: 'toml'), 'ini');
    expect(editorLanguageOf('README', format: ''), isNull);
    expect(editorLanguageOf('notes.txt', format: 'markdown'), 'markdown');
  });
}
