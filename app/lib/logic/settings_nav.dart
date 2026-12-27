// 設定的四組分類與導覽：區分只影響這台裝置的「本设备」，以及影響目前伺服器的「Agent 与对话」「执行内核」「访问与连接」，
// 維護各頁名稱、搜尋設定項、舊識別碼導向與手機第一層摘要。畫面在 lib/pages/settings/，測試在 test/logic/settings_nav_test.dart。
import 'agent_kinds.dart';
import 'update.dart' show isNewVersionFormat, versionWithKind;

/// 設定的分類（`name` 為持久化與導覽識別字串；混頁拆分後保留既有識別碼並新增拆出頁）。
enum SectionId {
  appearance,
  input,
  notify,
  performance,
  localDevice,
  savedServers,
  about,
  themes,
  plugins,
  notifyChannels,
  agents,
  parser,
  machine,
  memory,
  sharedFolders,
  lan,
  device,
  servers,
  connection,
  update,
  metrics,
  logs,
}

/// 一個設定項：id 對應畫面上那一列，搜尋與深層連結可依此定位所屬頁面。
class SettingItem {
  const SettingItem(this.id, this.label, [this.keywords]);

  final String id;
  final String label;
  final String? keywords;

  @override
  bool operator ==(Object other) =>
      other is SettingItem && other.id == id && other.label == label && other.keywords == keywords;

  @override
  int get hashCode => Object.hash(id, label, keywords);
}

class SectionMeta {
  const SectionMeta({required this.label, required this.detail, required this.keywords, required this.items});

  final String label;

  /// 這一類包含什麼（搜尋與頁頭說明文字）。
  final String detail;
  final String keywords;
  final List<SettingItem> items;
}

