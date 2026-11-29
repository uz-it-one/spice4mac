#!/usr/bin/env python3
"""Find and apply updates to the pinned native dependencies in Dependencies/native-lock.json.

  --check             report available updates (default)
  --apply             rewrite the lock file: new archive versions and checksums, new git commits
  --baseline          compare the Homebrew pkg-config versions with system_pkg_config_baseline
                      (run after build-dependencies.py; with --apply, record the found versions)
  --report FILE       write a Markdown summary (for a pull request body)
  --github-output     append changed=/patch_failures= to $GITHUB_OUTPUT

Archives only move within their `update.track` series (e.g. 1.10.x). A newer series is
reported but never applied. A git update whose commit no longer takes the Patches/ series
is reported as a patch failure and left unapplied. Nothing here builds or tests: the
dependency-updates workflow runs the full build and tests after --apply.
"""
import argparse, hashlib, http.client, json, os, pathlib, re, subprocess, sys, tarfile, tempfile, time, urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]
LOCK_PATH = ROOT / 'Dependencies/native-lock.json'
WORK = ROOT / '.build-native'
USER_AGENT = 'spice4mac-dependency-updater'


def fetch(url, attempts=4):
    """GET with retries: mirrors intermittently drop connections from automated clients."""
    request = urllib.request.Request(url, headers={'User-Agent': USER_AGENT})
    for attempt in range(attempts):
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                return response.read()
        except (OSError, http.client.HTTPException):
            if attempt == attempts - 1:
                raise
            time.sleep(2 ** attempt)


def version_key(text):
    return tuple(int(part) for part in text.split('.'))


def in_track(version, track):
    return version == track or version.startswith(track + '.')


def available_versions(item):
    """All released versions of an archive's package, newest last."""
    meta = item['update']
    if meta['source'] == 'gnome':
        cache = json.loads(fetch(f"https://download.gnome.org/sources/{meta['package']}/cache.json"))
        versions = cache[2][meta['package']]
    elif meta['source'] == 'index':
        page = fetch(meta['index']).decode('utf-8', 'replace')
        versions = re.findall(re.escape(meta['package']) + r'-(\d+(?:\.\d+)+)\.tar\.xz(?![.\w])', page)
    else:
        raise RuntimeError('Unknown update source for ' + item['name'])
    # x.y.9x is the common pre-release numbering (pkgconf 2.9.99 is a 3.0 beta).
    stable = [v for v in versions if re.fullmatch(r'\d+(?:\.\d+)+', v) and not any(int(n) >= 90 for n in v.split('.'))]
    return sorted(set(stable), key=version_key)


def expand(template, version):
    series = '.'.join(version.split('.')[:2])
    return template.format(version=version, series=series)


def upstream_checksum(meta, version, filename):
    """The publisher's SHA-256 for `filename`, or None when the source publishes none."""
    if 'checksums' not in meta:
        return None
    for line in fetch(expand(meta['checksums'], version)).decode().splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].lstrip('*') == filename:
            return parts[0].lower()
    raise RuntimeError(f'No published checksum for {filename}')


def check_archive(item):
    meta = item['update']
    versions = available_versions(item)
    candidates = [v for v in versions if in_track(v, meta['track'])]
    latest = candidates[-1] if candidates else meta['version']
    newest = versions[-1] if versions else meta['version']
    return {
        'kind': 'archive', 'name': meta['package'], 'current': meta['version'],
        'latest': latest if version_key(latest) > version_key(meta['version']) else None,
        'other_series': newest if not in_track(newest, meta['track']) and version_key(newest) > version_key(latest) else None,
    }


def apply_archive(item, version):
    meta = item['update']
    url = expand(meta['url'], version)
    filename = url.rsplit('/', 1)[1]
    data = fetch(url)
    digest = hashlib.sha256(data).hexdigest()
    published = upstream_checksum(meta, version, filename)
    if published is not None and published != digest:
        raise RuntimeError(f'Downloaded {filename} does not match its published SHA-256')
    downloads = WORK / 'downloads'
    downloads.mkdir(parents=True, exist_ok=True)
    name = f"{meta['package']}-{version}"
    (downloads / (name + '.tar.xz')).write_bytes(data)
    item.update(name=name, url=url, sha256=digest)
    meta['version'] = version
    return 'published checksum verified' if published else 'no published checksum; first-download SHA-256 recorded'


def git(*args, cwd=None):
    return subprocess.check_output(['git', *args], cwd=cwd, text=True).strip()


def check_repository(item):
    head = git('ls-remote', item['url'], 'HEAD').split()[0]
    return {'kind': 'git', 'name': item['name'], 'current': item['commit'],
            'latest': head if head != item['commit'] else None, 'url': item['url']}


