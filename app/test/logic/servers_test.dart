// 搬自 web/src/servers.test.ts 與 web/src/serverIcons.test.ts：同一批案例、同樣的預期值。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/events.dart' show Link;
import 'package:tap_code/logic/servers.dart';
import 'package:tap_code/ui/icons.dart';

RemoteServer server({
  String state = 'online',
  String? error,
  int waiting = 0,
  ServerPairing? pairing,
  String? os,
  String? arch,
  String? version,
}) => RemoteServer(
  id: 'a1',
  name: '测试服务器',
  url: 'https://tap.example.com/',
  state: state,
  error: error,
  waiting: waiting,
  pairing: pairing,
  os: os,
  arch: arch,
  version: version,
);

void main() {
  final base = server();

  group('服务器的说明', () {
    test('没有问题时写网址（去掉协议与结尾的斜线）', () {
      expect(serverNote(base), 'tap.example.com');
    });

    test('有在等你的会话时写几个', () {
      expect(serverNote(server(waiting: 2)), '2 个在等你');
    });

    test('有问题时写问题，优先于在等你的数量', () {
      expect(serverNote(server(state: 'offline', error: '连接超时', waiting: 2)), '无法连接：连接超时');
      expect(serverNote(server(state: 'unauthorized', waiting: 2)), '登录已失效');
      expect(serverNote(server(pairing: const ServerPairing(check: '1234', expiresAt: 0))), '等待确认');
      expect(
        serverNote(
          server(
            pairing: const ServerPairing(check: '1234', expiresAt: 0, error: '电脑上拒绝了这次配对'),
          ),
        ),
        '电脑上拒绝了这次配对',
      );
    });

    test('状态点：已连接绿、无法连接红、登录失效琥珀，其余灰', () {
      expect(stateTone(base), ServerTone.online);
      expect(stateTone(server(state: 'offline')), ServerTone.offline);
      expect(stateTone(server(state: 'unauthorized')), ServerTone.denied);
      expect(stateTone(server(state: 'unknown')), ServerTone.idle);
      expect(stateTone(server(pairing: const ServerPairing(check: '1234', expiresAt: 0))), ServerTone.idle);
    });
  });

  group('会话栏里那台的一组', () {
    test('连上了、正在连时不写原因', () {
      expect(groupNote(Link.online, base), isNull);
      expect(groupNote(Link.connecting, base), isNull);
    });

    test('连不上时写本机后端记下的原因，没有时写正在重试', () {
      expect(groupNote(Link.offline, server(error: '连接超时')), '无法连接：连接超时。正在重试…');
      expect(groupNote(Link.offline, base), '无法连接，正在重试…');
    });

    test('登录失效时请你重新连接', () {
      expect(groupNote(Link.denied, base), '本机在这台服务器上的登录已失效，请重新连接。');
    });

    test('主动断开时写明不显示会话、不接收提醒', () {
      expect(groupNote(Link.disconnected, base), '已断开连接，不显示这台的会话，也不接收它的提醒。');
      expect(serverNote(server(state: 'disconnected', waiting: 2)), '已断开连接');
      expect(stateTone(server(state: 'disconnected')), ServerTone.idle);
    });

    test('中转因闲置自动断开时显示后端原因与恢复方式，直接连接保留原说明', () {
      final idle = server(state: 'disconnected', error: '连续5分钟未打开此服务器的会话，已自动断开连接');
      expect(groupNote(Link.disconnected, idle), '连续5分钟未打开此服务器的会话，已自动断开连接。点击「连接」即可恢复。');
      expect(groupNote(Link.disconnected, idle, direct: true), '已断开连接，不显示这台的会话，也不接收它的提醒。');
      expect(groupNote(Link.disconnected, server(state: 'disconnected', error: '')), '已断开连接，不显示这台的会话，也不接收它的提醒。');
    });

    // 網頁端寫在 Sidebar.tsx 裡的對照（GROUP_LINKS 與狀態點的顏色），沒有 vitest 案例：照它的程式補上。
    test('标题上的状态：连上了不写，其余照连线状态；状态点的颜色同一套', () {
      expect(groupLinks[Link.online], isNull);
      expect(groupLinks[Link.connecting], '连接中');
      expect(groupLinks[Link.offline], '连接中断');
      expect(groupLinks[Link.denied], '登录已失效');
      expect(groupLinks[Link.disconnected], '已断开');
      expect(linkTone(Link.online), ServerTone.online);
      expect(linkTone(Link.offline), ServerTone.offline);
      expect(linkTone(Link.denied), ServerTone.denied);
      expect(linkTone(Link.connecting), ServerTone.idle);
      expect(linkTone(Link.disconnected), ServerTone.idle);
    });
  });

  group('设置清单里一台的说明', () {
    test('没有问题时写系统、版本与在等你的数量', () {
      expect(serverMeta(server(os: 'macos', arch: 'aarch64', version: '0.1.402', waiting: 1)), [
        'macOS · Apple 芯片',
        'Tap-Code 0.1.402',
        '1 个在等你',
      ]);
      expect(serverMeta(base), ['tap.example.com']);
    });

    test('有问题时只写问题', () {
      expect(serverMeta(server(os: 'linux', state: 'disconnected')), ['已断开连接']);
      expect(serverMeta(server(state: 'offline', error: '连接超时')), ['无法连接：连接超时']);
    });
  });

  group('服务器的图示与类型', () {
    test('图示先照本机选的，再照那台自己的，都没有时照系统', () {
      expect(iconIdOf(icon: 'cloud', remoteIcon: 'house', os: 'macos'), 'cloud');
      expect(iconIdOf(remoteIcon: 'house', os: 'linux'), 'house');
      expect(iconIdOf(os: 'macos'), 'laptop');
      expect(iconIdOf(os: 'linux'), 'server');
      // 不认得的图示（新版那台多了几种）照默认。
      expect(iconIdOf(icon: 'rocket', os: 'linux'), 'server');
      expect(defaultIcon(null), 'server');
      expect(iconOf('house'), TapIcon.house);
      expect(iconOf('rocket'), TapIcon.server);
    });

    test('系统写成中文的说法', () {
      expect(systemText('macos', 'aarch64'), 'macOS · Apple 芯片');
      expect(systemText('linux', 'x86_64'), 'Linux · x86_64');
      expect(systemText('linux', 'aarch64'), 'Linux · ARM64');
      expect(systemText(null, null), isNull);
    });

    test('没有取名时用主机名称的第一段', () {
      expect(shortHost('mac.tail1234.ts.net'), 'mac');
      expect(shortHost('VM-08ad1a43'), 'VM-08ad1a43');
      expect(shortHost(null), isNull);
    });

    test('本机的名称：取过名的写名称，没有时写主机名称的第一段', () {
      expect(localName(name: 'Linux 主机', host: 'vm.example'), 'Linux 主机');
      expect(localName(host: 'vm.example'), 'vm');
      expect(localName(), '本机');
    });

    test('已运行多久', () {
      const hour = 3600000;
      expect(uptimeText(0, 30000), '不到 1 分钟');
      expect(uptimeText(0, 12 * 60000), '12 分钟');
      expect(uptimeText(0, 5 * hour), '5 小时');
      expect(uptimeText(0, 50 * hour), '2 天 2 小时');
      expect(uptimeText(0, 48 * hour), '2 天');
    });
  });

  test('读后端给的一台（清单里的栏位）', () {
    final parsed = RemoteServer.fromJson({
      'id': 's1',
      'name': '构建机',
      'url': 'http://127.0.0.1:15729/',
      'host': 'vm',
      'os': 'linux',
      'arch': 'x86_64',
      'state': 'offline',
      'error': '无法建立连接',
      'waiting': 1,
      'pairing': {'check': '1234', 'expiresAt': 5, 'error': null},
    });
    expect(parsed.name, '构建机');
    expect(parsed.state, 'offline');
    expect(parsed.error, '无法建立连接');
    expect(parsed.waiting, 1);
    expect(parsed.pairing?.check, '1234');
    expect(serverIcon(parsed), TapIcon.server);
  });
}
