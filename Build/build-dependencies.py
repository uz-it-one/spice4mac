#!/usr/bin/env python3
"""Build pinned upstream SPICE client without GTK; never installs globally."""
import hashlib, json, os, pathlib, re, subprocess, sys, tarfile, urllib.request
os.environ['PATH'] = '/opt/homebrew/bin:' + os.environ.get('PATH', '')
ROOT = pathlib.Path(__file__).resolve().parents[1]
WORK = ROOT / '.build-native'
PREFIX = WORK / 'prefix'
LOCK = json.loads((ROOT / 'Dependencies/native-lock.json').read_text())

def source_name(package):
    """Versioned source folder of a pinned archive, e.g. 'json-glib' -> 'json-glib-1.10.0'."""
    matches = [a['name'] for a in LOCK['archives'] if a['update']['package'] == package]
    if len(matches) != 1: raise RuntimeError('Expected one pinned archive for '+package)
    return matches[0]

def baseline_drift(env):
    """Homebrew bottles are not pinned; report (or with SPICE4MAC_STRICT_BASELINE=1, refuse) drift."""
    drift = []
    for module, expected in LOCK['system_pkg_config_baseline'].items():
        found = subprocess.run(['pkg-config', '--modversion', module], env=env, capture_output=True, text=True).stdout.strip()
        if found != expected: drift.append(f'{module}: baseline {expected}, found {found or "missing"}')
    if drift:
        message = 'Homebrew baseline drift (run Build/update-dependencies.py --baseline --apply to record it):\n  ' + '\n  '.join(drift)
        if os.environ.get('SPICE4MAC_STRICT_BASELINE') == '1': raise RuntimeError(message)
        print('WARNING:', message, flush=True)

def run(args, **kw):
    print('+', ' '.join(map(str,args)), flush=True)
    subprocess.run(list(map(str,args)), check=True, **kw)

