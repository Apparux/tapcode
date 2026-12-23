// 搬自 web/src/projectActions.test.ts（同一批案例、同樣的預期值），另加「项目动作」那一列的字與 web/src/shells.ts 的終端
// 排序。
import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/api/models.dart';
import 'package:tap_code/logic/project_actions.dart';

Session shell(String id, String title, {String status = 'running', String parent = 'main', int createdAt = 0}) =>
    Session(id: id, projectId: 'p', title: title, agent: 'shell', createdAt: createdAt, status: status, parent: parent);

void main() {
  group('actionsOf', () {
    test('读出名称、命令都有的动作，去掉头尾空白，图标不认得的当成「运行」', () {
      expect(
        actionsOf({
          'actions': [
            {'name': ' 开发 ', 'command': ' npm run dev '},
            {'name': '测试', 'command': 'npm test', 'icon': 'test'},
            {'name': '检查', 'command': 'npm run lint', 'icon': '火箭'},
          ],
        }),
        [
          (name: '开发', command: 'npm run dev', icon: ActionIcon.play),
          (name: '测试', command: 'npm test', icon: ActionIcon.test),
          (name: '检查', command: 'npm run lint', icon: ActionIcon.play),
        ],
      );
    });

    test('没有 actions、写坏的、缺名称或命令的、同名的不算；最多 ACTION_LIMIT 个', () {
      expect(actionsOf(null), isEmpty);
      expect(actionsOf({}), isEmpty);
      expect(actionsOf({'actions': 'npm test'}), isEmpty);
      expect(
        actionsOf({
          'actions': [
            null,
            'npm test',
            {'name': '空命令', 'command': '  '},
            {'command': 'npm test'},
            {'name': '测试', 'command': 'npm test'},
            {'name': '测试', 'command': 'npm run test:e2e'},
          ],
        }),
        [(name: '测试', command: 'npm test', icon: ActionIcon.play)],
      );
      final many = [
        for (var index = 0; index < actionLimit + 3; index++) {'name': '动作 $index', 'command': 'echo $index'},
      ];
      expect(actionsOf({'actions': many}), hasLength(actionLimit));
    });
  });

  group('动作的终端与顺序', () {
    test('名称跟动作一样的那个终端就是它的', () {
      final shells = [shell('a', '终端 1'), shell('b', '测试', status: 'exited')];
      expect(actionShell(shells, (name: '测试', command: 'npm test', icon: ActionIcon.test))?.id, 'b');
      expect(actionShell(shells, (name: '开发', command: 'npm run dev', icon: ActionIcon.play)), isNull);
    });

    test('某個會話的附屬終端：依「终端 N」的號碼排，動作的終端在後面（依建立先後）；別的會話的不算', () {
      final list = [
        shell('d', '开发', createdAt: 5),
        shell('c', '终端 2', createdAt: 1),
        shell('x', '终端 1', parent: 'other'),
        shell('a', '终端 1', createdAt: 9),
        shell('b', '测试', createdAt: 3),
      ];
      expect([for (final item in shellsOf(list, 'main')) item.id], ['a', 'c', 'b', 'd']);
    });
  });

  test('有效的動作：名稱與命令都要有，同名只算一次', () {
    expect(
      actionNames(
        parseSettings(
          '{"actions":[{"name":"测试","command":"npm test"},{"name":"测试","command":"x"},{"name":"","command":"y"},{"name":"空"},"z"]}',
        ),
      ),
      ['测试'],
    );
  });

  test('最多 12 個', () {
    final items = [for (var i = 0; i < 15; i++) '{"name":"a$i","command":"c"}'].join(',');
    expect(actionNames(parseSettings('{"actions":[$items]}')).length, actionLimit);
  });

  test('那一列的字：幾個、尚未添加、格式有误', () {
    expect(actionsValue('{"actions":[{"name":"构建","command":"make"}]}'), '1 个');
    expect(actionsValue(''), '尚未添加');
    expect(actionsValue('{}'), '尚未添加');
    expect(actionsValue('{"actions":'), '格式有误');
    expect(actionsValue('[]'), '格式有误');
  });

  // 搬自 web/src/projectActions.test.ts 的 withActions、名称与命令、putAction 與「上移、下移」。
  group('withActions', () {
    test('换掉动作、其他的键照旧；图标是「运行」时不写', () {
      expect(
        withActions(
          {'other': 1, 'actions': []},
          [
            (name: '开发', command: 'npm run dev', icon: ActionIcon.play),
            (name: '测试', command: 'npm test', icon: ActionIcon.test),
          ],
        ),
        {
          'other': 1,
          'actions': [
            {'name': '开发', 'command': 'npm run dev'},
            {'name': '测试', 'command': 'npm test', 'icon': 'test'},
          ],
        },
      );
      expect(withActions(null, []), {'actions': []});
    });
  });

  group('名称与命令', () {
    const actions = <ProjectAction>[
      (name: '开发', command: 'npm run dev', icon: ActionIcon.play),
      (name: '测试', command: 'npm test', icon: ActionIcon.test),
    ];

    test('名称：不能是空的、太长、换行、跟别的动作同名，也不能写成一般终端的「终端 2」', () {
      expect(nameProblem('检查', actions), isNull);
      expect(nameProblem('  ', actions), '请输入名称');
      expect(nameProblem('长' * 25, actions), contains('不能超过 24 个字符'));
      expect(nameProblem('两\n行', actions), '名称不能包含换行');
      expect(nameProblem('终端 2', actions), contains('保留名称'));
      expect(nameProblem('测试', actions), '已存在同名动作');
      // 改的就是那一個：跟自己同名不算。
      expect(nameProblem('测试', actions, 1), isNull);
    });

    test('命令：不能是空的、换行', () {
      expect(commandProblem('npm test'), isNull);
      expect(commandProblem(' '), '请输入命令');
      expect(commandProblem('npm test\nrm -rf /'), '命令不能包含换行');
    });
  });

  group('putAction', () {
    const dev = (name: '开发', command: 'npm run dev', icon: ActionIcon.play);
    const disk = (name: '磁盘空间', command: 'df -hT /', icon: ActionIcon.play);

    test('新的动作加在最后；同一页再存一次时（排着队，前一次已加进去）换掉它，不再加一个', () {
      final first = putAction([dev], disk, null);
      expect(first, [dev, disk]);
      // 填完命令直接點圖示：第二次存的時候清單裡已經有第一次加進去的那一個。
      expect(putAction(first, (name: disk.name, command: disk.command, icon: ActionIcon.terminal), '磁盘空间'), [
        dev,
        (name: disk.name, command: disk.command, icon: ActionIcon.terminal),
      ]);
    });

    test('改名称：照上一次存进去的名称找到它，位置不变；找不到（已在别处删除）时加在最后', () {
      expect(putAction([disk, dev], (name: '磁盘', command: disk.command, icon: disk.icon), '磁盘空间'), [
        (name: '磁盘', command: disk.command, icon: disk.icon),
        dev,
      ]);
      expect(putAction([dev], disk, '磁盘空间'), [dev, disk]);
    });
  });

  test('上移、下移；移不动时照旧', () {
    expect(moved(['a', 'b', 'c'], 1, -1), ['b', 'a', 'c']);
    expect(moved(['a', 'b', 'c'], 1, 1), ['a', 'c', 'b']);
    expect(moved(['a', 'b', 'c'], 0, -1), ['a', 'b', 'c']);
    expect(moved(['a', 'b', 'c'], 2, 1), ['a', 'b', 'c']);
  });
}
