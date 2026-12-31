# The take follows the input device. Run by scripts/e2e-live. Two virtual loopback microphones (BlackHole) on GitHub's Mac.
import os,re,subprocess,sys,threading,time
W=sys.argv[1]; OUT=os.environ['OUT']; bad=0; A,B='BlackHole 2ch','BlackHole 16ch'; LOG=os.path.expanduser('~/.config/wstt/serve.log')
def sh(*a): return subprocess.run(a,capture_output=True,text=True,timeout=60).stdout.strip()
def default(d): return sh('SwitchAudioSource','-t','input','-s',d)
def say(d,t): play(d,t)
def ck(n,ok,detail=''):
    global bad; bad+=not ok; print('PASS' if ok else 'FAIL',n,detail,flush=True)
def heard(t,d,text,word,n=3):
    since=time.time()
    for _ in range(n):   # opening the microphone again after exact silence can cost a sentence here
        say(d,text)
        if t.wait(word,since,time.time()-since+15) is not None: return True
    return False
class Take:
    def __init__(s,*args,aec,w=W,kws=False):
        s.W=w
        env=dict(os.environ); env.pop('WSTT_NO_AEC',None)
        if not aec: env['WSTT_NO_AEC']='1'
        s.p=subprocess.Popen([s.W,'record','--no-clipboard','--language','en',*([] if kws else ['--no-kws']),*args],stdout=subprocess.PIPE,stderr=subprocess.PIPE,env=env)
        s.out=[]; s.t0=time.time(); threading.Thread(target=s.read,daemon=True).start()
    def read(s):
        buf=b''
        while d:=os.read(s.p.stderr.fileno(),65536):
            buf+=d; *whole,buf=re.split(rb'\r\x1b\[2K|\n',buf)
            s.out+=[(time.time(),l.decode('utf8','replace')) for l in whole if l.strip()]
    def wait(s,rx,since,limit=30):
        while time.time()-since<limit:
            for t,l in list(s.out):
                if t>=since and re.search(rx,l,re.I): return t-since
            time.sleep(.05)
    def stop(s):
        def stuck():   # where does the server hang?
            pid=sh('pgrep','-f','wstt serve').split(); print('HANG at stop, server',pid,flush=True)
            for p in pid[:1]: open(f'{OUT}/summary_zsample_{int(time.time())}.txt','w').write('SAMPLE '+subprocess.run(['sudo','sample',p,'2','-mayDie'],capture_output=True,text=True).stdout[:30000])
        a,b=threading.Timer(60,stuck),threading.Timer(120,s.p.kill); a.start(); b.start()
        s.p.send_signal(2); f=s.p.stdout.read().decode(); s.p.wait(); a.cancel(); b.cancel(); return f
def quit(aec=False,w=W):
    # Started from here, the server has the microphone permission GitHub gives its jobs; one that wstt starts itself asks for it.
    sh(W,'quit'); time.sleep(2); env=dict(os.environ); env.pop('WSTT_NO_AEC',None)
    if not aec: env['WSTT_NO_AEC']='1'
    subprocess.Popen([w,'serve','--no-clipboard'],env=env,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=open(LOG,'a'))
    for _ in range(60):
        time.sleep(1)
        if re.search('idle|ready',subprocess.run([W,'status'],capture_output=True,text=True).stdout): return
    print('server not ready',sh(W,'status'),flush=True)
threading.Timer(2700,lambda:(print('RESULT FAIL time limit',flush=True),os._exit(1))).start()
print(sh('SwitchAudioSource','-a','-t','input'),flush=True)
def play(d,t,ref=None):   # into every channel: `say` alone uses only channel 3 of the 16-channel device
    sh('SwitchAudioSource','-t','output','-s',ref or 'Null Audio Device'); n=16 if d==B else 2
    subprocess.run(['say','-o','/tmp/p.aiff',t],timeout=60); subprocess.run(['sox','-q','/tmp/p.aiff','-r','48000','-c',str(n),'/tmp/p.wav','remix']+['1']*n,timeout=60)
    for k in range(3):   # playing into a virtual device sometimes never ends on GitHub's Mac
        try: subprocess.run(['sox','-q','/tmp/p.wav','-t','coreaudio',d],timeout=20); return
        except subprocess.TimeoutExpired: print('  TEST: playing into',d,'hung, try',k+1,flush=True)
print(sh('SwitchAudioSource','-a','-t','output'))
part=os.environ['PART']
def show_crash(f):
    import json
    head,body=open(f).read().split('\n',1); j=json.loads(body); im=j['usedImages']; print('CRASH',f,'pid',j.get('pid'),j.get('procLaunch'),'to',j.get('captureTime'),j.get('exception'),j.get('asi'),j.get('termination'))
    for fr in (j.get('lastExceptionBacktrace') or [])[:25]: print('  X',im[fr['imageIndex']].get('name'),fr.get('symbol'))
    for fr in j['threads'][j.get('faultingThread',0)]['frames'][:25]: print('  T',im[fr['imageIndex']].get('name'),fr.get('symbol'))
