// 照 web/src/notifyChannels.test.ts 搬過來，預期值不改。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/notify_channels.dart';

// 時刻照這台裝置的時區建構（在任何時區跑都一樣）。
final now = DateTime(2026, 11, 24, 15, 30).millisecondsSinceEpoch;
final today = DateTime(2026, 11, 24, 14, 2).millisecondsSinceEpoch;
final yesterday = DateTime(2026, 11, 23, 9, 5).millisecondsSinceEpoch;
final earlier = DateTime(2026, 11, 20, 8, 0).millisecondsSinceEpoch;

NotifyChannel channel({
  String name = 'Bark',
  String kind = 'bark',
  String? format,
  String url = 'https://api.day.app/ynJ5Ft4atkMkWeo2PAvFhF',
  bool enabled = true,
  ChannelLast? last,
}) => NotifyChannel(id: 'c1', name: name, kind: kind, format: format, url: url, enabled: enabled, last: last);

void main() {
  group('通知渠道的名稱與說明', () {
    test('類型照 Bark 或 Webhook 的格式寫，沒取名時的名稱與後端一樣', () {
      expect(typeName('bark', null), 'Bark');
      expect(typeName('webhook', 'json'), '通用 JSON');
      expect(typeName('webhook', null), '通用 JSON');
      expect(typeName('webhook', 'dingtalk'), '钉钉群机器人');
      expect(defaultName('bark', null), 'Bark');
      expect(defaultName('webhook', 'json'), 'Webhook');
      expect(defaultName('webhook', 'feishu'), '飞书群机器人');
      expect(defaultName('webhook', 'wecom'), '企业微信群机器人');
    });

    test('只有釘釘與飛書要簽名的密鑰，欄位名稱照各家的叫法', () {
      expect(
        [signs('json'), signs('wecom'), signs('dingtalk'), signs('feishu'), signs(null)],
        [false, false, true, true, false],
      );
      expect(secretLabel('dingtalk'), '加签密钥');
      expect(secretLabel('feishu'), '签名校验密钥');
      expect(secretHint('dingtalk'), contains('SEC'));
      expect(secretHint('feishu'), contains('签名校验'));
    });

    test('設了自定义关键词的群機器人，說明寫要加哪個詞；網址的範例照各家的格式', () {
      for (final format in ['dingtalk', 'feishu']) {
        expect(urlHint('webhook', format), contains('「Tap-Code」'));
        expect(urlHint('webhook', format), contains('「【Tap-Code】」开头'));
      }
      expect(urlHint('webhook', 'json'), contains('event'));
      // 通用 JSON 多了額度提醒（quota）與在客户端中打開會話的網址（appUrl）。
      expect(urlHint('webhook', 'json'), contains('quota'));
      expect(urlHint('webhook', 'json'), contains('appUrl'));
      expect(urlHint('bark', null), contains('设备密钥'));
      expect(urlPlaceholder('bark', null), 'https://api.day.app/…');
      expect(urlPlaceholder('webhook', 'wecom'), contains('qyapi.weixin.qq.com'));
      expect(urlPlaceholder('webhook', 'dingtalk'), contains('oapi.dingtalk.com'));
      expect(urlPlaceholder('webhook', 'feishu'), contains('open.feishu.cn'));
      expect(kindHint('bark'), contains('iPhone 锁屏'));
      expect(kindHint('webhook'), contains('企业微信、钉钉、飞书'));
    });
  });

  group('通知渠道的清單與最近一次發送', () {
    test('清單只寫主機，不寫整個網址（網址裡有金鑰）', () {
      expect(channelHost('https://api.day.app/ynJ5Ft4atkMkWeo2PAvFhF'), 'api.day.app');
      expect(channelHost('http://192.168.1.8:8080/bark/key'), '192.168.1.8:8080');
      expect(channelHost('不是网址'), '');
    });

    test('最近一次：尚未发送、已发送或发送失败，照這台裝置的時間寫今天、昨天或月/日', () {
      expect(lastBrief(null, now), '尚未发送');
      expect(lastBrief(ChannelLast(at: today, event: 'finished', ok: true), now), '已发送 今天 14:02');
      expect(lastBrief(ChannelLast(at: yesterday, event: 'test', ok: false), now), '发送失败 昨天 09:05');
      expect(lastBrief(ChannelLast(at: earlier, event: 'needs_you', ok: true), now), '已发送 11/20 08:00');
      expect(lastDetail(ChannelLast(at: today, event: 'needs_you', ok: true), now), '今天 14:02 · 需要你处理 · 已发送');
      expect(
        lastDetail(ChannelLast(at: today, event: 'test', ok: false, status: 400, reason: 'HTTP 400：failed [***]'), now),
        '今天 14:02 · 测试通知 · 发送失败：HTTP 400：failed [***]',
      );
      expect(lastDetail(ChannelLast(at: today, event: 'finished', ok: false), now), '今天 14:02 · 一轮完成 · 发送失败：原因不明');
      // 額度提醒也送到通知渠道：寫「额度提醒」，不寫 quota。
      expect(lastDetail(ChannelLast(at: today, event: 'quota', ok: true), now), '今天 14:02 · 额度提醒 · 已发送');
    });

    test('清單一列的說明：類型跟名稱一樣時不寫，停用的寫已停用', () {
      expect(channelMeta(channel(), now), ['api.day.app', '尚未发送']);
      expect(
        channelMeta(
          channel(
            name: '我的 iPhone',
            last: ChannelLast(at: today, event: 'test', ok: true),
          ),
          now,
        ),
        ['Bark', 'api.day.app', '已发送 今天 14:02'],
      );
      expect(
        channelMeta(
          channel(
            name: '值班群',
            kind: 'webhook',
            format: 'dingtalk',
            url: 'https://oapi.dingtalk.com/robot/send?access_token=abc',
            enabled: false,
          ),
          now,
        ),
        ['钉钉群机器人', 'oapi.dingtalk.com', '已停用'],
      );
    });

    test('第一層的摘要：啟用了幾個；都停用了照實寫；沒有渠道時不寫', () {
      expect(channelsSummary(null), isNull);
      expect(channelsSummary(const []), isNull);
      expect(channelsSummary([channel(), channel(enabled: false)]), '1 个通知渠道');
      expect(channelsSummary([channel(enabled: false)]), '通知渠道已停用');
    });

    test('測試通知的結果', () {
      expect(testText(ok: true), '已发送，请在接收端查看');
      expect(testText(ok: false, reason: 'HTTP 400'), '发送失败：HTTP 400');
      expect(testText(ok: false), '发送失败：原因不明');
    });

    test('後端給的 JSON', () {
      final parsed = NotifyChannel.fromJson({
        'id': 'c9',
        'name': '值班群',
        'kind': 'webhook',
        'format': 'feishu',
        'url': 'https://open.feishu.cn/open-apis/bot/v2/hook/x',
        'secret': 'abc',
        'enabled': false,
        'createdAt': 5,
        'last': {'at': 7, 'event': 'test', 'ok': false, 'status': 400, 'reason': 'HTTP 400'},
      });
      expect(
        [parsed.id, parsed.name, parsed.kind, parsed.format, parsed.secret],
        ['c9', '值班群', 'webhook', 'feishu', 'abc'],
      );
      expect(parsed.enabled, isFalse);
      expect([parsed.last!.at, parsed.last!.status, parsed.last!.reason], [7, 400, 'HTTP 400']);
      expect(NotifyChannel.fromJson({'id': 'b', 'kind': 'bark', 'format': null, 'last': null}).last, isNull);
    });
  });
}
