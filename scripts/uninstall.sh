#!/usr/bin/env bash
# 由 scripts/assemble-uninstall.sh 组装，可独立执行。
set -euo pipefail
# BEGIN MANAGED UNINSTALL ENGINE
# 公開入口與離線部署工具內嵌同一段；不依賴已安裝的 tap-code。
managed_instances() {
  python3 -I - "$@" <<'PY'
import argparse
import contextlib
import errno
import fcntl
import functools
import grp
import hashlib
import json
import os
from pathlib import Path
import plistlib
import pwd
import re
import shlex
import shutil
import socket
import sqlite3
import stat
import struct
import subprocess
import sys
import tempfile
import time


class Rejected(Exception):
    pass


class ScopeError(Rejected):
    pass


def require(ok, message):
    if not ok:
        raise Rejected(message)


def present(path):
    return os.path.lexists(path)


def absolute(path):
    p = Path(path)
    require(p.is_absolute() and str(p) == os.path.normpath(str(p)) and
            not any(ord(c) < 32 for c in str(p)), f'不是有效的绝对路径：{p}')
    return p


def overlaps(a, b):
    return a == b or a in b.parents or b in a.parents


@functools.lru_cache(maxsize=None)
def private_group(uid, gid):
    try:
        owner, group = pwd.getpwuid(uid), grp.getgrgid(gid)
        return (uid != 0 and group.gr_name == owner.pw_name and owner.pw_gid == gid
                and all(name == owner.pw_name for name in group.gr_mem)
                and all(user.pw_uid == uid for user in pwd.getpwall() if user.pw_gid == gid))
    except KeyError:
        return False


def writable_by_others(info):
    return bool(info.st_mode & 0o002 or (info.st_mode & 0o020 and not private_group(info.st_uid, info.st_gid)))


def checked(path, kind=None):
    # 即使最後一層不存在，也不能沿著意外的父層連結建立檔案。
    require(path.resolve() == path, f'不接受符号链接路径：{path}')
    if not present(path):
        return None
    info = path.lstat()
    require(info.st_uid == os.geteuid() and not stat.S_ISLNK(info.st_mode)
            and not writable_by_others(info), f'路径所有者或权限不符合：{path}')
    if kind is not None:
        require(kind(info.st_mode), f'路径类型不符合：{path}')
    return info


def read_text(path):
    require(checked(path, stat.S_ISREG), f'缺少受管文件：{path}')
    with path.open(encoding='utf-8') as handle:
        text = handle.read(2 * 1024 * 1024 + 1)
    require(len(text) <= 2 * 1024 * 1024, f'文件过大：{path}')
    return text


def config(path):
    try:
        value = json.loads(read_text(path))
    except (ValueError, UnicodeError):
        raise Rejected(f'受管文件格式有误：{path}') from None
    require(isinstance(value, dict), f'受管文件格式有误：{path}')
    return value


def service_args(path):
    lines = [v.split('=', 1)[1] for v in read_text(path).splitlines() if v.startswith('ExecStart=')]
    require(len(lines) == 1, f'无法确认服务命令：{path}')
    try:
        return shlex.split(lines[0].replace('%%', '%'))
    except ValueError:
        raise Rejected(f'无法确认服务命令：{path}') from None


def effective_argv(value, expected):
    # systemctl show 的 ExecStart 是結構體陣列；拒絕多個命令，核對有效執行檔及所有參數。
    match = re.fullmatch(r'\{ path=(.*?) ; argv\[\]=(.*?) ;(?: [^{}]*)?\s*\}', value)
    if not match or match[1] != expected[0]:
        return False
    # 只採信能還原出同一組參數的顯示，拒絕無法區分參數邊界的路徑。
    try:
        return shlex.split(match[2]) == expected
    except ValueError:
        return False


def env_data(path, default):
    if not present(path):
        return default
    result = default
    for line in read_text(path).splitlines():
        if line.strip().startswith(('#', ';')) or '=' not in line:
            continue
        key, value = line.split('=', 1)
        if key.strip() == 'TAP_CODE_DATA_DIR':
            # 只接受部署工具寫出的字面絕對路徑，避免解讀 systemd 的續行或展開。
            require(value.strip() == value and not any(c in value for c in "\\\"'$"),
                    f'无法安全读取数据目录设置：{path}')
            result = absolute(value)
    return result


TEMPORARY_RECEIPT = re.compile(r'state\.new|\.failed-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}')


def ls(path):
    return sorted(path.iterdir()) if checked(path, stat.S_ISDIR) else []


def select_link(path, predicate):
    if not present(path):
        return None
    require(path.parent.resolve() == path.parent and path.is_symlink()
            and path.lstat().st_uid == os.geteuid(), f'不符合预期的链接：{path}')
    target = path.parent / os.readlink(path)
    target = Path(os.path.normpath(target))
    require(predicate(target), f'链接不指向本实例：{path}')
    return target


def wait_until(check, seconds=10):
    # 服務管理的狀態有時要過一下才跟上（launchctl bootout 之後、systemctl start 之後）：輪詢到成立或逾時。
    deadline = time.monotonic() + float(os.environ.get('TAP_CODE_TEST_SERVICE_WAIT', seconds))
    while True:
        if check():
            return True
        if time.monotonic() >= deadline:
            return False
        time.sleep(0.25)


def identities(items):
    result = []
    for p in items:
        if present(p):
            s = p.lstat()
            result.append((str(p), s.st_dev, s.st_ino, s.st_mtime_ns, s.st_mode,
                           os.readlink(p) if p.is_symlink() else None))
        else:
            result.append((str(p), None))
    return result


class Instance:
    def __init__(self, name, system, testing, internal=False):
        self.name = name
        self.system = system
        self.os = subprocess.check_output(['uname', '-s'], text=True).strip()
        self.uid = os.geteuid()
        self.prefix = absolute(testing) if testing else None
        require(self.os in ('Linux', 'Darwin'), '当前系统不支持卸载。')
        if self.os == 'Darwin' and system:
            raise ScopeError('Mac 本机部署不支持 --system。')
        # 測試覆寫只適用於所有路徑皆被限制在暫存根、且服務命令不會接觸真實服務的情況。
        if not self.prefix:
            if (self.uid == 0) != system:
                raise ScopeError('系统级操作需要 root 并明确指定 --system；普通用户不能指定 --system。')
        home_value = os.environ.get('HOME')
        if not home_value and system:
            home_value = pwd.getpwuid(self.uid).pw_dir
        require(home_value, '未设置 HOME，无法定位当前用户的部署。')
        home = absolute(home_value)
        state = absolute(os.environ.get('XDG_STATE_HOME') or str(home/'.local/state'))
        cfg = absolute(os.environ.get('XDG_CONFIG_HOME') or str(home/'.config'))
        datahome = absolute(os.environ.get('XDG_DATA_HOME') or str(home/'.local/share'))
        self.home = home
        if self.prefix:
            p = self.prefix
            checked(p, stat.S_ISDIR)
            self.app, self.default_data, self.conf = p/name, p/'data', p/'conf'
            self.state = p/'state'
            self.unit = p/'systemd'/f'{name}.service'
            if self.os == 'Darwin':
                self.unit = p/'LaunchAgents'/f'com.tap-code.{name}.plist'
            self.link, self.lock = p/'bin'/name, p/f'{name}-deploy.lock'
            suffix = '-system' if system else ''
            self.mgr, self.mstate = p/f'manager-lib{suffix}'/f'{name}-manager', p/f'manager-state{suffix}'/f'{name}-manager'
            self.legacy = p/'manager-lib'/f'{name}-frontend'
        elif system:
            lib = Path('/usr/local/lib')
            self.app, self.default_data, self.conf = lib/name, Path('/var/lib')/name, Path('/etc')/name
            self.state = Path('/var/lib')
            self.unit = Path('/etc/systemd/system')/f'{name}.service'
            self.link, self.lock = Path('/usr/local/bin')/name, Path('/run/lock')/f'{name}-deploy.lock'
            self.mgr, self.mstate = lib/f'{name}-manager', self.state/f'{name}-manager'
            self.legacy = lib/f'{name}-frontend'
        else:
            self.app, self.conf, self.state = datahome/name, cfg/name, state
            self.default_data, self.link = self.app/'data', home/'.local/bin'/name
            self.unit = cfg/'systemd/user'/f'{name}.service'
            if self.os == 'Darwin':
                self.unit = home/'Library/LaunchAgents'/f'com.tap-code.{name}.plist'
                lock_root = absolute(os.environ.get('TMPDIR') or '/tmp').resolve()
            else:
                lock_root = absolute(os.environ.get('XDG_RUNTIME_DIR') or '/tmp')
            self.lock = lock_root/f'{name}-{self.uid}-deploy.lock'
            self.mgr, self.mstate = home/'.local/lib'/f'{name}-manager', state/f'{name}-manager'
            self.legacy = home/'.local/lib'/f'{name}-frontend'
        self.munit = (self.prefix/'systemd-system' if self.prefix and system else self.unit.parent)/f'{name}-manager.service'
        self.receipt = self.state/f'{name}-retained'/'data.json'
        self.job = f'gui/{self.uid}/com.tap-code.{name}'
        self.env = self.conf/'server.env'
        self.current, self.releases, self.pending, self.web_client = [
            self.app/p for p in ('current','releases','pending','web-client')
        ]
        self.operations = self.app/'service-operations'
        self.data = env_data(self.env, self.default_data)
        if not present(self.env) and present(self.receipt):
            self.data = self.saved_identity()
        require(not self.prefix or self.prefix in self.data.parents,
                f'测试数据目录超出隔离范围：{self.data}')
        self.internal = internal

    def reserved_conflict(self):
        # 保留結尾的名稱可能就是舊服務管理器的單元、程式與狀態目錄。有任何部署痕跡時，單元必須確實是
        # 這支工具為同名執行內核寫出的，否則不碰。
        if not self.name.endswith(('-manager','-retained','-frontend')):
            return False
        if not any(present(p) for p in (self.unit,self.current,self.releases,self.pending,self.web_client,self.env,self.link)):
            return False
        if not present(self.unit) or self.unit.is_symlink() or not self.unit.is_file():
            return True
        try:
            text = self.unit.read_text(encoding='utf-8', errors='replace')
        except OSError:
            return True
        if self.os == 'Darwin':
            return f'Managed by tap-code ({self.name});' not in text or f'<string>{self.link}</string>' not in text
        lines = text.splitlines()
        return not (lines and lines[0].startswith(f'# Managed by tap-code ({self.name})') and any(
            l.startswith((f'ExecStart="{self.current}/tap-code-server" ', f'ExecStart={self.current}/tap-code-server '))
            for l in lines))

    def ctl(self, args):
        # 測試前綴預設只記錄操作。需要測服務身分時可給隔離的假執行檔。
        if self.prefix:
            fake = os.environ.get('TAP_CODE_TEST_SERVICE_COMMAND')
            if not fake:
                with (self.prefix/'systemctl.log').open('a') as out:
                    print(('launchctl' if self.os == 'Darwin' else 'systemctl'), *args, file=out)
                return subprocess.CompletedProcess(args, 3 if args[0] in ('is-active','is-enabled','print') else 0, '', '')
            require(self.prefix in absolute(fake).resolve().parents, '测试服务工具必须位于隔离目录内。')
            cmd = [fake]
        elif self.os == 'Darwin':
            cmd = ['launchctl']
        else:
            cmd = ['systemctl'] + ([] if self.system else ['--user'])
        return subprocess.run(cmd+args, capture_output=True, text=True)

    def run_ctl(self, args):
        require(self.ctl(args).returncode == 0, f'服务操作失败：{args[0]} {args[-1]}')

    def stop_member_slice(self, data):
        # 成員會話的記憶體上限：執行內核把成員的保管程序放進自己的 slice（server/src/teams/member_limits.rs 的
        # slice_name：資料目錄 realpath 的 sha256 前 8 碼）。保管程序停掉後 scope 自行收掉，這裡收掉這個實例
        # 空下來的 slice；同機其他實例的不碰。slice 不存在時不呼叫 systemctl。
        if self.os != 'Linux':
            return
        digest = hashlib.sha256(os.path.realpath(str(data)).encode()).hexdigest()[:8]
        name = f'tapcode-members-{digest}.slice'
        root = Path('/sys/fs/cgroup')
        if not self.system:
            root = root/f'user.slice/user-{self.uid}.slice/user@{self.uid}.service'
        if (root/'tapcode.slice'/'tapcode-members.slice'/name).is_dir():
            self.ctl(['stop', name])

    def verify_systemd(self, unit, args, working=None, environment=None):
        if self.prefix and not os.environ.get('TAP_CODE_TEST_SERVICE_COMMAND'):
            return
        q = self.ctl(['show', '-p', 'FragmentPath', '-p', 'ExecStart', '-p', 'WorkingDirectory', '-p', 'EnvironmentFiles', '-p', 'User', unit.name])
        fields = dict(s.split('=',1) for s in q.stdout.splitlines() if '=' in s)
        require(q.returncode == 0 and fields.get('FragmentPath') == str(unit)
                and effective_argv(fields.get('ExecStart',''), args)
                and (working is None or fields.get('WorkingDirectory') == str(working))
                and fields.get('EnvironmentFiles','') == (f'{environment} (ignore_errors=no)' if environment else '')
                and fields.get('User','') in ('',str(self.uid),pwd.getpwuid(self.uid).pw_name),
                f'运行中的服务定义与受管单元不符：{unit}')

    def manager(self):
        if self.os != 'Linux' or not any(present(p) for p in (self.munit,self.mgr,self.mstate)):
            return []
        if not present(self.munit) and not self.prefix:
            # 單元檔被取走後，systemd 仍可能留著正在執行的服務。
            self.inactive(self.munit)
            self.not_enabled(self.munit)
        exe = self.mgr/'current/tap-code-manager'
        cfg = self.mstate/'manager.json'
        args = [str(exe), '--config', str(cfg)]
        # 同時接受刪除中斷後只剩單元或設定的狀態；沒有任何身分證據則不靠名稱猜測。
        if not present(self.munit) and not present(cfg):
            require(not ls(self.mgr) and not ls(self.mstate), '无法确认旧服务管理器的实例身份。')
            return [p for p in (self.mgr,self.mstate) if present(p)]
        if present(self.munit):
            require(service_args(self.munit) == args, f'旧服务管理器的单元身份不符：{self.munit}')
            self.verify_systemd(self.munit, args)
        if present(cfg):
            saved = config(cfg)
            require(saved.get('name') == self.name and saved.get('system') is self.system
                    and saved.get('stateDir') == str(self.mstate)
                    and saved.get('assetsDir') == str(self.mgr/'current/manage')
                    and saved.get('installer') == str(self.mgr/'current/install-backend.sh')
                    and saved.get('coreDir') == str(self.app),
                    f'旧服务管理器的配置身份不符：{cfg}')
        for task in (self.mstate/'task.json', self.mstate/'task.new'):
            if present(task):
                job = config(task).get('job')
                if isinstance(job, dict) and job.get('state') == 'running' and not self.prefix:
                    self.inactive(self.munit)
                    self.not_enabled(self.munit)
                    pid = self.ctl(['show','-p','MainPID','--value',self.munit.name])
                    require(pid.returncode == 0 and pid.stdout.strip() == '0', '旧服务管理器仍有未完成的维护工作。')
                else:
                    require(job is None or (isinstance(job, dict) and job.get('state') in ('succeeded','failed','done','success')),
                            '旧服务管理器有未完成的维护工作，请稍后重试。')
        for p in (self.mgr, self.mstate):
            require(not any(overlaps(p, q) for q in (self.app, self.data, self.conf, self.legacy, self.receipt.parent)),
                    f'旧服务管理器路径与必须保留的文件重叠：{p}')
        releases = []
        statefiles = []
        for path in ls(self.mgr):
            if path.name == 'current' or re.fullmatch(r'\.next\.\d+', path.name):
                select_link(path, lambda target: target.parent == self.mgr and re.fullmatch(r'release\.[A-Za-z0-9]+', target.name))
                releases.append(path)
            else:
                require(re.fullmatch(r'release\.[A-Za-z0-9]+',path.name), f'旧服务管理器有未知文件：{path}')
                for asset in ls(path):
                    if asset.name == 'manage':
                        for web in ls(asset):
                            require(web.name in ('index.html','manager.css','manager.js'), f'旧服务管理器有未知文件：{web}')
                            checked(web, stat.S_ISREG)
                    else:
                        require(asset.name in ('tap-code-manager','install-backend.sh'), f'旧服务管理器有未知文件：{asset}')
                        checked(asset, stat.S_ISREG)
                safe_tree(path)
                releases.append(path)
        for path in ls(self.mstate):
            require(path.name in ('manager.json','token','task.json','task.new','listening.json')
                    or re.fullmatch(r'\.listening-[A-Za-z0-9]+', path.name), f'旧服务管理器有未知文件：{path}')
            checked(path, stat.S_ISREG)
            statefiles.append(path)
        # 留到最後才刪身分證據，讓停用後中斷可以重驗並繼續清理。
        return releases + [p for p in statefiles if p != cfg] + [self.munit, cfg]

    def stop_manager(self):
        if not present(self.munit):
            return
        self.run_ctl(['disable','--now',self.munit.name])
        self.inactive(self.munit)
        self.not_enabled(self.munit)

    def is_inactive(self, unit):
        q = self.ctl(['is-active',unit.name])
        return q.returncode in (3,4) and (q.stdout.strip() in ('inactive','failed','unknown')
                                         or (self.prefix is not None and not q.stdout.strip()))

    def inactive(self, unit):
        require(self.is_inactive(unit), f'无法确认服务已停止：{unit}')

    def not_enabled(self, unit):
        q = self.ctl(['is-enabled',unit.name])
        require(q.stdout.strip() in ('disabled','not-found','static')
                or (self.prefix and not q.stdout.strip() and q.returncode != 0),
                f'无法确认服务已停用：{unit}')

    def core(self, cleanup=True):
        checked(self.app,stat.S_ISDIR)
        checked(self.conf,stat.S_ISDIR)
        checked(self.data,stat.S_ISDIR)
        if present(self.conf/'service-app'):
            require(not cleanup and self.os == 'Darwin', '此部署仍由旧应用托管，请先运行 migrate-launch-agent。')
            require(present(self.current/'tap-code-server'), '找不到旧版应用托管的执行内核。')
            return [self.conf/'service-app']
        if not present(self.unit):
            if not cleanup:
                checked(self.unit.parent,stat.S_ISDIR)
                select_link(self.link,lambda p:p == self.current/'tap-code')
                require(not any(overlaps(self.data,p) for p in (self.conf,self.releases,self.current,self.pending,
                                                               self.web_client,self.mgr,self.mstate,self.legacy,self.receipt.parent)),
                        f'数据目录与部署文件重叠：{self.data}')
            # 發佈後、寫入服務單元前中斷：只在有本工具的安裝標記且 current 可辨認時續作。
            if not cleanup and present(self.conf/'.install-pending') and present(self.current):
                checked(self.conf/'.install-pending', stat.S_ISREG)
                self.complete_current()
                return [self.current]
            if not cleanup and present(self.conf/'.install-pending') and not present(self.current):
                checked(self.conf/'.install-pending', stat.S_ISREG)
                return []
            require(not any(present(p) for p in (self.current, self.releases, self.pending, self.web_client))
                    and (not cleanup or not present(self.env)),
                    f'有部署文件但缺少可辨认的服务单元：{self.unit}')
            return []
        require(checked(self.unit, stat.S_ISREG), f'找不到服务单元：{self.unit}')
        if self.os == 'Darwin':
            try:
                p = plistlib.loads(read_text(self.unit).encode())
            except (ValueError, TypeError, plistlib.InvalidFileException):
                raise Rejected(f'无法辨认 LaunchAgent：{self.unit}') from None
            require(isinstance(p, dict) and p.get('Label') == self.job.split('/')[-1]
                    and p.get('ProgramArguments') == ['/bin/bash', str(self.link), '--name', self.name, 'run']
                    and p.get('WorkingDirectory') == str(self.data), f'LaunchAgent 身份不符：{self.unit}')
        else:
            lines = read_text(self.unit).splitlines()
            args = service_args(self.unit)
            require(args[:4] == [str(self.current/'tap-code-server'), '--data-dir', str(self.data), 'serve']
                    and [l for l in lines if l.startswith('EnvironmentFile=')] == [f'EnvironmentFile={self.env}']
                    and f'WorkingDirectory={self.data}' in lines, f'执行内核单元身份不符：{self.unit}')
            self.verify_systemd(self.unit, args, self.data, self.env)
        select_link(self.current, lambda p: p.parent == self.releases and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*',p.name))
        if not cleanup:
            self.complete_current()
            return [self.unit]
        if present(self.current) and self.current.exists():
            self.complete_current()
        selected = [self.current]
        if present(self.link):
            if self.link.is_symlink() and os.path.normpath(self.link.parent/os.readlink(self.link)) == str(self.current/'tap-code'):
                select_link(self.link, lambda p: p == self.current/'tap-code')
                selected.append(self.link)
            else:
                print(f'将保留：不指向本实例的命令 {self.link}')
        blockers = []
        for base in (self.releases,self.pending):
            for release in ls(base):
                try:
                    temporary = release.name.startswith('.') and re.fullmatch(r'\.[A-Za-z0-9][A-Za-z0-9._-]*', release.name)
                    if temporary and base == self.pending and release.name.endswith('.tar.gz'):
                        checked(release, stat.S_ISREG)
                    else:
                        checked(release, stat.S_ISDIR)
                        # pending/ 另有後端下載的網頁版（web-<版本>）與本機建置留下的網頁版（local-web-<提交>）。
                        valid_meta = checked(release/'release.json', stat.S_ISREG) or (
                            base == self.pending and release.name.startswith(('web-', 'local-web-'))
                            and checked(release/'web-release.json', stat.S_ISREG)
                        )
                        require(temporary or valid_meta, f'无法辨认发布版本：{release}')
                        safe_tree(release)
                except Rejected as exc:
                    blockers.append(str(exc))
            # 不存在的目錄不列入計畫（例如從未下載過更新的 pending）。
            if present(base):
                selected.append(base)
        if present(self.web_client):
            try:
                checked(self.web_client, stat.S_ISDIR)
                web_releases = self.web_client/'releases'
                web_pending = self.web_client/'pending'
                for entry in ls(self.web_client):
                    if entry.name in ('current', '.current.next') or re.fullmatch(r'\.current-[0-9a-f-]+', entry.name):
                        select_link(entry, lambda p: p.parent == web_releases and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._+-]*', p.name))
                    elif entry.name in ('installed.json', 'current.txt') or re.fullmatch(r'\.(?:installed\.json|current\.txt|tmp)[A-Za-z0-9._-]*', entry.name):
                        checked(entry, stat.S_ISREG)
                    elif entry.name == 'releases':
                        checked(web_releases, stat.S_ISDIR)
                        for wrel in ls(web_releases):
                            wtemp = wrel.name.startswith('.') and re.fullmatch(r'\.[A-Za-z0-9][A-Za-z0-9._+-]*', wrel.name)
                            checked(wrel, stat.S_ISDIR)
                            require(wtemp or checked(wrel/'web-release.json', stat.S_ISREG), f'无法辨认网页客户端版本：{wrel}')
                            safe_tree(wrel)
                    elif entry.name == 'pending':
                        checked(web_pending, stat.S_ISDIR)
                        for wp in ls(web_pending):
                            wptemp = wp.name.startswith('.') and re.fullmatch(r'\.[A-Za-z0-9][A-Za-z0-9._+-]*', wp.name)
                            if wptemp and wp.name.endswith('.tar.gz'):
                                checked(wp, stat.S_ISREG)
                            else:
                                checked(wp, stat.S_ISDIR)
                                require(wptemp or (wp.name.startswith('web-') and checked(wp/'web-release.json', stat.S_ISREG)),
                                        f'无法辨认待应用的网页客户端：{wp}')
                                safe_tree(wp)
                    else:
                        raise Rejected(f'网页客户端目录中有未知文件：{entry}')
                selected.append(self.web_client)
            except Rejected as exc:
                blockers.append(str(exc))
        for path in ls(self.conf):
            try:
                require(path.name in ('server.env','legacy-app','.manager-migration-pending','.install-pending'), f'部署设置中有未知文件：{path}')
                checked(path, stat.S_ISREG)
                selected.append(path)
            except Rejected as exc:
                blockers.append(str(exc))
        require(not blockers, '\n'.join(blockers))
        require(not any(overlaps(p,self.data) for p in selected), f'数据目录与部署文件重叠：{self.data}')
        seen_data_meta = set()
        for meta_name in (
            'update-channel',
            'web-update-channel',
            'web-update-dev.json',
            'web-update-download.json',
            'web-update-check.json',
        ):
            meta_path = self.data/meta_name
            if present(meta_path):
                checked(meta_path, stat.S_ISREG)
                selected.append(meta_path)
                seen_data_meta.add(meta_path)
        if present(self.data):
            for meta_path in sorted(self.data.glob('web-update-check-*.json')):
                if meta_path not in seen_data_meta and re.fullmatch(r'web-update-check-[A-Za-z0-9._-]+\.json', meta_path.name):
                    checked(meta_path, stat.S_ISREG)
                    selected.append(meta_path)
                    seen_data_meta.add(meta_path)
        return selected+[self.unit]

    def operation_receipts(self, temporaries=None):
        # temporaries：收集維護工作與 Core 寫到一半的暫存（不列入身分比對）。
        if not present(self.operations):
            return []
        def private_directory(path):
            info = checked(path,stat.S_ISDIR)
            require(info and stat.S_IMODE(info.st_mode) == 0o700, f'维护收据目录权限不符合：{path}')

        private_directory(self.operations)
        allowed = {'request','binding','admitted','state','abort','release','unit','live.lock','worker'}
        blockers = []
        paths = [self.operations]
        for operation in ls(self.operations):
            try:
                require(re.fullmatch(r'[a-f0-9]{64}',operation.name), f'无法辨认维护操作目录：{operation}')
                private_directory(operation)
                paths.append(operation)
                for path in ls(operation):
                    try:
                        if TEMPORARY_RECEIPT.fullmatch(path.name):
                            # 外部工作寫 state.new、Core 寫 .failed-<uuid> 後才改名；中途被終止會留下，
                            # Core 運行中也可能短暫出現。照精確名稱接受，停機後清除。
                            if checked(path,stat.S_ISREG) and temporaries is not None:
                                temporaries.append(path)
                            continue
                        require(path.name in allowed, f'维护收据中有未知文件：{path}')
                        checked(path,stat.S_ISREG)
                        paths.append(path)
                    except Rejected as exc:
                        blockers.append(str(exc))
            except Rejected as exc:
                blockers.append(str(exc))
        require(not blockers, '\n'.join(blockers))
        safe_tree(self.operations,purge=True)
        return paths

    def complete_current(self):
        release = select_link(self.current, lambda p: p.parent == self.releases and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*',p.name))
        require(release and checked(release/'release.json',stat.S_ISREG) and all(
            checked(release/name,stat.S_ISREG) and (release/name).stat().st_mode & 0o111
            for name in ('tap-code-server','tap-code')), f'找不到完整的执行内核部署：{self.current}')

    def recording(self):
        # 測試前綴沒有給假服務工具時只記錄操作，查不到真正的狀態。
        return self.prefix is not None and not os.environ.get('TAP_CODE_TEST_SERVICE_COMMAND')

    def job_gone(self):
        q = self.ctl(['print',self.job])
        return q.returncode != 0 and ('Could not find service' in q.stderr
                                      or (self.prefix is not None and q.returncode in (3,113)))

    def job_running(self):
        q = self.ctl(['print',self.job])
        return q.returncode == 0 and re.search(r'^\s*state = running\s*$', q.stdout, re.M) is not None

    def stop_core(self):
        if self.os == 'Darwin':
            if self.ctl(['print',self.job]).returncode == 0:
                self.run_ctl(['bootout',self.job])
            # bootout 回來時 launchd 可能還在收工作（實測約 0.5 秒後才查不到）：等它消失，最多 10 秒。
            require(wait_until(self.job_gone), '无法确认 LaunchAgent 已卸载。')
        else:
            self.run_ctl(['disable','--now',self.unit.name])
            require(wait_until(lambda: self.is_inactive(self.unit)), f'无法确认服务已停止：{self.unit}')
            self.not_enabled(self.unit)

    def core_state(self):
        if self.os == 'Darwin':
            return (self.ctl(['print',self.job]).returncode == 0, False)
        # 不讀取環境內容；暫存啟用與持久啟用分開還原。
        active = self.ctl(['is-active',self.unit.name])
        enabled = self.ctl(['is-enabled',self.unit.name]).stdout.strip()
        require(active.returncode in (0,3,4), f'无法确认服务当前状态：{self.unit}')
        return (active.returncode == 0, enabled)

    def restore_core(self, state):
        active, enabled = state
        try:
            if self.os == 'Darwin':
                if active:
                    # 先等剛卸下的工作消失再載入；載入後確認真的在運行，不憑 print 的結束碼宣稱已恢復。
                    wait_until(self.job_gone)
                    if self.ctl(['print',self.job]).returncode != 0:
                        self.run_ctl(['bootstrap',f'gui/{self.uid}',str(self.unit)])
                    require(self.recording() or wait_until(self.job_running), '服务未恢复运行。')
            else:
                if enabled in ('enabled','enabled-runtime'):
                    self.run_ctl(['enable'] + (['--runtime'] if enabled == 'enabled-runtime' else []) + [self.unit.name])
                if active:
                    self.run_ctl(['start',self.unit.name])
                    require(self.recording() or wait_until(lambda: self.ctl(['is-active',self.unit.name]).returncode == 0),
                            '服务未恢复运行。')
            print('tap-code: 卸载未完成；已恢复原服务的启用和运行状态。',file=sys.stderr)
        except Rejected:
            print(f'tap-code: 卸载未完成；未能自动恢复服务，请通过 SSH 检查：{self.unit}',file=sys.stderr)

    def saved_identity(self):
        if not present(self.receipt):
            return None
        parent = checked(self.receipt.parent, stat.S_ISDIR)
        mode = checked(self.receipt, stat.S_ISREG).st_mode
        require(not parent.st_mode & 0o077 and stat.S_IMODE(mode) == 0o600,
                f'数据定位记录权限不符合：{self.receipt}')
        value = config(self.receipt)
        require(value.get('name') == self.name and value.get('system') is self.system,
                f'数据定位记录的实例不符：{self.receipt}')
        data = absolute(value.get('data',''))
        require(not self.prefix or self.prefix in data.parents, '数据定位记录超出测试范围。')
        current = checked(data, stat.S_ISDIR)
        # purge 已完成但腳本中斷時，保留相同定位證據，允許確認後清除收據。
        if current:
            require([current.st_dev,current.st_ino] == value.get('identity'), f'数据目录已被替换：{data}')
        return data

    def save_receipt(self, data):
        s = checked(data, stat.S_ISDIR)
        if not s:
            return
        self.receipt.parent.mkdir(mode=0o700,parents=True,exist_ok=True)
        parent = checked(self.receipt.parent, stat.S_ISDIR)
        require(not parent.st_mode & 0o077, f'记录目录权限不符合：{self.receipt.parent}')
        fd, staged = tempfile.mkstemp(prefix='.data-',dir=self.receipt.parent)
        try:
            with os.fdopen(fd,'w') as stream:
                json.dump({'name':self.name,'system':self.system,'data':str(data),'identity':[s.st_dev,s.st_ino]},stream)
                stream.flush()
                os.fsync(stream.fileno())
            os.replace(staged,self.receipt)
        finally:
            Path(staged).unlink(missing_ok=True)


def safe_tree(path, purge=False):
    root = checked(path, stat.S_ISDIR)
    if not root:
        return
    require(shutil.rmtree.avoids_symlink_attacks, '本机无法安全递归删除文件。')
    if os.path.ismount(path):
        raise Rejected(f'目录是挂载点：{path}')
    if Path('/proc/self/mountinfo').is_file():
        with open('/proc/self/mountinfo', encoding='utf-8') as mounts:
            for line in mounts:
                token = line.split()[4]
                point = Path(re.sub(r'\\([0-7]{3})',lambda m:chr(int(m[1],8)),token))
                require(point != path and path not in point.parents, f'目录包含挂载点：{point}')
    def fail(e):
        raise e
    for folder, dirs, files in os.walk(path, followlinks=False, onerror=fail):
        for name in dirs+files:
            item = Path(folder)/name
            entry = item.lstat()
            require(entry.st_dev == root.st_dev and entry.st_uid == os.geteuid(), f'目录包含其他所有者或文件系统：{item}')
            if stat.S_ISLNK(entry.st_mode):
                if purge:
                    target = item.resolve()
                    require(target == path or path in target.parents, f'数据包含指向外部的符号链接：{item}')
            elif stat.S_ISDIR(entry.st_mode):
                require(not os.path.ismount(item) and not writable_by_others(entry),
                        f'目录包含挂载点或可由其他用户写入的路径：{item}')


def checkpoint(db):
    # 只在確認服務與保管程序都已停止後呼叫；失敗時回傳原因，由呼叫端拒絕刪除。
    try:
        with contextlib.closing(sqlite3.connect(db.as_uri()+'?mode=rw',uri=True,timeout=2)) as conn:
            busy, _, _ = conn.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()
            return '数据库正被其他程序使用' if busy else ''
    except sqlite3.Error as exc:
        return str(exc)


def purge_check(instance, data, after_stop=False):
    require(data not in (instance.home, instance.home.parent, instance.default_data.parent)
            and len(data.parts) >= 3 and Path('/tmp') != data and Path('/var/tmp') != data,
            f'数据目录不是实例专用路径：{data}')
    protected = [instance.home, instance.conf, instance.mgr, instance.mstate, instance.receipt.parent, instance.legacy]
    require(instance.home not in data.parents or data == instance.default_data or
            (data.parts[len(instance.home.parts)] not in ('.ssh','.config','.claude','.codex','.gemini','Library')),
            f'数据目录在受保护的位置：{data}')
    require(not any(data == p or data in p.parents for p in protected), f'数据目录与保留位置重叠：{data}')
    if present(data):
        safe_tree(data, purge=True)
        db = data/'tap-code.sqlite3'
        require(checked(db, stat.S_ISREG), f'未找到可验证的执行内核数据库：{db}')
        walpath = db.with_name(db.name+'-wal')
        wal = checked(walpath,stat.S_ISREG)
        if wal and wal.st_size > 32:
            # immutable 避免列計畫時 SQLite 建立共享記憶體；有 WAL 就等停機後再核對，不讀過期專案清單。
            if not after_stop:
                return
            # 執行內核與保管程序都已退出：自己把 WAL 寫回主資料庫（舊版執行內核停止時不寫回），再核對專案。
            reason = checkpoint(db)
            wal = checked(walpath,stat.S_ISREG)
            require(not (wal and wal.st_size > 32),
                    f'数据库仍有待保存的记录，未能写回主数据库（{reason or "仍有其他连接"}）；未删除数据。')
        try:
            with contextlib.closing(sqlite3.connect(db.as_uri()+'?mode=ro&immutable=1',uri=True,timeout=2)) as conn:
                for (project,) in conn.execute('SELECT path FROM projects'):
                    if Path(project).is_absolute():
                        require(not overlaps(data, Path(project).resolve()), f'数据目录与项目重叠：{project}')
        except sqlite3.Error:
            raise Rejected(f'无法核对执行内核数据库与项目目录：{db}') from None


def session_count(instance, data):
    if instance.prefix and not os.environ.get('TAP_CODE_TEST_SERVICE_COMMAND'):
        return None
    db = data/'tap-code.sqlite3'
    try:
        if not instance.core_state()[0]:
            return None
        if not checked(db,stat.S_ISREG):
            return None
        # WAL/SHM 已存在時唯讀查目前資料；缺 SHM 就不能開有待保存的 WAL，避免預演建立檔案。
        wal = checked(db.with_name(db.name+'-wal'),stat.S_ISREG)
        shm = checked(db.with_name(db.name+'-shm'),stat.S_ISREG)
        if wal and wal.st_size > 32 and not shm:
            return None
        mode = '?mode=ro' if wal and shm else '?mode=ro&immutable=1'
        with contextlib.closing(sqlite3.connect(db.as_uri()+mode,uri=True,timeout=1)) as conn:
            return conn.execute("SELECT COUNT(*) FROM sessions WHERE json_extract(data,'$.status')='running'").fetchone()[0]
    except (sqlite3.Error,Rejected,OSError):
        return None
def exclusive_data(instance, data):
    # 其他已知实例的设置及定位收据不可指向同一目录或父子目录。
    paths = set(instance.conf.parent.glob('*/server.env'))
    paths.update(instance.state.glob('*-retained/data.json'))
    if not instance.prefix:
        paths.update(Path('/etc').glob('*/server.env'))
        paths.update(Path('/var/lib').glob('*-retained/data.json'))
        paths.update((instance.home/'.config').glob('*/server.env'))
        paths.update((instance.home/'.local/state').glob('*-retained/data.json'))
    blockers = []
    for path in sorted(paths - {instance.env, instance.receipt}):
        if path.name == 'server.env':
            name = path.parent.name
            system = Path('/etc') in path.parents and not instance.prefix
            default = Path('/var/lib')/name if system else instance.app.parent/name/'data'
            unit_dir = Path('/etc/systemd/system') if system else path.parent.parent/'systemd/user'
            peer = present(unit_dir/f'{name}.service') or overlaps(data,default)
            possible_overlap = False
            try:
                # 只辨認可能相關的鍵，不印其他設定。不安全的檔案僅在可能重疊時拒絕。
                if not peer:
                    s = path.lstat()
                    if not stat.S_ISREG(s.st_mode) or s.st_size > 2 * 1024 * 1024:
                        continue
                    with path.open(encoding='utf-8') as source:
                        assignments = [line.partition('=')[2].strip().strip('\"\'') for line in source
                                       if re.match(r'^\s*TAP_CODE_DATA_DIR\s*=',line)]
                    possible_overlap = any(Path(v).is_absolute() and overlaps(data,Path(v).resolve()) for v in assignments)
                    if not possible_overlap:
                        continue
                other = env_data(path, default)
            except (Rejected,OSError,UnicodeError):
                if peer or possible_overlap:
                    blockers.append(f'无法核对可能共用的数据目录：{path}')
                continue
        else:
            try:
                other = absolute(config(path).get('data',''))
            except (Rejected,OSError,UnicodeError):
                continue
        if overlaps(data, other):
            blockers.append(f'数据目录与其他实例共用：{path}')
    require(not blockers, '\n'.join(blockers))


def holders(data, platform):
    checked(data, stat.S_ISDIR)
    folder = data/'holders'
    out = []
    # 保管程序對過長的路徑使用同一個雜湊目錄；只看本資料目錄對應的那一個。
    fitted = Path('/tmp')/f'tap-code-{os.getuid()}'/hashlib.sha256(os.fsencode(folder)).hexdigest()[:16]
    limit = 103 if platform == 'Darwin' else 107
    if len(os.fsencode(folder/('0'*36+'.sock'))) > limit and present(fitted):
        for p in (fitted.parent,fitted):
            p = checked(p,stat.S_ISDIR)
            require(not p.st_mode & 0o077, '保管程序套接字目录权限不符合。')
    for parent in (folder,fitted) if len(os.fsencode(folder/('0'*36+'.sock'))) > limit else (folder,):
        for path in ls(parent):
            require(re.fullmatch(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\.sock',path.name),
                    f'无法辨认保管程序套接字：{path}')
            checked(path, stat.S_ISSOCK)
            out.append(path)
    return out


def stop_holders(sockets, probe=False):
    def read(stream, size):
        blocks = bytearray()
        while len(blocks) < size:
            block = stream.recv(size-len(blocks))
            if not block:
                raise OSError('closed')
            blocks.extend(block)
        return bytes(blocks)
    def send(stream, kind, body=b''):
        stream.sendall(struct.pack('>BI',kind,len(body))+body)
    def receive(stream):
        kind, length = struct.unpack('>BI',read(stream,5))
        if length > 8*1024*1024:
            raise OSError('oversize')
        return kind,read(stream,length)
    for path in sockets:
        try:
            with socket.socket(socket.AF_UNIX) as stream:
                stream.settimeout(1)
                try:
                    stream.connect(str(path))
                except OSError as e:
                    if e.errno in (errno.ENOENT,errno.ECONNREFUSED):
                        continue
                    raise
                # 不相容版本的 HELLO 仍會收到 WELCOME，但 holder 不會換掉目前接著的 Core。
                version = 0 if probe else 1
                send(stream,1,json.dumps({'version':version,'from':18446744073709551615}).encode())
                kind, raw = receive(stream)
                require(kind == 101 and json.loads(raw).get('version') == 1, f'无法核对保管程序：{path}')
                if probe:
                    continue
                send(stream,4)
                until = time.monotonic()+12
                while time.monotonic() < until:
                    try:
                        kind,_ = receive(stream)
                    except socket.timeout:
                        continue
                    if kind == 103:
                        send(stream,6)
                        break
                else:
                    raise OSError('timeout')
            until = time.monotonic()+3
            while present(path) and time.monotonic() < until:
                time.sleep(.05)
            require(not present(path), f'无法确认保管程序已退出：{path}')
        except (OSError,ValueError,AttributeError):
            verb = '身份' if probe else '已退出'
            raise Rejected(f'无法确认保管程序{verb}：{path}') from None


@contextlib.contextmanager
def deploy_lock(instance):
    path = instance.lock
    require(path.parent.resolve() == path.parent, f'部署锁位置不符合：{path}')
    path.parent.mkdir(parents=True,exist_ok=True)
    if not shutil.which('flock') and not instance.prefix:
        directory = path.with_suffix(path.suffix+'.d')
        try:
            directory.mkdir(mode=0o700)
        except FileExistsError:
            checked(directory,stat.S_ISDIR)
            owner = directory/'pid'
            if not present(owner):
                raise Rejected(f'已有部署工作，请稍后重试：{path}') from None
            text = read_text(owner).strip()
            require(re.fullmatch(r'[1-9][0-9]{0,8}',text), '部署锁的程序标识有误。')
            try:
                os.kill(int(text),0)
            except ProcessLookupError:
                owner.unlink()
                directory.rmdir()
                directory.mkdir(mode=0o700)
            else:
                raise Rejected(f'已有部署工作，请稍后重试：{path}') from None
        try:
            (directory/'pid').write_text(f'{os.getpid()}\n')
            yield
        finally:
            (directory/'pid').unlink(missing_ok=True)
            directory.rmdir()
    else:
        # Linux 外部工作可能已持有部署鎖的 fd 9。只在同一個正式鎖檔身分吻合時沿用，仍要實際取得 flock。
        inherited = os.environ.get('TAP_CODE_DEPLOY_LOCK_FD') == '9' and os.environ.get('LOCKED') == '1'
        if inherited:
            checked(path,stat.S_ISREG)
            try:
                held = os.fstat(9)
            except OSError:
                raise Rejected('未收到继承的部署锁（文件描述符 9），未更改本机。') from None
            require(present(path) and os.path.samestat(held,path.lstat()),'继承的部署锁不属于此实例。')
        fd = 9 if inherited else os.open(path,os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)
        try:
            s = os.fstat(fd)
            require(stat.S_ISREG(s.st_mode) and s.st_uid == os.geteuid() and s.st_nlink == 1,
                    f'部署锁身份不符合：{path}')
            try:
                fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:
                raise Rejected('已有部署工作，请稍后重试。') from None
            yield
        finally:
            if not inherited:
                os.close(fd)


def remove(path):
    if path.is_dir() and not path.is_symlink():
        shutil.rmtree(path)
    else:
        path.unlink(missing_ok=True)


def remove_manager(instance, paths):
    if not paths:
        return
    instance.stop_manager()
    fd = None
    try:
        if present(instance.mstate):
            fd = os.open(instance.mstate,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
            try:
                fcntl.flock(fd,fcntl.LOCK_EX|fcntl.LOCK_NB)
            except BlockingIOError:
                raise Rejected('无法确认旧服务管理器已停止。') from None
        require(instance.manager() == paths, '旧服务管理器已变化，请重试。')
        for path in paths:
            remove(path)
        for directory in (instance.mgr,instance.mstate):
            if present(directory):
                directory.rmdir()
        instance.run_ctl(['daemon-reload'])
        print(f'已移除旧服务管理器：{instance.munit}')
    finally:
        if fd is not None:
            os.close(fd)


def snapshot(instance, purge):
    core, manager = instance.core(), instance.manager()
    saved = instance.saved_identity()
    data = instance.data if core else (saved if saved else instance.default_data)
    if core and saved:
        require(data == saved, '部署与数据定位记录不一致。')
    if core or saved:
        exclusive_data(instance,data)
    require(not purge or core or saved or not present(data), f'没有足够证据删除数据：{data}')
    if purge and (core or saved) and present(data):
        purge_check(instance,data)
    if manager:
        require(not any(overlaps(data,p) for p in manager), f'数据与旧服务管理器路径重叠：{data}')
    paths = holders(data,instance.os) if (core or saved) and present(data) else []
    signature = identities(core+manager+[data,instance.receipt,instance.mstate/'task.json'])
    return core,manager,saved,data,paths,signature


def confirm(instance, args):
    if args.yes:
        return True
    try:
        with os.fdopen(os.open('/dev/tty', os.O_RDWR), 'r', encoding='utf-8') as tty:
            expected = f'删除数据 {instance.name}' if args.purge else instance.name
            os.write(tty.fileno(),f'请输入「{expected}」以确认：'.encode())
            return tty.readline().rstrip('\r\n') == expected
    except OSError:
        # 沒有終端不算輸入不符：只印這一句，呼叫端不再接「确认不符」。
        print('tap-code: 没有控制终端，未更改本机。自动化须同时指定 --name、--yes 和 --confirm-name。',file=sys.stderr)
        return None


def main(argv):
    class Parser(argparse.ArgumentParser):
        def error(self, _message):
            self.exit(2,'tap-code: 卸载参数有误，请执行 --help 查看用法。\n')

    parser = Parser(prog='uninstall.sh', add_help=False, allow_abbrev=False)
    parser.add_argument('action',choices=['uninstall','migration-check','migration-finish','install-data'])
    parser.add_argument('--name',action='append')
    parser.add_argument('--system',action='store_true')
    parser.add_argument('--purge',action='store_true')
    parser.add_argument('--yes',action='store_true')
    parser.add_argument('--confirm-name')
    parser.add_argument('--dry-run',action='store_true')
    parser.add_argument('--help',action='store_true')
    args = parser.parse_args(argv)
    if args.help:
        print('用法：uninstall.sh [--name NAME] [--system] [--purge] [--dry-run] [--yes --confirm-name NAME] [--help]\n默认实例：tap-code。默认保留数据；--purge 也删除此实例的数据。\n--system 仅支持 Linux 系统级安装，需要 root；Mac 仅支持本用户的 LaunchAgent。\n--dry-run 只列计划；非交互操作须同时指定 --name、--yes 和完全相同的 --confirm-name。')
        return 0
    if args.name and len(args.name) != 1:
        parser.error('duplicate name')
    name = args.name[0] if args.name else 'tap-code'
    # 保留結尾只在新裝時拒絕；已存在的這類實例仍可卸載，身分由服務單元與檔案核對。
    if not re.fullmatch(r'[a-z][a-z0-9-]{0,63}',name) or ((args.yes or args.confirm_name is not None) and
            (not args.yes or args.name is None or args.confirm_name != name)):
        print('tap-code: 实例名称或非交互确认参数有误。',file=sys.stderr)
        return 2
    prefix = os.environ.get('TAP_CODE_PREFIX')
    instance = Instance(name,args.system,prefix,args.action != 'uninstall')
    if args.action == 'uninstall' and instance.reserved_conflict():
        print(f'tap-code: 名称 {name} 不是已安装的执行内核实例（可能属于旧服务管理器或其他用途），未更改本机。',file=sys.stderr)
        return 2
    if args.action == 'uninstall' and instance.os == 'Darwin':
        if instance.uid == 0 and not instance.prefix:
            raise ScopeError('Mac 本机部署须由登录用户卸载。')
    if args.action == 'install-data':
        data = instance.saved_identity()
        if data:
            require(not present(instance.env) or instance.data == data, '部署与数据定位记录不一致。')
            require(not any(overlaps(data,p) for p in (instance.mgr,instance.mstate,instance.conf,instance.legacy)),
                    '定位记录与部署文件重叠。')
            exclusive_data(instance,data)
            print(data)
        return 0
    if args.action != 'uninstall':
        paths = instance.manager()
        core = instance.core(cleanup=False)
        instance.operation_receipts()
        if args.action == 'migration-finish':
            require(core and core != [instance.current], '执行内核尚未完整安装，保留旧服务管理器。')
            remove_manager(instance,paths)
        else:
            if instance.os == 'Linux' and present(instance.legacy):
                print(f'保留旧网页代理：{instance.legacy}。确认代理已切换后请另行处理。',file=sys.stderr)
            print(('installing' if core == [instance.current] else 'core' if core else 'none') + ('+manager' if paths else ''))
        return 0
    before = snapshot(instance,args.purge)
    core,manager,saved,data,paths,_ = before
    temporaries = []
    receipts = instance.operation_receipts(temporaries)
    receipts_identity = identities(receipts)
    if not core and not manager and not saved and not receipts:
        print('未发现此实例，无需卸载。')
        return 0
    print(f'实例：{name}（{"系统级" if args.system else "当前用户"}）')
    if core or saved or paths:
        count = session_count(instance, data) if core else None
        print(f'将结束的会话：{count} 个；所有设备将断开连接。' if count is not None else
              '将结束的会话：无法确认会话数量；将结束此实例的会话并断开所有设备。')
    else:
        print('将结束的会话：没有待停止的执行内核服务。')
    print('即将移除：')
    for path in core+manager+([] if args.purge else temporaries):
        print(f'  {path}')
    if core or saved:
        if args.purge:
            print(f'  {data}\n  {instance.receipt}')
        else:
            print(f'将保留：{data}\n数据定位记录：{instance.receipt}')
    if receipts:
        if args.purge:
            print(f'  {instance.operations}')
        else:
            print(f'将保留：{instance.operations}（用于通过 SSH 查看停止或卸载的结果）。')
    print('将保留：项目源代码、其他实例及客户端。')
    if core and instance.system:
        print(f'将保留：{instance.app}（保留外部维护工作及操作记录）。')
    if manager and present(instance.legacy):
        print(f'将保留旧网页代理：{instance.legacy}。确认代理已切换后请另行处理。')
    if args.dry_run or (not core and not manager and not args.purge):
        return 0
    sys.stdout.flush()
    if instance.os == 'Linux' and not instance.prefix:
        with open('/proc/self/cgroup',encoding='utf-8') as cgroups:
            own = {instance.unit.name, instance.munit.name}
            require(not any(own.intersection(line.rstrip().split('/')) for line in cgroups),
                    '请在要卸载的服务之外执行卸载。')
    confirmed = confirm(instance,args)
    if not confirmed:
        if confirmed is not None:
            print('tap-code: 确认不符，未更改本机。',file=sys.stderr)
        return 2
    with deploy_lock(instance):
        # 重新讀 scope、實際 DATA、服務與檔案身分；確認時看過的計畫不能改成另一份。
        fresh = Instance(name,args.system,prefix)
        after = snapshot(fresh,args.purge)
        require(before[:4] == after[:4] and before[5] == after[5], '卸载计划已变化，请重新检查并确认。')
        if args.purge:
            require(identities(fresh.operation_receipts()) == receipts_identity, '维护收据已变化，请重新检查并确认。')
            require(not overlaps(fresh.operations,data), f'维护收据与数据目录重叠：{fresh.operations}')
        if core or saved:
            stop_holders(holders(data,fresh.os),probe=True)
        created_receipt = False
        if core:
            # 先保留定位資料；排除停機／刪除一半後失去自訂 DATA 路徑的情況。
            created_receipt = not present(fresh.receipt)
            fresh.save_receipt(data)
        original = fresh.core_state() if core else None
        leftovers = []
        try:
            if core:
                fresh.stop_core()
            if core or saved:
                stop_holders(holders(data,fresh.os))
                fresh.stop_member_slice(data)
            if receipts and not args.purge:
                # 服務停止後、刪任何檔案前先核對收據並收集暫存：有新的未知檔就在這裡停下並恢復服務，
                # 不會刪了一半才失敗。
                fresh.operation_receipts(leftovers)
            if args.purge and (core or saved) and present(data):
                require(fresh.saved_identity() == data, '数据定位记录已变化。')
                purge_check(fresh,data,after_stop=True)
                exclusive_data(fresh,data)
        except (Rejected,OSError):
            if original is not None:
                fresh.restore_core(original)
                # 還沒移除任何部署檔案，設定仍指向資料目錄：這次才建的定位記錄不必留下。
                if created_receipt:
                    fresh.receipt.unlink(missing_ok=True)
                    with contextlib.suppress(OSError):
                        fresh.receipt.parent.rmdir()
            raise
        if manager:
            remove_manager(fresh,manager)
        if core:
            for path in core:
                remove(path)
            if fresh.os == 'Linux':
                fresh.run_ctl(['daemon-reload'])
            if present(fresh.conf):
                fresh.conf.rmdir()
        if args.purge and (core or saved):
            if present(data):
                require(fresh.saved_identity() == data, '数据定位记录已变化。')
                purge_check(fresh,data,after_stop=True)
                exclusive_data(fresh,data)
                remove(data)
            fresh.receipt.unlink(missing_ok=True)
            if present(fresh.receipt.parent):
                fresh.receipt.parent.rmdir()
        if args.purge and receipts:
            require(identities(fresh.operation_receipts()) == receipts_identity, '维护收据已变化，未删除维护记录。')
            remove(fresh.operations)
        else:
            # 保留收據時只清除停機後核對過的暫存；服務已停止，不會再有寫到一半的檔案。
            for path in leftovers:
                path.unlink(missing_ok=True)
        if args.purge:
            # 只清自己建立、已經空了的實例目錄（rmdir 不刪有內容的目錄），以及本實例的部署鎖檔。
            # 沿用外部工作的鎖時不刪，鎖檔仍由它持有。
            # 卸載已完成，清理失敗不影響結果。
            with contextlib.suppress(Rejected, OSError):
                if checked(fresh.app, stat.S_ISDIR):
                    fresh.app.rmdir()
            with contextlib.suppress(Rejected, OSError):
                if os.environ.get('TAP_CODE_DEPLOY_LOCK_FD') != '9' and checked(fresh.lock, stat.S_ISREG):
                    fresh.lock.unlink()
        print('卸载已完成。')
    return 0


try:
    sys.exit(main(sys.argv[1:]))
except ScopeError as exc:
    print(f'tap-code: {exc}',file=sys.stderr)
    sys.exit(2)
except (Rejected, OSError, KeyError, RuntimeError, subprocess.SubprocessError) as exc:
    print(f'tap-code: {exc}',file=sys.stderr)
    sys.exit(1)
PY
}
# END MANAGED UNINSTALL ENGINE
command -v python3 >/dev/null || { echo "请先安装 Python 3。" >&2; exit 1; }
managed_instances uninstall "$@"
