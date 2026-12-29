#!/usr/bin/env python3
"""發佈完成後刪掉這一次執行傳遞的檔案：私有倉庫經 Actions 快取傳遞（見 .github/actions/pass-files），佔用倉庫的快取額度，
已發佈的附件在 Release 上。
用法：scripts/public-release/drop-artifacts.py
環境變數：GH_TOKEN（actions: write）、GITHUB_REPOSITORY、GITHUB_RUN_ID、GITHUB_API_URL。
刪不掉時只提醒，不讓已經完成的發佈變成失敗；留下的七天沒有使用就由 GitHub 清除。"""
import json
import os
import urllib.request

api = f"{os.environ.get('GITHUB_API_URL', 'https://api.github.com')}/repos/{os.environ['GITHUB_REPOSITORY']}/actions"


def call(method, path):
    request = urllib.request.Request(f'{api}/{path}', method=method, headers={
        'Authorization': f"Bearer {os.environ['GH_TOKEN']}", 'Accept': 'application/vnd.github+json'})
    with urllib.request.urlopen(request, timeout=60) as response:
        return response.read()


try:
    run = int(os.environ['GITHUB_RUN_ID'])
    # key 是開頭相符：結尾的連字號不讓它對到編號開頭相同的其他執行。
    prefix = f'release-{run}-'
    for cache in json.loads(call('GET', f'caches?key={prefix}&per_page=100'))['actions_caches']:
        if not cache['key'].startswith(prefix):
            continue
        call('DELETE', f"caches/{int(cache['id'])}")
        print(f"Removed {cache['key'][len(prefix):]} ({cache['size_in_bytes']} bytes)")
except Exception as error:
    print(f'::warning::未能删除这次运行传递的文件，七天没有使用后由 GitHub 清除：{type(error).__name__}')
