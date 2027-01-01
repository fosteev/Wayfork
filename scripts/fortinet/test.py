"""Loopback only. Disposable helper without root check, blocked before PPP."""
import http.server, os, ssl, subprocess, threading, urllib.parse
from pathlib import Path
import sys
if os.geteuid() == 0 or not __debug__:
    raise SystemExit('Run without sudo')
d = Path.cwd()
subprocess.run([sys.argv[1], 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost', '-keyout', 'key', '-out', 'cert', '-days', '1'], cwd=d, check=True, stderr=subprocess.DEVNULL)
requests = []

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *args):
        pass

    def do_POST(self):
        requests.append(urllib.parse.parse_qs(self.rfile.read(int(self.headers['Content-Length'])).decode()))
        self.send_response(200)
        body = b'ret=2,tokeninfo=ftm,grp=test,reqid=123,polid=1,portal=test,magic=abc,peer=1,'
        if len(requests) > 1:
            self.send_header('Set-Cookie', 'SVPNCOOKIE=test; path=/; secure')
            body = b'ret=1,'
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)
srv = http.server.HTTPServer(('127.0.0.1', 0), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(d / 'cert', d / 'key')
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
threading.Thread(target=srv.serve_forever, daemon=True).start()

def run(ca, otp):
    return subprocess.run(['./helper', '--config=', '--ca-file=' + ca, '--realm=demo', 'localhost:' + str(srv.server_port)], input='test\nabc&x\n' + otp + '\n', text=True, cwd=d, env={'WAYFORK_UNIT': '101', 'OPENSSL_CONF': '/dev/null', 'SSL_CERT_DIR': '/var/empty'}, capture_output=True, timeout=10)
a = run('/etc/ssl/cert.pem', '012345')
assert not requests and 'WF_CERT_FAILED' in a.stdout
print('Untrusted TLS refused')
with subprocess.Popen(['./helper', '--config=', '--ca-file=' + str(d / 'cert'), '--realm=demo', 'localhost:' + str(srv.server_port)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, cwd=d, env={'WAYFORK_UNIT': '101', 'OPENSSL_CONF': '/dev/null', 'SSL_CERT_DIR': '/var/empty'}) as child:
    import select
    try:
        child.stdin.write('test\nabc&x\n')
        child.stdin.flush()
        for expected in [b'WF_TLS\n', b'WF_OTP\n']:
            line = b''
            while not line.endswith(b'\n'):
                assert select.select([child.stdout], [], [], 5)[0]
                byte = os.read(child.stdout.fileno(), 1)
                assert byte
                line += byte
            assert line == expected
        assert len(requests) == 1
        out, err = child.communicate('012345\n', timeout=8)
        assert out == 'WF_AUTH\n' and (not err)
    finally:
        if child.poll() is None:
            child.kill()
assert requests[0]['credential'] == ['abc&x'] and requests[0]['realm'] == ['demo'] and (requests[1]['code'] == ['012345'])
print('Interactive OTP challenge OK')
requests.clear()
a = run(str(d / 'cert'), 'bad')
assert len(requests) == 1 and 'WF_AUTH' not in a.stdout
print('OTP, password encoding, realm, rejection OK')
