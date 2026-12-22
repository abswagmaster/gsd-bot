import json,sys,time,random,hashlib,threading
from http.server import BaseHTTPRequestHandler,ThreadingHTTPServer
from urllib.parse import urlparse,unquote,parse_qs
D={};L=threading.Lock();C=dict(down=0,delay=0,lose=0);PUTS=[]
def get(p):
    n=D
    for k in p:
        if not isinstance(n,dict) or k not in n: return None
        n=n[k]
    return n
def put(p,v):
    if v is None:
        n=get(p[:-1]); 
        if isinstance(n,dict): n.pop(p[-1],None)
        return
    n=D
    for k in p[:-1]: n=n.setdefault(k,{})
    n[p[-1]]=v
def tag(v): return 'null_etag' if v is None else hashlib.sha1(json.dumps(v,sort_keys=True).encode()).hexdigest()
class H(BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def log_message(s,*a): pass
    def out(s,c,v,e=None):
        b=json.dumps(v).encode(); s.send_response(c); s.send_header('Content-Length',str(len(b)))
        if e: s.send_header('ETag',e)
        s.end_headers(); s.wfile.write(b)
    def do(s):
        u=urlparse(s.path); n=int(s.headers.get('Content-Length') or 0); body=json.loads(s.rfile.read(n)) if n else None
        if u.path=='/ctl': C.update(body); return s.out(200,1)
        if u.path=='/puts': return s.out(200,list(PUTS))
        raw=s.headers.get('X-Raw')
        if not raw:
            if C['delay']: time.sleep(random.random()*C['delay'])
            if C['down']: return s.out(503,{'error':'down'})
        p=[unquote(x) for x in u.path[1:].removesuffix('.json').split('/')]; q=parse_qs(u.query)
        with L:
            v=get(p)
            if s.command=='GET':
                if 'startAt' in q:
                    a,b=json.loads(q['startAt'][0]),json.loads(q['endAt'][0]); v={k:x for k,x in (v or {}).items() if a<=k<=b} or None
                return s.out(200,v,tag(v))
            m=s.headers.get('if-match')
            if m and m!=tag(v): return s.out(412,v,tag(v))
            put(p,body if s.command=='PUT' else None)
            if p[0]=='notebooks' and not raw: PUTS.append([s.command,'/'.join(p)])
        if not raw and random.random()<C['lose']: return s.out(500,{'error':'lost'})
        s.out(200,body)
    do_GET=do_PUT=do_DELETE=do
ThreadingHTTPServer(('127.0.0.1',int(sys.argv[1])),H).serve_forever()
