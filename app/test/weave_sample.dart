// 織布測試用的示範團隊：全部是虛構的紀錄，固定不變。
import 'package:tap_code/logic/team_weave.dart';

const weaveSampleNow = 1_798_000_000_000;
const _m = 60000;

int _ago(int minutes) => weaveSampleNow - minutes * _m;

const weaveSampleMembers = [
  WeaveMember(id: 'a', name: '界面设计', agent: 'claude', colorIndex: 0),
  WeaveMember(id: 'b', name: '前端开发', agent: 'codex', colorIndex: 1),
  WeaveMember(id: 'c', name: '后端开发', agent: 'agy', colorIndex: 3),
  WeaveMember(id: 'd', name: '测试工程师', agent: 'claude', colorIndex: 4),
  WeaveMember(id: 'e', name: '文档编辑', agent: 'codex', colorIndex: 7),
];

WeaveTask _task(
  int n,
  String member,
  List<(int, int)> rounds,
  String title, {
  bool open = false,
  bool rework = false,
}) => WeaveTask(
  key: 'T$n',
  code: 'T$n',
  title: title,
  memberId: member,
  rounds: [for (final (s, e) in rounds) (_ago(s), _ago(e))],
  open: open,
  rework: rework,
);

WeaveInput weaveSampleInput() => WeaveInput(
  now: weaveSampleNow,
  members: weaveSampleMembers,
  tasks: [
    _task(41, 'a', [(52, 0)], '首页的深色配色', open: true),
    _task(42, 'c', [(18, 0)], '搜索接口的分页', open: true),
    _task(40, 'b', [(96, 60), (55, 31)], '购物车改为分步填写'),
    _task(39, 'd', [(88, 47)], '核对支付流程'),
    _task(38, 'e', [(140, 78)], '更新安装说明'),
    _task(37, 'a', [(190, 150), (140, 104)], '商品页的图片浏览'),
    _task(36, 'c', [(230, 116)], '订单状态推送'),
    _task(35, 'b', [(170, 132)], '修正手机上的按钮间距', rework: true),
    _task(34, 'd', [(520, 470)], '补齐登录的测试'),
    _task(33, 'a', [(610, 498)], '重新绘制图标'),
    _task(32, 'c', [(640, 540)], '缩短首次加载的时间'),
  ],
  dispatches: [
    WeaveDispatch(at: _ago(52), memberId: 'a', code: 'T41'),
    WeaveDispatch(at: _ago(18), memberId: 'c', code: 'T42'),
    WeaveDispatch(at: _ago(96), memberId: 'b', code: 'T40'),
    WeaveDispatch(at: _ago(55), memberId: 'b', code: 'T40'),
    WeaveDispatch(at: _ago(88), memberId: 'd', code: 'T39'),
    WeaveDispatch(at: _ago(140), memberId: 'e', code: 'T38'),
    WeaveDispatch(at: _ago(230), memberId: 'c', code: 'T36'),
    WeaveDispatch(at: _ago(640), memberId: 'c', code: 'T32'),
  ],
  merges: [
    WeaveMerge(at: _ago(74), startedAt: _ago(235), title: '商品页改版'),
    WeaveMerge(at: _ago(462), startedAt: _ago(500), title: '登录与图标'),
  ],
  passes: [_ago(76), _ago(466)],
  failures: [WeaveFailure(at: _ago(100), id: 'v1', name: '客户端测试')],
  words: [_ago(54), _ago(98), _ago(142), _ago(236), _ago(645)],
);
