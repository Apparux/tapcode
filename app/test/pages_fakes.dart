// 常用頁面測試共用的：不連後端的工作區（一台伺服器、項目 web-app、幾個會話）、照路徑回固定資料的假後端（記下收到
// 的請求）、打開頁面的首頁與 1 倍的手機畫面（402×874，截圖跟網頁端用縮放 1 量的參考圖比）。資料與網頁端相同
// （app/tool/spec/pages.mjs 的情境）。
import 'dart:async';
import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/api.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/state/servers.dart';
import 'package:tap_code/state/workspace.dart';
import 'package:tap_code/theme/theme.dart';

import 'flutter_test_config.dart' show testSans;
import 'test_now.dart';

/// 一個請求：方法、路徑（含查詢）、送的內容。
typedef Sent = (String method, String path, Object? body);

/// 假的後端：[routes] 照「方法 路徑」（不含查詢）回資料；回 [ApiError] 的照丟。沒登記的丟 404。
class PagesApi extends Api {
  PagesApi(this.routes) : super('http://fake');

  final Map<String, Object? Function(Uri uri, Object? body)> routes;
  final requests = <Sent>[];

  /// 讓某些請求一直不回（讀取中的畫面）。
  final hold = <String>{};

  Future<T> _call<T>(String method, String path, Object? body) async {
    requests.add((method, path, body));
    final uri = Uri.parse(path);
    final key = '$method ${uri.path}';
    // 一直不回：`Future<T>.delayed` 在 T 不能是 null 時會丟錯，用不完成的 Completer。
    if (hold.contains(key)) return Completer<T>().future;
    final route = routes[key];
    if (route == null) throw ApiError('没有这个接口：$key', 404);
    final answer = route(uri, body);
    if (answer is ApiError) throw answer;
    // 照真的後端一樣經過 JSON，型別才會是 Map<String, dynamic>。
    return jsonDecode(jsonEncode(answer)) as T;
  }

  /// 送到某個路徑的請求。
  List<Sent> sent(String method, String path) => [
    for (final request in requests)
      if (request.$1 == method && Uri.parse(request.$2).path == path) request,
  ];

  @override
  Future<T> get<T>(String path, {Duration wait = Api.timeout}) => _call<T>('GET', path, null);

  @override
  Future<T> post<T>(String path, [Object? body, Duration wait = Api.timeout]) =>
      _call<T>('POST', path, body ?? const {});

  @override
  Future<T> put<T>(String path, [Object? body]) => _call<T>('PUT', path, body ?? const {});

  @override
  Future<T> patch<T>(String path, [Object? body]) => _call<T>('PATCH', path, body ?? const {});

  @override
  Future<T> delete<T>(String path) => _call<T>('DELETE', path, null);

  @override
  Future<T> deleteWithin<T>(String path, Duration wait) => delete<T>(path);
}

class PagesSpace extends ServerSpace {
  PagesSpace(this.fake) : super(const Server(id: 'local', name: '本机', address: 'http://fake', token: 't'));

  final PagesApi fake;

  /// 送進事件連線的（follow、unfollow）。
  final sentEvents = <Map<String, Object?>>[];

  @override
  Api get api => fake;

  @override
  void send(Map<String, Object?> message) => sentEvents.add(message);

  /// 登記要看事件連線推送的（定時任務的清單這類）：[deliver] 交給它們。
  final _heard = <void Function(Map<String, dynamic> message)>[];

  @override
  void listen(void Function(Map<String, dynamic> message) listener) => _heard.add(listener);

  @override
  void unlisten(void Function(Map<String, dynamic> message) listener) => _heard.remove(listener);

  /// 事件連線送來一則推送。
  void deliver(Map<String, dynamic> message) {
    for (final listener in [..._heard]) {
      listener(message);
    }
  }
}

/// 現在（毫秒）：會話、紀錄的時間照它往前推。就是這一項測試開始時的 [testNow]（以前是頂層的 final，合併入口裡在第一個讀到
/// 它的檔就固定，之後的檔讀到的已經過去幾分鐘）。
int get pagesNow => testNow;

/// 會話：Claude Code、在 web-app 裡，`fields` 換掉其中幾項。
Session pagesSession(String id, [Map<String, Object?> fields = const {}]) => Session.fromJson({
  'id': id,
  'projectId': 'p1',
  'title': 'web-app · claude',
  'agent': 'claude',
  'createdAt': pagesNow - 60000,
  'status': 'running',
  'topic': '跑一下测试，看看哪里有问题',
  // 每個會話各是一段對話（同一段對話的幾次執行，清單只列最新的那次）。
  'agentSessionId': id == 's1' ? '46129a1a-041f-4460-aa37-93dc26ec34ff' : 'conversation-$id',
  'cli': {'state': 'idle', 'at': pagesNow - 30000},
  'activity': {'lastOutputAt': pagesNow - 30000},
  ...fields,
});

/// 不連後端的工作區：一台伺服器（本機）、項目 web-app。
class PagesWorkspace extends Workspace {
  PagesWorkspace(PagesApi api, {List<Session> sessions = const [], Map<String, Object?> capabilities = const {}})
    : space = PagesSpace(api),
      super(Servers(MemoryStore())) {
    space
      ..projects = [
        Project.fromJson({'id': 'p1', 'name': 'web-app', 'path': '/var/tmp/tap-preview/flutter-pages/p'}),
      ]
      ..agents = [
        {
          'id': 'claude',
          'name': 'Claude Code',
          'available': true,
          'profiles': [
            {'id': 'default', 'name': '默认', 'env': [], 'args': []},
          ],
          'defaultProfile': 'default',
        },
        {'id': 'codex', 'name': 'Codex', 'available': true},
        {'id': 'shell', 'name': '终端', 'available': true},
      ]
      ..capabilities = {'batch': true, 'history': true, 'usage': true, ...capabilities}
      ..sessions = sessions
      ..loaded = true;
    // 那台的清單變了（隱藏、刪除先在本機改好）：工作區跟著通知（真的工作區也是這樣）。
    space.addListener(notifyListeners);
  }

  final PagesSpace space;

  @override
  List<ServerSpace> get spaces => [space];

  @override
  bool get settled => space.settled;

  @override
  List<Project> get projects => space.projects;

  /// 換掉會話清單（事件連線送來新的）。
  void put(List<Session> sessions) {
    space.sessions = sessions;
    notifyListeners();
  }
}

/// 手機畫面 402×874、1 倍（截圖跟網頁端縮放 1 的參考圖比）。
Future<void> phone1x(WidgetTester tester) async {
  tester.view.physicalSize = const Size(402, 874);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

/// 一打開就呼叫 [open] 的首頁（會話畫面的底色）。
class Opener extends StatefulWidget {
  const Opener({super.key, required this.open});

  final Future<void> Function(BuildContext context) open;

  @override
  State<Opener> createState() => _OpenerState();
}

class _OpenerState extends State<Opener> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.open(context));
  }

  @override
  Widget build(BuildContext context) => ColoredBox(color: TapTheme.colorsOf(context).sessionBg);
}

/// 包上主題（頁面推進 Navigator，主題要在 MaterialApp 的 builder 裡）。
Widget pagesApp(Widget home, Brightness brightness) => MaterialApp(
  debugShowCheckedModeBanner: false,
  theme: ThemeData(fontFamily: testSans, brightness: brightness),
  builder: (context, child) => TapThemeScope(brightness: brightness, child: child!),
  home: home,
);

/// 照無障礙名稱找（開頭相符；名稱與值接在一起時也找得到）。
Finder named(String label) => find.bySemanticsLabel(RegExp('^${RegExp.escape(label)}'));
