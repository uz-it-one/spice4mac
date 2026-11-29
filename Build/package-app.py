#!/usr/bin/env python3
"""Assemble a relocatable development app; audit and ad-hoc sign every Mach-O."""
import hashlib,json,os,pathlib,plistlib,re,shutil,subprocess
from version import version
ROOT=pathlib.Path(__file__).resolve().parents[1]
DECLARED_MINIMUM_OS='26.0'
DIST=ROOT/'dist'; APP=DIST/'Spice4Mac.app'; FW=APP/'Contents/Frameworks'; RES=APP/'Contents/Resources'
# The sandboxed protocol engine carries the SPICE stack in its own Frameworks: App Sandbox
# does not let it load libraries from the enclosing app's Contents/Frameworks.
ENGINE_ID='org.spice4mac.client.engine'; ENGINE=APP/'Contents/XPCServices'/(ENGINE_ID+'.xpc'); ENGINE_FW=ENGINE/'Contents/Frameworks'
ENTITLEMENTS=ROOT/'Build/SpiceEngine.entitlements'; APP_ENTITLEMENTS=ROOT/'Build/Spice4Mac.entitlements'
# Every Mach-O runs under the hardened runtime (no DYLD_* injection, no unsigned executable memory).
SIGN=['codesign','--force','--sign','-','--options','runtime']
def run(args): return subprocess.check_output(list(map(str,args)),text=True,stderr=subprocess.STDOUT)
def dependencies(path):
    return [line.strip().split(' (compatibility')[0] for line in run(['otool','-L',path]).splitlines()[1:]]
def system(path):return path.startswith('/System/') or path.startswith('/usr/lib/')
def rpaths(path):return re.findall(r'cmd LC_RPATH\n.*?path (.*?) \(offset',run(['otool','-l',path]),re.S)
def resolve(dep,owner):
    if dep.startswith('@loader_path/'):return owner.parent/dep[len('@loader_path/'):]
    if dep.startswith('@rpath/'):
        for p in rpaths(owner)+[str(ROOT/'.build-native/prefix/lib'),'/opt/homebrew/lib']:
            p=p.replace('@loader_path',str(owner.parent)).replace('@executable_path',str(ROOT/'.build/release'))
            candidate=pathlib.Path(p)/dep[len('@rpath/'):]
            if candidate.exists():return candidate
        raise RuntimeError('Unresolved '+dep+' from '+str(owner))
    return pathlib.Path(dep)
