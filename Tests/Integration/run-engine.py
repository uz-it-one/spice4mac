#!/usr/bin/env python3
"""Requires a logged-in graphical session. Kills the sandboxed protocol engine mid-session:
the app must report a failure and exit instead of hanging or crashing."""
import json,os,pathlib,signal,socket,subprocess,time
ROOT=pathlib.Path(__file__).resolve().parents[2];OUT=ROOT/'Artifacts';WORK=ROOT/'.build-native'
OUT.mkdir(exist_ok=True)
with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
log=open(OUT/'engine-server.log','w');server=subprocess.Popen([str(WORK/'spice-fixture'),str(port)],stdout=log,stderr=log)
client=None
try:
    time.sleep(.3)
    client=subprocess.Popen([str(ROOT/'dist/spice4mac'),'--app',str(ROOT/'dist/Spice4Mac.app'),'--host','127.0.0.1','--port',str(port),'--insecure','--exit-on-disconnect','--timeout','30'],
                            stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,start_new_session=True)
    events=[]
    for line in client.stdout:
        events.append(line.strip())
        if '"event":"frame"' in line:break
    engine=subprocess.run(['pgrep','-f','org.spice4mac.client.engine.xpc/Contents/MacOS/SpiceEngineService'],capture_output=True,text=True).stdout.split()
    assert engine,'Engine process not found while connected'
    os.kill(int(engine[0]),signal.SIGKILL)
    rest,_=client.communicate(timeout=15)
    events+=rest.splitlines()
    assert client.returncode==2,(client.returncode,events)
    assert any('"state":"Failed"' in e for e in events),events
    print(json.dumps({'name':'engine-killed-mid-session','passed':True,'exit':client.returncode}))
finally:
    server.terminate();server.wait(timeout=5);log.close()
    if client and client.poll() is None:os.killpg(client.pid,signal.SIGTERM)
