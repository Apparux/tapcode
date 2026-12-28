// 輸入權的純邏輯，逐行照 web/src/controlReclaim.ts；測試在 test/logic/control_reclaim_test.dart。
// - 誰可以申請空著的輸入權（shouldAcquireControl）、送出申請之後在等回覆的期間（acquiringAfter），這段期間不算「在別台」
//   （controlAway）；只有從別台切過來才亮「剛切過來」的紫光（arrivedFromOther）。
// - 這個頁面握著輸入權時，為了拿完整的回放自己重新接上（會話串流的 loadAll：手機從對話換到終端、「+」裡的「直接键入」）。
//   接上之前後端還記著剛關掉的舊連線握著輸入權，新的連線先收到「被佔用、不是你的」：照常處理的話，輸入權看起來被別台拿走，
//   終端變成唯讀，手機鍵盤剛打開又收起。所以接上時申請續接（握著的是自己的舊連線），這段期間收到的「不是你的」先不理，等回到
//   自己手上（reclaimStep）。
// - 代表這一頁的識別碼（newPageKey）：網路斷掉後重新連上時，後端照它認出這一頁還握著輸入權的舊連線，把輸入權交過來。

import 'dart:math';

/// 初次開啟可以申請空著的輸入權；之後只有原持有者自動續接，觀看頁面不參與競爭。
bool shouldAcquireControl(bool opened, bool holding) => !opened || holding;

/// 這個頁面送出申請（acquire：打開會話、原持有者重新接上；打開時接管也算）之後，在等後端回覆：輸入權還沒到手，但也不在
/// 別台。後端對新的連線先送接上那一刻的狀態（不是你的），處理完申請才送新的；以前這段期間照「不在這台」處理，每次打開會話
/// 輸入區都先變灰、浮出「当前设备尚未取得输入权」，拿到之後又亮「剛切過來」的紫光。
///
/// 照常處理一則輸入權的狀態（見 [reclaimStep]）之後還在不在等：這一則又送出申請或接管（[asked]）就等；拿到了不等；別台握著時
/// 不等（後端的 acquire 只拿空著的，這次申請不會成功），照別台在用處理；還空著是申請還在路上，接著等，最多 [acquireWait]。
bool acquiringAfter(bool acquiring, bool asked, bool mine, bool occupied) =>
    !mine && (asked || (acquiring && !occupied));

/// 收到接上那一刻的狀態之後，申請的回覆最多再等這麼久；還沒拿到就不等，照最後收到的狀態顯示（變灰、顯示切換的入口）。
/// 從接上那一刻的狀態起算：回放大、網路慢時，那一則要等回放送完才到。
const acquireWait = Duration(milliseconds: 3000);

/// 輸入區變灰、點不到，浮出「切换到这台」：會話在跑、連著、這台沒握著輸入權（別台在用，或空著、這台只在看），也不在等
/// 剛送出的申請（見 [acquiringAfter]）。
bool controlAway(bool running, bool online, bool mine, bool acquiring) => running && online && !mine && !acquiring;

/// 輸入卡亮一下紫光（「剛切過來」）：只在按「切换到这台」的那一刻別台正握著輸入權（[fromOther]），之後輸入權到了這台時亮。
/// 打開會話、斷線後申請回來、輸入權空著時切換的都不亮。
bool arrivedFromOther(bool fromOther, bool mine) => fromOther && mine;

/// 收到一則輸入權的狀態時怎麼辦：
/// - `apply`：沒有在接回，照常處理。
/// - `done`：接回來了，結束接回，照常處理這一則。
/// - `acquire`：還在接回，輸入權空著（舊連線關掉了）：要一次，狀態先不動。
/// - `wait`：還在接回，舊連線還握著：等舊連線釋放或續接完成，狀態先不動。
enum ReclaimStep { apply, done, acquire, wait }

