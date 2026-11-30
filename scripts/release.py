#!/usr/bin/env python3
"""Verify GitHub release assets and maintain download metadata."""
import argparse
import hashlib
import json
import re
import subprocess
from pathlib import Path

REPOSITORY = 'rectcircle/acu'

def checked(args, *, input=None, env=None, cwd=None, timeout=300):
    # Never print subprocess output: vendor errors can contain credentials or signed URLs.
    try:
        result = subprocess.run(args, input=input, text=True, capture_output=True,
                                env=env, cwd=cwd, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f'{args[0]} timed out') from None
    if result.returncode:
        raise RuntimeError(f'{args[0]} failed (exit {result.returncode}); no credentials logged')
    return result.stdout

def gh(*args, **kwargs):
    return checked(['gh', *args], **kwargs)

def version_from_tag(tag):
    if not re.fullmatch(r'v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)', tag):
        raise ValueError('Expected vMAJOR.MINOR.PATCH')
    return tag[1:]

def digest(path):
    with path.open('rb') as stream:
        return hashlib.file_digest(stream, 'sha256').hexdigest()

def inventory(directory, tag, release):
    version = version_from_tag(tag)
    base = f'ACU-{version}-macos-universal'
    installers = {base + suffix for suffix in ('.tar.gz', '.dmg')}
    names = installers | {name + '.sha256' for name in installers}
    assets = release['assets']
    if len(assets) != len(names) or {a['name'] for a in assets} != names:
        raise ValueError('Unexpected or missing GitHub Release assets')
    if {p.name for p in directory.iterdir()} != names:
        raise ValueError('Unexpected or missing downloaded assets')
    for name in installers:
        checksum = (directory / (name + '.sha256')).read_text()
        match = re.fullmatch(r'([0-9a-f]{64})  ' + re.escape(name) + r'\n?', checksum)
        if not match or digest(directory / name) != match[1]:
            raise ValueError('Installer checksum mismatch: ' + name)
    for asset in assets:
        if asset['size'] != (directory / asset['name']).stat().st_size:
            raise ValueError('GitHub asset size mismatch')
        # GitHub supplies SHA256 for current releases, including the inventory files.
        if asset.get('digest') != 'sha256:' + digest(directory / asset['name']):
            raise ValueError('GitHub asset digest missing or mismatched')
    return {name: directory / name for name in names}

def release_info(tag, repo, draft=False):
    version_from_tag(tag)
    release = json.loads(gh('release', 'view', tag, '--repo', repo,
                            '--json', 'tagName,isDraft,isPrerelease,assets'))
    if release['tagName'] != tag or release['isDraft'] != draft or release['isPrerelease']:
        raise ValueError('Expected a stable ' + ('draft' if draft else 'public') + ' release')
    return release

def verify(tag, repo, output, draft=False):
    release = release_info(tag, repo, draft)
    output.mkdir(parents=True, exist_ok=False)
    gh('release', 'download', tag, '--repo', repo, '--dir', str(output))
    sources = inventory(output, tag, release)
    print(f'Verified GitHub assets: {tag} ({len(sources)} files)', flush=True)
    return sources

ROOT = Path(__file__).resolve().parent.parent


