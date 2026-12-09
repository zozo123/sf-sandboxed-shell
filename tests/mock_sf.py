#!/usr/bin/env python3
"""Minimal mock of one Salesforce org: My Domain token endpoint plus a few REST
resources the sf CLI touches. Test fixture only. Every minted access token is
recorded in minted.txt (outside any sandbox) so a leak search can look for it."""
import hashlib, json, os, secrets, ssl, sys, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.environ.get("MOCK_STATE_DIR") or os.path.dirname(os.path.abspath(__file__))
ORG_ID = "00DMK0000000001EAA"
USER_ID = "005MK0000000001AAA"
CLIENT_ID = os.environ.get("MOCK_CLIENT_ID", "mock-client-id")
CLIENT_SECRET = os.environ["MOCK_CLIENT_SECRET"]
PORT = int(os.environ.get("MOCK_PORT", "8443"))
HOST = os.environ.get("MOCK_PUBLIC_HOST", "host.openshell.internal")
INSTANCE = f"https://{HOST}:{PORT}"
API = "64.0"
valid = {}
log_path = os.path.join(HERE, "requests.log")
minted_path = os.path.join(HERE, "minted.txt")

def h(v):
    return hashlib.sha256(v.encode()).hexdigest()[:12]

class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def record(self, status, auth_class):
        with open(log_path, "a") as f:
            f.write(json.dumps({"t": time.strftime("%H:%M:%S"), "m": self.command,
                                "path": self.path.split("?")[0], "status": status,
                                "auth": auth_class, "ua": self.headers.get("User-Agent", "")[:40]}) + "\n")

    def send(self, status, body, auth_class="-"):
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json;charset=UTF-8")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        self.record(status, auth_class)

    def auth(self):
        a = self.headers.get("Authorization", "")
        if not a.startswith("Bearer "):
            return None, "none"
        tok = a[7:].strip()
        if tok in valid and valid[tok] > time.time():
            return tok, "real-token:" + h(tok)
        if "OPENSHELL" in tok.upper() or "openshell:" in tok:
            return None, "PLACEHOLDER-LEAKED-UPSTREAM"
        return None, "invalid:" + h(tok)

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(n).decode()
        if self.path.startswith("/services/oauth2/token"):
            f = urllib.parse.parse_qs(body)
            cid = f.get("client_id", [""])[0]
            csec = f.get("client_secret", [""])[0]
            basic = self.headers.get("Authorization", "")
            if basic.startswith("Basic "):
                import base64
                cid, _, csec = base64.b64decode(basic[6:]).decode().partition(":")
            if f.get("grant_type", [""])[0] != "client_credentials" or cid != CLIENT_ID or csec != CLIENT_SECRET:
                return self.send(400, {"error": "invalid_client", "error_description": "invalid client credentials"}, "token-endpoint-bad-client")
            tok = f"{ORG_ID}!REAL.{secrets.token_hex(24)}"
            valid[tok] = time.time() + 7200
            with open(minted_path, "a") as fh:
                fh.write(tok + "\n")
            # Salesforce client credentials responses carry no expires_in or refresh_token.
            return self.send(200, {"access_token": tok, "signature": secrets.token_urlsafe(32),
                                   "scope": "api", "instance_url": INSTANCE,
                                   "id": f"{INSTANCE}/id/{ORG_ID}/{USER_ID}", "token_type": "Bearer",
                                   "issued_at": str(int(time.time() * 1000))}, "token-endpoint-ok:" + h(tok))
        tok, cls = self.auth()
        if not tok:
            return self.send(401, [{"message": "Session expired or invalid", "errorCode": "INVALID_SESSION_ID"}], cls)
        return self.send(201, {"id": "001MK0000000001AAA", "success": True, "errors": []}, cls)

    def do_GET(self):
        u = urllib.parse.urlparse(self.path)
        p = u.path.rstrip("/")
        import re
        p = re.sub(r"^/services/data/v\d+\.\d", f"/services/data/v{API}", p)
        if p == "/services/data":
            return self.send(200, [{"label": "Winter '27", "url": f"/services/data/v{API}", "version": API}])
        tok, cls = self.auth()
        if not tok:
            return self.send(401, [{"message": "Session expired or invalid", "errorCode": "INVALID_SESSION_ID"}], cls)
        if p in ("/services/oauth2/userinfo", f"/id/{ORG_ID}/{USER_ID}"):
            return self.send(200, {"sub": f"{INSTANCE}/id/{ORG_ID}/{USER_ID}", "user_id": USER_ID,
                                   "organization_id": ORG_ID, "preferred_username": "integration@mock.example",
                                   "username": "integration@mock.example", "email": "integration@mock.example",
                                   "name": "Integration User", "urls": {"rest": f"{INSTANCE}/services/data/v{{version}}/"}}, cls)
        if p.endswith("/limits"):
            return self.send(200, {"DailyApiRequests": {"Max": 15000, "Remaining": 14990}}, cls)
        if p.endswith("/query"):
            q = urllib.parse.parse_qs(u.query).get("q", [""])[0]
            ql = q.lower()
            if "from organization" in ql:
                rec = {"attributes": {"type": "Organization"}, "Id": ORG_ID, "Name": "Mock Org",
                       "IsSandbox": False, "TrialExpirationDate": None, "NamespacePrefix": None,
                       "OrganizationType": "Developer Edition", "InstanceName": "MOCK1"}
            elif "from user" in ql:
                rec = {"attributes": {"type": "User"}, "Id": USER_ID, "Username": "integration@mock.example"}
            else:
                rec = {"attributes": {"type": "Account"}, "Id": "001MK0000000001AAA", "Name": "Acme (mock)"}
            return self.send(200, {"totalSize": 1, "done": True, "records": [rec]}, cls)
        if p.startswith(f"/services/data/v{API}/sobjects/User/"):
            return self.send(200, {"attributes": {"type": "User"}, "Id": USER_ID, "Username": "integration@mock.example",
                                   "Email": "integration@mock.example", "Name": "Integration User", "ProfileId": "00eMK0000000001AAA"}, cls)
        if p.startswith(f"/services/data/v{API}/sobjects/Organization"):
            return self.send(200, {"Id": ORG_ID, "Name": "Mock Org", "OrganizationType": "Developer Edition"}, cls)
        if p == f"/services/data/v{API}":
            return self.send(200, {"sobjects": f"/services/data/v{API}/sobjects", "query": f"/services/data/v{API}/query", "limits": f"/services/data/v{API}/limits"}, cls)
        return self.send(404, [{"message": "mock: not implemented " + p, "errorCode": "NOT_FOUND"}], cls)

ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.load_cert_chain(os.environ["MOCK_CERT"], os.environ["MOCK_KEY"])
srv = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
print(f"mock salesforce on {INSTANCE}", flush=True)
srv.serve_forever()
