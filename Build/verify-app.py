#!/usr/bin/env python3
"""Verify the ZIP is self-contained and contains no test/audit JSON."""
import hashlib,pathlib,plistlib,re,subprocess,tempfile,zipfile
from version import version
ROOT=pathlib.Path(__file__).resolve().parents[1]

def output(*args):return subprocess.check_output(list(map(str,args)),text=True).strip()
def main():
    archive=ROOT/'dist'/f'Spice4Mac-{version()}-arm64.zip'
    with zipfile.ZipFile(archive) as zip:
        assert not any(name.endswith('.json') for name in zip.namelist()), 'Unexpected JSON in ZIP'
        assert not any('dependency-sources' in name for name in zip.namelist())
    with tempfile.TemporaryDirectory(prefix='spice4mac-standalone-') as temporary:
        subprocess.run(['ditto','-x','-k',str(archive),temporary],check=True)
        folder=pathlib.Path(temporary)/archive.stem
        app=folder/'Spice4Mac.app';cli=folder/'spice4mac'
        for binary in [cli,app]:subprocess.run(['codesign','--verify','--deep','--strict',str(binary)],check=True)
        assert output(cli,'--version')=='spice4mac '+version()
        assert (folder/'README.md').read_bytes()==(ROOT/'README.md').read_bytes()
        assert (folder/'LICENSE').read_bytes()==(ROOT/'LICENSE').read_bytes()
        engine=app/'Contents/XPCServices/org.spice4mac.client.engine.xpc'
        engine_binary=engine/'Contents/MacOS/SpiceEngineService'
        assert engine_binary.is_file(),'Protocol engine missing'
        # The engine runs sandboxed with exactly these entitlements.
        def entitlements(path):
            return plistlib.loads(subprocess.check_output(['codesign','-d','--entitlements',':-',str(path)],stderr=subprocess.DEVNULL))
        hardened={'com.apple.security.hardened-process':True,'com.apple.security.hardened-process.enhanced-security-version-string':'2',
                  'com.apple.security.hardened-process.hardened-heap':True,'com.apple.security.hardened-process.dyld-ro':True,
                  'com.apple.security.hardened-process.platform-restrictions-string':'2'}
        engine_expected={'com.apple.security.app-sandbox':True,'com.apple.security.network.client':True,
                         'com.apple.security.cs.disable-library-validation':True,**hardened}
        assert entitlements(engine)==engine_expected,entitlements(engine)
        for path in [app,cli]:assert entitlements(path)==hardened,(path.name,entitlements(path))
        assert plistlib.loads((engine/'Contents/Info.plist').read_bytes())['XPCService']['ServiceType']=='Application'
        # Only the engine may load the SPICE stack (spice-client-glib, OpenSSL, GLib, decoders).
        app_binary=app/'Contents/MacOS/Spice4MacApp'
        outside=[d for d in output('otool','-L',app_binary).splitlines()[1:] if not d.strip().startswith(('/System/','/usr/lib/'))]
        assert not outside,f'App executable links non-system libraries: {outside}'
        assert not (app/'Contents/Frameworks').exists(),'Libraries outside the engine bundle'
        binaries=[cli,app_binary,engine_binary,*app.rglob('*.dylib')]
        for binary in binaries:
            details=subprocess.run(['codesign','-dv',str(binary)],capture_output=True,text=True).stderr
            assert re.search(r'flags=0x[0-9a-f]+\([^)]*\bruntime\b',details),f'Not signed for the hardened runtime: {binary.name}'
            frameworks=engine/'Contents/Frameworks'
            for line in output('otool','-L',binary).splitlines()[1:]:
                dep=line.strip().split(' (compatibility')[0]
                if dep.startswith(('/System/','/usr/lib/')):continue
                assert dep.startswith('@rpath/'),f'External dependency: {binary.name}: {dep}'
                name=dep.removeprefix('@rpath/')
                assert (frameworks/name).is_file() or (binary.name==name and binary.suffix=='.dylib'),dep
        print(f'Standalone ZIP verified: {len(binaries)} Mach-O files; hardened runtime; sandboxed engine with network-client only; app links no protocol libraries')
if __name__=='__main__':main()
