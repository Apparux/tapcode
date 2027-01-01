// 設定存的偏好照著畫的數字與文字（lib/logic/view_prefs.dart）：對話字級、對話欄寬度、字體的說明、送出的提示。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/terminal_reader.dart' show readerCopyLine;
import 'package:tap_code/logic/view_prefs.dart';

void main() {
  test('沒設定過時照網頁端的預設：觸控與滑鼠不同', () {
    const touch = ViewPrefsData.defaults(touch: true);
    expect((touch.uiSize, touch.chatSize, touch.enterSends, touch.keybar, touch.mascots), (13, 14, false, true, true));
    expect((touch.chatFont, touch.chatWidth, touch.shellDock), ('ui', 'full', 'side'));
    const mouse = ViewPrefsData.defaults(touch: false);
    expect(
      (mouse.uiSize, mouse.chatSize, mouse.enterSends, mouse.keybar, mouse.chatWidth),
      (14, 15, true, false, 'full'),
    );
    // 織线：對話頁預設關閉，團隊流程的布面預設開啟，兩個分開存。
    expect((mouse.weave, mouse.weaveCloth), (false, true));
  });

  test('對話字級是固定的像素：除掉介面的縮放', () {
    // 手機預設：介面 13（不縮放）、對話 14。
    expect(chatTextSize(14, 13), 14);
    // 電腦預設：整個畫面放大 14/13，對話 15 像素。
    expect(chatTextSize(15, 14) * 14 / 13, closeTo(15, 1e-9));
    // 介面字號調大，對話字號在螢幕上不變。
    expect(chatTextSize(18, 17) * 17 / 13, closeTo(18, 1e-9));
    expect(const ViewPrefsData.defaults(touch: false).chatText, closeTo(13.9286, 1e-4));
  });

  test('字體的說明：照網頁端；用不到系統字型的平台寫明以哪一種顯示', () {
    String note(String id, {bool system = false, bool web = false}) => fontNote(fontOf(id)!, system: system, web: web);
    expect(note('inter'), '界面常用，小字清楚');
    expect(note('inconsolata'), '窄字宽：手机终端多显示约两成的列，中文也对得齐');
    expect(note('serif'), '适合读长文');
    expect(note('fira'), '带连字');
    expect(note('maple', web: true), '圆润，久看不累');
    // iOS、macOS 的原生版：系統字照網頁端；系統等寬寫 App 實際用的。
    expect(note('system', system: true), '苹方、SF Pro、微软雅黑');
    expect(note('system-mono', system: true), 'SF Mono、Menlo');
    // 網頁版與其他平台用不到系統字型。
    expect(note('system', web: true), '网页版无法使用系统字体，以 Inter 显示');
    expect(note('system-mono', web: true), '网页版无法使用系统字体，以 Inconsolata 显示');
    expect(note('system'), '此平台无法使用系统字体，以 Inter 显示');
    expect(note('system-mono'), '此平台无法使用系统字体，以 Inconsolata 显示');
    expect(fontNote((id: 'ui', name: '跟随界面', kind: 'sans', note: '和界面用同一种字体'), system: false, web: false), '和界面用同一种字体');
  });

  test('對話欄的寬度：預設跟隨頁面取 78%（760 到 1180），較寬 1040，舊存檔值換算為跟隨頁面', () {
    expect(chatColumn(1008, 'full'), closeTo(786.24, 1e-9));
    expect(chatColumn(800, 'full'), 760);
    expect(chatColumn(2000, 'full'), 1180);
    expect(chatColumn(1008, 'wide'), 1040);
    // 未知或舊值同樣落入跟隨頁面算法。
    expect(chatColumn(1008, 'legacy'), closeTo(786.24, 1e-9));
    // 滑鼠操作時 CSS 像素是 13/14。
    expect(chatColumn(936, 'full', px: 13 / 14), closeTo(730.08, 1e-9));
    expect(chatColumn(936, 'wide', px: 13 / 14), closeTo(1040 * 13 / 14, 1e-9));
  });

  test('限寬置中時左右的留白', () {
    expect(columnInset(402, null, least: 12), 12);
    // 手機：對話欄比畫面寬，照原本的留白。
    expect(columnInset(402, 760, least: 12), 12);
    expect(columnInset(1008, 786, least: 12), 111);
    expect(columnInset(1008, 1000, least: 12), 12);
  });

  test('輸入框提示裡怎麼送出', () {
    expect(sendHint(enterSends: true, mac: true), '回车发送 · Shift+回车换行');
    expect(sendHint(enterSends: false, mac: true), '⌘+回车发送');
    expect(sendHint(enterSends: false, mac: false), 'Ctrl+回车发送');
    expect(composerHint('回车发送 · Shift+回车换行', queueing: false), '（回车发送 · Shift+回车换行）');
    // 排隊時只換第一個「发送」（網頁端的 String.replace）。
    expect(composerHint('回车发送 · Shift+回车换行', queueing: true), '（回车排队 · Shift+回车换行）');
    expect(composerHint('⌘+回车发送', queueing: true), '（⌘+回车排队）');
  });

  test('相同的偏好相等（只有變了才重畫）', () {
    expect(const ViewPrefsData.defaults(touch: true), const ViewPrefsData.defaults(touch: true));
    expect(
      const ViewPrefsData.defaults(touch: true) ==
          const ViewPrefsData(uiSize: 13, chatSize: 14, enterSends: false, keybar: true, mascots: false),
      isFalse,
    );
  });

  test('閱讀版拷貝：空的一列還原成空行', () {
    expect(readerCopyLine(' '), '');
    expect(readerCopyLine('ls -la'), 'ls -la');
  });
}
