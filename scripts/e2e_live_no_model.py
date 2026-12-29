# `wstt record --no-model`: no large model in memory, words, speech lines and the pipe still work; the model comes and goes with a job. Usage: nomodel.py WSTT, GitHub's Mac, BlackHole 2ch.
import os,re,subprocess,sys,threading,time
W=sys.argv[1]; OUT=os.environ['OUT']; bad=0; LOG=os.path.expanduser('~/.config/wstt/serve.log'); A='BlackHole 2ch'
def sh(*a,t=120): return subprocess.run(a,capture_output=True,text=True,timeout=t,stdin=subprocess.DEVNULL).stdout
def ck(n,ok,d=''):
    global bad; bad+=not ok; print('PASS' if ok else 'FAIL',n,d,flush=True)
def pid(): return (sh('pgrep','-f','wstt serve').split() or [''])[0]
def mem():
    m=re.search(r'phys_footprint: ([\d.]+) (\w+)',sh('sudo','footprint',pid())); return float(m[1])*{'KB':.001,'MB':1,'GB':1000}[m[2]] if m else -1
def cpu():
    m=re.search(r'(?:(\d+):)?(\d+):([\d.]+)',sh('ps','-o','time=','-p',pid())); return int(m[1] or 0)*3600+int(m[2])*60+float(m[3])
def log(): return open(LOG,errors='replace').read()
class Take:
    def __init__(s,*a):
        s.p=subprocess.Popen([W,'record','--no-clipboard','--language','en',*a],stdout=subprocess.PIPE,stderr=subprocess.PIPE,stdin=subprocess.DEVNULL); s.out=[]; threading.Thread(target=s.read,daemon=True).start()
    def read(s):
        buf=b''
        while d:=os.read(s.p.stderr.fileno(),65536):
            buf+=d; *w,buf=re.split(rb'\r\x1b\[2K|\n',buf); s.out+=[l.decode('utf8','replace') for l in w if l.strip()]
    def has(s,rx,limit=30):
        t=time.time()
        while time.time()-t<limit:
            for l in list(s.out):
                if re.search(rx,l): return l
            time.sleep(.1)
    def stop(s):
        s.p.send_signal(2)
        try: return s.p.communicate(timeout=60)[0].decode()
        except subprocess.TimeoutExpired: s.p.kill(); return 'HUNG'
def serve(*a):
    sh(W,'quit'); time.sleep(2); subprocess.Popen([W,'serve','--no-clipboard',*a],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=open(LOG,'a'),env=dict(os.environ,WSTT_MODEL_IDLE='15'))
    for _ in range(60):
        time.sleep(1)
        if 'idle' in sh(W,'status'): return
threading.Timer(1500,lambda:(print('RESULT FAIL time limit',flush=True),os._exit(1))).start()
hub=os.path.expanduser('~/.cache/huggingface/hub'); print('models before',os.listdir(hub) if os.path.isdir(hub) else [],flush=True)
sh('say','-v','Samantha','-o','/tmp/n.aiff','So that was the bridge. [[slnc 2000]] Attention! [[slnc 700]] Please move the blue chair next to the window. [[slnc 2500]] Tomato. [[slnc 1500]]')
sh('sox','/tmp/n.aiff','-r','16000','-c','1','/tmp/n.wav','pad','1','1'); secs=float(sh('soxi','-D','/tmp/n.wav')); sh('sox','-n','-r','16000','-c','1','/tmp/q.wav','synth','45','pinknoise','vol','0.002')
sh(W,'quit'); open(LOG,'w').close()
# 1. record starts the server itself: nothing to download but the small models
pipe='/tmp/np'; os.mkfifo(pipe); got=[]
def read():
    fd=os.open(pipe,os.O_RDONLY)
    while b:=os.read(fd,65536): got.append(b)