def patches_apply(source, commit, patches):
    """Return the first Patches/ file that fails on `commit`, or None when the series applies."""
    with tempfile.TemporaryDirectory(prefix='spice4mac-patch-check-') as temporary:
        tree = pathlib.Path(temporary)
        archive = subprocess.run(['git', '-C', str(source), 'archive', commit], check=True, capture_output=True).stdout
        archive_file = tree / 'source.tar'
        archive_file.write_bytes(archive)
        with tarfile.open(archive_file) as tar:
            tar.extractall(tree / 'src', filter='data')
        git('init', '-q', cwd=tree / 'src')
        for patch in patches:
            if subprocess.run(['git', 'apply', str(ROOT / patch['path'])], cwd=tree / 'src', capture_output=True).returncode:
                return patch['path']
    return None


def apply_repository(lock, item, commit):
    source = WORK / 'sources' / item['name']
    if not (source / '.git').exists():
        subprocess.run(['git', 'clone', '--no-checkout', item['url'], str(source)], check=True)
    subprocess.run(['git', '-C', str(source), 'fetch', '--tags', 'origin'], check=True)
    if item['name'] == 'spice-gtk':
        failed = patches_apply(source, commit, lock['patches'])
        if failed:
            return False, f'{failed} no longer applies'
        lock['spice_gtk_build_version'] = git('-C', str(source), 'describe', '--tags', '--abbrev=7', '--match', 'v*', commit).removeprefix('v')
    item['commit'] = commit
    return True, 'patch series applies' if item['name'] == 'spice-gtk' else 'updated'


def pkg_config_versions(modules):
    env = os.environ.copy()
    prefix = WORK / 'prefix'
    env['PKG_CONFIG_PATH'] = ':'.join([str(prefix / 'lib/pkgconfig'), str(prefix / 'share/pkgconfig'),
                                       '/opt/homebrew/opt/openssl@3/lib/pkgconfig', '/opt/homebrew/opt/libffi/lib/pkgconfig',
                                       '/opt/homebrew/lib/pkgconfig', '/opt/homebrew/share/pkgconfig'])
    tool = WORK / 'tools/bin/pkg-config'
    command = str(tool) if tool.exists() else 'pkg-config'
    return {m: subprocess.run([command, '--modversion', m], env=env, capture_output=True, text=True).stdout.strip() or None
            for m in modules}


def short(value):
    return value[:12] if value and re.fullmatch(r'[0-9a-f]{40}', value) else value


def markdown(rows, baseline):
    lines = ['## Native dependency updates', '']
    if rows:
        lines += ['| Dependency | Pinned | Available | Result |', '| --- | --- | --- | --- |']
        for row in rows:
            link = ''
            if row['kind'] == 'git' and row.get('latest') and 'gitlab.freedesktop.org' in row['url']:
                link = f" ([diff]({row['url'].removesuffix('.git')}/-/compare/{row['current']}...{row['latest']}))"
            available = short(row.get('latest')) or '—'
            if row.get('other_series'):
                available += f" (newer series {row['other_series']} not applied)"
            lines.append(f"| {row['name']} | {short(row['current'])} | {available}{link} | {row.get('result', '')} |")
    if baseline:
        lines += ['', '### Homebrew pkg-config baseline', '', '| Module | Baseline | Found |', '| --- | --- | --- |']
        lines += [f'| {m} | {old} | {new or "missing"} |' for m, (old, new) in baseline.items()]
    return '\n'.join(lines) + '\n'


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--apply', action='store_true')
    parser.add_argument('--check', action='store_true')
    parser.add_argument('--baseline', action='store_true')
    parser.add_argument('--report')
    parser.add_argument('--github-output', action='store_true')
    args = parser.parse_args()
    lock = json.loads(LOCK_PATH.read_text())
    rows, baseline, failures, changed = [], {}, [], False

    if args.baseline:
        expected = lock['system_pkg_config_baseline']
        found = pkg_config_versions(expected)
        baseline = {m: (expected[m], found[m]) for m in expected if found[m] != expected[m]}
        if args.apply and baseline:
            missing = [m for m, (_, new) in baseline.items() if new is None]
            if missing:
                raise SystemExit('pkg-config cannot find: ' + ', '.join(missing))
            lock['system_pkg_config_baseline'] = {m: found[m] for m in expected}
            changed = True
    else:
        for item in lock['archives']:
            row = check_archive(item)
            if row['latest'] and args.apply:
                row['result'] = apply_archive(item, row['latest'])
                changed = True
            if row['latest'] or row['other_series']:
                rows.append(row)
        for item in lock['repositories']:
            row = check_repository(item)
            if row['latest'] and args.apply:
                applied, row['result'] = apply_repository(lock, item, row['latest'])
                if applied:
                    changed = True
                else:
                    failures.append(f"{item['name']} {short(row['latest'])}: {row['result']}")
            if row['latest']:
                rows.append(row)

    if changed:
        LOCK_PATH.write_text(json.dumps(lock, indent=2) + '\n')
    summary = markdown(rows, baseline)
    print(summary if rows or baseline else 'All pinned native dependencies are current.')
    if args.report:
        pathlib.Path(args.report).write_text(summary)
    if args.github_output and os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            output.write(f'changed={"true" if changed else "false"}\n')
            output.write('patch_failures=' + json.dumps('; '.join(failures)) + '\n')
    return 0


if __name__ == '__main__':
    sys.exit(main())
