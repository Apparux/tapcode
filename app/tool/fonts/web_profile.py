#!/usr/bin/env python3
"""網頁建置用獨立 pubspec，避免原生字型被 Flutter FontManifest 預載；不改原專案的 pubspec。"""
import shutil
import sys
from pathlib import Path


def manifest(source):
    source = source.replace('    - assets/fonts/extra/\n', ''.join(
        f'    - assets/fonts/web/{family}-OFL.txt\n' for family in ['Inter', 'NotoSansSC', 'Inconsolata']))
    before, separator, _ = source.partition('  fonts:\n')
    if not separator:
        raise ValueError('pubspec.yaml 缺少字型宣告')
    lines = [before.rstrip(), '  fonts:']
    for family in ['Inter', 'NotoSansSC', 'Inconsolata']:
        lines += [f'    - family: {family}', '      fonts:']
        for weight in ([400, 500, 600, 700] if family in ('Inter', 'NotoSansSC') else [400]):
            name = family if family == 'Inconsolata' else f'{family}-{weight}'
            lines.append(f'        - asset: assets/fonts/web/{name}.woff2')
            if weight != 400:
                lines.append(f'          weight: {weight}')
    # Cupertino 選字工具列的 TextStyle 不繼承字型；Web 引擎預設找 Roboto，必須讓該名字也有中文。
    # 重用同一資產網址，不增加另一份字型檔；正文仍使用 Inter 與 NotoSansSC 的明確字族。
    lines += ['    - family: Roboto', '      fonts:',
              '        - asset: assets/fonts/web/NotoSansSC-400.woff2']
    return '\n'.join(lines) + '\n'


def prepare(app, target):
    target.mkdir(parents=True, exist_ok=True)
    for name in ['lib', 'assets', 'shaders', 'web', 'tool', 'analysis_options.yaml']:
        src = app / name
        link = target / name
        if src.exists() and not link.exists():
            link.symlink_to(src, target_is_directory=src.is_dir())
    (target / 'pubspec.yaml').write_text(manifest((app / 'pubspec.yaml').read_text()))
    shutil.copy2(app / 'pubspec.lock', target / 'pubspec.lock')


if __name__ == '__main__':
    prepare(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