def main():
    for d in ['sources','downloads','prefix','logs']:
        (WORK/d).mkdir(parents=True,exist_ok=True)
    for item in LOCK['archives']:
        archive = WORK/'downloads'/(item['name']+'.tar.xz')
        if not archive.exists(): urllib.request.urlretrieve(item['url'], archive)
        if hashlib.sha256(archive.read_bytes()).hexdigest() != item['sha256']:
            raise RuntimeError('SHA-256 mismatch: '+item['name'])
        source = WORK/'sources'/item['name']
        if not source.exists():
            with tarfile.open(archive) as tar: tar.extractall(WORK/'sources',filter='data')
    for item in LOCK['repositories']:
        if item['name'] == 'spice-server' and '--server' not in sys.argv: continue
        source=WORK/'sources'/item['name']
        if not (source/'.git').exists():
            run(['git','clone','--no-checkout',item['url'],source])
        run(['git','-C',source,'checkout','--detach',item['commit']])
        if (source/'.gitmodules').exists(): run(['git','-C',source,'submodule','update','--init','--recursive'])
    venv=WORK/'venv'
    if not (venv/'bin/python3').exists(): run([sys.executable,'-m','venv',venv])
    run([venv/'bin/pip','install','--require-hashes','-r',ROOT/'Build/requirements-build.txt'])
    tools=WORK/'tools'
    # A stamp per versioned source rebuilds a tool when its pinned version changes.
    for package,configure in [('bison',['--disable-nls']),('pkgconf',[])]:
        name=source_name(package);stamp=tools/(name+'.built')
        if stamp.exists():continue
        source=WORK/'sources'/name
        run(['./configure','--prefix='+str(tools)]+configure,cwd=source)
        run(['make','-j8'],cwd=source)
        run(['make','install'],cwd=source)
        stamp.write_text(name+'\n')
    if not (tools/'bin/pkg-config').exists(): (tools/'bin/pkg-config').symlink_to('pkgconf')
    sdk=pathlib.Path(subprocess.check_output(['xcrun','--show-sdk-path'],text=True).strip())
    zlib_header=(sdk/'usr/include/zlib.h').read_text()
    zlib_version=re.search(r'#define ZLIB_VERSION "([^"]+)"',zlib_header).group(1)
    pc=PREFIX/'lib/pkgconfig';pc.mkdir(parents=True,exist_ok=True)
    (pc/'zlib.pc').write_text('Name: zlib\nDescription: macOS SDK zlib\nVersion: '+zlib_version+'\nLibs: -lz\n')
    engine=WORK/'sources/spice-gtk'
    (engine/'.tarball-version').write_text(LOCK['spice_gtk_build_version']+'\n')
    for patch in LOCK['patches']:
        path=ROOT/patch['path']
        if hashlib.sha256(path.read_bytes()).hexdigest()!=patch['sha256']:raise RuntimeError('Patch digest mismatch')
        applied=subprocess.run(['git','-C',str(engine),'apply','--reverse','--check',str(path)],capture_output=True).returncode==0
        if not applied:run(['git','-C',engine,'apply',path])
    # Zero-initialise stack variables (no stale data in uninitialised locals) and state the
    # stack protector explicitly instead of relying on the compiler default. The macOS SDK
    # implements _FORTIFY_SOURCE up to level 2, which Apple clang enables when optimising.
    hardening='-ftrivial-auto-var-init=zero -fstack-protector-strong'
    target='-arch arm64 -mmacosx-version-min=26.0'
    # --sanitize: ASan/UBSan build of the protocol stack for the nightly sanitizer job. It
    # replaces the release libraries in .build-native; rebuild without it before packaging.
    sanitize='--sanitize' in sys.argv
    env=os.environ.copy()
    env.update(PATH=str(tools/'bin')+':'+str(venv/'bin')+':'+env['PATH'], MACOSX_DEPLOYMENT_TARGET=LOCK['deployment_target'],
               PKG_CONFIG_PATH=str(PREFIX/'lib/pkgconfig')+':'+str(PREFIX/'share/pkgconfig')+':/opt/homebrew/opt/openssl@3/lib/pkgconfig:/opt/homebrew/opt/libffi/lib/pkgconfig:/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/usr/lib/pkgconfig:/opt/homebrew/lib/pkgconfig:/opt/homebrew/share/pkgconfig',
               CFLAGS=target+' '+hardening, LDFLAGS=target+' -lobjc', CXXFLAGS=target+' '+hardening)
    jobs=[('spice-protocol',[]),(source_name('json-glib'),['-Dintrospection=disabled','-Ddocumentation=disabled','-Dtests=false']),
          ('spice-gtk',['-Dgtk=disabled','-Dwayland-protocols=disabled','-Dwebdav=disabled','-Dusbredir=disabled','-Dlibcap-ng=disabled','-Dpolkit=disabled','-Dintrospection=disabled','-Dvapi=disabled','-Dsasl=disabled','-Dsmartcard=disabled','-Degl=disabled','-Dgtk_doc=disabled','-Dcoroutine=gthread','-Dlz4=disabled','-Dgstreamer=disabled'])]
    if '--server' in sys.argv:
        jobs.append(('spice-server',['-Dgstreamer=no','-Dsasl=false','-Dsmartcard=disabled','-Dmanual=false','-Dtests=false','-Dlz4=false']))
    baseline_drift(env)
    for name,opts in jobs:
        source=WORK/'sources'/name; build=WORK/('build-'+name)
        compile_options=['-Dc_args='+target+' '+hardening,'-Dc_link_args='+target+' -lobjc']
        if name=='spice-server': compile_options+=['-Dcpp_args='+target+' '+hardening,'-Dcpp_link_args='+target]
        instrumented=sanitize and name in ('spice-gtk','spice-server')
        # spice-server only backs the test fixture; it has known UBSan findings (red-qxl.cpp
        # message structs), so it gets ASan only. The shipped client gets both.
        sanitizers='address,undefined' if name=='spice-gtk' else 'address'
        compile_options+=['-Db_sanitize='+(sanitizers if instrumented else 'none'),'-Db_lundef='+('false' if instrumented else 'true')]
        buildtype='debugoptimized' if instrumented else 'release'
        run(['meson','setup']+(['--reconfigure'] if (build/'meson-private/coredata.dat').exists() else [])+[build,source,'--prefix='+str(PREFIX),'--libdir=lib','--buildtype='+buildtype,'--wrap-mode=nofallback','-Ddefault_library=shared']+opts+compile_options,env=env)
        run(['meson','compile','-C',build,'-j',str(min(os.cpu_count() or 4,8))],env=env)
        run(['meson','install','-C',build,'--no-rebuild'],env=env)
    print('Native prefix:',PREFIX)
if __name__=='__main__': main()
