import http.server, ssl, sys
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"<!doctype html><title>Stand-in</title><h1>A page of the stand-in</h1><script>setTimeout(()=>location.href='run.cyfr.app:/account/x?hash='+location.hash.slice(1),4000)</script>"
        self.send_response(200); self.send_header("content-type", "text/html"); self.send_header("content-length", str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): print("asked:", self.path, self.headers.get("user-agent", "")[:60], flush=True)
s = http.server.ThreadingHTTPServer(("127.0.0.1", 443), H)
c = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.load_cert_chain("tls.crt", "tls.key"); s.socket = c.wrap_socket(s.socket, server_side=True); s.serve_forever()
