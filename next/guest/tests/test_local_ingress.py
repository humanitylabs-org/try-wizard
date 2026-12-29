#!/usr/bin/env python3
"""Run the actual ingress config with disposable HTTP upstreams, never a VM."""
import http.client,http.server,importlib.machinery,importlib.util,json,os,pathlib,shutil,socket,subprocess,sys,tempfile,threading,time,unittest
GUEST=pathlib.Path(__file__).parents[1]
CONFIG=GUEST/'overlay/opt/wizard/local-proxy.conf'
OWNER_INC=GUEST/'overlay/opt/wizard/local-proxy-owner.inc'
ROUTES=GUEST/'overlay/opt/wizard/bin/wizard-local-routes'
NGINX=shutil.which('nginx') or '/opt/homebrew/bin/nginx'
def load_routes():
 loader=importlib.machinery.SourceFileLoader('wizard_local_routes',str(ROUTES))
 spec=importlib.util.spec_from_loader(loader.name,loader);m=importlib.util.module_from_spec(spec);loader.exec_module(m);return m
class Upstream(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  if self.path.endswith('/redirect'):   # an app's redirect built from the Host it was given
   self.send_response(302);self.send_header('Location',f"https://{self.headers['Host']}/files/x");self.end_headers();return
  if self.path.endswith('/own-redirect'):   # an app on its own loopback address redirects to that address
   self.send_response(302);self.send_header('Location',f"http://{self.headers['Host']}/signed-in");self.end_headers();return
  self.send_response(200);self.end_headers()
  self.wfile.write(json.dumps({'port':self.server.server_port,'path':self.path,'login':self.headers.get('Tailscale-User-Login',''),'logins':self.headers.get_all('Tailscale-User-Login',[]),'fwd':self.headers.get('X-Forwarded-For',''),'origin':self.headers.get('Origin',''),'host':self.headers.get_all('Host',[])}).encode())
 def log_message(self,*args):pass
def serve():
 s=http.server.ThreadingHTTPServer(('127.0.0.1',0),Upstream);threading.Thread(target=s.serve_forever,daemon=True).start();return s
class Routes(unittest.TestCase):
 def setUp(self):self.m=load_routes()
 def test_owner_is_the_nodes_tailnet_login(self):
  status={'Self':{'UserID':7},'User':{'7':{'LoginName':'owner@example.com'},'8':{'LoginName':'other@example.com'}}}
  self.assertEqual(self.m.owner_login(status),'owner@example.com')
  self.assertEqual(self.m.owner_login({}),'')
  self.assertEqual(self.m.owner_login({'Self':{'UserID':7},'User':{'7':{'LoginName':'a";b'}}}),'')
 def test_only_the_shell_ports_box_local_handlers(self):
  serve={'Web':{'wizard.example-tailnet.ts.net:8796':{'Handlers':{'/':{'Proxy':'http://127.0.0.1:8796'},'/files/':{'Proxy':'http://127.0.0.1:8794/files/'},
   '/wizard-os-home/store-install':{'Proxy':'http://127.0.0.1:7791'},'/far/':{'Proxy':'http://203.0.113.9:80'},'/bad path/':{'Proxy':'http://127.0.0.1:1'}}},
   'wizard.example-tailnet.ts.net:8799':{'Handlers':{'/x/':{'Proxy':'http://127.0.0.1:8799'}}}}}
  self.assertEqual(self.m.handlers(serve,8796),[('/wizard-os-home/store-install','http://127.0.0.1:7791'),('/files/','http://127.0.0.1:8794/files/')])
 def test_shell_owner_is_the_one_the_service_knows(self):
  # try-wizard#208: the 0.4.0 disk's Agent Service (every fresh Mac) accepts only its compose owner list as the owner;
  # the door's empty (or tailnet) login got every window call refused with access_required, the Host's lease too.
  with tempfile.TemporaryDirectory() as td:
   disk=pathlib.Path(td)/'docker-compose.yml'
   disk.write_text('services:\n  wizard-shell:\n    environment:\n      WIZARD_APP_TRUSTED_PROXY_IPS: 172.19.0.1\n'
                   '      WIZARD_APP_OWNER_LOGINS: owner@wizard.local\n      WIZARD_AUTH_MODE: none\n')
   listed=pathlib.Path(td)/'listed.yml'
   listed.write_text('services:\n  wizard-shell:\n    environment:\n      - "WIZARD_APP_OWNER_LOGINS=Owner@Example.com, owner@wizard.local"\n')
   none=pathlib.Path(td)/'none.yml';none.write_text('services:\n  wizard-shell:\n    environment:\n      WIZARD_AUTH_MODE: none\n')
   self.assertEqual(self.m.service_owners([pathlib.Path(td)/'missing.yml',disk]),['owner@wizard.local'])
   self.assertEqual(self.m.service_owners([listed]),['owner@example.com','owner@wizard.local'])
   self.assertEqual(self.m.service_owners([none,pathlib.Path(td)/'missing.yml']),[])
  self.assertEqual(self.m.shell_login('',['owner@wizard.local']),'owner@wizard.local')                  # fresh Mac
  self.assertEqual(self.m.shell_login('me@example.com',['owner@wizard.local']),'owner@wizard.local')    # tailnet not listed
  self.assertEqual(self.m.shell_login('Me@Example.com',['me@example.com','owner@wizard.local']),'Me@Example.com')
  self.assertEqual(self.m.shell_login('me@example.com',[]),'me@example.com')                            # no list: as before
  self.assertEqual(self.m.shell_login('',[]),'')
  self.assertIn('include /run/wizard-local-proxy/owner.conf;',self.m.location('/files/','http://127.0.0.1:8794/files/'))
  self.assertNotIn('include /run/wizard-local-proxy/owner.conf',OWNER_INC.read_text())   # each location names its own owner, never two logins
  self.assertEqual(CONFIG.read_text().count('include /run/wizard-local-proxy/shell-owner.conf;'),3)
 def test_main_writes_both_owner_files(self):
  with tempfile.TemporaryDirectory() as td:
   compose=pathlib.Path(td)/'c.yml';compose.write_text('      WIZARD_APP_OWNER_LOGINS: owner@wizard.local\n')
   m=self.m;m.OUT=pathlib.Path(td)/'run';m.SHELL_COMPOSE=[compose];m.tailscale_json=lambda *a:{};m.shell_port=lambda:8796
   m.main()
   # try-wizard#296: before a Tailscale sign-in the window names the Mac's local owner, the one the App Manager's
   # Store listener takes from this door until then (wam store_install.MAC_WINDOW_OWNER).
   self.assertIn('Tailscale-User-Login "owner@wizard.local";',(m.OUT/'owner.conf').read_text())
   self.assertIn('Tailscale-User-Login "owner@wizard.local";',(m.OUT/'shell-owner.conf').read_text())
 def test_store_and_updates_are_routed_before_a_tailscale_sign_in(self):
  # try-wizard#296: a fresh Mac's Serve is empty until the owner signs in to Tailscale, so the window answered 404 for
  # every Store and Updates path (Settings Store, Updates, disk status, feature switches). The App Manager's own mount
  # is routed anyway, with the window's own Origin and Host; once Serve has the row, Serve's row is the only one.
  with tempfile.TemporaryDirectory() as td:
   m=self.m;m.OUT=pathlib.Path(td)/'run';m.SHELL_COMPOSE=[];m.shell_port=lambda:8796
   m.tailscale_json=lambda *a:{}
   m.main()
   routes=(m.OUT/'routes.conf').read_text()
   self.assertEqual(routes.count('location '),2)
   self.assertIn('location ~ ^/wizard\\-os\\-home/store\\-install(/.*)?$ {',routes)
   # try-wizard#308: the Store's app list and installed apps (the App Manager's Store data service, path kept).
   self.assertIn('location ~ ^/wizard\\-os\\-home/store\\-data(/.*)?$ {',routes)
   self.assertIn('proxy_pass http://127.0.0.1:9584/wizard-os-home/store-data$wz_rest$is_args$args;',routes)
   self.assertIn('proxy_pass http://127.0.0.1:7791$wz_rest$is_args$args;',routes)
   self.assertIn('include /run/wizard-local-proxy/owner.conf;',routes)
   self.assertIn('proxy_set_header Origin $http_origin;',routes)
   self.assertIn('proxy_set_header Host $http_host;',routes)
   self.assertNotIn('$wz_serve_origin',routes)
   # Signed in, Serve's own row (Serve's origin and Host) and nothing else.
   serve={'Web':{'box.example-tailnet.ts.net:8796':{'Handlers':{'/':{'Proxy':'http://127.0.0.1:8796'},
    '/wizard-os-home/store-install':{'Proxy':'http://127.0.0.1:7791'},
    '/wizard-os-home/store-data':{'Proxy':'http://127.0.0.1:9584/wizard-os-home/store-data'}}}}}
   m.tailscale_json=lambda *a:(serve if a==('serve','status') else {'Self':{'UserID':1},'User':{'1':{'LoginName':'me@example.com'}}})
   m.main()
   routes=(m.OUT/'routes.conf').read_text()
   self.assertEqual(routes.count('location '),2)
   self.assertNotIn('Origin $http_origin',routes)
   self.assertIn('proxy_set_header Origin $wz_serve_origin;',routes)
   self.assertIn('Tailscale-User-Login "me@example.com";',(m.OUT/'owner.conf').read_text())
   # Signed in but Serve not published yet (the App Manager publishes a moment later): the Store still answers.
   m.tailscale_json=lambda *a:({} if a==('serve','status') else {'Self':{'UserID':1},'User':{'1':{'LoginName':'me@example.com'}}})
   m.main()
   self.assertIn('127.0.0.1:7791',(m.OUT/'routes.conf').read_text())
   self.assertIn('127.0.0.1:9584',(m.OUT/'routes.conf').read_text())
 def test_same_serve_table_writes_the_same_routes_in_every_process(self):
  # A set's order differs per process (PYTHONHASHSEED): equal-length mounts came out shuffled, so the 30 s timer
  # rewrote routes.conf and reloaded nginx on most runs (269 reloads in 3 h on a Mac).
  serve={'Web':{'box.example-tailnet.ts.net:8796':{'Handlers':{f'/{n}/':{'Proxy':f'http://127.0.0.1:{9000+i}'} for i,n in enumerate(['aa','bb','cc','dd','ee','ff'])}}}}
  code=('import importlib.machinery,importlib.util,json\n'
        f'l=importlib.machinery.SourceFileLoader("r",{str(ROUTES)!r});s=importlib.util.spec_from_loader("r",l);m=importlib.util.module_from_spec(s);l.exec_module(m)\n'
        f'print(json.dumps(m.handlers({serve!r},8796)))')
  outs={subprocess.run([sys.executable,'-c',code],env={**os.environ,'PYTHONHASHSEED':str(seed)},capture_output=True,text=True,check=True).stdout for seed in range(8)}
  self.assertEqual(len(outs),1,outs)
 def test_routes_follow_the_app_managers_publish_not_only_the_timer(self):
  # A just-installed app opened before the next 30 s tick had no window route: the shell answered its path and the
  # Agent Service refused the window's owner header ("This app opens here only on the box's own Wizard address.").
  unit=(GUEST/'overlay/etc/systemd/system/wizard-local-routes.path').read_text()
  for line in ('PathChanged=/var/lib/tailscale/tailscaled.state','PathChanged=/home/wizard/.wizard-os/links.json','PathChanged=/home/wizard/.wizard-os/apps.json',
               'Unit=wizard-local-routes.service','WantedBy=paths.target'):
   self.assertIn(line,unit.splitlines())
  self.assertIn("'etc/systemd/system/wizard-local-routes.path'",(GUEST/'build-code-payload.py').read_text())
  service=(GUEST/'overlay/etc/systemd/system/wizard-local-routes.service').read_text().splitlines()
  # Several writes per Store install: systemd's start limit (5 in 10 s) must never turn the path unit off.
  self.assertIn('StartLimitIntervalSec=0',service)
  self.assertIn('ExecStart=/opt/wizard/bin/wizard-local-routes --until-settled',service)
 def test_a_publish_during_a_copy_is_copied_too(self):
  # systemd drops a path event that comes while the service runs. One Store install writes apps.json (the run starts,
  # Serve has no route yet), then Serve + links.json during that run: the copy must go again, or the route waited 30 s.
  with tempfile.TemporaryDirectory() as td:
   td=pathlib.Path(td);links=td/'links.json';apps=td/'apps.json';links.write_text('{}');apps.write_text('{}')
   m=self.m;m.OUT=td/'run';m.SHELL_COMPOSE=[];m.shell_port=lambda:8796;m.PUBLISHED=[links,apps];m.QUIET_SECONDS=0.3
   reloads=td/'reloads';m.RELOAD_CMD=[sys.executable,'-c',f'open({str(reloads)!r},"a").write("r")']
   serve={'Web':{'box.example-tailnet.ts.net:8796':{'Handlers':{'/files/':{'Proxy':'http://127.0.0.1:8794/files/'}}}}}
   reads=[]
   def ts(*a):
    if a==('status',):return {'Self':{'UserID':1},'User':{'1':{'LoginName':'owner@wizard.local'}}}
    reads.append(1);seen=json.loads(json.dumps(serve))
    if len(reads)==1:   # the App Manager publishes right after this first copy read Serve
     serve['Web']['box.example-tailnet.ts.net:8796']['Handlers']['/wizardos-tracker/']={'Proxy':'http://127.0.0.1:9796'}
     links.write_text('{"tracker":1}')
    return seen
   m.tailscale_json=ts
   m.main(['--until-settled'])
   self.assertEqual(len(reads),2)
   self.assertIn('wizardos\\-tracker',(m.OUT/'routes.conf').read_text())
   self.assertEqual(reloads.read_text(),'rr')   # the first copy's files, then the tracker route
   m.main(['--until-settled'])                  # nothing changed: one copy, no reload
   self.assertEqual(len(reads),3)
   self.assertEqual(reloads.read_text(),'rr')
   # A publish just after a copy (the App Manager's Serve call is slow) lands while the service still runs: caught too.
   def later():
    serve['Web']['box.example-tailnet.ts.net:8796']['Handlers']['/late/']={'Proxy':'http://127.0.0.1:9797'}
    apps.write_text('{"late":1}')
   threading.Timer(0.1,later).start()
   m.main(['--until-settled'])
   self.assertEqual(len(reads),5)
   self.assertIn('late/',(m.OUT/'routes.conf').read_text())
   self.assertEqual(reloads.read_text(),'rrr')
 def test_window_host_follows_serve_origin_or_stays(self):
  self.assertIn('set $wz_served_host "box.example-tailnet.ts.net:8796";',self.m.shell_conf(8796,'https://box.example-tailnet.ts.net:8796'))
  self.assertIn('set $wz_served_host $http_host;',self.m.shell_conf(8796,''))
  self.assertIn('proxy_set_header Host $wz_serve_host;',self.m.location('/files/','http://127.0.0.1:8794/files/'))
  self.assertNotIn('proxy_set_header Host',OWNER_INC.read_text())   # one Host line per location, never two
class Ingress(unittest.TestCase):
 def test_setup_shell_uses_public_authority_not_transport_port(self):
  import ast, asyncio
  from urllib.parse import urlsplit
  tree=ast.parse((CONFIG.parent/'setup/server.py').read_text())
  function=next(node for node in tree.body if isinstance(node,ast.AsyncFunctionDef) and node.name=='shell')
  namespace={'Any':object,'urlsplit':urlsplit,'PUBLIC_UX_ORIGIN':'http://127.0.0.1:48023','SHELL_ORIGIN':'http://127.0.0.1:8924',
   'shell_token_headers':lambda:{}}   # the box's shell token (read from a file) is not part of this check
  calls=[]
  async def request(*args):calls.append(args);return (200,{'ok':True})
  namespace['_request']=request
  exec(compile(ast.Module(body=[function],type_ignores=[]),'<production-shell>','exec'),namespace)
  asyncio.run(namespace['shell']('GET','/wizard/v1/agents'))
  self.assertEqual(calls[0][1],'http://127.0.0.1:8924/wizard/v1/agents')
  self.assertEqual(calls[0][3]['Host'],'127.0.0.1:48023')
 @unittest.skipUnless(pathlib.Path(NGINX).exists(),'nginx not installed')
 def test_exact_authorities_owner_injection_and_serve_paths(self):
  m=load_routes()
  with tempfile.TemporaryDirectory() as td:
   root=pathlib.Path(td);run=root/'run';run.mkdir()
   shell,store,files=serve(),serve(),serve()
   with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
   rows=m.handlers({'Web':{'box.example-tailnet.ts.net:8796':{'Handlers':{'/':{'Proxy':'http://127.0.0.1:8796'},
    '/wizard-os-home/store-install':{'Proxy':f'http://127.0.0.1:{store.server_port}'},'/files/':{'Proxy':f'http://127.0.0.1:{files.server_port}/files/'}}}}},8796)
   (run/'routes.conf').write_text(''.join(m.location(a,b) for a,b in rows).replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
    .replace('/run/wizard-local-proxy/',f'{run}/'))
   (run/'owner.conf').write_text('proxy_set_header Tailscale-User-Login "owner@example.com";\n')
   (run/'shell-owner.conf').write_text('proxy_set_header Tailscale-User-Login "owner@wizard.local";\n')
   (run/'shell.conf').write_text(m.shell_conf(shell.server_port,'https://box.example-tailnet.ts.net:8796'))
   (root/'owner.inc').write_text(OWNER_INC.read_text().replace('/run/wizard-local-proxy/',f'{run}/'))
   text=(CONFIG.read_text().replace('/run/wizard-local-proxy.pid',str(root/'nginx.pid')).replace('user root root;','')
    .replace('/run/wizard-local-proxy/',f'{run}/').replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
    .replace('127.0.0.1:8924',f'127.0.0.1:{port}').replace('127.0.0.1:8798',f'127.0.0.1:{shell.server_port}'))
   (root/'nginx.conf').write_text(text)
   process=subprocess.Popen([NGINX,'-p',td,'-c',str(root/'nginx.conf'),'-g','daemon off;'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
   try:
    for _ in range(80):
     try:
      with socket.create_connection(('127.0.0.1',port),timeout=.1):break
     except OSError:time.sleep(.05)
    def request(host,path='/wizard/v1/agents',headers=None):
     c=http.client.HTTPConnection('127.0.0.1',port,timeout=2);c.request('GET',path,headers={'Host':host,**(headers or {})});r=c.getresponse();out=(r.status,r.read());c.close()
     return out[0],(json.loads(out[1]) if out[0]==200 else None)
    class UnixHTTP(http.client.HTTPConnection):
     def connect(self):
      self.sock=socket.socket(socket.AF_UNIX);self.sock.connect(str(run/'window.sock'))
    def window(path,headers):
     c=UnixHTTP('localhost',timeout=2);c.request('GET',path,headers={'Host':'127.0.0.1:48023',**headers});r=c.getresponse();out=json.loads(r.read());c.close();return out
    for host in ['attacker.test','attacker.test:48023','127.0.0.1','127.0.0.1:9999','localhost:9999','[::1]:48023']:
     self.assertEqual(request(host)[0],421,host)
    st,body=request('127.0.0.1:48023',headers={'Tailscale-User-Login':'attacker@example.com','X-Forwarded-For':'203.0.113.9'})
    self.assertEqual((st,body['port'],body['login'],body['fwd']),(200,shell.server_port,'owner@wizard.local',''))
    # wizard-os#133 (18 Nov): any VM program can open guest loopback, so it reaches the shell port only, never Serve's
    # other listeners (Store/Updates, Files, ...): those paths go to the shell, which has no such route.
    for path in ['/wizard-os-home/store-install/_updates?x=1','/wizard-os-home/store-install','/files/a/b.txt']:
     st,body=request('127.0.0.1:48023',path,{'Origin':'https://box.example-tailnet.ts.net:8796'})
     self.assertEqual((st,body['port'],body['path']),(200,shell.server_port,path),path)
    # The Mac window gets the whole table.
    body=window('/wizard-os-home/store-install/_updates?x=1',{})
    self.assertEqual((body['port'],body['path'],body['login']),(store.server_port,'/_updates?x=1','owner@example.com'))
    self.assertEqual(window('/wizard-os-home/store-install',{})['path'],'/')
    self.assertEqual(window('/wizard-os-home/store-installer',{})['port'],shell.server_port)
    body=window('/files/a/b.txt',{})
    self.assertEqual((body['port'],body['path']),(files.server_port,'/files/a/b.txt'))
    self.assertEqual(request('localhost:48023')[0],404)
    st,body=request('localhost:48023','/apps/test/')
    self.assertEqual((st,body['login']),(200,'owner@wizard.local'))
    # try-wizard#208: the shell port gets the Service's owner from the window too (one login, never two).
    body=window('/wizard/v1/maintenance',{'Tailscale-User-Login':'attacker@example.com'})
    self.assertEqual((body['port'],body['login'],body['fwd']),(shell.server_port,'owner@wizard.local','wizard-mac-window'))
    # Guest loopback is never the owner's device: no hop for the App Manager, Origin untouched.
    st,body=request('127.0.0.1:48023','/wizard/v1/agents',{'Origin':'http://127.0.0.1:48023'})
    self.assertEqual((body['port'],body['fwd'],body['origin']),(shell.server_port,'','http://127.0.0.1:48023'))
    # The Mac window's root-only socket is: named hop, and a same-origin write gets Serve's origin on Serve's routes.
    body=window('/wizard-os-home/store-install/_updates',{'Origin':'http://127.0.0.1:48023','X-Forwarded-For':'203.0.113.9'})
    self.assertEqual((body['port'],body['fwd'],body['origin']),(store.server_port,'wizard-mac-window','https://box.example-tailnet.ts.net:8796'))
    self.assertEqual(window('/wizard-os-home/store-install/_updates',{'Origin':'https://attacker.test'})['origin'],'https://attacker.test')
    body=window('/wizard/v1/agents',{'Origin':'http://127.0.0.1:48023'})
    self.assertEqual((body['port'],body['fwd'],body['origin']),(shell.server_port,'wizard-mac-window','http://127.0.0.1:48023'))
    # try-wizard#117: the Host goes with the rewritten Origin (apps that check Origin against Host, like the Claude
    # connection app, refused every window write), exactly once; a cross-site Origin keeps the window's Host.
    self.assertEqual(window('/files/x',{'Origin':'http://127.0.0.1:48023'})['host'],['box.example-tailnet.ts.net:8796'])
    # A window page load (no Origin) gets Serve's Host too: builder-made apps trust only Serve's Host (WIZARD_TRUSTED_HOSTS)
    # and answered "Unknown host." in the Mac window. Their redirects come back to the window's own address.
    self.assertEqual(window('/files/x',{})['host'],['box.example-tailnet.ts.net:8796'])
    c=UnixHTTP('localhost',timeout=2);c.request('GET','/files/redirect',headers={'Host':'127.0.0.1:48023'});r=c.getresponse();r.read();c.close()
    self.assertEqual((r.status,r.getheader('Location')),(302,'http://127.0.0.1:48023/files/x'))
    self.assertEqual(window('/files/x',{'Origin':'https://attacker.test'})['host'],['127.0.0.1:48023'])
    self.assertEqual(window('/wizard/v1/agents',{'Origin':'http://127.0.0.1:48023'})['host'],['127.0.0.1:48023'])
    self.assertEqual(request('127.0.0.1:48023','/files/x',{'Origin':'http://127.0.0.1:48023'})[1]['port'],shell.server_port)
    self.assertEqual(request('localhost:48023','/apps/test/')[1]['host'],['localhost:48023'])
   finally:
    process.terminate();process.communicate(timeout=5)
    for s in (shell,store,files):s.shutdown();s.server_close()
 @unittest.skipUnless(pathlib.Path(NGINX).exists(),'nginx not installed')
 def test_window_reaches_the_store_before_a_tailscale_sign_in(self):
  # try-wizard#296: no Tailscale login, Serve empty. The real door (local-proxy.conf + what wizard-local-routes writes)
  # sends the window's Store and Updates paths to the App Manager's listener as the Mac's local owner, with the
  # window's own Origin and Host and the window hop; guest loopback still gets only the shell.
  m=load_routes()
  with tempfile.TemporaryDirectory() as td:
   root=pathlib.Path(td);run=root/'run'
   shell,store,data=serve(),serve(),serve()
   with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
   m.OUT=run;m.SHELL_COMPOSE=[];m.shell_port=lambda:shell.server_port;m.tailscale_json=lambda *a:{}
   m.main()
   for name in ('routes.conf','owner.conf','shell-owner.conf','shell.conf'):
    p=run/name;p.write_text(p.read_text().replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
     .replace('/run/wizard-local-proxy/',f'{run}/').replace('http://127.0.0.1:7791',f'http://127.0.0.1:{store.server_port}')
     .replace('http://127.0.0.1:9584',f'http://127.0.0.1:{data.server_port}'))
   (root/'owner.inc').write_text(OWNER_INC.read_text().replace('/run/wizard-local-proxy/',f'{run}/'))
   (root/'nginx.conf').write_text(CONFIG.read_text().replace('/run/wizard-local-proxy.pid',str(root/'nginx.pid')).replace('user root root;','')
    .replace('/run/wizard-local-proxy/',f'{run}/').replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
    .replace('127.0.0.1:8924',f'127.0.0.1:{port}').replace('127.0.0.1:8798',f'127.0.0.1:{shell.server_port}'))
   process=subprocess.Popen([NGINX,'-p',td,'-c',str(root/'nginx.conf'),'-g','daemon off;'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
   try:
    for _ in range(80):
     try:
      with socket.create_connection(('127.0.0.1',port),timeout=.1):break
     except OSError:time.sleep(.05)
    class UnixHTTP(http.client.HTTPConnection):
     def connect(self):
      self.sock=socket.socket(socket.AF_UNIX);self.sock.connect(str(run/'window.sock'))
    def window(path,headers):
     c=UnixHTTP('localhost',timeout=2);c.request('GET',path,headers={'Host':'127.0.0.1:48023',**headers});r=c.getresponse();out=json.loads(r.read());c.close();return out
    for path,want in (('/wizard-os-home/store-install/_updates','/_updates'),('/wizard-os-home/store-install/_feature-switches?x=1','/_feature-switches?x=1'),
                      ('/wizard-os-home/store-install/_disk','/_disk'),('/wizard-os-home/store-install','/')):
     body=window(path,{'Origin':'http://127.0.0.1:48023','Tailscale-User-Login':'attacker@example.com','X-Forwarded-For':'203.0.113.9'})
     self.assertEqual((body['port'],body['path'],body['login'],body['fwd'],body['origin'],body['host']),
      (store.server_port,want,'owner@wizard.local','wizard-mac-window','http://127.0.0.1:48023',['127.0.0.1:48023']),path)
    self.assertEqual(window('/wizard-os-home/store-install/_updates',{'Origin':'https://attacker.test'})['origin'],'https://attacker.test')
    # try-wizard#308: the Store's list and installed apps reach the Store data service with its own prefix (it answers
    # nothing else); before, they fell to the shell and the Store said "The App Index isn't reachable right now".
    for path in ('/wizard-os-home/store-data/wizard/v1/index/search?limit=100&offset=0','/wizard-os-home/store-data/api/apps/installed',
                 '/wizard-os-home/store-data/wizard/v1/installed-apps'):
     body=window(path,{})
     self.assertEqual((body['port'],body['path'],body['host']),(data.server_port,path,['127.0.0.1:48023']),path)
    self.assertEqual(window('/wizard-os-home/store-database',{})['port'],shell.server_port)
    self.assertEqual(window('/files/a',{})['port'],shell.server_port)   # other Serve paths wait for Serve
    c=http.client.HTTPConnection('127.0.0.1',port,timeout=2);c.request('GET','/wizard-os-home/store-install/_updates',headers={'Host':'127.0.0.1:48023'})
    self.assertEqual(json.loads(c.getresponse().read())['port'],shell.server_port);c.close()   # guest loopback: shell only
    c=http.client.HTTPConnection('127.0.0.1',port,timeout=2);c.request('GET','/wizard-os-home/store-data/api/apps/installed',headers={'Host':'127.0.0.1:48023'})
    self.assertEqual(json.loads(c.getresponse().read())['port'],shell.server_port);c.close()
   finally:
    process.terminate();process.communicate(timeout=5)
    for s in (shell,store,data):s.shutdown();s.server_close()
class AppPages(unittest.TestCase):
 APPS={'apps':[{'id':'wizard-tinfoil','view':{'url':'http://127.0.0.1:18804/'}},
  {'id':'files','view':{'url':'http://127.0.0.1:8794/files/'}},
  {'id':'wizard-ux','provides':['shell'],'view':{'url':'http://127.0.0.1:8796/wizard-os-home/'}},
  {'id':'agent-x','type':'agent','view':{'url':'http://127.0.0.1:9001/'}},
  {'id':'proofed','owner_proof':{'x':1},'view':{'url':'http://127.0.0.1:9002/'}},
  {'id':'far','view':{'url':'http://203.0.113.9:80/'}},
  {'id':'shadow','view':{'url':'http://127.0.0.1:9003/wizard-os-home/'}},
  {'id':'browser','view':None},'junk']}
 def test_app_pages_follow_the_app_managers_list(self):
  # try-wizard#300: apps.json pages the Agent Service would route on loopback (same rule), never the shell, an agent,
  # an owner-proof app, a far address or a path the shell answers; a row Serve already has stays Serve's.
  m=load_routes()
  self.assertEqual(m.app_routes(self.APPS),[('/wizard-tinfoil/','127.0.0.1:18804',18804,True),('/files/','127.0.0.1:8794',8794,False)])
  self.assertEqual(m.app_routes(self.APPS,['/files/','/wizard-os-home/store-install']),[('/wizard-tinfoil/','127.0.0.1:18804',18804,True)])
  self.assertEqual(m.app_routes({}),[]);self.assertEqual(m.app_routes(None),[])
 @unittest.skipUnless(pathlib.Path(NGINX).exists(),'nginx not installed')
 def test_window_opens_an_app_as_its_own_loopback_address(self):
  # try-wizard#300: a fresh Mac (no Tailscale sign-in, Serve empty) sent /wizard-tinfoil/ through the shell, the
  # app got the window's Host 127.0.0.1:48023 and answered 403 Untrusted host to the page and to Connect. The door now
  # asks the app on its own loopback address: that Host, a same-origin write's Origin, no identity or forwarding.
  m=load_routes()
  with tempfile.TemporaryDirectory() as td:
   root=pathlib.Path(td);run=root/'run'
   shell,store,app,files=serve(),serve(),serve(),serve()
   with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
   apps=root/'apps.json';apps.write_text(json.dumps({'apps':[{'id':'wizard-tinfoil','view':{'url':f'http://127.0.0.1:{app.server_port}/'}},
    {'id':'files','view':{'url':f'http://127.0.0.1:{files.server_port}/files/'}}]}))
   m.OUT=run;m.SHELL_COMPOSE=[];m.shell_port=lambda:shell.server_port;m.tailscale_json=lambda *a:{};m.APPS_JSON=apps
   m.main()
   for name in ('routes.conf','owner.conf','shell-owner.conf','shell.conf'):
    p=run/name;p.write_text(p.read_text().replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
     .replace('/run/wizard-local-proxy/',f'{run}/').replace('http://127.0.0.1:7791',f'http://127.0.0.1:{store.server_port}'))
   (root/'owner.inc').write_text(OWNER_INC.read_text().replace('/run/wizard-local-proxy/',f'{run}/'))
   (root/'nginx.conf').write_text(CONFIG.read_text().replace('/run/wizard-local-proxy.pid',str(root/'nginx.pid')).replace('user root root;','')
    .replace('/run/wizard-local-proxy/',f'{run}/').replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
    .replace('127.0.0.1:8924',f'127.0.0.1:{port}').replace('127.0.0.1:8798',f'127.0.0.1:{shell.server_port}'))
   process=subprocess.Popen([NGINX,'-p',td,'-c',str(root/'nginx.conf'),'-g','daemon off;'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
   try:
    for _ in range(80):
     try:
      with socket.create_connection(('127.0.0.1',port),timeout=.1):break
     except OSError:time.sleep(.05)
    class UnixHTTP(http.client.HTTPConnection):
     def connect(self):
      self.sock=socket.socket(socket.AF_UNIX);self.sock.connect(str(run/'window.sock'))
    def window(path,headers=None,method='GET'):
     c=UnixHTTP('localhost',timeout=2);c.request(method,path,headers={'Host':'127.0.0.1:48023',**(headers or {})});r=c.getresponse();b=r.read();c.close()
     return r,(json.loads(b) if r.status==200 else None)
    own=f'127.0.0.1:{app.server_port}'
    r,body=window('/wizard-tinfoil/?connect=1',{'Tailscale-User-Login':'attacker@example.com','X-Forwarded-For':'203.0.113.9'})
    self.assertEqual((body['port'],body['path'],body['host'],body['login'],body['fwd'],body['origin']),(app.server_port,'/?connect=1',[own],'','',''))
    r,body=window('/wizard-tinfoil/api/status',{'Origin':'http://127.0.0.1:48023'})
    self.assertEqual((body['port'],body['path'],body['host'],body['origin']),(app.server_port,'/api/status',[own],f'http://{own}'))
    self.assertEqual(window('/wizard-tinfoil/x',{'Origin':'https://attacker.test'})[1]['origin'],'https://attacker.test')   # cross-site stays cross-site
    r,body=window('/files/a/b.txt')
    self.assertEqual((body['port'],body['path'],body['host']),(files.server_port,'/files/a/b.txt',[f'127.0.0.1:{files.server_port}']))
    r,_=window('/wizard-tinfoil/own-redirect')   # the app's redirect built from its own Host comes back to the window's path
    self.assertEqual((r.status,r.getheader('Location')),(302,'http://127.0.0.1:48023/wizard-tinfoil/signed-in'))
    self.assertEqual(window('/wizard-os-home/store-install/_updates')[1]['port'],store.server_port)
    self.assertEqual(window('/wizard/v1/agents')[1]['port'],shell.server_port)
    c=http.client.HTTPConnection('127.0.0.1',port,timeout=2);c.request('GET','/wizard-tinfoil/',headers={'Host':'127.0.0.1:48023'})
    self.assertEqual(json.loads(c.getresponse().read())['port'],shell.server_port);c.close()   # guest loopback: shell only
   finally:
    process.terminate();process.communicate(timeout=5)
    for s in (shell,store,app,files):s.shutdown();s.server_close()
class CspSelf(http.server.BaseHTTPRequestHandler):
 # An app page as Messages and the Importer send it: a CSP that names 'self' (and one answer with no CSP at all).
 POLICY="default-src 'self'; script-src 'self'; style-src 'self'; img-src 'self' data: blob:; frame-ancestors 'self'"
 def do_GET(self):
  self.send_response(200)
  if not self.path.endswith('/none'):self.send_header('Content-Security-Policy',self.POLICY)
  self.end_headers();self.wfile.write(b'ok')
 def log_message(self,*args):pass
class WindowCsp(unittest.TestCase):
 @unittest.skipUnless(pathlib.Path(NGINX).exists(),'nginx not installed')
 def test_window_names_its_own_address_beside_every_self(self):
  # A fresh Mac's Importer and Messages panes drew unstyled, dead HTML (Robert, 0.3.901): the app frames are sandboxed
  # (opaque origin) and WebKit matches CSP 'self' against that opaque origin, so every same-origin style and script
  # was refused. The window's door now puts its own address beside each 'self'; nothing else in the policy changes.
  m=load_routes()
  with tempfile.TemporaryDirectory() as td:
   root=pathlib.Path(td);run=root/'run'
   shell=serve();store=serve()
   app=http.server.ThreadingHTTPServer(('127.0.0.1',0),CspSelf);threading.Thread(target=app.serve_forever,daemon=True).start()
   with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
   apps=root/'apps.json';apps.write_text(json.dumps({'apps':[{'id':'messenger','view':{'url':f'http://127.0.0.1:{app.server_port}/'}}]}))
   m.OUT=run;m.SHELL_COMPOSE=[];m.shell_port=lambda:shell.server_port;m.tailscale_json=lambda *a:{};m.APPS_JSON=apps
   m.main()
   for name in ('routes.conf','owner.conf','shell-owner.conf','shell.conf'):
    p=run/name;p.write_text(p.read_text().replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
     .replace('/run/wizard-local-proxy/',f'{run}/').replace('http://127.0.0.1:7791',f'http://127.0.0.1:{store.server_port}'))
   (root/'owner.inc').write_text(OWNER_INC.read_text().replace('/run/wizard-local-proxy/',f'{run}/'))
   (root/'nginx.conf').write_text(CONFIG.read_text().replace('/run/wizard-local-proxy.pid',str(root/'nginx.pid')).replace('user root root;','')
    .replace('/run/wizard-local-proxy/',f'{run}/').replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
    .replace('127.0.0.1:8924',f'127.0.0.1:{port}').replace('127.0.0.1:8798',f'127.0.0.1:{shell.server_port}'))
   process=subprocess.Popen([NGINX,'-p',td,'-c',str(root/'nginx.conf'),'-g','daemon off;'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
   try:
    for _ in range(80):
     try:
      with socket.create_connection(('127.0.0.1',port),timeout=.1):break
     except OSError:time.sleep(.05)
    class UnixHTTP(http.client.HTTPConnection):
     def connect(self):
      self.sock=socket.socket(socket.AF_UNIX);self.sock.connect(str(run/'window.sock'))
    def window(path):
     c=UnixHTTP('localhost',timeout=2);c.request('GET',path,headers={'Host':'127.0.0.1:48023'});r=c.getresponse();r.read();c.close()
     return r
    w="'self' http://127.0.0.1:48023"
    r=window('/messenger/app.css')
    self.assertEqual(r.status,200)
    self.assertEqual(r.getheader('Content-Security-Policy'),
     f"default-src {w}; script-src {w}; style-src {w}; img-src {w} data: blob:; frame-ancestors {w}")
    self.assertEqual(len(r.msg.get_all('Content-Security-Policy')),1)   # replaced, never a second policy beside it
    self.assertIsNone(window('/messenger/none').getheader('Content-Security-Policy'))   # no policy: none added
   finally:
    process.terminate();process.communicate(timeout=5)
    for s in (shell,store,app):s.shutdown();s.server_close()
  # The policy pattern itself: an address already present is not added twice, and quotes-only 'none' is untouched.
  conf=CONFIG.read_text()
  self.assertIn("proxy_hide_header Content-Security-Policy;",conf)
  self.assertIn("add_header Content-Security-Policy $wz_csp16 always;",conf)
class SecureCookie(http.server.BaseHTTPRequestHandler):
 # An app's session cookie as Messages sets it (wizard-messenger web.py: HttpOnly; SameSite=Strict; Secure), and the
 # cookie header the next request brings back.
 def do_GET(self):
  self.send_response(200)
  self.send_header('Set-Cookie','wizard_messenger_session=abc; Path=/; HttpOnly; SameSite=Strict; Secure')
  self.send_header('Set-Cookie','other=1; Secure; Path=/')
  self.send_header('Set-Cookie','__Host-own=1; Path=/; Secure')
  self.end_headers();self.wfile.write((self.headers.get('Cookie') or '').encode())
 def log_message(self,*args):pass
class WindowCookies(unittest.TestCase):
 @unittest.skipUnless(pathlib.Path(NGINX).exists(),'nginx not installed')
 def test_window_cookies_are_kept_on_its_plain_http_address(self):
  # A fresh Mac on macOS 15 (WebKit before macOS 26) drops a Secure cookie set on http://127.0.0.1: Messages answered
  # the first call (the box vouches for the owner), lost its session cookie, and every later call was signed out, so
  # onboarding's Messages pane said "Couldn't reach Messages. Tap Try again." for good. The window is plain http on the
  # Mac's own loopback, where Secure protects nothing, so its door drops only that flag; HttpOnly and SameSite stay.
  m=load_routes()
  with tempfile.TemporaryDirectory() as td:
   root=pathlib.Path(td);run=root/'run'
   shell=serve();store=serve()
   app=http.server.ThreadingHTTPServer(('127.0.0.1',0),SecureCookie);threading.Thread(target=app.serve_forever,daemon=True).start()
   with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
   apps=root/'apps.json';apps.write_text(json.dumps({'apps':[{'id':'messenger','view':{'url':f'http://127.0.0.1:{app.server_port}/'}}]}))
   m.OUT=run;m.SHELL_COMPOSE=[];m.shell_port=lambda:shell.server_port;m.tailscale_json=lambda *a:{};m.APPS_JSON=apps
   m.main()
   for name in ('routes.conf','owner.conf','shell-owner.conf','shell.conf'):
    p=run/name;p.write_text(p.read_text().replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
     .replace('/run/wizard-local-proxy/',f'{run}/').replace('http://127.0.0.1:7791',f'http://127.0.0.1:{store.server_port}'))
   (root/'owner.inc').write_text(OWNER_INC.read_text().replace('/run/wizard-local-proxy/',f'{run}/'))
   (root/'nginx.conf').write_text(CONFIG.read_text().replace('/run/wizard-local-proxy.pid',str(root/'nginx.pid')).replace('user root root;','')
    .replace('/run/wizard-local-proxy/',f'{run}/').replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
    .replace('127.0.0.1:8924',f'127.0.0.1:{port}').replace('127.0.0.1:8798',f'127.0.0.1:{shell.server_port}'))
   process=subprocess.Popen([NGINX,'-p',td,'-c',str(root/'nginx.conf'),'-g','daemon off;'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
   try:
    for _ in range(80):
     try:
      with socket.create_connection(('127.0.0.1',port),timeout=.1):break
     except OSError:time.sleep(.05)
    class UnixHTTP(http.client.HTTPConnection):
     def connect(self):
      self.sock=socket.socket(socket.AF_UNIX);self.sock.connect(str(run/'window.sock'))
    def window(path,host='127.0.0.1:48023'):
     c=UnixHTTP('localhost',timeout=2);c.request('GET',path,headers={'Host':host,'Cookie':'wizard_messenger_session=abc'});r=c.getresponse();b=r.read();c.close()
     return r,b
    r,body=window('/messenger/api/view/session')
    self.assertEqual(r.status,200)
    self.assertEqual(r.msg.get_all('Set-Cookie'),['wizard_messenger_session=abc; Path=/; HttpOnly; SameSite=Strict','other=1; Path=/',
     '__Host-own=1; Path=/; Secure'])   # a browser refuses this name without the flag, so it stays
    self.assertEqual(body,b'wizard_messenger_session=abc')   # the cookie still reaches the app
   finally:
    process.terminate();process.communicate(timeout=5)
    for s in (shell,store,app):s.shutdown();s.server_close()
  # Both window servers (127.0.0.1:48023 and the isolated app origin localhost:48023) drop it; the guest-loopback-only
  # shell server (the onboarding server, not a browser) is left as it was.
  conf=CONFIG.read_text()
  self.assertEqual(conf.count('proxy_cookie_flags "~^(?!__(?:Host|Secure)-)" nosecure;'),2)
class AppWaits(unittest.TestCase):
 APPS={'apps':[{'id':'messenger','name':'Messenger','status':'installing','view':{'url':'http://127.0.0.1:9245/'}},
  {'id':'files','name':'Files','status':'error','view':{'url':'http://127.0.0.1:8794/files/'}},
  {'id':'odd','name':'Bad \"name$','status':'Running; x','view':{'url':'http://127.0.0.1:9300/'}}]}
 def test_every_app_page_route_has_its_getting_ready_page(self):
  # try-wizard#336: a page route nginx can't pass on (the app isn't listening yet) answers the app's wait page, from
  # apps.json routes and from Serve's rows for an app; the Store listener and other Serve rows keep plain errors.
  m=load_routes()
  self.assertEqual(m.app_facts(self.APPS),{9245:('Messenger','installing'),8794:('Files','error'),9300:('odd','')})
  self.assertIn('error_page 502 503 504 = @wz_wait_9245;',m.app_location('/messenger/','127.0.0.1:9245',9245,True,wait=True))
  self.assertNotIn('error_page',m.app_location('/messenger/','127.0.0.1:9245',9245,True))
  self.assertIn('error_page 502 503 504 = @wz_wait_8794;',m.location('/files/','http://127.0.0.1:8794/files/',wait=8794))
  self.assertNotIn('error_page',m.store_location())
  w=m.wait_location(9245,'Messenger','installing')
  self.assertIn('location @wz_wait_9245 {',w);self.assertIn('return 503 "',w);self.assertIn('set $wz_wait "starting";',w)
  self.assertIn('Messenger is getting ready\u2026',w);self.assertIn('About 5 min',w)
  self.assertIn('set $wz_wait "down";',m.wait_location(8794,'Files','error'))
  self.assertIn('About 1 min',m.wait_location(9300,'odd',''))
  page=m.wait_page('Messenger','installing');self.assertFalse(set(page)&set('$"\\'))
 @unittest.skipUnless(pathlib.Path(NGINX).exists(),'nginx not installed')
 def test_window_shows_getting_ready_then_the_app(self):
  # try-wizard#336: Messenger is in apps.json (status installing) minutes before it listens. The window's page load
  # got nginx's "502 Bad Gateway"; now it gets "Messenger is getting ready" (503, no-store, readable wait marker), an
  # app's own call keeps the plain 502, and once the app listens the same address is the app.
  m=load_routes()
  with tempfile.TemporaryDirectory() as td:
   root=pathlib.Path(td);run=root/'run'
   shell,store=serve(),serve()
   with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
   with socket.socket() as s:s.bind(('127.0.0.1',0));app_port=s.getsockname()[1]
   with socket.socket() as s:s.bind(('127.0.0.1',0));dead=s.getsockname()[1]
   apps=root/'apps.json';apps.write_text(json.dumps({'apps':[
    {'id':'messenger','name':'Messenger','status':'installing','view':{'url':f'http://127.0.0.1:{app_port}/'}},
    {'id':'broken','name':'Broken','status':'error','view':{'url':f'http://127.0.0.1:{dead}/'}}]}))
   m.OUT=run;m.SHELL_COMPOSE=[];m.shell_port=lambda:shell.server_port;m.tailscale_json=lambda *a:{};m.APPS_JSON=apps
   m.main()
   for name in ('routes.conf','owner.conf','shell-owner.conf','shell.conf'):
    p=run/name;p.write_text(p.read_text().replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
     .replace('/run/wizard-local-proxy/',f'{run}/').replace('http://127.0.0.1:7791',f'http://127.0.0.1:{store.server_port}'))
   (root/'owner.inc').write_text(OWNER_INC.read_text().replace('/run/wizard-local-proxy/',f'{run}/'))
   (root/'nginx.conf').write_text(CONFIG.read_text().replace('/run/wizard-local-proxy.pid',str(root/'nginx.pid')).replace('user root root;','')
    .replace('/run/wizard-local-proxy/',f'{run}/').replace('/opt/wizard/local-proxy-owner.inc',str(root/'owner.inc'))
    .replace('127.0.0.1:8924',f'127.0.0.1:{port}').replace('127.0.0.1:8798',f'127.0.0.1:{shell.server_port}'))
   process=subprocess.Popen([NGINX,'-p',td,'-c',str(root/'nginx.conf'),'-g','daemon off;'],stdout=subprocess.PIPE,stderr=subprocess.PIPE)
   app=None
   try:
    for _ in range(80):
     try:
      with socket.create_connection(('127.0.0.1',port),timeout=.1):break
     except OSError:time.sleep(.05)
    class UnixHTTP(http.client.HTTPConnection):
     def connect(self):
      self.sock=socket.socket(socket.AF_UNIX);self.sock.connect(str(run/'window.sock'))
    def window(path,headers=None):
     c=UnixHTTP('localhost',timeout=2);c.request('GET',path,headers={'Host':'127.0.0.1:48023',**(headers or {})});r=c.getresponse();b=r.read();c.close()
     return r,b.decode()
    page={'Sec-Fetch-Mode':'navigate','Accept':'text/html,application/xhtml+xml,*/*;q=0.8'}
    r,b=window('/messenger/',page)
    self.assertEqual((r.status,r.getheader('X-Wizard-App-Wait'),r.getheader('Cache-Control'),r.getheader('Access-Control-Allow-Origin')),(503,'starting','no-store','*'))
    self.assertIn('Messenger is getting ready\u2026',b);self.assertIn('About 5 min',b);self.assertNotIn('Bad Gateway',b)
    r,b=window('/messenger/inbox?x=1',{'Sec-Fetch-Mode':'cors','Accept':'text/html'})   # the wait page asking again
    self.assertEqual((r.status,r.getheader('X-Wizard-App-Wait')),(503,'starting'))
    r,b=window('/messenger/api/threads',{'Sec-Fetch-Mode':'cors','Accept':'application/json'})   # an app's own call
    self.assertEqual((r.status,r.getheader('X-Wizard-App-Wait')),(502,None))
    r,b=window('/broken/',page)
    self.assertEqual((r.status,r.getheader('X-Wizard-App-Wait')),(503,'down'));self.assertIn('down=1',b)
    app=http.server.ThreadingHTTPServer(('127.0.0.1',app_port),Upstream);threading.Thread(target=app.serve_forever,daemon=True).start()
    r,b=window('/messenger/inbox',page)
    self.assertEqual((r.status,json.loads(b)['path']),(200,'/inbox'))
   finally:
    process.terminate();process.communicate(timeout=5)
    for s in (shell,store,app):
     if s:s.shutdown();s.server_close()
if __name__=='__main__':unittest.main()
