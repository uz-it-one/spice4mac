#!/usr/bin/env python3
"""List CVEs published recently for the native components Spice4Mac ships.

Queries the NVD CVE API by keyword over the last --days days (default 8, so a weekly run
overlaps). It cannot tell whether a CVE affects the pinned version: every hit is for a
person to triage. Writes Markdown to --report and appends count= to $GITHUB_OUTPUT.
Set NVD_API_KEY to raise the API rate limit (optional).
"""
import argparse, datetime, json, os, pathlib, sys, time, urllib.parse, urllib.request

API = 'https://services.nvd.nist.gov/rest/json/cves/2.0'
# Keywords match CVE descriptions. Keep them specific: a hit is triaged by hand.
COMPONENTS = {
    'spice-gtk / spice-common': ['spice-gtk', 'spice-common', 'spice client'],
    'OpenSSL': ['OpenSSL'],
    'GLib': ['GNOME GLib'],
    'JSON-GLib': ['json-glib'],
    'libjpeg-turbo': ['libjpeg-turbo'],
    'Opus': ['libopus'],
    'Pixman': ['pixman'],
    'PCRE2': ['PCRE2'],
    'libffi': ['libffi'],
}


def query(keyword, start, end):
    params = {'keywordSearch': keyword, 'pubStartDate': start, 'pubEndDate': end}
    headers = {'User-Agent': 'spice4mac-advisory-check'}
    if os.environ.get('NVD_API_KEY'):
        headers['apiKey'] = os.environ['NVD_API_KEY']
    request = urllib.request.Request(API + '?' + urllib.parse.urlencode(params), headers=headers)
    for attempt in range(4):
        try:
            with urllib.request.urlopen(request, timeout=60) as response:
                return json.load(response).get('vulnerabilities', [])
        except OSError:
            if attempt == 3:
                raise
            time.sleep(10 * (attempt + 1))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n')[0])
    parser.add_argument('--days', type=int, default=8)
    parser.add_argument('--report')
    args = parser.parse_args()
    now = datetime.datetime.now(datetime.timezone.utc)
    fmt = '%Y-%m-%dT%H:%M:%S.000'
    start, end = (now - datetime.timedelta(days=args.days)).strftime(fmt), now.strftime(fmt)
    # Without an API key NVD allows 5 requests per 30 seconds.
    pause = 0.7 if os.environ.get('NVD_API_KEY') else 6.5
    found = {}
    for component, keywords in COMPONENTS.items():
        for keyword in keywords:
            for entry in query(keyword, start, end):
                cve = entry['cve']
                summary = next((d['value'] for d in cve.get('descriptions', []) if d['lang'] == 'en'), '')
                found.setdefault(cve['id'], {'component': component, 'published': cve.get('published', '')[:10], 'summary': summary})
            time.sleep(pause)
    lines = [f'## CVEs published {start[:10]} – {end[:10]} for shipped native components', '']
    if found:
        lines += ['Each hit needs triage against the pinned versions in `Dependencies/native-lock.json` and the Homebrew baseline.', '',
                  '| CVE | Component | Published | Summary |', '| --- | --- | --- | --- |']
        for cve_id, item in sorted(found.items()):
            summary = item['summary'].replace('|', '\\|').replace('\n', ' ')
            if len(summary) > 220:
                summary = summary[:217] + '…'
            lines.append(f"| [{cve_id}](https://nvd.nist.gov/vuln/detail/{cve_id}) | {item['component']} | {item['published']} | {summary} |")
    else:
        lines.append('No matching CVEs.')
    report = '\n'.join(lines) + '\n'
    print(report)
    if args.report:
        pathlib.Path(args.report).write_text(report)
    if os.environ.get('GITHUB_OUTPUT'):
        with open(os.environ['GITHUB_OUTPUT'], 'a') as output:
            output.write(f'count={len(found)}\n')
    return 0


if __name__ == '__main__':
    sys.exit(main())