def downloads(tag, assets, notes_only=False):
    import html
    release = release_info(tag, REPOSITORY)
    sources = inventory(assets, tag, release)
    version = version_from_tag(tag)
    proxies = json.loads((ROOT / 'website/download-proxies.json').read_text())
    for proxy in proxies:
        if not re.fullmatch(r'https://[a-zA-Z0-9.-]+/', proxy['prefix']):
            raise ValueError('Invalid proxy prefix')
    manifest = {'version': version, 'releaseUrl': f'https://github.com/{REPOSITORY}/releases/tag/{tag}',
                'assets': [{'name': name, 'url': f'https://github.com/{REPOSITORY}/releases/download/{tag}/{name}',
                            'sha256': digest(path), 'size': path.stat().st_size}
                           for name, path in sorted(sources.items())]}
    headers = ['文件 / File', 'GitHub'] + [p['name'] for p in proxies]
    rows = []
    html_rows = []
    for asset in manifest['assets']:
        links = [('GitHub', asset['url'])] + [(p['name'], p['prefix'] + asset['url']) for p in proxies]
        rows.append('| ' + asset['name'] + ' | ' + ' | '.join(f'[{label}]({url})' for label, url in links) + ' |')
        html_rows.append('<tr><th scope="row">' + html.escape(asset['name']) + '</th>' + ''.join(
            f'<td><a href="{html.escape(url, quote=True)}" target="_blank" rel="noopener noreferrer">{html.escape(label)}</a></td>' for label, url in links) + '</tr>')
    warning = '社区加速由第三方提供，可用性可能变化；请核对下方 SHA-256。 / Community proxies are third-party services; availability varies. Verify SHA-256 below.'
    hashes = '\n'.join(f"{a['sha256']}  {a['name']}" for a in manifest['assets'] if not a['name'].endswith('.sha256'))
    table = '| ' + ' | '.join(headers) + ' |\n|' + '|'.join([' --- '] * len(headers)) + '|\n' + '\n'.join(rows)
    changelog = subprocess.check_output([str(ROOT / 'scripts/extract-release-notes.sh'), tag], text=True).strip()
    notes = changelog + '\n\n### 下载 / Downloads\n\n' + warning + '\n\n' + table + '\n\n```text\n' + hashes + '\n```\n'
    notes_path = assets.with_name(assets.name + '-release-notes.md')
    notes_path.write_text(notes)
    # Public release only; never regenerate assets or publish a draft here.
    gh('release', 'edit', tag, '--repo', REPOSITORY, '--notes-file', str(notes_path))
    if notes_only:
        return
    target = ROOT / 'website/downloads.json'
    if target.exists():
        current = json.loads(target.read_text())['version']
        if tuple(map(int, current.split('.'))) > tuple(map(int, version.split('.'))):
            print('Skipping website downgrade')
            return
    target.write_text(json.dumps(manifest, ensure_ascii=False, indent=2) + '\n')
    dmg = next(a for a in manifest['assets'] if a['name'].endswith('.dmg'))
    accelerated = ' · '.join(
        f'<a href="{html.escape(p["prefix"] + dmg["url"], quote=True)}" target="_blank" rel="noopener noreferrer">加速下载 {i}</a>'
        for i, p in enumerate(proxies[:2], 1))
    section = ('<div class="download-mirror" lang="zh-CN" aria-label="国内下载">'
               f'<p>GitHub 下载慢？试试社区加速 · v{html.escape(version)}<br>{accelerated}</p>'
               '<details><summary>SHA-256</summary><code>' + html.escape(dmg['sha256']) + '</code></details></div>')
    index = ROOT / 'website/index.html'
    content = index.read_text()
    content, count = re.subn(r'<!-- DOWNLOADS:START -->.*?<!-- DOWNLOADS:END -->',
                            lambda _: '<!-- DOWNLOADS:START -->\n' + section + '\n<!-- DOWNLOADS:END -->', content, flags=re.S)
    if count != 1:
        raise ValueError('Missing download section markers')
    dmg = next(a for a in manifest['assets'] if a['name'].endswith('.dmg'))
    content = re.sub(r'(class="button secondary download-button"\s+href=")[^"]+',
                     lambda m: m[1] + dmg['url'], content)
    index.write_text(content)
    print(f'Updated website downloads: {tag}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='command', required=True)
    verify_parser = sub.add_parser('verify')
    verify_parser.add_argument('tag')
    verify_parser.add_argument('--output', type=Path, required=True)
    verify_parser.add_argument('--draft', action='store_true')
    download_parser = sub.add_parser('downloads')
    download_parser.add_argument('tag')
    download_parser.add_argument('--assets', type=Path, required=True)
    download_parser.add_argument('--notes-only', action='store_true')
    args = parser.parse_args()
    if args.command == 'verify':
        verify(args.tag, REPOSITORY, args.output, args.draft)
    else:
        downloads(args.tag, args.assets, args.notes_only)
