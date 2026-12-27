#!/usr/bin/env python3
"""發佈完成後刪掉這一次執行的建置產物：私有倉庫的產物佔用帳號的儲存額度，已發佈的附件在 Release 上。
用法：scripts/public-release/drop-artifacts.py
環境變數：GH_TOKEN（actions: write）、GITHUB_REPOSITORY、GITHUB_RUN_ID、GITHUB_API_URL。
刪不掉時只提醒，不讓已經完成的發佈變成失敗；留下的會照保留天數過期。"""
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
    artifacts = json.loads(call('GET', f'runs/{run}/artifacts?per_page=100'))['artifacts']
    for artifact in artifacts:
        call('DELETE', f"artifacts/{int(artifact['id'])}")
        print(f"Removed {artifact['name']} ({artifact['size_in_bytes']} bytes)")
except Exception as error:
    print(f'::warning::未能删除这次运行的构建产物，它们会在保留天数后过期：{type(error).__name__}')
