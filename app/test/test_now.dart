// 測試裡的「現在」：每一項測試開始前取一次，同一項裡讀到的都一樣（由 flutter_test_config.dart 的 setUp、tearDown 管）。
//
// tool/test_all.sh 把測試檔合成幾個入口時，所有檔的 main 在一開始就宣告完：宣告時（main、group 的本體，或頂層的 final
// 第一次被讀到時）記下的現在時間，到真的跑那一項時已經過去幾分鐘，lib 照 DateTime.now() 算的「刚刚」變成「3分钟前」。
// 測試要現在時間一律讀 [testNow]，不直接寫 DateTime.now()（tool/test_all.dart 的 _cannotMerge 看到直接寫的檔只能逐檔跑）；
// 宣告時讀到 [testNow] 就丟錯誤，逐檔跑時也一樣，寫錯的地方當場看得到。

int? _now;

/// 這一項測試開始時的現在時間（毫秒）。只能在測試本體、setUp、tearDown 裡讀；setUpAll 與宣告時讀到會丟錯誤。
int get testNow =>
    _now ??
    (throw StateError(
      'testNow 只能在測試本體、setUp、tearDown 裡讀：宣告測試時（main、group 的本體、頂層的 final）記下的時間，'
      '合併跑時到真的跑那一項已經過期',
    ));

/// flutter_test_config.dart 用：每一項開始前取現在時間。
void startTestNow() => _now = DateTime.now().millisecondsSinceEpoch;

/// flutter_test_config.dart 用：每一項結束後清掉，之後（下一項開始前、宣告時）讀到就丟錯誤。
void stopTestNow() => _now = null;