threading.Thread(target=read,daemon=True).start()
t=Take('--no-model','--input','/tmp/n.wav','--audio-to',pipe); t.has('speech_seconds',90); text=t.p.communicate(timeout=60)[0].decode(); print('  lines',t.out,flush=True)
ck('words',bool(t.has('kws: ATTENTION',1)) and bool(t.has('kws: TOMATO',1))); ck('no text',not text.strip() and not any(l.startswith(('seg:','done:','lost:')) for l in t.out),repr(text)); ck('first take exit 0',t.p.returncode==0)
n=sum(map(len,got))/32000; ck('pipe has the sound',abs(n-secs)<1.5,(round(n,2),round(secs,2)))
print('  footprint',mem(),'MB'); ck('small footprint',0<mem()<400,mem()); ck('model not loaded','models ready' not in log() and 'mlx device' not in log())
print('models after',os.listdir(hub) if os.path.isdir(hub) else [],flush=True); ck('large model not downloaded',not (os.path.isdir(hub) and any('qwen' in d.lower() for d in os.listdir(hub))))
t=Take('--no-model','--input','/tmp/n.wav'); t.has('speech_seconds',90); t.p.communicate(timeout=60); ck('speech lines',sum(l.startswith('speech: start') for l in t.out)>=2 and any(l.startswith('speech: end') for l in t.out),[l for l in t.out if 'speech:' in l])
# 2. cost
for name,f in (('silence','/tmp/q.wav'),):
    t=Take('--no-model','--input',f); time.sleep(5); a,b=cpu(),time.time(); time.sleep(25); print(f'COST no model, {name}: {100*(cpu()-a)/(time.time()-b):.1f} % of a core, {mem()} MB',flush=True); t.stop()
# 3. microphone with echo cancellation, and a job that needs the model meanwhile
print('setup',sh(W,'setup',t=600)[-200:].strip()); sh('SwitchAudioSource','-t','input','-s',A); sh('SwitchAudioSource','-t','output','-s','Null Audio Device')
serve('--no-model'); small=mem(); t=Take('--no-model','--device','default'); ck('microphone named',bool(t.has('^mic: '+A,40))); time.sleep(4)
sh('sox','/tmp/n.wav','-r','48000','-c','2','/tmp/n2.wav')
def play():
    try: subprocess.run(['sox','-q','/tmp/n2.wav','-t','coreaudio',A],timeout=40)
    except subprocess.TimeoutExpired: print('  TEST: playing hung')
play()
if not t.has('kws: ATTENTION',3): play()
ck('microphone: word',bool(t.has('kws: ATTENTION',5))); ck('microphone: speech line',bool(t.has('speech: start',2)),[l for l in t.out if 'speech' in l][:4])
a,b=cpu(),time.time(); time.sleep(20); print(f'COST no model, microphone with echo cancellation: {100*(cpu()-a)/(time.time()-b):.1f} % of a core, {mem()} MB',flush=True)
text=sh(W,'transcribe','/tmp/n.wav','--no-clipboard',t=300); big=mem(); ck('transcribe meanwhile','blue chair' in text.lower(),text.strip()[:120]); ck('model loaded for it',big>1500,big)
for _ in range(20):
    time.sleep(5)
    if 'releasing it' in log(): break
time.sleep(4); after=mem(); ck('model released again',after<small+700,(small,big,after))
text=sh(W,'transcribe','/tmp/n.wav','--no-clipboard',t=300); ck('loaded a second time','blue chair' in text.lower(),mem())
r=subprocess.run([W,'toggle'],capture_output=True,text=True); time.sleep(2); r2=subprocess.run([W,'toggle'],capture_output=True,text=True); ck('hotkey take meanwhile',r.returncode==0 and r2.returncode==0,(r.stdout.strip(),r2.stderr[-100:]))
n=len(t.out); play(); time.sleep(2); ck('still listening',any('kws: ATTENTION' in l for l in t.out[n:])); text=t.stop(); ck('take ends without text',not text.strip(),repr(text))
# 4. released while idle, then a normal server is as before
serve(); t=Take('--input','/tmp/n.wav'); text=t.p.communicate(timeout=300)[0].decode(); ck('normal take as before','blue chair' in text.lower() and any(l.startswith('seg:') for l in t.out),text.strip()[:120])
print('RESULT','PASS' if not bad else 'FAIL',bad,flush=True); print(''.join(open(LOG,errors='replace').readlines()[-25:])[:3000]); os._exit(bad>0)
