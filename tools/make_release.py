#!/usr/bin/env python3
"""创建 GitHub Release 并上传三资产（qtlink 发版用）。

用法： python3 tools/make_release.py 1.8.0 [notes.md]
环境： 读 /tmp/gh150_tok.txt 取 token（不打印明文）。
"""
import json
import os
import sys
import urllib.request

OWNER = 'qtgf520'
REPO = 'qitongshebeihulian'
DOWNLOAD = '/storage/emulated/0/Download/qitongshebeihulian'


def api(url, method='GET', data=None, token='', base='https://api.github.com'):
    body = None
    headers = {
        'Authorization': f'Bearer {token}',
        'Accept': 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
    }
    if data is not None:
        body = json.dumps(data).encode()
        headers['Content-Type'] = 'application/json'
    req = urllib.request.Request(f'{base}{url}', data=body, headers=headers,
                                 method=method)
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, json.loads(r.read().decode() or '{}')
    except urllib.error.HTTPError as e:
        txt = e.read().decode(errors='replace')
        try:
            return e.code, json.loads(txt)
        except Exception:
            return e.code, {'raw': txt}


def upload(upload_url, path, token):
    name = os.path.basename(path)
    size = os.path.getsize(path)
    url = upload_url.split('{')[0] + f'?name={name}'
    with open(path, 'rb') as f:
        data = f.read()
    req = urllib.request.Request(
        url, data=data, method='POST',
        headers={
            'Authorization': f'Bearer {token}',
            'Content-Type': 'application/octet-stream',
            'Content-Length': str(size),
        },
    )
    with urllib.request.urlopen(req, timeout=900) as r:
        j = json.loads(r.read().decode())
    return j.get('name'), j.get('size'), j.get('state')


def main():
    ver = sys.argv[1] if len(sys.argv) > 1 else '1.8.0'
    tag = f'v{ver}'
    notes_path = sys.argv[2] if len(sys.argv) > 2 else None
    token = open('/tmp/gh150_tok.txt').read().strip()
    print(f'token_len={len(token)} (不明文回显)')

    body_md = f'## v{ver}\n'
    if notes_path and os.path.exists(notes_path):
        body_md = open(notes_path, encoding='utf-8').read()

    # 已存在则复用
    st, j = api(f'/repos/{OWNER}/{REPO}/releases/tags/{tag}', token=token)
    if st == 200:
        rel = j
        print(f'release exists id={rel["id"]}')
    else:
        st, rel = api(f'/repos/{OWNER}/{REPO}/releases', method='POST', token=token,
                      data={
                          'tag_name': tag,
                          'name': f'qtlink {tag}',
                          'body': body_md,
                          'draft': False,
                          'prerelease': False,
                      })
        if st not in (200, 201):
            print(f'CREATE FAILED {st} {rel}')
            return 1
        print(f'release created id={rel["id"]}')

    assets = [
        f'{DOWNLOAD}/qtlink-v{ver}.apk',
        f'{DOWNLOAD}/qtlink-windows-amd64-v{ver}.exe',
        f'{DOWNLOAD}/qtlink-src-v{ver}.zip',
    ]
    upload_url = rel['upload_url']
    for p in assets:
        if not os.path.exists(p):
            print(f'  MISSING {p}')
            continue
        local = os.path.getsize(p)
        name, remote, state = upload(upload_url, p, token)
        ok = (remote == local and state == 'uploaded')
        print(f'  {name}: local={local:,} remote={remote:,} state={state} '
              f'{"OK" if ok else "MISMATCH"}')

    print(f'https://github.com/{OWNER}/{REPO}/releases/tag/{tag}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