def finish():   # a server that crashed late, or was replaced by a fresh one, must not pass
    import glob
    time.sleep(10); crashes=glob.glob(os.path.expanduser('~/Library/Logs/DiagnosticReports/wstt*')); ck('no crash report',not crashes,crashes)
    for f in crashes[:3]: show_crash(f)
    print('RESULT','PASS' if not bad else 'FAIL',bad,flush=True); os._exit(bad>0)
def diag(why):   # is the server alive, and where does it wait? else its crash report
    import glob
    p=sh('pgrep','-f','wstt serve').split(); print('SERVER',why,p or 'GONE',flush=True); print('LOG '+'LOG '.join(open(LOG,errors='replace').readlines()[-12:]),flush=True)
    if p:
        s=subprocess.run(['sudo','sample',p[0],'2','-mayDie'],capture_output=True,text=True).stdout; print('SAMPLE',*[t[:9000] for t in re.split(r'\n(?=    \d+ Thread_)',s) if re.search('AVFAudio|MicrophoneCapture',t)],sep='\n',flush=True)
        c=sh('pgrep','-x','coreaudiod').split(); print('coreaudiod',c)
        if c: print('SAMPLE coreaudiod',subprocess.run(['sudo','sample',c[0],'1','-mayDie'],capture_output=True,text=True).stdout[:5000],flush=True)
        return
    time.sleep(10)
    for f in glob.glob(os.path.expanduser('~/Library/Logs/DiagnosticReports/wstt*'))[:1]: show_crash(f)
if part in ('loopon','loopoff'):   # many switches in one take: does the server crash or hang?
  aec=part=='loopon'; quit(aec); default(A); t=Take(aec=aec); time.sleep(3); t.stop(); t=Take('--device','default',aec=aec); t.wait('^mic: '+A,time.time(),60); time.sleep(3)
  for k in range(16):
    d=(B,A)[k%2]; n=time.time(); default(d); w=t.wait('^mic: '+d,n,25); ck(f'switch {k} to {d}',w is not None,w)
    if w is None:
      pid=sh('pgrep','-f','wstt serve').split(); print('SERVER',pid or 'GONE',flush=True)
      if pid: print(subprocess.run(['sudo','sample',pid[0],'2','-mayDie'],capture_output=True,text=True).stdout[:16000])
      break
    time.sleep(2.5)
  print('LOG'); print(''.join(open(LOG,errors='replace').readlines()[-60:])[-9000:],flush=True); time.sleep(8)
  finish()
if part=='stuck':   # echo cancellation blocks from the fifth opening on: the take ends with its text, the server makes room
  quit(True); sh(W,'quit'); time.sleep(3); env=dict(os.environ,WSTT_TEST_STUCK_AFTER='4'); env.pop('WSTT_NO_AEC',None); default(A)
  subprocess.Popen([W,'serve','--no-clipboard'],env=env,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=open(LOG,'a')); time.sleep(25)
  t=Take(aec=True); time.sleep(3); t.stop(); t=Take('--device','default',aec=True); ck('opened',t.wait('^mic: '+A,time.time(),40) is not None); ck('heard',heard(t,A,'The first microphone hears the yellow bicycle.','bicycle'))
  pid=sh('pgrep','-f','wstt serve').split(); n=time.time()
  for k in range(6):   # exact silence may have used up openings, so switch until it blocks
    default((B,A)[k%2])
    try: t.p.wait(28 if k>1 else 8); break
    except subprocess.TimeoutExpired: pass
  f=t.p.stdout.read().decode() if t.p.poll() is not None else 'STILL RUNNING'
  ck('take ends by itself with its text','bicycle' in f.lower(),(round(time.time()-n,1),t.p.returncode,f[:100])); time.sleep(3); ck('server made room',not sh('pgrep','-f','wstt serve').split(),pid)
  quit(True); default(A); t=Take('--device','default',aec=True); ck('a fresh server records again',t.wait('^mic: '+A,time.time(),40) is not None); ck('heard again',heard(t,A,'After the crash we still hear the orange tractor.','tractor')); t.stop()
  finish()
