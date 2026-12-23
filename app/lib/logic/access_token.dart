// 登入頁的訪問憑據（web/src/accessToken.ts）：貼上的、或用中文鍵盤打的字可能夾著空白與換行（iPhone 的拼音鍵盤打英文
// 時，字跟字之間會插入空白），憑據本身沒有空白，送出前拿掉。剩下的不是可見的 ASCII 字元時放不進請求標頭，算格式
// 有誤（傳回 null）。
String? cleanToken(String text) {
  final token = text.replaceAll(RegExp(r'\s+'), '');
  return RegExp(r'^[\x21-\x7e]*$').hasMatch(token) ? token : null;
}
