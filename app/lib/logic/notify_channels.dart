// 通知渠道（設定 → 通知）：逐行照 web/src/notifyChannels.ts。所有裝置的頁面都不在眼前時，後端把「需要你」與
// 「一轮完成」、共享資料夾的提醒另外送到 Bark（iPhone 鎖屏推送）或 Webhook（通用 JSON、企業微信、釘釘、飛書的群機器人），額度提醒
// 跟系統推送一樣隨時送，見 server/src/channels.rs。這裡是資料與純函式，畫面在 lib/pages/settings/notify_channels.dart。
import 'details.dart' show dayTime;

/// 最近一次送出的結果；[event] 是送的哪一種（needs_you、finished、quota、shared_folder、test）。
class ChannelLast {
  const ChannelLast({required this.at, required this.event, required this.ok, this.status, this.reason});

  factory ChannelLast.fromJson(Map<String, dynamic> json) => ChannelLast(
    at: (json['at'] as num?)?.toInt() ?? 0,
    event: json['event'] as String? ?? '',
    ok: json['ok'] == true,
    status: (json['status'] as num?)?.toInt(),
    reason: json['reason'] as String?,
  );

  final int at;
  final String event;
  final bool ok;
  final int? status;
  final String? reason;
}

/// 一個通知渠道（`GET /push/channels` 的一項）。[kind] 是 bark 或 webhook，[format] 是 Webhook 的格式（json、wecom、
/// dingtalk、feishu；Bark 是 null），[secret] 是釘釘、飛書簽名用的密鑰。
class NotifyChannel {
  const NotifyChannel({
    required this.id,
    required this.name,
    required this.kind,
    this.format,
    required this.url,
    this.secret,
    this.enabled = true,
    this.createdAt = 0,
    this.last,
  });

  factory NotifyChannel.fromJson(Map<String, dynamic> json) => NotifyChannel(
    id: json['id'] as String? ?? '',
    name: json['name'] as String? ?? '',
    kind: json['kind'] as String? ?? 'webhook',
    format: json['format'] as String?,
    url: json['url'] as String? ?? '',
    secret: json['secret'] as String?,
    enabled: json['enabled'] != false,
    createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
    last: json['last'] is Map ? ChannelLast.fromJson((json['last'] as Map).cast<String, dynamic>()) : null,
  );

  final String id;
  final String name;
  final String kind;
  final String? format;
  final String url;
  final String? secret;
  final bool enabled;
  final int createdAt;
  final ChannelLast? last;

  NotifyChannel copyWith({String? name, bool? enabled}) => NotifyChannel(
    id: id,
    name: name ?? this.name,
    kind: kind,
    format: format,
    url: url,
    secret: secret,
    enabled: enabled ?? this.enabled,
    createdAt: createdAt,
    last: last,
  );
}

/// 類型的分段選擇。
const kindOptions = [('bark', 'Bark'), ('webhook', 'Webhook')];

/// Webhook 的格式（下拉選單的順序）。
const formatOptions = [('json', '通用 JSON'), ('wecom', '企业微信群机器人'), ('dingtalk', '钉钉群机器人'), ('feishu', '飞书群机器人')];

String _formatName(String? format) =>
    formatOptions.firstWhere((item) => item.$1 == (format ?? 'json'), orElse: () => formatOptions.first).$2;

/// 類型的名稱：Bark，或 Webhook 的格式。
String typeName(String kind, String? format) => kind == 'bark' ? 'Bark' : _formatName(format);

/// 沒取名時後端給的名稱（新增頁的名稱欄位照它寫提示）。
String defaultName(String kind, String? format) {
  if (kind == 'bark') return 'Bark';
  return format != null && format != 'json' ? _formatName(format) : 'Webhook';
}

/// 要不要簽名的密鑰：釘釘的加簽、飛書的簽名校驗。
bool signs(String? format) => format == 'dingtalk' || format == 'feishu';

/// 類型底下的說明。
String kindHint(String kind) => kind == 'bark'
    ? '推送至 iPhone 锁屏。在 iPhone 上安装 Bark 应用，复制应用首页显示的网址并粘贴至下方；也可使用自行部署的 bark-server。'
    : '将每条通知以 JSON 发送至指定网址，可接入企业微信、钉钉、飞书的群机器人或自己的服务。';