if part=='blocked':   # macOS's sound system answers nobody for 14 s, right after a switch: the take's sound goes on as silence
  quit(); default(A); pipe='/tmp/blocked.pipe'; os.path.exists(pipe) or os.mkfifo(pipe); got=[]
  def drain():
    with open(pipe,'rb',buffering=0) as f:
      while d:=f.read(65536): got.append((time.time(),len(d)/32000))
  threading.Thread(target=drain,daemon=True).start()
  t=Take('--device','default','--audio-to',pipe,aec=False); ck('opened',t.wait('^mic: '+A,time.time(),60) is not None)
  n=Take('--device','default','--standby','ATTENTION,TORNADO',aec=False,kws=True); ck('second take rests',n.wait('^mode: standby',time.time(),60) is not None); time.sleep(4)   # as Neovim runs it: 10 s without a line and it starts wstt again
  pid=sh('pgrep','-x','coreaudiod').split()[0]; default(B); t0=time.time(); sh('sudo','kill','-STOP',pid)
  try: time.sleep(14)
  finally: sh('sudo','kill','-CONT',pid)
  back=t.wait('^mic: '+B,t0,60); time.sleep(3); t1=time.time()
  times=[t0]+[x for x,_ in got if t0<=x<=t1]+[t1]; gap=max(b-a for a,b in zip(times,times[1:])); sound=sum(n for x,n in got if t0<=x<=t1)
  ck('sound goes on',gap<3,f'longest pause {gap:.1f} s'); ck('clock stays right',abs(sound-(t1-t0))<2,f'{sound:.1f} s of sound in {t1-t0:.1f} s')
  lines=[t0]+[x for x,_ in list(n.out) if t0<=x<=t1]+[t1]; quiet=max(b-a for a,b in zip(lines,lines[1:])); ck('lines go on',quiet<5,f'longest pause {quiet:.1f} s')
  ck('new microphone opened',back is not None,back); ck('heard after it',heard(t,B,'The second microphone hears the purple elephant.',"elephant"))
  sh('sudo','kill','-STOP',pid); t0=time.time()   # for good: the take ends by itself, with its text
  try: t.p.wait(100)
  except subprocess.TimeoutExpired: pass
  finally: sh('sudo','kill','-CONT',pid)
  took=time.time()-t0; ck('ends by itself',t.p.poll() is not None and took>50,f'{took:.0f} s')
  for x in (t,n):
    if x.p.poll() is None: x.p.kill()
  ck('keeps its text','elephant' in t.p.stdout.read().decode().lower()); finish()
if part=='named':
  quit()
  for k in range(8):
    default(B); t=Take('--device',A,aec=False); T=time.time(); ok=t.wait('^mic: '+A,T,12) is not None
    if not ok: diag('named'); ok=t.wait('^mic: '+A,T,60) is not None
    for _ in range(3): default(A); time.sleep(.3); default(B); time.sleep(.3)
    time.sleep(3); t0=time.time(); t.stop(); d=time.time()-t0; ck(f'named {k}',ok and d<30,(round(d,1),[l for _,l in t.out if 'mic: ' in l]))
    if d>50: quit()
  finish()
for aec in {'aecoff':(False,),'aecon':(True,)}.get(part,()):
    tag=f'echo cancellation {"wanted" if aec else "off"}:'; quit(aec); default(A); t=Take(aec=aec); time.sleep(3); t.stop(); t=Take('--device','default',aec=aec); T=time.time()
    w=t.wait('^mic: '+A,T,120); ck(tag+' names the first device',w is not None,w)
    if w is None: print(t.out[-5:]); t.stop(); continue
    ck(tag+' first device heard',heard(t,A,'The first microphone hears the yellow bicycle.','bicycle'))
    n=time.time(); default(B); w=t.wait('^mic: '+B,n,20); w is None and diag('switch'); ck(tag+' new default within 4 s',w is not None and w<4,w)
    (ck if not aec else (lambda n,ok: print('INFO',n,ok,flush=True)))(tag+' second device heard',heard(t,B,'The second microphone hears the purple elephant.','elephant'))
    if aec:   # the 16-channel device is very quiet with echo cancellation: judge the way back
        n=time.time(); default(A); w=t.wait('^mic: '+A,n,20); ck(tag+' back within 4 s',w is not None and w<4,w); ck(tag+' first device heard again',heard(t,A,'After the switch we hear the orange tractor.','tractor')); default(B); t.wait('^mic: '+B,n,20)
    n=time.time(); say(A,'Nobody should hear the green umbrella.'); time.sleep(12); ck(tag+' old device not heard',t.wait('umbrella',n,1) is None)
    if not aec:
        n=time.time(); sh('sudo','killall','coreaudiod'); time.sleep(6); print('  default after restart',sh('SwitchAudioSource','-c','-t','input'))
        ck(tag+' goes on after the sound system restarted',heard(t,B,'After the crash we still hear the orange tractor.','tractor'))
    f=t.stop(); print('   final:',f.strip()); ck(tag+' one take with all',all(x in f.lower() for x in ('bicycle','tractor' if aec else 'elephant')))
if part in ('aecoff','aecon'): finish()
quit(); default(B); t=Take('--device',A,aec=False); T=time.time(); ck('named device used',t.wait('^mic: '+A,T,60) is not None)
default(A); default(B); time.sleep(3); ck('named device heard',heard(t,A,'The named microphone hears the silver kettle.','kettle')); ck('named device kept',sum('mic: ' in l for _,l in t.out)==1,[l for _,l in t.out if 'mic: ' in l]); t.stop()
quit(); default(A); t=Take('--device','No Such Microphone',aec=False); T=time.time(); ck('missing name: default',t.wait('^mic: '+A,T,60) is not None); t.stop()
quit(True); default(B); t=Take('--device',A,aec=True); T=time.time(); ck('named device used, echo cancellation',t.wait('^mic: '+A,T,60) is not None); ck('named device heard, echo cancellation',heard(t,A,'The named microphone hears the silver kettle.','kettle')); t.stop()
quit(); t=Take(aec=False); T=time.time(); time.sleep(8); ck('no mic lines without the option',not any('mic: ' in l for _,l in t.out)); t.stop()
finish()