def main():
    if APP.exists():shutil.rmtree(APP)
    for p in [APP/'Contents/MacOS',FW,RES,ENGINE/'Contents/MacOS',ENGINE_FW]:p.mkdir(parents=True,exist_ok=True)
    binary=ROOT/'.build/release/Spice4MacApp'; target=APP/'Contents/MacOS/Spice4MacApp';shutil.copy2(binary,target)
    engine_binary=ROOT/'.build/release/SpiceEngineService'; engine_target=ENGINE/'Contents/MacOS/SpiceEngineService';shutil.copy2(engine_binary,engine_target)
    # Each entry copies its non-system dependencies into the Frameworks folder it belongs to.
    queue=[(binary,target,FW),(engine_binary,engine_target,ENGINE_FW)];libraries={FW:{},ENGINE_FW:{}};audit=[]
    for original,dest,frameworks in queue:
        mapped=libraries[frameworks]
        dest.chmod(dest.stat().st_mode | 0o200)
        for dep in dependencies(original):
            if system(dep):continue
            src=resolve(dep,original).resolve()
            if src==original.resolve():continue
            name=src.name
            if name in mapped and mapped[name]!=src:raise RuntimeError('Library basename collision: '+name)
            if name not in mapped:
                mapped[name]=src;copy=frameworks/name;shutil.copy2(src,copy);queue.append((src,copy,frameworks))
            run(['install_name_tool','-change',dep,'@rpath/'+name,dest])
        if dest.suffix=='.dylib':run(['install_name_tool','-id','@rpath/'+dest.name,dest])
        # Keep only bundle-relative search paths. Absolute ones (Homebrew, the native prefix
        # wherever it lives, symlinked checkouts) would load development copies first.
        for rpath in set(rpaths(dest)):
            if not rpath.startswith('@'):run(['install_name_tool','-delete_rpath',rpath,dest])
        if dest in (target,engine_target):run(['install_name_tool','-add_rpath','@executable_path/../Frameworks',dest])
        load=run(['otool','-l',dest]);versions=re.findall(r'\bminos ([\d.]+)',load)
        arch=run(['lipo','-archs',dest]).strip()
        if 'arm64' not in arch:raise RuntimeError('Not arm64: '+str(dest))
        audit.append({'file':str(dest.relative_to(APP)),'source':str(original),'architectures':arch,'minimum_os':versions,'sha256_source':hashlib.sha256(original.read_bytes()).hexdigest()})
        run(['strip','-S',dest])
        run(SIGN+[dest])
    key=lambda s:tuple(map(int,s.split('.')))
    minimum=max([DECLARED_MINIMUM_OS]+[v for row in audit for v in row['minimum_os']],key=key)
    # A newer Homebrew bottle or runner must not silently drop supported macOS releases.
    allowed=os.environ.get('SPICE4MAC_ALLOW_MINIMUM_OS',DECLARED_MINIMUM_OS)
    if key(minimum)>key(allowed):
        newer=sorted({row['file'] for row in audit if any(key(v)>key(allowed) for v in row['minimum_os'])})
        raise RuntimeError(f'Bundle requires macOS {minimum}, above the supported {allowed}: '+', '.join(newer)+
                           '. Rebuild those libraries for the supported release, or set SPICE4MAC_ALLOW_MINIMUM_OS to accept it.')
    lock=json.loads((ROOT/'Dependencies/native-lock.json').read_text())
    engine_info={'CFBundleExecutable':'SpiceEngineService','CFBundleIdentifier':ENGINE_ID,'CFBundleName':'Spice4Mac Protocol Engine','CFBundlePackageType':'XPC!','CFBundleShortVersionString':version(),'CFBundleVersion':version(),'LSMinimumSystemVersion':minimum,'XPCService':{'ServiceType':'Application'}}
    (ENGINE/'Contents/Info.plist').write_bytes(plistlib.dumps(engine_info))
    info={'SpiceBackendVersion':lock['spice_gtk_build_version'],'CFBundleExecutable':'Spice4MacApp','CFBundleIdentifier':'org.spice4mac.client','CFBundleName':'Spice4Mac','CFBundleDisplayName':'Spice4Mac','CFBundlePackageType':'APPL','CFBundleShortVersionString':version(),'CFBundleVersion':version(),'LSMinimumSystemVersion':minimum,'NSHighResolutionCapable':True,'NSPrincipalClass':'NSApplication'}
    (APP/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    # Bundle CA roots explicitly; OpenSSL's Homebrew default path is not portable.
    ca=pathlib.Path('/opt/homebrew/etc/ca-certificates/cert.pem')
    if ca.exists():shutil.copy2(ca,RES/'ca-bundle.pem')
    licenses=RES/'Licenses';licenses.mkdir(exist_ok=True)
    json_glib=next(a['name'] for a in lock['archives'] if a['update']['package']=='json-glib')
    for name in ['spice-gtk','spice-protocol',json_glib]:
        folder=ROOT/'.build-native/sources'/name
        for filename in ['COPYING','LICENSE','COPYING.LIB']:
            if (folder/filename).exists():shutil.copy2(folder/filename,licenses/(name+'-'+filename))
    for lib in [*libraries[FW].values(),*libraries[ENGINE_FW].values()]:
        parts=lib.parts
        if 'Cellar' in parts:
            n=parts.index('Cellar');keg=pathlib.Path(*parts[:n+3])
            for f in keg.iterdir():
                if f.is_file() and ('LICENSE' in f.name.upper() or 'COPYING' in f.name.upper()):shutil.copy2(f,licenses/(parts[n+1]+'-'+f.name))
    (ROOT/'.build-native/native-audit-private.json').write_text(json.dumps(audit,indent=2)+'\n')
    audit=[{**{k:v for k,v in row.items() if k!='source'},'source_name':pathlib.Path(row['source']).name} for row in audit]
    shutil.copy2(ROOT/'LICENSE',RES/'LICENSE-Spice4Mac')
    shutil.copy2(ROOT/'docs/THIRD_PARTY.md',RES/'THIRD_PARTY.md')
    # The app executable must not load the protocol stack; only the engine may.
    if libraries[FW]:raise RuntimeError('App executable links native libraries outside the engine: '+', '.join(sorted(libraries[FW])))
    FW.rmdir()
    # Sign inside-out without --deep, which would drop the engine's entitlements.
    run(SIGN+['--entitlements',ENTITLEMENTS,ENGINE])
    run(SIGN+['--entitlements',APP_ENTITLEMENTS,APP])
    run(['codesign','--verify','--deep','--strict',APP])
    shutil.copy2(ROOT/'.build/release/spice4mac',DIST/'spice4mac');run(['strip','-S',DIST/'spice4mac']);run(SIGN+['--entitlements',APP_ENTITLEMENTS,DIST/'spice4mac'])
    for _,dest,_ in queue:
        if any(not system(d) and not d.startswith('@rpath/') for d in dependencies(dest)):raise RuntimeError('Non-relocatable dependency: '+str(dest))
        if any(not r.startswith('@') for r in rpaths(dest)):raise RuntimeError('Absolute rpath left in: '+str(dest))
    (DIST/'native-audit.json').write_text(json.dumps({'minimum_os':minimum,'binaries':audit},indent=2)+'\n')
    print('Packaged',APP,'minimum OS',minimum,'engine libraries',len(libraries[ENGINE_FW]))
if __name__=='__main__':main()
