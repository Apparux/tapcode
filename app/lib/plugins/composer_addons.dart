// 輸入卡的插件槽（網頁端 web/src/composerAddons.tsx）：每個插件在每個輸入卡上各有一份 [ComposerAddon]，交出三個位置的
// 內容與送出前的處理；送給 CLI 的小欄位（提問的「其他」、拒绝并说明，lib/pages/session/addon_field.dart）也各有一份
// （[ComposerContext.field]）。輸入卡不認得任何一個插件，只提供三個位置：
// - note：浮在輸入卡右上方的提示（例如「已转为繁体 · 撤销」）
// - preview：輸入框下方（例如同步預覽）
// - action：送出鍵左邊的工具鍵
// 送出前依順序呼叫各插件的 [ComposerAddon.prepareSend]，前一個的結果交給下一個；有一個傳回 null 就不送出，原文由
// 輸入卡放回；插件出錯時也不送出（寧可再按一次，也不要送出沒處理過的文字）。
// 內建插件以 Dart 實作；上輸入卡的只有語言轉換（lib/plugins/lang_convert/，寫在 [composerPlugins]），它自己照
// 伺服器上的開關與設定決定出不出現。插件的開關與設定頁見 lib/plugins/host.dart、lib/pages/settings/plugin_market.dart；
// 自己做的插件還沒有 Dart 版。
import 'package:flutter/widgets.dart';

import '../api/api.dart';
import 'lang_convert/composer_addon.dart';

/// 交給插件的輸入卡（網頁端的 ComposerContext）：草稿與選取範圍在 [controller] 裡，換掉草稿就是設定它的值。
class ComposerContext {
  const ComposerContext({
    required this.agent,
    required this.controller,
    required this.focusNode,
    this.sessionId,
    this.api,
    this.onMissing,
    this.field = false,
  });

  /// 這個輸入卡的 CLI。
  final String agent;

  /// 送給 CLI 的小欄位（提問的「其他」、拒绝并说明，網頁端的 AddonField）：工具鍵在輸入框右邊、預覽在下面，不是輸入卡。
  final bool field;

  /// 會話的 ID：插件可以用它記住這個會話自己的選擇。
  final String? sessionId;
  final TextEditingController controller;
  final FocusNode focusNode;

  /// 會話所在那台的接口（讀插件的設定）。
  final Api? api;

  /// 應用裡還沒有的功能：說一聲，請使用者到網頁端。
  final ValueChanged<String>? onMissing;
}

/// 一個插件在一個輸入卡上（網頁端的 Runner）：內容變了就通知，輸入卡跟著重畫。
abstract class ComposerAddon extends ChangeNotifier {
  /// 浮在輸入卡右上方的提示。
  Widget? note(BuildContext context) => null;

  /// 輸入框下方。
  Widget? preview(BuildContext context) => null;

  /// 送出鍵左邊的工具鍵。
  Widget? action(BuildContext context) => null;

  /// 狀態列插件選單對應的插件；有子選單時，手機會話把工具鍵移到這裡，避免擠壓模型名稱。
  String? get menuPluginId => null;

  /// 操作目前這份草稿與會話的子選單內容，沿用輸入卡持有的同一份插件。
  Widget? menu(BuildContext context) => null;

  /// 送出時在輸入框立即清空之前呼叫，讓插件快照本次草稿的暫存狀態（例如語言轉換在預覽中挑選的寫法）。
  void snapshotForSend() {}

  /// 送出流程結束時呼叫；[sent] 為 false 且輸入框已放回原文時，插件可藉此還原快照狀態。
  void finishSend({required bool sent}) {}

  /// 送出前改寫要送的文字；傳回 null 不送出（原文由輸入卡放回）。
  /// 呼叫期間輸入框已先清空，插件不得在此方法內改寫 `host.controller`。
  Future<String?> prepareSend(String text) async => text;
}

typedef ComposerPlugin = ComposerAddon Function(ComposerContext context);

/// 上輸入卡的插件（照順序）。
final List<ComposerPlugin> composerPlugins = [LangConvertAddon.new];

/// 依順序交給各插件處理要送的文字；有一個說不送（null）或出錯就是 null。
Future<String?> prepareSendWith(List<ComposerAddon> addons, String text) async {
  var next = text;
  for (final addon in addons) {
    String? result;
    try {
      result = await addon.prepareSend(next);
    } catch (error) {
      debugPrint('插件处理要发送的文字时出错：$error');
      return null;
    }
    if (result == null) return null;
    next = result;
  }
  return next;
}
