// 合併入口（tool/test_all.dart 產生的 test/_test_all_*.dart）用的包裝：每個測試檔包成一個 group，名稱是原本的檔案路徑，
// 失敗的名稱仍找得到是哪一個檔。逐檔跑時每個檔各有一個程序，全域的狀態跟著程序結束；合在一起時同一個程序接著跑下一個檔，
// 這裡在每個檔開始前把會影響它的全域狀態設成新程序的樣子，跑完換回來。
//
// 以後在 lib 裡加全域的快取（頂層或 static 的 Map、Set，記住量過、讀過的結果），換到下一個檔就要重來的，加一個
// `@visibleForTesting` 的清除函式，在下面的 setUpAll 裡呼叫以維持全域狀態隔離。
//
// 這個檔只編進 test/ 底下的合併入口，分析器照位置（tool/）不把它當成測試。
// ignore_for_file: invalid_use_of_visible_for_testing_member
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/pages/session/files_panel.dart' show clearFileListings;
import 'package:tap_code/pages/team/team_member_options.dart' show clearTeamModelCaches;
import 'package:tap_code/platform/drop_files.dart' show DropFiles;
import 'package:tap_code/platform/paste_files.dart' show PasteFiles;
import 'package:tap_code/plugins/host.dart' show cpaQuotaPlugin;
import 'package:tap_code/plugins/ui_cards/ui_cards.dart' show clearOpenUiCardCaches;
import 'package:tap_code/state/search_folding.dart' show searchFolding;
import 'package:tap_code/state/self_update.dart' show SelfUpdateController;
import 'package:tap_code/theme/fonts.dart' show clearMonoMetrics;
import 'package:tap_code/ui/markdown.dart' show clearMarkdownMetrics;
import 'package:tap_code/ui/markdown_plugins.dart';

import '../test/text_cache_reset.dart' show clearTextCaches;

/// 把 [path]（從 app/ 算起的路徑）的 `main` 包成一個 group。[uri] 是那個檔的絕對位置：截圖照它所在的資料夾找。
void testFile(String path, String uri, void Function() body) {
  group(path, () {
    late GoldenFileComparator comparator;
    setUpAll(() async {
      // 逐檔跑時 flutter test 的入口照測試檔的位置建比對器（子資料夾的截圖在子資料夾的 goldens/）。
      comparator = goldenFileComparator;
      goldenFileComparator = LocalFileComparator(Uri.parse(uri));
      // 讀過的資產字串、解好的圖與 SVG 都有快取：前一個檔在假時間裡開始讀、沒讀完的那一份會一直掛在快取裡，
      // 這個檔再要同一份就永遠等不到（逐檔跑時快取是空的，這個檔自己讀得到）。
      rootBundle.clear();
      PaintingBinding.instance.imageCache
        ..clear()
        ..clearLiveImages();
      svg.cache.clear();
      await clearTextCaches();
      // lib 裡照引擎量字的結果記下的（Markdown 的行高、字型的上下伸，等寬字的字寬）跟著清掉，用到時重新量。
      clearMarkdownMetrics();
      clearMonoMetrics();
      // 右側欄的檔案清單照專案與會話記 30 秒（照真的時間）：前一個檔用同樣的 p1、s1 讀過別的清單時，這個檔畫成那一份。
      clearFileListings();
      clearTeamModelCaches();
      clearOpenUiCardCaches();
      // 插件宿主換上的 Markdown 上色與公式、搜尋的簡繁對照（plugins/host.dart 的 applyPlugins）：PluginHost.reset 不換回來，
      // 之後的檔畫的程式碼區塊都有顏色（status_plugins_desktop_test 以前因此逐檔跑）。
      markdownPlugins.value = const MarkdownPlugins();
      searchFolding.set(null);
      SelfUpdateController.debugReset();
      cpaQuotaPlugin.value = false;
      DropFiles.reset();
      PasteFiles.reset();
    });
    tearDownAll(() {
      goldenFileComparator = comparator;
      debugDefaultTargetPlatformOverride = null;
    });
    body();
  });
}