ReclaimStep reclaimStep(bool reclaiming, bool mine, bool occupied) {
  if (!reclaiming) return ReclaimStep.apply;
  if (mine) return ReclaimStep.done;
  return occupied ? ReclaimStep.wait : ReclaimStep.acquire;
}

/// 接回最多等這麼久；還沒回到手上就照最後收到的狀態處理（例如真的被另一台接走）。
const reclaimWait = Duration(milliseconds: 3000);

/// 前景可見會話串流的靜默心跳間隔：對齊中轉 WebSocket 的 20 秒探測週期，涵蓋常見 30–60 秒 NAT／代理閒置逾時；
/// 期間若已有輸出或狀態訊框到達則略過當輪 ping，不在背景或非當前分頁發送。
const streamHeartbeatInterval = Duration(seconds: 20);

/// 會話串流 `ping` 的回應逾時（與 `wake()` 及事件連線一致為 4 秒）：容忍行動網路抖動，無回應即重連。
const streamProbeTimeout = Duration(seconds: 4);

/// 點擊「切换到这台」送出 `takeover` 後若限定時間內仍未取得輸入權（例如舊連線已無聲斷開），自動重連並再接管一次。
const takeoverRetryTimeout = Duration(milliseconds: 1800);

/// 目前連線清單中是否存在「非本裝置」的其他裝置（`device` 為憑據 ID 或中轉憑據加原裝置識別，同一裝置的多個視窗相同）。
bool hasOtherConnectedDevice(Iterable<({String id, String device})> devices, String? selfId) {
  ({String id, String device})? self;
  for (final item in devices) {
    if (item.id == selfId) {
      self = item;
      break;
    }
  }
  for (final item in devices) {
    if (item.id == selfId) continue;
    if (self == null || self.device.isEmpty || item.device.isEmpty || item.device != self.device) {
      return true;
    }
  }
  return false;
}

/// HTTP 409 回應是否為會話或團隊統籌的輸入權拒絕（含結構化 `code` 與舊版文字回落）。
bool isHttpInputControlDenied(int status, String? code, String message) {
  if (status != 409) return false;
  if (code != null) return code == 'input_control_required' || code == 'control_required';
  final hasWord = message.contains('输入权') || message.contains('控制权');
  if (!hasWord) return false;
  return message.contains('切换到这台') || message.contains('尚未取得') || message.contains('保留') || message.contains('属于其他设备');
}

/// 已確認場上只有這一台裝置（無其他連線裝置、亦無後端串流明確回報的離線他台保留）時，不顯示「另一台设备」「其他设备」等說法。
String sanitizeControlDenialMessage(String raw, {required bool knownSingleDevice}) {
  if (knownSingleDevice && (raw.contains('另一台设备') || raw.contains('其他设备'))) {
    return '当前设备尚未取得输入权，请先切换到这台';
  }
  return raw;
}

/// 代表這一頁的識別碼，接上會話串流時放在登入訊息裡（server/src/stream.rs 的 `page`）：同一個串流（api/stream.dart 的
/// SessionStream）重新連線時沿用，新開的串流換新的；背景補齊那一條（ReplayFetch）不帶。
///
/// 網路斷掉（手機進電梯、換網路）時，這一頭的連線已中斷，後端那一頭還沒發現、仍握著輸入權，要等 TCP 逾時（前面有反向代理時
/// 可能十幾分鐘）。以前重新連上之後申請不到（後端以為輸入權在別台），等 3 秒浮出「另一台设备正在输入」，要按「切换到这台」
/// 再確認。現在後端照這個識別碼認出同一頁的舊連線（只在同一個憑據裡比對），把輸入權交給新的連線、斷開舊的。
/// 32 個十六進位字（16 個隨機位元組，用系統的安全亂數）。
String newPageKey([Random? random]) {
  final source = random ?? Random.secure();
  return [for (var i = 0; i < 16; i++) source.nextInt(256).toRadixString(16).padLeft(2, '0')].join();
}