/// 網址的範例（輸入框的提示字）。
String urlPlaceholder(String kind, String? format) {
  if (kind == 'bark') return 'https://api.day.app/…';
  return switch (format ?? 'json') {
    'wecom' => 'https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=…',
    'dingtalk' => 'https://oapi.dingtalk.com/robot/send?access_token=…',
    'feishu' => 'https://open.feishu.cn/open-apis/bot/v2/hook/…',
    _ => 'https://',
  };
}

/// 網址底下的說明：去哪裡拿網址、送出去的是什麼、自定义关键词要加什麼。
String urlHint(String kind, String? format) {
  if (kind == 'bark') return '保存时仅保留至设备密钥的部分，示例中的推送内容不会保存。';
  return switch (format ?? 'json') {
    'wecom' => '在群聊中添加群机器人，复制其 Webhook 地址。',
    'dingtalk' => '在群设置的「机器人」中添加自定义机器人，复制其 Webhook 地址。安全设置选择「自定义关键词」时，请添加关键词「Tap-Code」：每条通知均以「【Tap-Code】」开头。',
    'feishu' => '在群设置的「群机器人」中添加自定义机器人，复制其 Webhook 地址。安全设置选择「自定义关键词」时，请添加关键词「Tap-Code」：每条通知均以「【Tap-Code】」开头。',
    _ => '执行内核以 POST 发送 JSON：event（needs_you、finished、quota、shared_folder 或 test）、title、body、session（id、name、cli）、folder（id、kind）、appUrl（在客户端中打开该会话或共享文件夹的链接）、at 与 time。',
  };
}

/// 密鑰欄位的名稱與說明（只有釘釘、飛書）。
String secretLabel(String? format) => format == 'feishu' ? '签名校验密钥' : '加签密钥';

String secretHint(String? format) =>
    format == 'feishu' ? '开启「签名校验」时，填写机器人设置中显示的密钥；未开启时留空。' : '安全设置选择「加签」时，填写以 SEC 开头的密钥；未选择时留空。';

/// 網址的主機（清單上那一列寫它，不寫整個網址：網址裡有金鑰）。主機後面帶連接埠（網頁端 URL 的 host）。
String channelHost(String url) {
  final parsed = Uri.tryParse(url);
  if (parsed == null || !parsed.hasScheme || parsed.host.isEmpty) return '';
  return parsed.hasPort ? '${parsed.host}:${parsed.port}' : parsed.host;
}

const _eventNames = {
  'needs_you': '需要你处理',
  'finished': '一轮完成',
  'quota': '额度提醒',
  'shared_folder': '共享文件夹提醒',
  'test': '测试通知',
};

/// 清單那一列最後一段：尚未發送、已发送或发送失败與時刻。
String lastBrief(ChannelLast? last, int now) {
  if (last == null) return '尚未发送';
  return '${last.ok ? '已发送' : '发送失败'} ${dayTime(last.at, now)}';
}

/// 渠道那一頁的「最近一次发送」：時刻、哪一種、結果與原因。
String lastDetail(ChannelLast? last, int now) {
  if (last == null) return '尚未发送';
  final parts = [dayTime(last.at, now), _eventNames[last.event] ?? last.event];
  final reason = last.reason ?? '';
  return '${parts.join(' · ')} · ${last.ok ? '已发送' : '发送失败：${reason.isEmpty ? '原因不明' : reason}'}';
}

/// 清單那一列的說明：類型（跟名稱一樣時不寫）、主機、最近一次（停用的寫已停用）。
List<String> channelMeta(NotifyChannel channel, int now) {
  final type = typeName(channel.kind, channel.format);
  final host = channelHost(channel.url);
  return [
    if (type != channel.name) type,
    if (host.isNotEmpty) host,
    channel.enabled ? lastBrief(channel.last, now) : '已停用',
  ];
}

/// 設定第一層「通知」那一行的摘要：啟用了幾個；都停用了照實寫；沒有渠道時不寫。
String? channelsSummary(List<NotifyChannel>? channels) {
  if (channels == null || channels.isEmpty) return null;
  final enabled = channels.where((channel) => channel.enabled).length;
  return enabled > 0 ? '$enabled 个通知渠道' : '通知渠道已停用';
}

/// 測試通知的結果（測試那一列的說明）。
String testText({required bool ok, String? reason}) {
  if (ok) return '已发送，请在接收端查看';
  return '发送失败：${reason == null || reason.isEmpty ? '原因不明' : reason}';
}
