// Windows 本機執行內核的純邏輯（lib/logic/local_service_windows.dart）：路徑與檔案格式要跟 scripts/install.ps1、
// scripts/tap-code.ps1 一致，命令組成不把憑據放進命令列，失敗只顯示認得的固定句子。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:tap_code/logic/local_service.dart';
import 'package:tap_code/logic/local_service_windows.dart';

/// 把 -EncodedCommand 的參數解回腳本（UTF-16LE）。
String decodeCommand(String encoded) {
  final bytes = base64.decode(encoded);
  return String.fromCharCodes([for (var i = 0; i < bytes.length; i += 2) bytes[i] | (bytes[i + 1] << 8)]);
}

void main() {
  test('路徑與 tap-code.ps1 的 Get-TapInstancePaths 相同', () {
    final paths = WindowsLocalPaths(
      localAppData: r'C:\Users\amy\AppData\Local\',
      appData: r'C:\Users\amy\AppData\Roaming',
    );
    expect(paths.installDir, r'C:\Users\amy\AppData\Local\tap-code');
    expect(paths.releaseDir('pre-0.0.4'), r'C:\Users\amy\AppData\Local\tap-code\releases\pre-0.0.4');
    expect(paths.currentFile, r'C:\Users\amy\AppData\Local\tap-code\current.txt');
    expect(paths.currentLink, r'C:\Users\amy\AppData\Local\tap-code\current');
    expect(paths.pidFile, r'C:\Users\amy\AppData\Local\tap-code\data\server.pid');
    expect(paths.logFile, r'C:\Users\amy\AppData\Local\tap-code\data\logs\tap-code.log');
    expect(paths.deployLock, r'C:\Users\amy\AppData\Local\tap-code\.deploy.lock');
    expect(paths.envFile, r'C:\Users\amy\AppData\Roaming\tap-code\server.env');
    expect(paths.taskName, 'Tap-Code-tap-code');
  });

  test('current.txt 只接受安全的版本資料夾名稱', () {
    expect(parseWindowsCurrentRelease('pre-0.0.4\r\n'), 'pre-0.0.4');
    expect(parseWindowsCurrentRelease('20261218T010000Z-0.3.0'), '20261218T010000Z-0.3.0');
    for (final bad in ['', '..', '.hidden', r'..\..\Windows', 'a/b', 'a\u0001b']) {
      expect(parseWindowsCurrentRelease(bad), isNull, reason: bad);
    }
  });

  test('release.json 先取 serverVersion，沒有才取 version', () {
    expect(parseWindowsReleaseVersion('{"version":"pre-0.0.4","serverVersion":"573"}'), '573');
    expect(parseWindowsReleaseVersion('{"version":"0.3.0"}'), '0.3.0');
    expect(parseWindowsReleaseVersion('不是 JSON'), '');
    expect(parseWindowsReleaseVersion('[]'), '');
  });

  test('server.env 的讀法與 Read-TapEnvFile 相同，改寫時保留其他設定', () {
    const text =
        '\uFEFF# 註解\r\nTAP_CODE_LISTEN = "127.0.0.1:3001"\r\n; 另一種註解\r\nTAP_CODE_GITHUB_TOKEN=abc\r\nTAP_CODE_LISTEN=0.0.0.0:3001\r\n';
    final env = parseWindowsServerEnv(text);
    expect(env['TAP_CODE_LISTEN'], '0.0.0.0:3001');
    expect(env['TAP_CODE_GITHUB_TOKEN'], 'abc');
    expect(env.containsKey('# 註解'), isFalse);

    final updated = updateWindowsServerEnv(text, 'TAP_CODE_LISTEN', '192.168.1.20:3005');
    expect(updated, '# 註解\nTAP_CODE_LISTEN=192.168.1.20:3005\n; 另一種註解\nTAP_CODE_GITHUB_TOKEN=abc\n');
    expect(updateWindowsServerEnv(null, 'TAP_CODE_LISTEN', '127.0.0.1:3001'), 'TAP_CODE_LISTEN=127.0.0.1:3001\n');
    expect(updateWindowsServerEnv('A=1', 'TAP_CODE_LISTEN', '127.0.0.1:3001'), 'A=1\nTAP_CODE_LISTEN=127.0.0.1:3001\n');

    expect(removeWindowsServerEnvKey('A=1\nTAP_CODE_LISTEN=x\n', 'TAP_CODE_LISTEN'), 'A=1\n');
    expect(removeWindowsServerEnvKey('TAP_CODE_LISTEN=x\n', 'TAP_CODE_LISTEN'), isNull);
    expect(removeWindowsServerEnvKey(null, 'TAP_CODE_LISTEN'), isNull);
  });

  test('PID 紀錄與健康檢查回應', () {
    expect(parseWindowsPidRecord('{"pid":4242,"exe":"C:\\\\x\\\\tap-code-server.exe","startedAt":"2026"}\n'), 4242);
    expect(parseWindowsPidRecord('4242'), 4242);
    expect(parseWindowsPidRecord('{"pid":0}'), isNull);
    expect(parseWindowsPidRecord('壞掉'), isNull);
    expect(parseWindowsHealthz('{"ok":true,"pid":4242}'), 4242);
    expect(parseWindowsHealthz('{"ok":true}'), 0);
    expect(parseWindowsHealthz('{"ok":false,"pid":1}'), isNull);
    expect(parseWindowsHealthz('<html>'), isNull);
  });

  test('健康檢查的位址與 Get-TapHealthUrl 相同：所有網卡改連回環位址', () {
    expect(windowsHealthTarget('127.0.0.1:3001'), (host: '127.0.0.1', port: 3001));
    expect(windowsHealthTarget('0.0.0.0:3105'), (host: '127.0.0.1', port: 3105));
    expect(windowsHealthTarget('192.168.1.20:3001'), (host: '192.168.1.20', port: 3001));
    expect(windowsHealthTarget('[::]:3001'), (host: '::1', port: 3001));
    expect(windowsHealthTarget(''), (host: '127.0.0.1', port: 3001));
    expect(windowsHealthTarget('localhost'), (host: '127.0.0.1', port: 3001));
    expect(windowsListenPort('0.0.0.0:3105'), 3105);
    expect(windowsListenPort('x'), isNull);
  });

  test('區域網位址只取私有 IPv4，實體網卡排在虛擬網卡前面', () {
    final lan = windowsLanInterfaces([
      ('vEthernet (WSL)', '172.20.0.1'),
      ('以太网', '192.168.1.20'),
      ('Wi-Fi', '10.0.0.8'),
      ('Tailscale', '100.101.1.2'),
      ('Wi-Fi', '10.0.0.8'),
      ('Loopback Pseudo-Interface 1', '127.0.0.1'),
    ]);
    expect(lan.addresses, ['192.168.1.20', '10.0.0.8', '172.20.0.1']);
    expect(lan.interfaces, {'172.20.0.1': 'vEthernet (WSL)', '192.168.1.20': '以太网', '10.0.0.8': 'Wi-Fi'});
  });

  test('Windows 命令列參數的引號規則', () {
    expect(windowsQuoteArg('start'), 'start');
    expect(windowsQuoteArg(''), '""');
    expect(
      windowsQuoteArg(r'C:\Program Files\Tap-Code\data\install.ps1'),
      r'"C:\Program Files\Tap-Code\data\install.ps1"',
    );
    expect(windowsQuoteArg(r'C:\a b\'), r'"C:\a b\\"');
    expect(windowsQuoteArg('say "hi"'), r'"say \"hi\""');
    expect(psLiteral("it's"), "'it''s'");
  });

  test('外層腳本先改成 UTF-8 再以同一個主控台跑內層，結束碼照內層', () {
    const ps = r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe';
    final args = windowsWrapperArguments(
      powershell: ps,
      script: r"C:\Users\o'neil\AppData\Local\tap-code\releases\pre-0.0.4\tap-code.ps1",
      arguments: windowsManageArguments('start'),
    );
    expect(args.sublist(0, 5), ['-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-EncodedCommand']);
    final script = decodeCommand(args.last);
    expect(script, startsWith('try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding'));
    expect(script, contains("\$psi.FileName = '$ps'"));
    expect(
      script,
      contains(
        "\$psi.Arguments = '-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "
        r"C:\Users\o''neil\AppData\Local\tap-code\releases\pre-0.0.4\tap-code.ps1 --name tap-code start'",
      ),
    );
    expect(script, contains(r'$psi.UseShellExecute = $false'));
    expect(script, endsWith(r'exit $p.ExitCode'));
    // 不等整個子程序樹（啟動的執行內核要一直跑下去）。
    expect(script, isNot(contains('Start-Process')));
  });

  test('安裝與管理命令的參數', () {
    expect(windowsInstallArguments(), ['-Name', 'tap-code', '-NoStart', '-NoCredential']);
    expect(windowsInstallArguments(name: 'tap-local-test-a', preview: true, listen: '127.0.0.1:3191'), [
      '-Name',
      'tap-local-test-a',
      '-NoStart',
      '-NoCredential',
      '-Preview',
      '-Listen',
      '127.0.0.1:3191',
    ]);
    expect(windowsManageArguments('stop'), ['--name', 'tap-code', 'stop']);
    expect(windowsManageArguments('uninstall'), [
      '--name',
      'tap-code',
      'uninstall',
      '--yes',
      '--confirm-name',
      'tap-code',
    ]);
  });

  test('執行腳本的環境：拿掉上層的 TAP_CODE_* 與 PSModulePath，權杖只經環境變數', () {
    final env = windowsScriptEnvironment(
      {
        'Path': r'C:\Windows',
        'TAP_CODE_SESSION': 's1',
        'tap_code_name': 'x',
        'TAP_CODE_LISTEN': '0.0.0.0:1',
        'PSModulePath': r'C:\pwsh7',
        'LOCALAPPDATA': r'C:\L',
      },
      releaseRepo: 'tapaixx/Tap-Code',
      serverEnv: {'TAP_CODE_GITHUB_TOKEN': 'secret', 'TAP_CODE_UPDATE_REPO': 'o/r', 'TAP_CODE_LISTEN': '1.2.3.4:5'},
    );
    expect(env, {
      'Path': r'C:\Windows',
      'LOCALAPPDATA': r'C:\L',
      'GH_PROMPT_DISABLED': '1',
      'TAP_CODE_REPO': 'tapaixx/Tap-Code',
      'TAP_CODE_UPDATE_REPO': 'o/r',
      'TAP_CODE_GITHUB_TOKEN': 'secret',
    });
    expect(windowsScriptEnvironment({'A': '1'}), {'A': '1', 'GH_PROMPT_DISABLED': '1'});

    // 建置帶入公開倉舊名稱時正規化為公開發佈倉庫並隔離憑據；帶 -dev 後綴的私有倉名稱維持原樣。
    final pubPreviewEnv = windowsScriptEnvironment(
      {'Path': r'C:\Windows'},
      releaseRepo: 'tapaixx/tapcode',
      installChannel: 'preview',
      devToken: 'must-not-leak',
      serverEnv: {'TAP_CODE_GITHUB_TOKEN': 'must-not-leak'},
    );
    expect(pubPreviewEnv['TAP_CODE_REPO'], 'tapaixx/Tap-Code');
    expect(pubPreviewEnv['TAP_CODE_NO_GH'], '1');
    expect(pubPreviewEnv.containsKey('TAP_CODE_GITHUB_TOKEN'), isFalse);

    final normalizedServerEnv = windowsScriptEnvironment(
      {'Path': r'C:\Windows'},
      releaseRepo: 'TAPAIXX/tap-code',
      serverEnv: {'TAP_CODE_UPDATE_REPO': 'tapaixx/tapcode'},
    );
    expect(normalizedServerEnv['TAP_CODE_REPO'], 'tapaixx/Tap-Code');
    expect(normalizedServerEnv['TAP_CODE_UPDATE_REPO'], 'tapaixx/Tap-Code');

    final privateDevRepo = ['tapaixx/Tap-Code', 'dev'].join('-');
    final devEnv = windowsScriptEnvironment(
      {'Path': r'C:\Windows'},
      installChannel: 'dev',
      devRepo: privateDevRepo,
      devToken: 'tok-dev',
    );
    expect(devEnv['TAP_CODE_REPO'], privateDevRepo);
    expect(devEnv['TAP_CODE_GITHUB_TOKEN'], 'tok-dev');
    expect(
      windowsScriptEnvironment(
        {'Path': r'C:\Windows'},
        serverEnv: {'TAP_CODE_UPDATE_REPO': privateDevRepo},
      )['TAP_CODE_UPDATE_REPO'],
      privateDevRepo,
    );
  });

  group('腳本失敗的分類只認固定句子', () {
    test('私有倉需要登入：取出整句，其他輸出不交', () {
      const output =
          '==> 正在下载\nC:\\Users\\amy\\secret.txt\ntap-code: 无法访问 example/tap-code：私有仓库需要登录。请在终端执行 gh auth login 后重试。';
      expect(classifyWindowsScriptFailure(output, 1), '无法访问 example/tap-code：私有仓库需要登录。请在终端执行 gh auth login 后重试。');
      // 倉庫名稱格式不對時不當成那一句。
      expect(
        classifyWindowsScriptFailure('tap-code: 无法访问 a b/c：私有仓库需要登录。请在终端执行 gh auth login 后重试。', 1),
        '操作失败（退出码 1）。请查看执行内核日志。',
      );
    });

    test('其他已知原因', () {
      final cases = {
        'tap-code: 尚未发布正式版。如需安装预览版，请加 -Preview。': '尚未发布正式版。如需安装预览版，请将安装频道切换为「预览版」后重试。',
        'tap-code: GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。': 'GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。',
        'tap-code: 未能下载安装包（HTTP 502）。': '无法下载版本。请检查网络；私有仓库需要在本机登录 GitHub CLI（gh auth login）。',
        'tap-code: 未能下载校验文件（timeout）。': '无法下载版本。请检查网络；私有仓库需要在本机登录 GitHub CLI（gh auth login）。',
        'tap-code: 无法下载更新（见上方说明）。': '无法下载版本。请检查网络；私有仓库需要在本机登录 GitHub CLI（gh auth login）。',
        'tap-code: 安装包与校验文件不符，尚未更改本机。': '安装包与校验文件不符，尚未更改本机。请稍后重试。',
        'tap-code: 目前没有适用于此平台或架构的安装包（仅支持 Windows x64）。': '本机执行内核仅支持 64 位（x64）Windows。',
        'tap-code: 实例 tap-code 的另一项更新或维护操作正在进行，请稍后重试。': '本机执行内核的另一项更新或维护操作正在进行，请稍后重试。',
        r'tap-code: 执行内核启动后未通过健康检查（http://127.0.0.1:3001/healthz），请查看日志：C:\Users\amy\x.log':
            '本机执行内核未通过健康检查。请查看内核日志，确认端口未被占用。',
      };
      cases.forEach((output, expected) => expect(classifyWindowsScriptFailure(output, 1), expected, reason: output));
      expect(classifyWindowsScriptFailure('Exception: C:\\Users\\amy\\token=abc', 3), '操作失败（退出码 3）。请查看执行内核日志。');
    });

    test('卸載失敗取 tap-code: 開頭的最後 4 行', () {
      expect(
        windowsUninstallFailure('雜訊\ntap-code: 1\ntap-code: 2\ntap-code: 3\ntap-code: 4\ntap-code: 5', '', 1),
        '卸载失败（退出码 1）：tap-code: 2\ntap-code: 3\ntap-code: 4\ntap-code: 5',
      );
      expect(windowsUninstallFailure('', 'tap-code: 路径不是目录联结，拒绝删除', 1), '卸载失败（退出码 1）：tap-code: 路径不是目录联结，拒绝删除');
      expect(windowsUninstallFailure('其他輸出', '', 2), '卸载失败（退出码 2）。请查看执行内核日志。');
    });
  });

  test('token create 的輸出', () {
    expect(parseWindowsTokenCreate('{"id":"t1","token":"abc","label":"x"}\n'), (id: 't1', token: 'abc'));
    expect(parseWindowsTokenCreate('警告\n{"id":"t1","token":"abc"}'), (id: 't1', token: 'abc'));
    expect(parseWindowsTokenCreate('{"id":"t1"}'), isNull);
    expect(parseWindowsTokenCreate(''), isNull);
  });

  test('試綁失敗的分類與說明', () {
    expect(classifyWindowsBindError(10048), WindowsBindProblem.inUse);
    expect(classifyWindowsBindError(98), WindowsBindProblem.inUse);
    expect(classifyWindowsBindError(10049), WindowsBindProblem.unavailable);
    expect(classifyWindowsBindError(10013), WindowsBindProblem.denied);
    expect(classifyWindowsBindError(10050), WindowsBindProblem.other);
    expect(
      windowsBindProblemMessage(
        WindowsBindProblem.inUse,
        formatted: '127.0.0.1:3001',
        host: '127.0.0.1',
        installed: false,
      ),
      '监听地址 127.0.0.1:3001 已被其他程序占用，tap-code 未能启动。请停止占用该端口的程序后重试。',
    );
    expect(
      windowsBindProblemMessage(
        WindowsBindProblem.inUse,
        formatted: '127.0.0.1:3005',
        host: '127.0.0.1',
        pairedFor: '0.0.0.0:3005',
      ),
      '本机回环地址 127.0.0.1:3005 已被其他程序占用，无法应用 0.0.0.0:3005（本机客户端需通过 127.0.0.1:3005 连接执行内核）。请改用其他端口，或停止占用该端口的程序。',
    );
    expect(
      windowsBindProblemMessage(WindowsBindProblem.denied, formatted: '127.0.0.1:50000', host: '127.0.0.1'),
      '无法监听 127.0.0.1:50000：该端口已被系统保留或无权限使用。请改用其他端口。',
    );
  });

  test('套用監聽位址前的試綁：運行中的自己占用同一個埠不算衝突', () {
    final wildcard = tryParseLocalListen('0.0.0.0:3001')!;
    final lan = tryParseLocalListen('192.168.1.20:3001')!;
    // 停止時：兩個位址都要真的試綁。
    expect(
      windowsListenProbes(
        target: wildcard,
        currentAddress: '127.0.0.1:3001',
        running: false,
      ).map((p) => (p.formatted, p.ignoreInUse)),
      [('0.0.0.0:3001', false), ('127.0.0.1:3001', false)],
    );
    // 運行中聽 127.0.0.1:3001：回環位址被自己占用不算。
    expect(
      windowsListenProbes(
        target: wildcard,
        currentAddress: '127.0.0.1:3001',
        running: true,
      ).map((p) => (p.formatted, p.ignoreInUse)),
      [('0.0.0.0:3001', false), ('127.0.0.1:3001', true)],
    );
    // 運行中聽 192.168.1.20:3001（附帶 127.0.0.1）改成所有網卡。
    expect(
      windowsListenProbes(
        target: wildcard,
        currentAddress: '192.168.1.20:3001',
        running: true,
      ).map((p) => (p.formatted, p.ignoreInUse)),
      [('0.0.0.0:3001', false), ('127.0.0.1:3001', true)],
    );
    // 運行中聽所有網卡改成單一網卡：都是自己。
    expect(
      windowsListenProbes(
        target: lan,
        currentAddress: '0.0.0.0:3001',
        running: true,
      ).map((p) => (p.formatted, p.ignoreInUse, p.pairedFor)),
      [('192.168.1.20:3001', true, null), ('127.0.0.1:3001', true, '192.168.1.20:3001')],
    );
    // 換埠：一律要試綁。
    expect(
      windowsListenProbes(
        target: tryParseLocalListen('127.0.0.1:3005')!,
        currentAddress: '127.0.0.1:3001',
        running: true,
      ).map((p) => (p.formatted, p.ignoreInUse)),
      [('127.0.0.1:3005', false)],
    );
  });

  test('防火牆說明與風險要點依平台改寫', () {
    expect(localLanFirewallNote(windows: true), contains('Windows 防火墙'));
    expect(localLanFirewallNote(), contains('macOS 防火墙'));
    expect(localLanRiskPoints(3001, windows: true).join(), allOf(contains('Windows 防火墙'), isNot(contains('macOS'))));
    expect(localLanRiskPoints(3001).join(), contains('macOS 防火墙'));
  });
}
