# `wstt record --standby` with the real spotter and model. Usage: standby.py WSTT  (WSTT_TRACE=1)
# Speech in standby must cost no model run; a start word wakes; nothing after it is lost; `standby` on stdin rests again.
import array,os,random,re,subprocess,sys,threading,time,wave
W=sys.argv[1]; OUT=os.environ['OUT']; R=16000; LOG=os.path.expanduser('~/.config/wstt/serve.log'); random.seed(5); bad=0
def say(t,v='Samantha'):
    subprocess.run(['say','-v',v,'-o','/tmp/sb.wav','--data-format=LEI16@16000',t],check=True)
    with wave.open('/tmp/sb.wav') as w: return [x/32768 for x in array.array('h',w.readframes(w.getnframes()))]
def q(s): return [random.gauss(0,.0004) for _ in range(int(s*R))]
def runs(): return open(LOG,errors='replace').read().count('trace: mlx') if os.path.exists(LOG) else 0
raw=[]
def take(x,script,args=('--standby','ATTENTION,TORNADO')):
    """script: list of [regex of a line, command]; each command is written once, when its line appears (HIT is the last kws time)"""
    with wave.open('/tmp/t.wav','wb') as w: w.setparams((1,2,R,0,'NONE','')); w.writeframes(array.array('h',[round(max(-1,min(1,v))*32767) for v in x]).tobytes())
    p=subprocess.Popen([W,'record','--input','/tmp/t.wav','--no-clipboard','--language','en',*args],stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE)
    t0=time.time(); buf=b''; out=[]; hit='0'; todo=list(script); raw.clear()
    while True:
        d=os.read(p.stderr.fileno(),65536)
        if not d: break
        raw.append((round(time.time()-t0,2),d)); buf+=d; *whole,buf=re.split(rb'\r\x1b\[2K|\n',buf)
        for l in whole:
            l=l.decode('utf8','replace')
            if not l.strip(): continue
            out.append((time.time()-t0,l,runs()))
            m=re.match(r'kws: \w+ t=([\d.]+)',l); hit=m[1] if m else hit
            if todo and re.search(todo[0][0],l): p.stdin.write((todo.pop(0)[1].replace('HIT',hit)+'\n').encode()); p.stdin.flush()
    final=p.stdout.read().decode().strip(); p.wait(); return out,final
def ck(name,ok,detail=''):
    global bad; bad+=not ok; print('PASS' if ok else 'FAIL',name,detail,flush=True)
def show(o): 
    for t,l,n in o: print(f'   {t:6.2f} runs {n} {l[:200]}')
take(q(1),[])
for _ in range(240):
    if 'models ready' in open(LOG,errors='replace').read(): break
    time.sleep(.5)
time.sleep(3)                         # loads the model
talk=say('We looked at the old bridge this morning, and nobody wanted to walk over it in the rain. ')
a=runs(); o,f=take(q(2)+talk+q(2)+talk+q(8),[]); b=runs(); a=o[0][2]; show(o)   # a run logged before the take's first line is the warm-up
ck('no model run in standby',a==b,f'{b-a} runs in {len(q(2)+talk+q(2)+talk+q(8))/R:.0f} s with speech')
ck('no text in standby',f=='' and not any(l.startswith('seg:') for _,l,_ in o),repr(f))
ck('starts in standby',any(l=='mode: standby 0.000' for _,l,_ in o)); ck('speech lines',[l.split()[1] for _,l,_ in o if l.startswith('speech:')][:2]==['start','end'])
o,f=take(q(2)+[random.uniform(-.1,.1) for _ in range(3*R)]+q(3)+[random.uniform(-.3,.3)*(i%4000<300) for i in range(4*R)]+q(2),[]); show(o); ck('loud noise and clicks are not speech',not any(l.startswith('speech:') for _,l,_ in o))
for v in ('Samantha','Daniel'):
    x=q(4)+talk+q(1.5)+say('So that was the bridge. Attention. Please move the blue chair next to the window.',v)+q(1.2)+say('Tomato.',v)+q(3)+talk+q(6)
    o,f=take(x,[[r'^kws: TOMATO','standby HIT']]); show(o); print('   final:',f)
    open(f'{OUT}/summary_raw_{v}.txt','w').write(''.join(f'RAW {v} {t} {d!r}\n' for t,d in raw))
    kw=[(t,l) for t,l,_ in o if l.startswith('kws: ATTENTION')]; live=[(t,l) for t,l,_ in o if l.startswith('mode: live')]
    ck(v+' the word wakes the model',bool(kw) and bool(live))
    D=[(t,float(l.split()[1])) for t,l,_ in o if l.startswith('done: ')]; ck(v+' done never goes back',bool(D) and [d for _,d in D]==sorted(d for _,d in D),[d for _,d in D])
    end=[float(l.split('t=')[1]) for _,l,_ in o if l.startswith('kws: TOMATO')]
    if end:
        i=next((i for i,(_,l,_) in enumerate(o) if l.startswith('done: ') and float(l.split()[1])>=end[0]),None)
        before=' '.join(l for _,l,_ in o[:i] if not re.match(r'(kws|mode|speech|done|lost):',l)) if i is not None else ''
        ck(v+' the text is whole when done passes the end word',bool(re.search(r'blue chair next to the window',before)),i is not None and round(o[i][0],2))
    ck(v+' words after it arrive',bool(re.search(r'blue chair next to the window',f)))
    if kw: 
        text=next((t for t,l,_ in o if t>kw[0][0] and re.search(r'attention|blue|please',l,re.I) and not l.startswith(('kws','mode','speech'))),None); print('   word to first text:',text and round(text-kw[0][0],2),'s')
    st=[(t,n) for t,l,n in o if l.startswith('mode: standby') and float(l.split()[2])>0]   # not the one the take starts with
    ck(v+' rests again',bool(st)); 
    if st: end=o[-1][2]; ck(v+' at most 2 runs after standby',end-st[0][1]<=2,str(end-st[0][1])); ck(v+' later speech gives no text',f.lower().count('bridge')<=1,f)
o,f=take(q(6)+say('Please move the blue chair next to the window.')+q(2),[['.','live']]); show(o); ck('opened by hand',bool(re.search('blue chair',f)),f)
o,f=take(q(1)+say('Please move the blue chair next to the window.')+q(1),[],()); ck('without the option as before','blue chair' in f and not any(l.startswith('mode') for _,l,_ in o),f)
print('RESULT','FAIL' if bad else 'PASS',bad)
sys.exit(bad>0)
