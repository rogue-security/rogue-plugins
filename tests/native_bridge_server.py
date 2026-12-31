"""
Mock of GET /api/v1/hooks/download and the presigned download it points to, for the
native bridge install tests. Appends "<path> key=<x-rogue-api-key>" per request to
<dir>/requests and serves <dir>/blob as the binary, with <dir>/signature as the route's
signature when that file exists. While <dir>/not-served exists, the route answers 404 as it does
for an organization without the rogue-hook binary, and while <dir>/missing exists, the 404 it
gives for a release it does not have. While <dir>/delay exists, the binary is served only after the
number of seconds in it. POSTed hook events get {} and are appended as
"<path> <body>" to <dir>/posts.

Usage: python3 native_bridge_server.py <port> <dir>
Port 0 picks a free port; once listening, the server writes the port it got to <dir>/port.
"""
import http.server
import json
import socketserver
import os
import sys
import time

srv = sys.argv[2]


class Server(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

    # HTTPServer looks up its own host name on bind, which can stall for seconds on macOS runners.
    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        with open(f"{srv}/requests", "a") as f:
            f.write(f"{self.path} key={self.headers.get('x-rogue-api-key')}\n")
        for marker, error in (("not-served", "No hook binary for this organization"),
                              ("missing", "No hook binary for this version and platform")):
            if self.path.startswith("/api/v1/hooks/download?") and os.path.exists(f"{srv}/{marker}"):
                body = json.dumps({"error": error}).encode()
                self.send_response(404)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
        if self.path.startswith("/api/v1/hooks/download?"):
            answer = {"url": f"http://127.0.0.1:{port}/blob?X-Amz-Signature=abc&X-Amz-Expires=300"}
            if os.path.exists(f"{srv}/signature"):
                with open(f"{srv}/signature") as f:
                    answer["signature"] = f.read()
            body = json.dumps(answer).encode()
        else:
            if os.path.exists(f"{srv}/delay"):
                with open(f"{srv}/delay") as f:
                    time.sleep(float(f.read()))
            with open(f"{srv}/blob", "rb") as f:
                body = f.read()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length") or 0)).decode()
        with open(f"{srv}/posts", "a") as f:
            f.write(f"{self.path} {body}\n")
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"{}")

    def log_message(self, *_):
        pass


server = Server(("127.0.0.1", int(sys.argv[1])), Handler)
port = server.server_address[1]
with open(os.path.join(srv, "port.tmp"), "w") as f:
    f.write(str(port))
os.replace(os.path.join(srv, "port.tmp"), os.path.join(srv, "port"))
server.serve_forever()