const sections = <SectionId, SectionMeta>{
  SectionId.appearance: SectionMeta(
    label: '外观',
    detail: '主题、深浅、终端配色、字号、字体、字重与对话宽度',
    keywords: 'appearance waiguan',
    items: [
      SettingItem('theme', '主题', 'theme 默认 深浅 浅色 深色 暗色 跟随系统 dark light 夜间 已安装的主题'),
      SettingItem('theme-terminal', '终端配色', 'terminal colors 终端颜色 配色 跟随主题'),
      SettingItem('mascots', '像素小图', 'pixel mascot 像素 小螃蟹 螃蟹 吉祥物 codex claude 图示 动画'),
      SettingItem('ui-size', '界面字号', 'ui size zoom 缩放 大小'),
      SettingItem('ui-font', '界面字体', 'ui font ziti'),
      SettingItem('ui-weight', '字重', 'font weight zizhong 粗细 加粗 发虚 模糊'),
      SettingItem('chat-size', '对话字号', 'chat size'),
      SettingItem('chat-font', '对话字体', 'chat font 宋体 衬线'),
      SettingItem('chat-width', '对话宽度', 'chat width 适中 较宽 跟随页面'),
      SettingItem('term-size', '终端字号', 'terminal size 双指'),
      SettingItem('mono-font', '等宽字体', 'mono font terminal 终端字体 代码'),
      SettingItem('weave', '织线', 'weave ribbon cloth 编织 布面 织带 团队流程'),
    ],
  ),
  SectionId.input: SectionMeta(
    label: '输入',
    detail: '回车发送、终端按键与预览自动加载标注',
    keywords: 'input keyboard shuru',
    items: [
      SettingItem('enter-sends', '回车直接发送', 'enter send 换行 shift'),
      SettingItem('keybar', '显示终端按键', 'keybar keys esc ctrl 方向键 键帽'),
      SettingItem('preview-bridge', '预览自动加载标注', 'preview annotate bridge 标注 预览 脚本 授权 撤回 自动加载'),
    ],
  ),
  SectionId.notify: SectionMeta(
    label: '系统通知',
    detail: '此设备的系统通知与推送测试',
    keywords: 'notification tongzhi 通知 系统通知',
    items: [
      SettingItem('notify', '系统通知', 'notification push 提醒 推送 锁屏 浏览器通知 桌面通知'),
      SettingItem('push-test', '测试推送', 'test push 测试'),
    ],
  ),
  SectionId.performance: SectionMeta(
    label: '性能',
    detail: '画面帧率监看与渲染设置',
    keywords: 'performance xingneng fps 性能 帧率 流畅 卡顿 省电',
    items: [
      SettingItem('perf-monitor', '显示性能监看', 'fps frame rate 帧率 性能监看 画面'),
      SettingItem('fps-only', '仅显示 FPS', 'fps compact 帧率 右上角'),
    ],
  ),
  // 已整合至 SectionId.device（保留枚舉與後設資料供舊偏好與呼叫端無縫轉向）。
  SectionId.localDevice: SectionMeta(label: '设备与访问令牌', detail: '记住登录与退出登录已整合至「设备与访问令牌」', keywords: '', items: []),
  // 已整合至 SectionId.servers（保留枚舉與後設資料供舊偏好與呼叫端無縫轉向）。
  SectionId.savedServers: SectionMeta(label: '服务器与连接', detail: '直连服务器管理已整合至「服务器与连接」', keywords: '', items: []),
  // 已整合至 SectionId.update（保留枚舉與後設資料供舊偏好與呼叫端無縫轉向）。
  SectionId.about: SectionMeta(label: '版本与更新', detail: '客户端版本与更新已整合至「版本与更新」', keywords: '', items: []),
  SectionId.themes: SectionMeta(
    label: '主题商店',
    detail: '在服务器上安装、启用或卸载主题包',
    keywords: 'theme store 主题 商店 皮肤 安装 卸载',
    items: [SettingItem('theme-store', '主题商店', 'install 安装 卸载 启用 主题 theme store 官方内置')],
  ),
  // 插件自己的設定頁（設定項、關鍵字）在執行時併進來，見 withPluginPages。
  SectionId.plugins: SectionMeta(
    label: '插件',
    detail: '插件市场',
    keywords: 'plugins market extension 插件 扩展 市场',
    items: [SettingItem('plugins-market', '插件市场', 'install 安装 卸载 plugin')],
  ),
  SectionId.notifyChannels: SectionMeta(
    label: '通知渠道',
    detail: 'Bark、Webhook 通知渠道与 CLI 提醒',
    keywords: 'notification channel bark webhook tongzhi 通知 通知渠道',
    items: [
      SettingItem(
        'notify-channels',
        '通知渠道',
        'channel bark webhook iphone 锁屏 推送 渠道 企业微信 钉钉 飞书 群机器人 机器人 wecom dingtalk feishu lark json',
      ),
      SettingItem('cli-bell', '让 CLI 发出提醒', 'bell 响铃 osc iterm2 osc9'),
    ],
  ),
  SectionId.agents: SectionMeta(
    label: 'Agent',
    detail: 'CLI 的版本与更新、连线与模型、权限、设置文件、多组配置、添加其他 CLI 与重新连接',
    keywords: 'agent cli claude codex 智能体 配置 config 设置',
    items: [
      SettingItem(
        'agent-settings',
        '设置文件',
        'settings.json claude.md agents.md config.toml 全局 说明 记忆 memory 设置文件 原文 编辑 系统 提示词 prompt 指令',
      ),
      SettingItem(
        'agent-quick',
        '连线、模型与其他设置',
        'api key 密钥 地址 base url 中转 连线 模型 model 模型对应 思考 effort 语言 language 代理 proxy 供应者 provider 审批 沙箱 '
            'sandbox 认证 token env 环境变量 更新频道 channel',
      ),
      SettingItem(
        'agent-rules',
        '权限（全局）',
        'permission permissions allow ask deny rule rules 权限 允许 询问 拒绝 规则 批准 审批 不再询问 目录',
      ),
      SettingItem('agent-version', '版本与更新', 'version update upgrade 版本 更新 升级 新版本 最新 changelog 更新说明'),
      SettingItem(
        'agent-hooks',
        'Tap-Code 的 hook',
        'hook hooks 审批卡 提问卡 提问前的说明 额度 statusline permissionrequest messagedisplay pretooluse 信任 trust 重新连接',
      ),
      SettingItem('agent-paths', 'CLI 程序路径', 'path claude codex 路径 程序 executable'),
      SettingItem(
        'agent-profiles',
        '多组配置',
        'profile profiles 配置 多组 切换 中转 官方 订阅 供应商 env environment 环境变量 api key base url 代理 proxy anthropic '
            'openai token 密钥 地址 args arguments flags 参数 启动 选项 model 模型 effort 思考强度 推理 permission 审批 权限 默认',
      ),
      SettingItem('agent-add', '添加 CLI', 'add cli gemini opencode qwen copilot cursor aider 添加 加入 自定义 命令 其他 智能体'),
      SettingItem('agent-reconnect', '重新连接', 'reconnect restart 重连 重新连接 重启 生效 旧的配置'),
    ],
  ),
  SectionId.parser: SectionMeta(
    label: '对话解析',
    detail: '读取各 CLI 记录的外挂：版本、体检与维护',
    keywords: 'parser harness 对话解析 外挂 解析 体检 未识别 记录 核对 缓存 问题报告 claude codex',
    items: [SettingItem('parser-list', '对话解析', 'parser 外挂 版本 体检 未识别 问题报告 复制 核对当前版本 清除解析缓存 更新记录')],
  ),
  SectionId.machine: SectionMeta(
    label: '执行机器',
    detail: '主机、执行身份、终端、执行内核与模型价格',
    keywords: 'machine server 执行机器 服务器',
    items: [
      SettingItem('host', '主机', 'host hostname 执行机器'),
      SettingItem('run-as', '执行身份', 'user root 用户 权限 身份 安全'),
      SettingItem('backend', '执行内核', 'backend id'),
      SettingItem('model-prices', '模型价格与自动更新', 'price prices cost model 价格 标价 模型价格 同步 自动更新 models.dev litellm'),
    ],
  ),
  SectionId.memory: SectionMeta(
    label: '内存管理',
    detail: '本机内存保护、团队成员内存上限与作用说明',
    keywords: 'memory ram 内存 内存管理',
    items: [
      SettingItem('memory-how', '这些设置如何起作用', 'how help 作用 说明 原理 区别 关系 结束 例子 换算'),
      SettingItem('memory-guard', '内存保护', 'guard earlyoom oom 内存保护 保护模式 可用内存 阈值 上限 内存压力 psi 持续时间 自动结束 仅提醒 最近记录'),
      SettingItem(
        'member-limits',
        '成员内存上限',
        'member limits team cgroup slice scope swap 成员内存上限 团队成员 合计上限 每人上限 置换 交换空间 唤醒门槛 同时醒着',
      ),
    ],
  ),
  // 只在執行內核開啟核心池（`capabilities.kernelPool`）時出現，見 withKernelPoolSetting。
  SectionId.sharedFolders: SectionMeta(
    label: '共享文件夹',
    detail: '将本机文件夹共享给自己的其他执行内核',
    keywords: 'pool share shared folder sync conflict 共享 共享文件夹 核心池 同步 写回 冲突',
    items: [
      SettingItem('shared-folders', '共享文件夹', 'pool share 共享文件夹 共享本地文件夹 核心池 同步'),
      SettingItem('pool-conflicts', '写回冲突处理', 'conflict recovery 写回 冲突 恢复'),
    ],
  ),
  SectionId.lan: SectionMeta(
    label: '局域网访问',
    detail: '允许局域网或 Tailscale 网络下的其他设备访问当前主机，支持一键扫码配对',
    keywords: 'lan local network listen ip port tailscale 0.0.0.0 127.0.0.1 局域网 监听 监听地址 端口 网卡 扫码 手机访问',
    items: [
      SettingItem(
        'lan-access',
        '局域网访问',
        'lan local network listen ip port tailscale 0.0.0.0 127.0.0.1 局域网 监听 监听地址 端口 网卡 扫码 手机访问',
      ),
    ],
  ),
  SectionId.device: SectionMeta(
    label: '设备与访问令牌',
    detail: '扫码授权新设备、已授权的设备与中转节点、记住登录与访问令牌',
    keywords: 'device account login remember logout token pair 设备 设备与访问令牌 访问令牌 凭据 配对 扫码 记住 退出 登出 中转节点',
    items: [
      SettingItem('pair', '扫码授权新设备', 'qr pair scan 扫码 扫码登录新设备 扫码授权新设备 配对 二维码 登录 授权 手机 新设备'),
      SettingItem('devices', '已授权的设备与中转节点', 'devices 设备 已登录的设备 已授权 中转节点 管理 退出 手机 电脑'),
      SettingItem('remember', '在此设备记住登录', 'remember token 记住此设备 记住登录 凭据 草稿 此设备'),
      SettingItem('logout', '退出登录', 'logout sign out 登出 断开 此设备登录'),
      SettingItem('tokens', '访问令牌', 'token 访问凭据 访问令牌 凭据 令牌 轮换 重置 管理 撤销 revoke'),
      SettingItem('new-token', '新建访问令牌', 'new token create 新建访问凭据 新建访问令牌 新建 凭据 令牌 添加设备'),
    ],
  ),
  SectionId.servers: SectionMeta(
    label: '服务器与连接',
    detail: '当前连接的主工作区、多机同屏中转服务器与当前设备保存的直连服务器',
    keywords:
        'server servers relay remote direct saved host connect 服务器 服务器与连接 中转 转发 直连 直接连接 已保存 远程 连接 切换 主工作区 多机同屏 其他机器',
    items: [
      SettingItem('servers', '服务器与连接', 'servers relay 服务器 服务器与连接 中转 转发 当前连接 主工作区 列表 切换 移除'),
      SettingItem('add-server', '添加服务器', 'add server pair relay 添加 中转 转发 配对码 访问令牌 网址 连接'),
      SettingItem('saved-servers', '此设备保存的其他直连服务器', 'saved direct 直连 已保存 列表 切换 移除 名称 图示'),
      SettingItem('direct-server', '直接连接服务器', 'direct connect add pair 直连 直接连接 添加 配对码 访问令牌 网址 凭据'),
    ],
  ),
  // 只在執行內核經原網址提供連線引導時出現（`capabilities.connectionGuidance`，見 withConnectionGuidanceSetting）。
  SectionId.connection: SectionMeta(
    label: '连接方式',
    detail: 'tailnet 私有访问、附近连接与服务器指纹',
    keywords: 'connection guidance tailnet tailscale nearby lan 连接方式 附近 局域网 私有访问',
    items: [
      SettingItem('connection-tailnet', 'tailnet 私有访问', 'tailscale serve funnel tailnet 私有 访问方式 检查访问方式 ts.net'),
      SettingItem('connection-nearby', '附近连接', 'nearby lan bonjour 附近 局域网 发现 网卡 接口 实例名称 端口'),
      SettingItem('connection-fingerprint', '服务器指纹', 'fingerprint pin spki 指纹 朗读 复制 核对 配对'),
    ],
  ),
  SectionId.update: SectionMeta(
    label: '版本与更新',
    detail: '客户端与执行内核各自的版本、更新频道、开发源与更新日志',
    keywords: 'update upgrade version release changelog notes about client tap code 更新 版本与更新 软件更新 关于 客户端 客户端更新 网页客户端 版本 发布 更新日志 发行说明 升级 回滚 服务管理 服务端 执行内核 内核',
    items: [
      SettingItem(
        'client-about',
        '客户端版本与更新',
        'web app 客户端更新 网页客户端更新 检查客户端更新 客户端更新频道 客户端更新日志 客户端版本 版本 build 诊断信息 发布页面 新版本 下载 ipa dmg apk zip setup',
      ),
      SettingItem('update-now', '执行内核更新', 'update check download 检查更新 下载更新 重新启动 应用'),
      SettingItem('release-notes', '执行内核更新日志', 'release notes changelog 更新说明 版本说明 改动记录'),
      SettingItem('update-channel', '执行内核更新频道', 'channel stable preview dev 频道 正式版 预览版 开发版 开发环境'),
      SettingItem('version', '执行内核详情', 'version 版本 网页客户端 执行内核 web server 服务详情 内核 重启 服务管理'),
      SettingItem('rollback', '回到上一版', 'rollback revert 回滚 上一版 退回'),
    ],
  ),
  SectionId.metrics: SectionMeta(
    label: '实测指标',
    detail: '推送与渲染延迟、执行内核资源与对话解析统计',
    keywords: 'metrics telemetry latency cpu memory rss 实测指标 指标 延迟 内存 压缩',
    items: [SettingItem('metrics', '实测指标', 'metrics latency cpu memory rss 延迟 内存 压缩 指标 速度 解析 回放')],
  ),
  SectionId.logs: SectionMeta(
    label: '日志',
    detail: '执行内核、客户端与旧版托管应用的事件与错误，用于定位问题',
    keywords: 'log logs rizhi 日志 错误 诊断 排查 问题 debug',
    items: [SettingItem('logs', '日志', 'log 日志 错误 搜索 复制')],
  ),
};

