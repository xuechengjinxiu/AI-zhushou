"""Regression probe: interrupt then empty-input continuation, using a local fake model only."""
import sys,json,os,queue,subprocess,tempfile,threading,time,http.server
from pathlib import Path
class Endpoint(http.server.BaseHTTPRequestHandler):
    bodies=[]
    def log_message(self,*_):pass
    def do_POST(self):
        body=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        self.bodies.append(body)
        self.send_response(200);self.send_header('Content-Type','text/event-stream');self.end_headers()
        r={'id':f'resp_{len(self.bodies)}','object':'response','status':'in_progress','output':[]}
        def event(t,data):
            self.wfile.write(('event: '+t+'\ndata: '+json.dumps({'type':t,**data})+'\n\n').encode());self.wfile.flush()
        try:
            event('response.created',{'response':r})
            if len(self.bodies)==1:time.sleep(2)
            event('response.completed',{'response':{**r,'status':'completed','usage':{'input_tokens':1,'output_tokens':1,'total_tokens':2}}})
        except (BrokenPipeError,ConnectionResetError):pass
s=http.server.ThreadingHTTPServer(('127.0.0.1',0),Endpoint)
threading.Thread(target=s.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory() as d:
 root = Path(__file__).resolve().parents[3]
 binary = root / 'work/codex-server/codex-app-server'
 windows = '--windows' in sys.argv or sys.platform == 'win32'
 under_wine = windows and sys.platform != 'win32'
 wine = root / 'work/toolchains/wine-stable-11.0_1/Wine Stable.app/Contents/Resources/wine/bin/wine'
 if windows:
  binary = root / 'work/windows-app/vendor/codex-runtime/package/vendor/x86_64-pc-windows-msvc/bin/codex.exe'
 args=([str(wine)] if under_wine else [])+[str(binary),'app-server','--stdio']
 cwd = ('Z:' + d.replace('/', '\\')) if under_wine else d
 env={**os.environ,'CODEX_HOME':cwd,'LOCAL_TEST_TOKEN':'dummy'}
 if under_wine: env.update(WINEPREFIX=str(root / 'work/windows-wine-prefix'),WINEDEBUG='-all')
 for k,v in {'model':'"glm-5.3-flash"','model_provider':'"local_test"','model_providers.local_test.name':'"local"','model_providers.local_test.base_url':f'"http://127.0.0.1:{s.server_port}/v1"','model_providers.local_test.wire_api':'"responses"','model_providers.local_test.env_key':'"LOCAL_TEST_TOKEN"'}.items():args+=['-c',f'{k}={v}']
 p=subprocess.Popen(args,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True,env=env)
 q=queue.Queue()
 def read(process):
  for line in process.stdout:
   try:q.put(json.loads(line))
   except ValueError:pass
 threading.Thread(target=read,args=(p,),daemon=True).start()
 def send(i,m,params):
  p.stdin.write(json.dumps({'id':i,'method':m,'params':params})+'\n');p.stdin.flush()
 def wait(match):
  end=time.monotonic()+(120 if windows else 15)
  while time.monotonic()<end:
   try:a=q.get(timeout=1)
   except queue.Empty:
    if p.poll() is not None:raise AssertionError("server exited before response")
    continue
   if a.get('error'):raise AssertionError(a)
   if match(a):return a
  raise AssertionError('timeout')
 try:
  send(1,'initialize',{'clientInfo':{'name':'pause_probe','version':'1'},'capabilities':{'experimentalApi':True}});wait(lambda a:a.get('id')==1)
  p.stdin.write('{"method":"initialized"}\n');p.stdin.flush()
  send(2,'thread/start',{'cwd':cwd,'approvalPolicy':'never','sandbox':'read-only'});t=wait(lambda a:a.get('id')==2)['result']['thread']['id']
  send(3,'turn/start',{'threadId':t,'input':[{'type':'text','text':'Finish this task'}]});r=wait(lambda a:a.get('id')==3)['result']['turn']['id']
  end=time.monotonic()+8
  while not Endpoint.bodies and time.monotonic()<end:time.sleep(.05)
  send(4,'turn/interrupt',{'threadId':t,'turnId':r});wait(lambda a:a.get('method')=='turn/completed')
  # The desktop replaces its server on pause; resume must survive that too.
  p.terminate();p.wait()
  p=subprocess.Popen(args,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.DEVNULL,text=True,env=env)
  q=queue.Queue()
  threading.Thread(target=read,args=(p,),daemon=True).start()
  send(10,'initialize',{'clientInfo':{'name':'pause_probe','version':'1'},'capabilities':{'experimentalApi':True}});wait(lambda a:a.get('id')==10)
  p.stdin.write('{"method":"initialized"}\n');p.stdin.flush()
  send(11,'thread/resume',{'threadId':t});wait(lambda a:a.get('id')==11)
  send(5,'turn/start',{'threadId':t,'input':[]});print('continue result',wait(lambda a:a.get('id')==5))
  status=wait(lambda a:a.get('method')=='turn/completed')['params']['turn']['status']
  print('continue completed',status);assert status=='completed'
  print('model requests',len(Endpoint.bodies))
  send(6,'thread/read',{'threadId':t,'includeTurns':True});history=wait(lambda a:a.get('id')==6)['result']['thread']
  users=[i for turn in history['turns'] for i in turn['items'] if i['type']=='userMessage']
  print('user messages',len(users));assert len(Endpoint.bodies)==2 and len(users)==1
  print('PASS empty-input continuation executes without adding a user prompt')
 finally:p.terminate();p.wait();s.shutdown()
