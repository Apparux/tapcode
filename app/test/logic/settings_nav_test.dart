// 設定兩大區導覽、搜尋、舊 id 導向、中轉伺服器名稱與首頁摘要測試。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/settings_nav.dart';

const _prefs = SummaryPrefs(
  uiSize: 13,
  chatSize: 14,
  fontSize: 12,
  enterSends: false,
  keybar: true,
  notify: false,
  gpu: false,
  virtualList: false,
);

const _base = SummaryState(
  prefs: _prefs,
  gpu: GpuState.off,
  remembered: true,
  themeName: '浅色',
  themesInstalled: 0,
  pluginsInstalled: 1,
  pluginPages: [
    (title: '示例插件', parts: ['甲 → 乙', '手动']),
  ],
  notice: (supported: true, permission: 'default', push: true, app: false),
  host: 'myus1',
  agents: [
    (id: 'claude', available: true, name: null),
    (id: 'codex', available: true, name: null),
    (id: 'shell', available: true, name: null),
  ],
);

List<(SectionId, String)> _firsts(List<SearchHit> hits) => [for (final hit in hits) (hit.id, hit.items.first.id)];

void main() {
  group('兩大區分類與伺服器名稱', () {
    test('每一類在第一層、subSections 或舊轉向表各出現一次，設定項 id 不重複，且執行機器包含模型價格與自動更新', () {
      expect(subSections, {SectionId.themes: SectionId.appearance});
      expect(legacySectionRedirects, {
        SectionId.localDevice: SectionId.device,
        SectionId.savedServers: SectionId.servers,
        SectionId.about: SectionId.update,
      });
      for (final MapEntry(key: sub, value: parent) in subSections.entries) {
        expect(sectionOrder, isNot(contains(sub)));
        expect(sectionOrder, contains(parent));
      }
      for (final MapEntry(key: legacy, value: target) in legacySectionRedirects.entries) {
        expect(sectionOrder, isNot(contains(legacy)));
        expect(sectionOrder, contains(target));
      }
      expect(
        [...sectionOrder, ...subSections.keys, ...legacySectionRedirects.keys]
          ..sort((a, b) => a.name.compareTo(b.name)),
        [...sections.keys]..sort((a, b) => a.name.compareTo(b.name)),
      );
      expect([for (final group in sectionGroups) ...group], sectionOrder);
      final ids = [
        for (final id in [...sectionOrder, ...subSections.keys])
          for (final item in sections[id]!.items) item.id,
      ];
      expect(ids.toSet().length, ids.length);
      expect(sections[SectionId.machine]!.items.map((item) => item.id), contains('model-prices'));
    });

    test('分為「本设备」「Agent 与对话」「Tap Code Core」「访问与连接」四組，各組開頭標明影響範圍並可反查所屬大區', () {
      expect(settingCategories, hasLength(4));
      expect(
        [for (final category in settingCategories) category.label],
        ['本设备', 'Agent 与对话', 'Tap Code Core', '访问与连接'],
      );
      expect(
        [for (final category in settingCategories) category.subtitle],
        ['当前设备的显示、通知与版本更新', '影响此服务器上的所有设备与会话', '影响此服务器的运行与所有会话', '影响此服务器的登录设备与连接'],
      );
      expect(settingCategories[0].sections, [
        SectionId.appearance,
        SectionId.input,
        SectionId.notify,
        SectionId.performance,
        SectionId.update,
      ]);
      expect(settingCategories[1].sections, [
        SectionId.agents,
        SectionId.parser,
        SectionId.notifyChannels,
        SectionId.plugins,
      ]);
      expect(settingCategories[2].sections, [
        SectionId.machine,
        SectionId.memory,
        SectionId.sharedFolders,
        SectionId.metrics,
        SectionId.logs,
      ]);
      expect(settingCategories[3].sections, [SectionId.lan, SectionId.servers, SectionId.device, SectionId.connection]);
      for (final category in settingCategories) {
        for (final id in category.sections) {
          expect(categoryOf(id).id, category.id);
        }
      }
      expect(categoryOf(SectionId.themes).id, SettingCategoryId.device);
      expect(categoryOf(SectionId.localDevice).id, SettingCategoryId.access);
      expect(categoryOf(SectionId.savedServers).id, SettingCategoryId.access);
      expect(categoryOf(SectionId.lan).id, SettingCategoryId.access);
      expect(resolveSettingTarget('theme-store'), const SettingSectionTarget(SectionId.themes, itemId: 'theme-store'));
      expect(_firsts(searchSettings('主题商店')), [(SectionId.themes, 'theme-store')]);
      expect(categoryOf(SectionId.about).id, SettingCategoryId.device);
      expect(categoryOf(SectionId.agents).id, SettingCategoryId.agent);
      expect(categoryOf(SectionId.memory).id, SettingCategoryId.kernel);
      expect(categoryOf(SectionId.update).id, SettingCategoryId.device);
      expect(categoryOf(SectionId.servers).id, SettingCategoryId.access);
    });

    test('伺服器範圍名稱與右側頁頭麵包屑：直連優先取自訂名稱或主機簡稱，經中轉轉發時顯示中轉目標名稱', () {
      final deviceCat = settingCategories[0];
      final kernelCat = settingCategories[2];
      final localByHost = resolveServerScopeName(
        viewingRelay: false,
        localHost: 'build-01.tail1a2b3c.ts.net',
        savedServerName: '本机',
      );
      expect(localByHost, 'build-01');
      expect(categoryTitle(deviceCat, serverName: localByHost), '本设备');
      expect(categoryTitle(kernelCat, serverName: localByHost), 'Tap Code Core');
      expect(categoryBreadcrumb(deviceCat, serverName: localByHost), '本设备 · 当前设备的显示、通知与版本更新');
      expect(categoryBreadcrumb(kernelCat, serverName: localByHost), 'Tap Code Core（build-01） · 影响此服务器的运行与所有会话');

      final localNamed = resolveServerScopeName(
        viewingRelay: false,
        localInfoName: '主力开发机',
        localHost: 'build-01',
        savedServerName: '本机',
      );
      expect(categoryBreadcrumb(kernelCat, serverName: localNamed), 'Tap Code Core（主力开发机） · 影响此服务器的运行与所有会话');

      final relayName = resolveServerScopeName(
        viewingRelay: true,
        viewedName: 'nas-01',
        localInfoName: '主力开发机',
        localHost: 'build-01',
      );
      expect(relayName, 'nas-01');
      expect(categoryBreadcrumb(kernelCat, serverName: relayName), 'Tap Code Core（nas-01） · 影响此服务器的运行与所有会话');

      // 中轉時若暫未取得伺服器名稱，麵包屑不帶空括號。
      final relayFallback = resolveServerScopeName(
        viewingRelay: true,
        viewedName: '   ',
        localInfoName: '主力开发机',
        localHost: 'build-01',
      );
      expect(relayFallback, '');
      expect(categoryBreadcrumb(kernelCat, serverName: relayFallback), 'Tap Code Core · 影响此服务器的运行与所有会话');
      expect(
        categoryBreadcrumb(
          kernelCat,
          serverName: resolveServerScopeName(viewingRelay: true, viewedName: null, localHost: 'myus1'),
        ),
        'Tap Code Core · 影响此服务器的运行与所有会话',
      );
    });

    test('只認得已知分類與相容別名，舊項目 id 與模型價格都能導向統一後的新位置', () {
      expect(sectionOf('plugins'), SectionId.plugins);
      expect(sectionOf('lan'), SectionId.lan);
      expect(sectionOf('lan-access'), SectionId.lan);
      expect(sectionOf('localDevice'), SectionId.localDevice);
      expect(sectionOf('local-device'), SectionId.device);
      expect(sectionOf('notify-channels'), SectionId.notifyChannels);
      expect(sectionOf('server-metrics'), SectionId.metrics);
      expect(sectionOf('lang'), isNull);
      expect(sectionOf('toString'), isNull);
      expect(sectionOf(null), isNull);

      // 整併後的舊子項與舊分類皆無縫轉向「设备与访问令牌」、「输入」與「服务器与连接」。
      expect(resolveSettingTarget('localDevice'), const SettingSectionTarget(SectionId.device));
      expect(resolveSettingTarget('local-device'), const SettingSectionTarget(SectionId.device));
      expect(resolveSettingTarget('remember'), const SettingSectionTarget(SectionId.device, itemId: 'remember'));
      expect(
        resolveSettingTarget('preview-bridge'),
        const SettingSectionTarget(SectionId.input, itemId: 'preview-bridge'),
      );
      expect(resolveSettingTarget('logout'), const SettingSectionTarget(SectionId.device, itemId: 'logout'));
      expect(
        resolveSettingTarget('notify-channels'),
        const SettingSectionTarget(SectionId.notifyChannels, itemId: 'notify-channels'),
      );
      expect(
        resolveSettingTarget('cli-bell'),
        const SettingSectionTarget(SectionId.notifyChannels, itemId: 'cli-bell'),
      );
      expect(resolveSettingTarget('metrics'), const SettingSectionTarget(SectionId.metrics, itemId: 'metrics'));
      expect(resolveSettingTarget('pair'), const SettingSectionTarget(SectionId.device, itemId: 'pair'));
      expect(resolveSettingTarget('lan-access'), const SettingSectionTarget(SectionId.lan, itemId: 'lan-access'));

      // 統一後的「服务器与连接」：servers / add-server / saved-servers / direct-server / savedServers 皆導向 SectionId.servers。
      expect(resolveSettingTarget('servers'), const SettingSectionTarget(SectionId.servers, itemId: 'servers'));
      expect(resolveSettingTarget('add-server'), const SettingSectionTarget(SectionId.servers, itemId: 'add-server'));
      expect(
        resolveSettingTarget('saved-servers'),
        const SettingSectionTarget(SectionId.servers, itemId: 'saved-servers'),
      );
      expect(
        resolveSettingTarget('savedServers'),
        const SettingSectionTarget(SectionId.servers, itemId: 'saved-servers'),
      );
      expect(
        resolveSettingTarget('direct-server'),
        const SettingSectionTarget(SectionId.servers, itemId: 'direct-server'),
      );
      expect(sectionOf('saved-servers'), SectionId.servers);

      // 舊的 model-prices 導向用量頁價格段；舊後端無 prices 時回 null。
      expect(resolveSettingTarget('model-prices'), const UsagePricesTarget());
      expect(resolveSettingTarget('model-prices', hasPrices: false), isNull);

      // 舊後端無 memoryGuard / memberLimits 時不導向不存在的子項；新後端皆導向新獨立的「内存管理」頁。
      expect(resolveSettingTarget('memory-guard', hasMemoryGuard: false), isNull);
      expect(
        resolveSettingTarget('memory-guard', hasMemoryGuard: true),
        const SettingSectionTarget(SectionId.memory, itemId: 'memory-guard'),
      );
      expect(resolveSettingTarget('member-limits', hasMemberLimits: false), isNull);
      expect(
        resolveSettingTarget('member-limits', hasMemberLimits: true),
        const SettingSectionTarget(SectionId.memory, itemId: 'member-limits'),
      );
      expect(resolveSettingTarget('memory'), const SettingSectionTarget(SectionId.memory));
      expect(sectionOf('memory-management'), SectionId.memory);
      expect(sectionOf('about'), SectionId.about);
      expect(sectionOf('client-update'), SectionId.update);
      expect(sectionOf('software-update'), SectionId.update);
      expect(resolveSettingTarget('about'), const SettingSectionTarget(SectionId.update, itemId: 'client-about'));
      expect(
        resolveSettingTarget('client-about'),
        const SettingSectionTarget(SectionId.update, itemId: 'client-about'),
      );
    });
  });

  group('searchSettings 與價格搜尋導向', () {
    test('沒有輸入時沒有結果', () {
      expect(searchSettings('  '), isEmpty);
      expect(matchesUsagePrices('  '), isFalse);
    });

    test('找到各個字體設定，都在外观', () {
      final hits = searchSettings('字体');
      expect([for (final hit in hits) hit.id], [SectionId.appearance]);
      expect([for (final item in hits.first.items) item.id], ['ui-font', 'chat-font', 'mono-font']);
    });

    test('搜尋「通知」同時找到本設備的系统通知與伺服器的通知渠道；舊後端無 notifyChannels 時不列出渠道項', () {
      final hits = searchSettings('通知');
      expect([for (final hit in hits) hit.id], [SectionId.notify, SectionId.notifyChannels]);
      final legacy = withNotifyChannelsSetting(false);
      final barkHits = searchSettings('bark', legacy);
      expect(barkHits, isEmpty);
    });

    test('大區說明與伺服器名稱片段不灌水；搜「设备」命中統一設備頁，搜「局域网」命中局域網訪問', () {
      final deviceQuery = searchSettings('设备', sections, 'tap-linux-prod');
      expect([for (final hit in deviceQuery) hit.id], contains(SectionId.device));
      expect([for (final hit in deviceQuery) hit.id], isNot(contains(SectionId.appearance)));

      expect(_firsts(searchSettings('局域网访问')), [(SectionId.lan, 'lan-access')]);
      expect(_firsts(searchSettings('0.0.0.0')), [(SectionId.lan, 'lan-access')]);
      expect(searchSettings('tailscale').map((h) => h.id), contains(SectionId.lan));
      expect(_firsts(searchSettings('标注')), [(SectionId.input, 'preview-bridge')]);

      // 搜大區說明裡的詞或伺服器名稱片段：不會整區列出。
      expect(searchSettings('影响', sections, 'tap-linux-prod'), isEmpty);
      expect(searchSettings('当前设备', sections, 'tap-linux-prod'), isEmpty);
      expect(searchSettings('nas-01', sections, 'nas-01'), isEmpty);
      expect(searchSettings('tap', sections, 'tap-linux-prod').map((h) => h.id), [SectionId.update, SectionId.agents]);

      // 整個查詢等於四組大區名稱（或舊名「执行内核」）時列出該組全部項目。
      final wholeDevice = searchSettings('本设备', sections, 'nas-01');
      expect([for (final hit in wholeDevice) hit.id], settingCategories[0].sections);
      final wholeAgent = searchSettings('Agent 与对话', sections, 'nas-01');
      expect([for (final hit in wholeAgent) hit.id], settingCategories[1].sections);
      final wholeKernel = searchSettings('Tap Code Core', sections, 'nas-01');
      expect([for (final hit in wholeKernel) hit.id], settingCategories[2].sections);
      final wholeKernelLegacy = searchSettings('执行内核', sections, 'nas-01');
      // 「版本与更新」在「本设备」，內容含執行內核的更新，一起列出。
      expect([for (final hit in wholeKernelLegacy) hit.id], [SectionId.update, ...settingCategories[2].sections]);
      final wholeAccess = searchSettings('访问与连接', sections, 'nas-01');
      expect([for (final hit in wholeAccess) hit.id], settingCategories[3].sections);
      final serverQuery = searchSettings('服务器与连接', sections, 'tap-linux-prod');
      expect(serverQuery.first.id, SectionId.servers);
      expect(
        searchSettings('服务器', sections, 'tap-linux-prod').map((h) => h.id),
        containsAll([SectionId.servers, SectionId.machine]),
      );
    });

    test('點擊搜尋結果定位到名稱最相符的那一項：分類的搜尋詞也算命中，不能只取第一項', () {
      String? best(String query) {
        final hit = searchSettings(query).firstWhere((hit) => hit.id == SectionId.update);
        return bestItemOf(hit, query)?.id;
      }

      expect(best('回到上一版'), 'rollback');
      expect(best('执行内核更新'), 'update-now');
      expect(best('执行内核 频道'), 'update-channel');
      expect(best('客户端更新'), 'client-about');
      expect(best('版本与更新'), 'client-about');
      expect(best('下载更新'), 'update-now');
      expect(bestItemOf((id: SectionId.update, items: const []), '更新'), isNull);
    });

    test('搜尋「价格」「models.dev」「自动更新」同時命中执行机器與 matchesUsagePrices；舊後端無 prices 時不列出', () {
      expect(_firsts(searchSettings('价格')), [(SectionId.machine, 'model-prices')]);
      expect(_firsts(searchSettings('模型价格')), [(SectionId.machine, 'model-prices')]);
      expect(_firsts(searchSettings('models.dev')), [(SectionId.machine, 'model-prices')]);
      expect(_firsts(searchSettings('自动更新')), [(SectionId.machine, 'model-prices')]);
      expect(matchesUsagePrices('价格'), isTrue);
      expect(matchesUsagePrices('模型价格'), isTrue);
      expect(matchesUsagePrices('price sync'), isTrue);
      expect(matchesUsagePrices('litellm'), isTrue);
      expect(matchesUsagePrices('models.dev'), isTrue);
      expect(matchesUsagePrices('价格', enabled: false), isFalse);
      expect(matchesUsagePrices('字体'), isFalse);

      final legacy = withPricesSetting(false);
      expect(searchSettings('价格', legacy), isEmpty);
      expect(searchSettings('models.dev', legacy), isEmpty);
      expect(legacy[SectionId.machine]!.detail, '主机、执行身份、终端与执行内核');
    });

    test('多個詞要落在同一個設定項，大小寫不拘', () {
      expect(_firsts(searchSettings('Claude 路径')), [(SectionId.agents, 'agent-paths')]);
      expect(_firsts(searchSettings('环境变量 api')), [(SectionId.agents, 'agent-quick')]);
      expect(_firsts(searchSettings('多组 中转')), [(SectionId.agents, 'agent-profiles')]);
      expect(searchSettings('不存在的设置'), isEmpty);
    });

    test('原生與舊後端搜尋不出現停止與卸載，僅網頁支援時經 withServiceLifecycleSetting 加入', () {
      expect(searchSettings('停止执行内核'), isEmpty);
      expect(searchSettings('卸载并保留数据'), isEmpty);
      expect(searchSettings('停止执行内核', withServiceLifecycleSetting(false)), isEmpty);
      final webLifecycle = withServiceLifecycleSetting(true);
      expect(_firsts(searchSettings('停止执行内核', webLifecycle)), [(SectionId.update, 'service-lifecycle')]);
      expect(_firsts(searchSettings('卸载并保留数据', webLifecycle)), [(SectionId.update, 'service-lifecycle')]);
    });
  });

  group('withPluginPages', () {
    const pages = [
      PluginPageMeta(
        title: '示例插件',
        keywords: 'demo 示例 繁体',
        items: [SettingItem('demo-pair', '方向', '源 目标'), SettingItem('demo-dict', '个人词库', 'dictionary 词库')],
      ),
    ];

    test('沒有插件的設定頁時就是原本的分類', () {
      expect(identical(withPluginPages([]), sections), isTrue);
      expect(searchSettings('词库'), isEmpty);
    });

    test('插件的設定項併進「插件」這一類，搜尋得到', () {
      final all = withPluginPages(pages);
      expect(all[SectionId.plugins]!.detail, '插件市场与示例插件');
      expect([for (final item in all[SectionId.plugins]!.items) item.id], ['plugins-market', 'demo-pair', 'demo-dict']);
      expect([for (final item in searchSettings('词库', all).first.items) item.id], ['demo-dict']);
      final hits = searchSettings('繁体', all);
      expect(hits, hasLength(1));
      expect(hits.first.id, SectionId.plugins);
      expect(hits.first.items, all[SectionId.plugins]!.items);
      expect(sectionKeywords(SectionId.plugins, all), contains('个人词库'));
      expect(sections[SectionId.plugins]!.items, hasLength(1));
    });
  });

  group('summarize', () {
    test('性能：開了 GPU 加速卻用不了時寫出來', () {
      final prefs = _prefs.copyWith(gpu: true, virtualList: true);
      expect(summarize(_base.copyWith(prefs: prefs, gpu: GpuState.on))[SectionId.performance], ['GPU 加速', '虚拟列表']);
      expect(
        summarize(_base.copyWith(prefs: prefs, gpu: GpuState.unsupported))[SectionId.performance]!.first,
        'GPU 加速不可用',
      );
    });

    test('預設狀態的一行摘要', () {
      // 對話解析的摘要尚未讀到時不寫；未安裝主題時寫內建主題；沒有中轉或額外直連伺服器時寫當前主工作區。
      expect(summarize(_base), {
        SectionId.appearance: ['浅色', '界面 13', '对话 14', '终端 12'],
        SectionId.input: ['回车换行', '显示终端按键'],
        SectionId.notify: ['未开启'],
        SectionId.performance: ['不用 GPU 加速', '不用虚拟列表'],
        SectionId.localDevice: ['已记住此设备'],
        SectionId.savedServers: <String>[],
        SectionId.about: ['网页客户端'],
        SectionId.themes: ['内置 Claude 与经典'],
        SectionId.plugins: ['示例插件 甲 → 乙', '手动'],
        SectionId.notifyChannels: ['Bark 与 Webhook'],
        SectionId.agents: ['Claude Code、Codex'],
        SectionId.parser: <String>[],
        SectionId.machine: ['myus1'],
        SectionId.memory: ['内存保护与成员上限'],
        SectionId.sharedFolders: ['管理本机共享出去的文件夹'],
        SectionId.lan: ['扫码配对与监听地址'],
        SectionId.device: ['已记住登录', '访问令牌'],
        SectionId.servers: ['当前主工作区'],
        SectionId.connection: ['tailnet 与附近连接'],
        SectionId.update: ['网页客户端', '开发模式'],
        SectionId.metrics: ['延迟与资源占用'],
        SectionId.logs: ['事件与错误'],
      });
      // 連上了其他中轉伺服器或原生端保存了多台直連伺服器：分別寫出幾台。
      expect(summarize(_base.copyWith(servers: 2))[SectionId.servers], ['中转 2 台']);
      expect(summarize(_base.copyWith(servers: 2, savedServers: 3))[SectionId.servers], ['中转 2 台', '直连 3 台']);
      expect(summarize(_base.copyWith(lanSummary: '对外监听 0.0.0.0:3001'))[SectionId.lan], ['对外监听 0.0.0.0:3001']);
      expect(summarize(_base.copyWith(savedServers: 1))[SectionId.savedServers], ['当前 1 台']);
      expect(summarize(_base.copyWith(savedServers: 3))[SectionId.savedServers], ['已保存 3 台']);
      // 體檢過的 CLI 才列入對話解析摘要。
      expect(
        summarize(
          _base.copyWith(
            parsers: [
              (agent: 'claude', version: 2, at: 1, unknown: []),
              (agent: 'codex', version: 1, at: null, unknown: []),
            ],
          ),
        )[SectionId.parser],
        ['Claude Code 全部可识别'],
      );
    });

    test('插件：設定頁的摘要接在名稱後面；停用了寫已停用；沒裝時寫未安装', () {
      List<String> plugins({int? installed, List<PluginPageSummary>? pages, List<String>? paused}) => summarize(
        _base.copyWith(pluginsInstalled: installed, pluginPages: pages, pluginsPaused: paused),
      )[SectionId.plugins]!;
      expect(
        plugins(
          pages: [
            (title: '示例插件', parts: ['甲 → 乙', '自动', '3 个词']),
          ],
        ),
        ['示例插件 甲 → 乙', '自动', '3 个词'],
      );
      expect(plugins(pages: [(title: '示例插件', parts: [])]), ['示例插件']);
      expect(plugins(installed: 0, pages: []), ['未安装插件']);
      expect(plugins(installed: 2, pages: []), ['2 个插件']);
      expect(plugins(pages: [], paused: ['示例插件']), ['示例插件已停用']);
      expect(plugins(installed: 3, pages: [], paused: ['示例插件']), ['示例插件已停用', '3 个插件']);
    });

    test('主題：外觀寫出選用的主題，主題商店寫裝了幾個', () {
      final summary = summarize(_base.copyWith(themeName: '构成', themesInstalled: 1));
      expect(summary[SectionId.appearance]!.first, '构成');
      expect(summary[SectionId.themes], ['已装 1 个主题']);
    });

    test('系统通知：不支援、被拒絕、只在頁面開著時', () {
      List<String> notify(NoticeState notice, [bool on = true]) => summarize(
        _base.copyWith(
          prefs: _prefs.copyWith(notify: on),
          notice: notice,
        ),
      )[SectionId.notify]!;
      expect(notify((supported: false, permission: 'denied', push: false, app: false)), ['此浏览器不支持']);
      expect(notify((supported: true, permission: 'denied', push: true, app: false)), ['浏览器已拒绝']);
      expect(notify((supported: true, permission: 'granted', push: true, app: false)), ['已开启']);
      expect(notify((supported: true, permission: 'granted', push: false, app: false)), ['已开启', '仅页面开着时']);
      expect(notify((supported: true, permission: 'granted', push: true, app: false), false), ['未开启']);
      expect(notify((supported: false, permission: 'denied', push: false, app: true)), ['由 Tap Code 应用显示']);
    });

    test('Agent：缺的 CLI 優先說，有要重新連接的會話時寫出幾個；執行機器寫主機與執行身份', () {
      final summary = summarize(
        SummaryState(
          prefs: _prefs,
          gpu: GpuState.off,
          remembered: false,
          themeName: '浅色',
          themesInstalled: 0,
          pluginsInstalled: 1,
          notice: _base.notice,
          agents: const [(id: 'claude', available: true, name: null), (id: 'codex', available: false, name: null)],
        ),
      );
      expect(summary[SectionId.agents], ['未找到 Codex']);
      expect(summary[SectionId.machine], <String>[]);
      expect(summary[SectionId.localDevice], ['不保存访问凭据']);
      final more = summarize(_base.copyWith(reconnect: 2, user: (name: 'dev', root: false)));
      expect(more[SectionId.agents], ['Claude Code、Codex', '2 个会话待重新连接']);
      expect(summarize(_base.copyWith(updates: ['Claude Code 2.1.310']))[SectionId.agents], [
        'Claude Code、Codex',
        '可更新：Claude Code 2.1.310',
      ]);
      expect(more[SectionId.machine], ['myus1', '执行身份 dev']);
      expect(summarize(_base.copyWith(user: (name: null, root: true)))[SectionId.machine], ['myus1', '执行身份 root']);
    });
  });

  group('网页版（!directServers）过滤直连专属搜索项并将旧 id 转向统一服务器页（A1）', () {
    test('大区清单不出现旧拆页，!directServers 过滤直连子项并将旧 id 转向 SectionId.servers', () {
      final webCategories = settingCategoriesFor(directServers: false);
      expect(webCategories.first.sections, isNot(contains(SectionId.savedServers)));
      expect(webCategories.first.sections, hasLength(5));
      expect(sectionOrderFor(directServers: false), isNot(contains(SectionId.savedServers)));

      final webAll = withDirectServersSetting(false);
      expect(webAll.containsKey(SectionId.savedServers), isFalse);
      expect(searchSettings('直连', webAll), isEmpty);
      expect(searchSettings('服务器', webAll).map((hit) => hit.id), contains(SectionId.servers));
      expect(searchSettings('设备', webAll).map((hit) => hit.id), [SectionId.device]);
      expect(searchSettings('本设备', webAll).map((hit) => hit.id), webCategories.first.sections);

      expect(
        resolveSettingTarget('saved-servers', directServers: false),
        const SettingSectionTarget(SectionId.servers),
      );
      expect(resolveSettingTarget('savedServers', directServers: false), const SettingSectionTarget(SectionId.servers));
      expect(
        resolveSettingTarget('direct-server', directServers: false),
        const SettingSectionTarget(SectionId.servers),
      );
      expect(
        resolveSettingTarget('saved-servers', directServers: true),
        const SettingSectionTarget(SectionId.servers, itemId: 'saved-servers'),
      );
    });
  });

  group('搜尋直達 CLI 的小頁', () {
    const agents = <AgentPages>[
      (id: 'claude', name: 'Claude Code', pages: [(page: 'connection', label: '连线'), (page: 'model', label: '模型')]),
      (id: 'codex', name: 'Codex', pages: [(page: 'provider', label: '供应者'), (page: 'model', label: '模型')]),
    ];
    final all = withAgentPageSettings(agents);

    test('「思考强度」每個 CLI 的「模型」各一筆，排在 Agent 其他設定項後面', () {
      final hits = searchSettings('思考强度', all).where((hit) => hit.id == SectionId.agents).toList();
      // 第一筆是 Agent 本身的設定項（不直達），後面一頁一筆。
      expect(agentPageOfHit(hits.first), isNull);
      expect(hits.skip(1).map((hit) => hit.items.single.label), ['Claude Code · 模型', 'Codex · 模型']);
      expect(hits.skip(1).map(agentPageOfHit), ['claude/model', 'codex/model']);
    });

    test('CLI 的小頁只比對自己的詞：搜「codex」不列出 Claude Code 的每一頁', () {
      final labels = [
        for (final hit in searchSettings('codex', all))
          if (agentPageOfHit(hit) != null) hit.items.single.label,
      ];
      expect(labels, ['Codex · 供应者', 'Codex · 模型']);
      expect(searchSettings('代理', all).map(agentPageOfHit).whereType<String>(), ['claude/connection']);
    });

    test('沒有可直達的 CLI 時不變', () {
      expect(withAgentPageSettings(const []), same(sections));
      expect(searchSettings('思考强度').map(agentPageOfHit).whereType<String>(), isEmpty);
    });
  });
}