/// 設定四組大區識別碼：依實際影響範圍與職責劃分為「本设备」「Agent 与对话」「执行内核」「访问与连接」。
enum SettingCategoryId { device, agent, kernel, access }

/// 一個設定大區：集中維護名稱、開頭影響範圍說明與所屬小類順序（單一真相來源）。
class SettingCategory {
  const SettingCategory({required this.id, required this.label, required this.subtitle, required this.sections});

  final SettingCategoryId id;
  final String label;

  /// 每區開頭一行影響範圍說明。
  final String subtitle;
  final List<SectionId> sections;
}

/// 第一層四組大區 → 小類註冊表。
const settingCategories = <SettingCategory>[
  SettingCategory(
    id: SettingCategoryId.device,
    label: '本设备',
    subtitle: '当前设备的显示、通知与版本更新',
    sections: [SectionId.appearance, SectionId.input, SectionId.notify, SectionId.performance, SectionId.update],
  ),
  SettingCategory(
    id: SettingCategoryId.agent,
    label: 'Agent 与对话',
    subtitle: '影响此服务器上的所有设备与会话',
    sections: [SectionId.agents, SectionId.parser, SectionId.notifyChannels, SectionId.plugins],
  ),
  SettingCategory(
    id: SettingCategoryId.kernel,
    label: 'Tap Code Core',
    subtitle: '影响此服务器的运行与所有会话',
    sections: [SectionId.machine, SectionId.memory, SectionId.sharedFolders, SectionId.metrics, SectionId.logs],
  ),
  SettingCategory(
    id: SettingCategoryId.access,
    label: '访问与连接',
    subtitle: '影响此服务器的登录设备与连接',
    sections: [SectionId.lan, SectionId.servers, SectionId.device, SectionId.connection],
  ),
];

