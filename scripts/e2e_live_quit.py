# The server is told to quit at many moments while the model loads or decodes; none may leave a crash report. Run by scripts/e2e-live.
import glob,json,os,subprocess,sys,time
W=sys.argv[1]; OUT=os.environ['OUT']; LOG=os.path.expanduser('~/.config/wstt/serve.log'); WAV='tests/data/librispeech-dev-clean-240s.wav'
env=dict(os.environ,WSTT_NO_AEC='1')
def log(): return open(LOG,errors='replace').read() if os.path.exists(LOG) else ''
def serve():
    at=len(log()); p=subprocess.Popen([W,'serve','--no-clipboard'],env=env,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=open(LOG,'a'))
    while 'listening on' not in log()[at:]: time.sleep(.05)
    return p,at
def quit(p,what):
    subprocess.run([W,'quit'],capture_output=True,timeout=60)
    try: code=p.wait(30)
    except subprocess.TimeoutExpired: p.kill(); code='hung'
    codes.append((what,code)); print('quit',what,'exit',code,flush=True)
codes=[]
p,at=serve(); t=time.time()
while 'models ready' not in log()[at:] and time.time()-t<240: time.sleep(.1)
load=time.time()-t; print(f'load {load:.1f} s',flush=True); quit(p,'ready')
for k in range(10):   # while loading
    p,_=serve(); time.sleep(load*(k+.5)/10); quit(p,f'{(k+.5)*10:.0f} % of the load')
for k in range(6):    # while decoding
    p,at=serve()
    c=subprocess.Popen([W,'transcribe',WAV,'--no-clipboard'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    t=time.time()
    while 'models ready' not in log()[at:] and time.time()-t<240: time.sleep(.1)
    time.sleep(1+.7*k); quit(p,f'decoding, {1+.7*k:.1f} s'); c.kill(); c.wait()
time.sleep(15)   # crash reports come late
crashes=glob.glob(os.path.expanduser('~/Library/Logs/DiagnosticReports/wstt*'))
for f in crashes[:3]:
    j=json.loads(open(f).read().split('\n',1)[1]); im=j['usedImages']; print('CRASH',j.get('exception'),j.get('termination'))
    for fr in j['threads'][j.get('faultingThread',0)]['frames'][:20]: print('  T',im[fr['imageIndex']].get('name'),fr.get('symbol'))
bad=[c for c in codes if c[1]!=0]; ok=not bad and not crashes
print('PASS' if ok else 'FAIL','every quit is clean:',len(codes),'quits,',len(crashes),'crash reports',bad); print('RESULT','PASS' if ok else 'FAIL',flush=True); sys.exit(not ok)