/// 解析伺服器區標頭要顯示的目前伺服器名稱：
/// - 經「服务器」中轉查看其他伺服器（[viewingRelay] 為 true）時：使用中轉目標名稱 [viewedName]。
/// - 直連目前根伺服器時：優先取伺服器自訂名稱 [localInfoName]，其次取客戶端已保存的非預設名稱 [savedServerName]，
///   再回落主機簡稱（`mac.local` → `mac`）或 `'本机'`。
String resolveServerScopeName({
  required bool viewingRelay,
  String? viewedName,
  String? localInfoName,
  String? localHost,
  String? savedServerName,
}) {
  String? clean(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  if (viewingRelay) return clean(viewedName) ?? '';
  final custom = clean(localInfoName);
  if (custom != null) return custom;
  final saved = clean(savedServerName);
  if (saved != null && saved != '本机') return saved;
  final host = clean(localHost);
  if (host != null) {
    final first = host.split('.').first;
    return first.isNotEmpty ? first : host;
  }
  return saved ?? '本机';
}

/// 大區顯示標題：回傳四組大區各自的固定名稱。
String categoryTitle(SettingCategory category, {String? serverName}) => category.label;

/// 電腦右側內容頁頂部麵包屑：非本設備區在有伺服器名稱時一併標出伺服器名稱與影響範圍說明。
String categoryBreadcrumb(SettingCategory category, {String? serverName}) {
  final trimmed = serverName?.trim();
  if (category.id != SettingCategoryId.device && trimmed != null && trimmed.isNotEmpty) {
    return '${category.label}（$trimmed） · ${category.subtitle}';
  }
  return '${category.label} · ${category.subtitle}';
}

/// 相容既有呼叫端：皆直接由 [settingCategories] 衍生。
final sectionGroups = <List<SectionId>>[for (final category in settingCategories) category.sections];

final sectionOrder = <SectionId>[for (final category in settingCategories) ...category.sections];

/// 依當前客戶端是否支援直連多伺服器（[directServers]；網頁版為 `false`）、目前根伺服器是否提供連線引導
/// （[connectionGuidance]，`capabilities.connectionGuidance`）與目標伺服器是否開啟核心池
/// （[kernelPool]，`capabilities.kernelPool`）回傳實際顯示的大區與分類清單。
List<SettingCategory> settingCategoriesFor({
  bool directServers = true,
  bool connectionGuidance = false,
  bool kernelPool = false,
}) => [
  for (final category in settingCategories)
    SettingCategory(
      id: category.id,
      label: category.label,
      subtitle: category.subtitle,
      sections: [
        for (final id in category.sections)
          if ((id != SectionId.savedServers || directServers) &&
              (id != SectionId.connection || connectionGuidance) &&
              (id != SectionId.sharedFolders || kernelPool))
            id,
      ],
    ),
];

/// 依當前客戶端是否支援直連多伺服器（[directServers]）、連線引導（[connectionGuidance]）與核心池（[kernelPool]）回傳扁平分類順序（供命令面板等處使用）。
List<SectionId> sectionOrderFor({
  bool directServers = true,
  bool connectionGuidance = false,
  bool kernelPool = false,
}) => [
  for (final category in settingCategoriesFor(
    directServers: directServers,
    connectionGuidance: connectionGuidance,
    kernelPool: kernelPool,
  ))
    ...category.sections,
];

/// 收斂於另一一級分類下的子入口（不重複列在頂層側欄／首頁，但仍可從父頁、搜尋與舊識別碼直達）。
const subSections = <SectionId, SectionId>{SectionId.themes: SectionId.appearance};

/// 已整併之舊分類頁對新統一分類頁的無縫轉向表（保留既有 SectionId 枚舉值與舊偏好相容性）。
const legacySectionRedirects = <SectionId, SectionId>{
  SectionId.localDevice: SectionId.device,
  SectionId.savedServers: SectionId.servers,
  SectionId.about: SectionId.update,
};

/// 查出小類所屬的大區（供頁頭麵包屑、導覽展開與搜尋標註使用）。
SettingCategory categoryOf(SectionId id) {
  final resolved = legacySectionRedirects[id] ?? subSections[id] ?? id;
  return settingCategories.firstWhere((category) => category.sections.contains(resolved));
}

const _sectionAliases = <String, SectionId>{
  'lan-access': SectionId.lan,
  'local-network': SectionId.lan,
  'local-device': SectionId.device,
  'this-device': SectionId.device,
  'saved-servers': SectionId.servers,
  'direct-servers': SectionId.servers,
  'about': SectionId.update,
  'client-update': SectionId.update,
  'software-update': SectionId.update,
  'system-notify': SectionId.notify,
  'notify-channels': SectionId.notifyChannels,
  'server-metrics': SectionId.metrics,
  'theme-store': SectionId.themes,
  'agent': SectionId.agents,
  'memory-management': SectionId.memory,
  'shared-folders': SectionId.sharedFolders,
  'pool': SectionId.sharedFolders,
};

/// 認得的分類（網頁端的 isSection，相容新增分類的連字號別名）。
SectionId? sectionOf(Object? value) {
  if (value is! String) return null;
  final direct = SectionId.values.where((id) => id.name == value).firstOrNull;
  return direct ?? _sectionAliases[value];
}

/// 用量頁「模型价格」在設定搜尋與舊連結中的對應定義。
const usagePricesItem = SettingItem(
  'model-prices',
  '模型价格',
  'price pricing cost sync litellm models.dev 价格 价目 花费 费用 同步 更新 自动更新 用量 统计 标价 内置价格',
);

/// 設定導覽與舊識別碼的解析目標：導向某個設定分類頁 [SettingSectionTarget]，或導向用量頁的價格段 [UsagePricesTarget]。
sealed class SettingTarget {
  const SettingTarget();
}

class SettingSectionTarget extends SettingTarget {
  const SettingSectionTarget(this.section, {this.itemId});

  final SectionId section;
  final String? itemId;

  @override
  bool operator ==(Object other) => other is SettingSectionTarget && other.section == section && other.itemId == itemId;

  @override
  int get hashCode => Object.hash(section, itemId);
}

class UsagePricesTarget extends SettingTarget {
  const UsagePricesTarget();

  @override
  bool operator ==(Object other) => other is UsagePricesTarget;

  @override
  int get hashCode => (UsagePricesTarget).hashCode;
}

const _legacyMemoryGuardIds = {'memory-guard'};
const _legacyMemberLimitsIds = {'member-limits'};
const _legacyUsagePriceIds = {'model-prices', 'usage-prices', 'prices'};

/// 解析設定分類、舊書籤或拆頁後的設定項 id 到最新位置：
/// - `'model-prices'` 等價格識別碼 → [UsagePricesTarget]（開啟用量頁「模型价格」段）。
/// - 已知 [SectionId] 名稱與別名 → [SettingSectionTarget]。
/// - 任一設定項 `id`（含從舊「执行机器」拆出的 `memory-guard`、新增的 `member-limits` 等）→ 所屬新分類的 [SettingSectionTarget]。
SettingTarget? resolveSettingTarget(
  Object? rawId, {
  Map<SectionId, SectionMeta> all = sections,
  bool hasMemoryGuard = true,
  bool hasMemberLimits = true,
  bool hasPrices = true,
  bool directServers = true,
  bool connectionGuidance = false,
  bool kernelPool = false,
}) {
  if (rawId is! String) return null;
  final id = rawId.trim();
  if (id.isEmpty) return null;
  if (_legacyUsagePriceIds.contains(id)) {
    return hasPrices ? const UsagePricesTarget() : null;
  }
  SettingTarget? normalize(SettingSectionTarget target) {
    if (target.section == SectionId.localDevice) {
      return SettingSectionTarget(SectionId.device, itemId: target.itemId);
    }
    if (target.section == SectionId.about) {
      return SettingSectionTarget(SectionId.update, itemId: target.itemId ?? 'client-about');
    }
    if (target.section == SectionId.savedServers) {
      return directServers
          ? SettingSectionTarget(SectionId.servers, itemId: target.itemId ?? 'saved-servers')
          : const SettingSectionTarget(SectionId.servers);
    }
    if (!directServers &&
        target.section == SectionId.servers &&
        (target.itemId == 'saved-servers' || target.itemId == 'direct-server')) {
      return const SettingSectionTarget(SectionId.servers);
    }
    // 沒有提供連線引導的伺服器（舊版、經中轉或附近入口）：舊連結不指向不存在的分類。
    if (!connectionGuidance && target.section == SectionId.connection) return null;
    if (!kernelPool && target.section == SectionId.sharedFolders) return null;
    return target;
  }

  // 先檢查設定項 id（例如 `'notify-channels'` 同時是別名與設定項 id 時，能一併保留 itemId）。
  final effective = withMemorySettings(all, memoryGuard: hasMemoryGuard, memberLimits: hasMemberLimits);
  for (final sectionId in [...sectionOrder, ...subSections.keys]) {
    final meta = effective[sectionId];
    if (meta == null) continue;
    for (final item in meta.items) {
      if (item.id == id) return normalize(SettingSectionTarget(sectionId, itemId: item.id));
    }
  }
  if (!hasMemoryGuard && _legacyMemoryGuardIds.contains(id)) return null;
  if (!hasMemberLimits && _legacyMemberLimitsIds.contains(id)) return null;
  final section = sectionOf(id);
  if (section != null) return normalize(SettingSectionTarget(section));
  return null;
}

/// 插件註冊的設定頁裡跟搜尋有關的部分。
class PluginPageMeta {
  const PluginPageMeta({required this.title, this.keywords, this.items = const []});

  final String title;
  final String? keywords;
  final List<SettingItem> items;
}

/// 併進插件的設定頁：「插件」這一類加上各頁的名稱（說明文字）、關鍵字與設定項，搜尋時找得到。沒有插件的設定頁時
/// 就是 [all]。
Map<SectionId, SectionMeta> withPluginPages(List<PluginPageMeta> pages, [Map<SectionId, SectionMeta> all = sections]) {
  if (pages.isEmpty) return all;
  final base = all[SectionId.plugins]!;
  return {
    ...all,
    SectionId.plugins: SectionMeta(
      label: base.label,
      detail: '${base.detail}与${pages.map((page) => page.title).join('、')}',
      keywords: [base.keywords, for (final page in pages) ?page.keywords].join(' '),
      items: [...base.items, for (final page in pages) ...page.items],
    ),
  };
}

/// 依後端是否具備 `capabilities.memoryGuard` 與 `capabilities.memberLimits` 過濾「内存管理」的可搜尋項目，
/// 使舊後端不出現尚未支援的設定子項。
Map<SectionId, SectionMeta> withMemorySettings(
  Map<SectionId, SectionMeta> all, {
  required bool memoryGuard,
  required bool memberLimits,
}) {
  final base = all[SectionId.memory];
  if (base == null || (memoryGuard && memberLimits)) return all;
  final filtered = [
    for (final item in base.items)
      if ((item.id != 'memory-guard' || memoryGuard) && (item.id != 'member-limits' || memberLimits)) item,
  ];
  final detail = switch ((memoryGuard, memberLimits)) {
    (true, true) => base.detail,
    (true, false) => '本机内存保护与作用说明',
    (false, true) => '团队成员内存上限与作用说明',
    (false, false) => '内存保护与作用说明',
  };
  if (filtered.length == base.items.length && detail == base.detail) return all;
  return {
    ...all,
    SectionId.memory: SectionMeta(label: base.label, detail: detail, keywords: base.keywords, items: filtered),
  };
}

/// 相容既有呼叫端（命令面板與測試）：依後端是否具備 `capabilities.memoryGuard` 過濾「内存保护」搜尋項。
Map<SectionId, SectionMeta> withMemoryGuardSetting(bool enabled, [Map<SectionId, SectionMeta> all = sections]) =>
    withMemorySettings(all, memoryGuard: enabled, memberLimits: enabled);

/// 依後端是否具備 `capabilities.notifyChannels` 過濾「通知渠道」搜尋項：舊後端不支援時僅保留「让 CLI 发出提醒」。
Map<SectionId, SectionMeta> withNotifyChannelsSetting(bool enabled, [Map<SectionId, SectionMeta> all = sections]) {
  if (enabled) return all;
  final base = all[SectionId.notifyChannels]!;
  final filtered = [
    for (final item in base.items)
      if (item.id != 'notify-channels') item,
  ];
  if (filtered.length == base.items.length) return all;
  return {
    ...all,
    SectionId.notifyChannels: SectionMeta(
      label: base.label,
      detail: 'CLI 响铃与通知提醒',
      keywords: 'notification bell tongzhi 通知 提醒',
      items: filtered,
    ),
  };
}

/// 依客戶端是否支援直連多伺服器（網頁版為 `false`）過濾直連專屬設定項與舊分類鍵。
Map<SectionId, SectionMeta> withDirectServersSetting(bool enabled, [Map<SectionId, SectionMeta> all = sections]) {
  if (enabled) return all;
  final serverBase = all[SectionId.servers];
  return {
    for (final MapEntry(:key, :value) in all.entries)
      if (key != SectionId.savedServers)
        key: key == SectionId.servers && serverBase != null
            ? SectionMeta(
                label: serverBase.label,
                detail: '当前连接的主工作区与经当前主机代为连接的中转服务器',
                keywords: 'server servers relay remote host connect 服务器 服务器与连接 中转 转发 远程 连接 切换 主工作区 多机同屏 其他机器',
                items: [
                  for (final item in serverBase.items)
                    if (item.id != 'saved-servers' && item.id != 'direct-server') item,
                ],
              )
            : value,
  };
}

/// 依目前根伺服器是否提供連線引導（`capabilities.connectionGuidance`）過濾服務器區的「连接方式」。
Map<SectionId, SectionMeta> withConnectionGuidanceSetting(bool enabled, [Map<SectionId, SectionMeta> all = sections]) {
  if (enabled || !all.containsKey(SectionId.connection)) return all;
  return {
    for (final MapEntry(:key, :value) in all.entries)
      if (key != SectionId.connection) key: value,
  };
}

/// 依所選伺服器是否開啟核心池（`capabilities.kernelPool`）過濾執行內核區的「共享文件夹」。
Map<SectionId, SectionMeta> withKernelPoolSetting(bool enabled, [Map<SectionId, SectionMeta> all = sections]) {
  if (enabled || !all.containsKey(SectionId.sharedFolders)) return all;
  return {
    for (final MapEntry(:key, :value) in all.entries)
      if (key != SectionId.sharedFolders) key: value,
  };
}

/// 依後端是否具備 `capabilities.prices` 過濾「执行机器」中的「模型价格与自动更新」搜尋項。
Map<SectionId, SectionMeta> withPricesSetting(bool enabled, [Map<SectionId, SectionMeta> all = sections]) {
  if (enabled) return all;
  final base = all[SectionId.machine];
  if (base == null) return all;
  final filtered = [
    for (final item in base.items)
      if (item.id != 'model-prices') item,
  ];
  if (filtered.length == base.items.length) return all;
  return {
    ...all,
    SectionId.machine: SectionMeta(
      label: base.label,
      detail: '主机、执行身份、终端与执行内核',
      keywords: base.keywords,
      items: filtered,
    ),
  };
}

/// 只在網頁同源且後端宣告支援停止或卸載時，於設定搜尋中加入「停止与卸载」項（iPhone、Mac 遠端與舊後端不顯示）。
Map<SectionId, SectionMeta> withServiceLifecycleSetting(bool enabled, [Map<SectionId, SectionMeta> all = sections]) {
  final current = all[SectionId.update];
  if (!enabled || current == null) return all;
  if (current.items.any((item) => item.id == 'service-lifecycle')) return all;
  return {
    ...all,
    SectionId.update: SectionMeta(
      label: current.label,
      detail: current.detail,
      keywords: '${current.keywords} stop uninstall 停止 卸载',
      items: [...current.items, const SettingItem('service-lifecycle', '停止与卸载', 'stop uninstall 停止执行内核 卸载并保留数据 停止 卸载')],
    ),
  };
}

/// 一個分類的所有可搜尋文字。
String sectionKeywords(SectionId id, [Map<SectionId, SectionMeta> all = sections]) {
  final section = all[id]!;
  return [
    section.keywords,
    section.detail,
    for (final item in section.items) '${item.label} ${item.keywords ?? ''}',
  ].join(' ');
}

/// 搜尋到的一類與符合的設定項（只符合分類名稱時是全部）。
/// 搜尋直達某個 CLI 小頁的設定項 ID：`agent-page:<CLI>/<小頁>`（小頁是 agent_detail.dart 的 agentPages 的鍵）。
const agentPageItemPrefix = 'agent-page:';

/// 各小頁除了名稱以外的搜尋詞。
const agentPageKeywords = <String, String>{
  'connection': '连线 认证 api key 密钥 token 地址 base url 中转 代理 proxy 归属 attribution',
  'model': '模型 model 思考 思考强度 推理 effort reasoning 上下文 context 模型对应 别名 opus sonnet haiku fast',
  'permissions': '权限 permission permissions 允许 询问 拒绝 规则 allow ask deny rule 目录',
  'env': '环境变量 env environment 变量',
  'other': '其他 语言 language 更新频道 channel 自动更新 归属',
  'provider': '供应者 provider 中转 base url api key 地址 密钥 model_provider',
  'approval': '审批 沙箱 approval sandbox 网络 network',
};

/// 一個 CLI 能直達的小頁：ID、給人看的名稱，以及各小頁的鍵與名稱。
typedef AgentPages = ({String id, String name, List<({String page, String label})> pages});

/// 在「Agent」加上各 CLI 的小頁（「Claude Code · 模型」），搜尋「思考强度」「代理」「供应者」時直接打開那一頁。
Map<SectionId, SectionMeta> withAgentPageSettings(
  List<AgentPages> agents, [
  Map<SectionId, SectionMeta> all = sections,
]) {
  final base = all[SectionId.agents];
  if (base == null || agents.isEmpty) return all;
  return {
    ...all,
    SectionId.agents: SectionMeta(
      label: base.label,
      detail: base.detail,
      keywords: base.keywords,
      items: [
        ...base.items,
        for (final agent in agents)
          for (final (:page, :label) in agent.pages)
            SettingItem(
              '$agentPageItemPrefix${agent.id}/$page',
              '${agent.name} · $label',
              '${agent.id} ${agentPageKeywords[page] ?? ''}',
            ),
      ],
    ),
  };
}

/// 搜尋結果裡直達 CLI 小頁的那一筆：傳回「claude/model」，其他傳回 null。
String? agentPageOfHit(SearchHit hit) {
  if (hit.id != SectionId.agents || hit.items.length != 1) return null;
  final id = hit.items.single.id;
  return id.startsWith(agentPageItemPrefix) ? id.substring(agentPageItemPrefix.length) : null;
}

typedef SearchHit = ({SectionId id, List<SettingItem> items});

/// 點擊搜尋結果時定位到哪一項：名稱含整個查詢的優先，其次是名稱含每個詞的、自己的搜尋詞含每個詞的，都沒有時是第一項。
/// 分類的搜尋詞也算命中（一類常列出全部的項），只取第一項會定位到不相干的地方。
SettingItem? bestItemOf(SearchHit hit, String query) {
  final words = query.trim().toLowerCase().split(RegExp(r'\s+')).where((word) => word.isNotEmpty).toList();
  if (words.isEmpty) return hit.items.firstOrNull;
  final whole = words.join(' ');
  bool label(SettingItem item, bool Function(String text) test) => test(item.label.toLowerCase());
  return hit.items.where((item) => label(item, (text) => text == whole)).firstOrNull ??
      hit.items.where((item) => label(item, (text) => text.contains(whole))).firstOrNull ??
      hit.items.where((item) => label(item, (text) => words.every(text.contains))).firstOrNull ??
      hit.items
          .where((item) => words.every('${item.label} ${item.keywords ?? ''}'.toLowerCase().contains))
          .firstOrNull ??
      hit.items.firstOrNull;
}

/// 設定搜尋：以空白分詞，只比對分類名稱、分類關鍵字與同一個設定項的名稱及關鍵字（大區範圍說明與伺服器名稱片段不參與逐詞比對）。
/// 僅在整個查詢等於四組大區名稱（「本设备」「Agent 与对话」「执行内核」「访问与连接」）時列出該大區全部項目；分類標題與整個查詢完全相同時排在首位。
List<SearchHit> searchSettings(String query, [Map<SectionId, SectionMeta> all = sections, String? serverName]) {
  final words = query.trim().toLowerCase().split(RegExp(r'\s+')).where((word) => word.isNotEmpty).toList();
  if (words.isEmpty) return [];
  final normalized = words.join(' ');
  final compactQuery = normalized.replaceAll(' · ', '·');
  final hits = <SearchHit>[];
  for (final category in settingCategories) {
    final fullTitle = categoryTitle(category, serverName: serverName).toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
    final wholeCategory =
        normalized == category.label.toLowerCase() ||
        (category.id == SettingCategoryId.kernel && normalized == '执行内核') ||
        normalized == fullTitle ||
        compactQuery == fullTitle.replaceAll(' · ', '·');
    for (final id in category.sections) {
      final section = all[id];
      if (section == null) continue;
      if (wholeCategory) {
        hits.add((id: id, items: section.items));
        continue;
      }
      final items = [
        for (final item in section.items)
          if (words.every((word) => _haystack(section, item).contains(word))) item,
      ];
      if (items.isNotEmpty) hits.add((id: id, items: items));
    }
  }
  for (final id in subSections.keys) {
    final section = all[id];
    if (section == null || hits.any((hit) => hit.id == id)) continue;
    final items = [
      for (final item in section.items)
        if (words.every((word) => _haystack(section, item).contains(word))) item,
    ];
    if (items.isNotEmpty) hits.add((id: id, items: items));
  }
  int labelRank(SectionId id) {
    final label = all[id]!.label.toLowerCase();
    if (label == normalized) return 0;
    if (label.contains(normalized)) return 1;
    return 2;
  }

  final bestRank = [for (final hit in hits) labelRank(hit.id)].fold<int>(2, (a, b) => a < b ? a : b);
  if (bestRank < 2) {
    final bestIndex = hits.indexWhere((hit) => labelRank(hit.id) == bestRank);
    if (bestIndex > 0) {
      final best = hits.removeAt(bestIndex);
      hits.insert(0, best);
    }
  }
  return _splitAgentPages(hits);
}

/// 一項設定拿來比對的字：分類的名稱與搜尋詞加上這一項的。CLI 的小頁只比對自己的（分類的搜尋詞有 claude、codex，
/// 不然搜「codex」也會列出 Claude Code 的每一頁）。
String _haystack(SectionMeta section, SettingItem item) => item.id.startsWith(agentPageItemPrefix)
    ? 'agent ${item.label} ${item.keywords ?? ''}'.toLowerCase()
    : '${section.label} ${section.keywords} ${item.label} ${item.keywords ?? ''}'.toLowerCase();

/// CLI 的小頁一頁一筆：同一筆裡只能打開一處，「Claude Code · 模型」「Codex · 模型」要能分開點。
List<SearchHit> _splitAgentPages(List<SearchHit> hits) => [
  for (final hit in hits)
    if (hit.id != SectionId.agents)
      hit
    else ...[
      if (hit.items.where((item) => !item.id.startsWith(agentPageItemPrefix)).toList() case final rest
          when rest.isNotEmpty)
        (id: hit.id, items: rest),
      for (final item in hit.items)
        if (item.id.startsWith(agentPageItemPrefix)) (id: hit.id, items: [item]),
    ],
];

/// 搜尋詞是否命中已搬到「用量统计」的「模型价格」段（舊後端不支援 `prices` 時傳 `enabled: false`）。
bool matchesUsagePrices(String query, {bool enabled = true}) {
  if (!enabled) return false;
  final words = query.trim().toLowerCase().split(RegExp(r'\s+')).where((word) => word.isNotEmpty).toList();
  if (words.isEmpty) return false;
  final haystack = '用量统计 ${usagePricesItem.label} ${usagePricesItem.keywords ?? ''}'.toLowerCase();
  return words.every(haystack.contains);
}

/// 終端的 GPU 加速在這台裝置上用起來怎麼樣（網頁端 gpu.ts 的 GpuState）。
enum GpuState { on, off, unsupported, software, lost }

/// 摘要用到的偏好（網頁端 Prefs 的那幾項）。
class SummaryPrefs {
  const SummaryPrefs({
    required this.uiSize,
    required this.chatSize,
    required this.fontSize,
    required this.enterSends,
    required this.keybar,
    required this.notify,
    required this.gpu,
    required this.virtualList,
  });

  final int uiSize;
  final int chatSize;
  final int fontSize;
  final bool enterSends;
  final bool keybar;
  final bool notify;
  final bool gpu;
  final bool virtualList;

  SummaryPrefs copyWith({bool? gpu, bool? virtualList, bool? notify}) => SummaryPrefs(
    uiSize: uiSize,
    chatSize: chatSize,
    fontSize: fontSize,
    enterSends: enterSends,
    keybar: keybar,
    notify: notify ?? this.notify,
    gpu: gpu ?? this.gpu,
    virtualList: virtualList ?? this.virtualList,
  );
}

/// 一個 CLI（/info 的 agents 裡的一項）。
typedef SummaryAgent = ({String id, bool available, String? name});

/// 系統通知：支不支援、權限，以及能不能在頁面關著時推送；`app` 是在 macOS 的 Tap-Code.app 裡（由 App 顯示）。
typedef NoticeState = ({bool supported, String permission, bool push, bool app});

/// 插件有設定頁的那幾個的摘要（名稱與目前的狀態，最重要的在前）。
typedef PluginPageSummary = ({String title, List<String> parts});

/// 一個 CLI 對話解析的摘要（網頁端 parserApi.ts 的 ParserBrief）：最近一次體檢的時間（沒體檢過是 null）、
/// 未識別的種類。
typedef ParserBrief = ({String agent, int version, int? at, List<String> unknown});

class SummaryState {
  const SummaryState({
    this.servers,
    this.savedServers,
    this.lanSummary,
    required this.prefs,
    required this.gpu,
    required this.remembered,
    required this.themeName,
    required this.themesInstalled,
    required this.pluginsInstalled,
    this.pluginPages = const [],
    this.pluginsPaused = const [],
    required this.notice,
    this.channelsSummary,
    this.host,
    this.agents = const [],
    this.user,
    this.version,
    this.versionChannel,
    this.reconnect,
    this.updates,
    this.parsers,
    this.client = '网页客户端',
  });

  /// 經此伺服器轉發的其他伺服器有幾台（伺服器區的「服务器」）。
  final int? servers;

  /// 原生用戶端保存在此設備的直連伺服器有幾台；網頁版不支援直連時為 null。
  final int? savedServers;

  /// 「局域网访问」的摘要（例如「对外监听 0.0.0.0:3001」「仅本机 127.0.0.1:3001」）。
  final String? lanSummary;
  final SummaryPrefs prefs;
  final GpuState gpu;
  final bool remembered;

  /// 主題：這台裝置選用的那一個的名稱，與主題商店裡裝了幾個。
  final String themeName;
  final int themesInstalled;

  /// 插件：裝了幾個；在作用的插件設定頁的摘要；裝了、有設定頁、卻停用了的插件名稱。
  final int pluginsInstalled;
  final List<PluginPageSummary> pluginPages;
  final List<String> pluginsPaused;
  final NoticeState notice;

  /// 伺服器「通知渠道」的摘要（例如「3 个通知渠道」「尚未添加」）。
  final String? channelsSummary;
  final String? host;
  final List<SummaryAgent> agents;

  /// 後端以誰的身分執行（/info 的 user）。
  final ({String? name, bool root})? user;
  final String? version;
  final String? versionChannel;

  /// 還在用舊的 Agent 設定、要重新連接才生效的執行中會話有幾個。
  final int? reconnect;

  /// 有新版本的 CLI（「Claude Code 2.1.310」）。
  final List<String>? updates;

  /// 各 CLI 對話解析的摘要（尚未讀到時沒有）。
  final List<ParserBrief>? parsers;

  /// 「客户端」那一類的摘要：這個客戶端是哪一種（網頁端寫「网页客户端」；App 照平台寫，見 update_page.dart 的
  /// `clientKind`）。
  final String client;

  SummaryState copyWith({
    int? servers,
    int? savedServers,
    String? lanSummary,
    SummaryPrefs? prefs,
    GpuState? gpu,
    bool? remembered,
    String? themeName,
    int? themesInstalled,
    int? pluginsInstalled,
    List<PluginPageSummary>? pluginPages,
    List<String>? pluginsPaused,
    NoticeState? notice,
    String? channelsSummary,
    List<SummaryAgent>? agents,
    ({String? name, bool root})? user,
    int? reconnect,
    List<String>? updates,
    List<ParserBrief>? parsers,
  }) => SummaryState(
    servers: servers ?? this.servers,
    savedServers: savedServers ?? this.savedServers,
    lanSummary: lanSummary ?? this.lanSummary,
    prefs: prefs ?? this.prefs,
    gpu: gpu ?? this.gpu,
    remembered: remembered ?? this.remembered,
    themeName: themeName ?? this.themeName,
    themesInstalled: themesInstalled ?? this.themesInstalled,
    pluginsInstalled: pluginsInstalled ?? this.pluginsInstalled,
    pluginPages: pluginPages ?? this.pluginPages,
    pluginsPaused: pluginsPaused ?? this.pluginsPaused,
    notice: notice ?? this.notice,
    channelsSummary: channelsSummary ?? this.channelsSummary,
    host: host,
    agents: agents ?? this.agents,
    user: user ?? this.user,
    version: version,
    versionChannel: versionChannel,
    reconnect: reconnect ?? this.reconnect,
    updates: updates ?? this.updates,
    parsers: parsers ?? this.parsers,
    client: client,
  );
}

/// CLI 的名稱（網頁端 connection.ts 的 agentName）：接好的照適配器，終端寫「终端」，加進來的照它自己的名稱。
String agentLabel(String id, [String? name]) =>
    cliOf(id)?.name ?? (isShell(id) ? '终端' : (name != null && name.isNotEmpty ? name : id));

/// 對話解析的摘要（網頁端 parserApi.ts 的 briefsSummary）：體檢過的 CLI 各寫一段。
List<String> briefsSummary(List<ParserBrief> briefs) {
  final checked = briefs.where((brief) => brief.at != null).toList();
  if (checked.isEmpty) return ['尚未体检'];
  return [
    for (final brief in checked)
      '${agentLabel(brief.agent)} ${brief.unknown.isNotEmpty ? '${brief.unknown.length} 种未识别' : '全部可识别'}',
  ];
}

/// 手機第一層每一類名稱下面那一行：目前最關鍵的幾個值（畫面上用圓點隔開）。
Map<SectionId, List<String>> summarize(SummaryState state) {
  final prefs = state.prefs;
  final notice = state.notice;
  final cli = state.agents.where((agent) => !isShell(agent.id)).toList();
  final found = [
    for (final agent in cli)
      if (agent.available) agentLabel(agent.id, agent.name),
  ];
  final missing = [
    for (final agent in cli)
      if (!agent.available) agentLabel(agent.id, agent.name),
  ];
  final pages = state.pluginPages;
  final user = state.user;
  final updates = state.updates ?? const [];
  return {
    SectionId.appearance: [state.themeName, '界面 ${prefs.uiSize}', '对话 ${prefs.chatSize}', '终端 ${prefs.fontSize}'],
    SectionId.input: [prefs.enterSends ? '回车发送' : '回车换行', prefs.keybar ? '显示终端按键' : '不显示终端按键'],
    SectionId.notify: notice.app
        ? ['由 Tap Code 应用显示']
        : !notice.supported
        ? ['此浏览器不支持']
        : notice.permission == 'denied'
        ? ['浏览器已拒绝']
        : prefs.notify && notice.permission == 'granted'
        ? (notice.push ? ['已开启'] : ['已开启', '仅页面开着时'])
        : ['未开启'],
    SectionId.performance: [
      !prefs.gpu
          ? '不用 GPU 加速'
          : state.gpu == GpuState.on || state.gpu == GpuState.off
          ? 'GPU 加速'
          : 'GPU 加速不可用',
      prefs.virtualList ? '虚拟列表' : '不用虚拟列表',
    ],
    SectionId.localDevice: [state.remembered ? '已记住此设备' : '不保存访问凭据'],
    SectionId.savedServers: [if (state.savedServers case final count?) count > 1 ? '已保存 $count 台' : '当前 1 台'],
    SectionId.about: [state.client],
    SectionId.themes: state.themesInstalled > 0 ? ['已装 ${state.themesInstalled} 个主题'] : ['内置 Claude 与经典'],
    // 有設定頁的插件在作用時寫出它的狀態（「名稱 第一項」接著其他項）；停用了就說停用了。
    SectionId.plugins: pages.isNotEmpty
        ? [
            for (final page in pages)
              if (page.parts.isNotEmpty) ...[
                '${page.title} ${page.parts.first}',
                ...page.parts.skip(1),
              ] else
                page.title,
          ]
        : state.pluginsPaused.isNotEmpty
        ? [
            for (final name in state.pluginsPaused) '$name已停用',
            if (state.pluginsInstalled > 1) '${state.pluginsInstalled} 个插件',
          ]
        : state.pluginsInstalled > 0
        ? ['${state.pluginsInstalled} 个插件']
        : ['未安装插件'],
    SectionId.notifyChannels: [state.channelsSummary ?? 'Bark 与 Webhook'],
    SectionId.agents: [
      missing.isNotEmpty
          ? '未找到 ${missing.join('、')}'
          : found.isNotEmpty
          ? found.join('、')
          : '未找到 CLI',
      if (updates.isNotEmpty) '可更新：${updates.join('、')}',
      if ((state.reconnect ?? 0) > 0) '${state.reconnect} 个会话待重新连接',
    ],
    SectionId.parser: state.parsers == null ? [] : briefsSummary(state.parsers!),
    SectionId.machine: [
      if (state.host case final host? when host.isNotEmpty) host,
      if (user != null) '执行身份 ${user.root ? 'root' : (user.name ?? '未知')}',
    ],
    SectionId.memory: ['内存保护与成员上限'],
    SectionId.sharedFolders: ['管理本机共享出去的文件夹'],
    SectionId.lan: [state.lanSummary ?? '扫码配对与监听地址'],
    SectionId.device: [state.remembered ? '已记住登录' : '临时会话', '访问令牌'],
    SectionId.servers: [
      if ((state.servers ?? 0) > 0) '中转 ${state.servers} 台',
      if ((state.savedServers ?? 0) > 1) '直连 ${state.savedServers} 台',
      if ((state.servers ?? 0) == 0 && (state.savedServers ?? 0) <= 1) '当前主工作区',
    ],
    SectionId.connection: ['tailnet 与附近连接'],
    SectionId.update: [
      state.client,
      state.version?.isNotEmpty == true
          ? (isNewVersionFormat(state.version)
                ? '执行内核 ${versionWithKind(state.version!, channel: state.versionChannel)}'
                : '部署版本 ${state.version}')
          : '开发模式',
    ],
    SectionId.metrics: ['延迟与资源占用'],
    SectionId.logs: ['事件与错误'],
  };
}
