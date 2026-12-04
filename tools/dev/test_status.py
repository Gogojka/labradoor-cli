"""The agent VM's status page (tools/agent/features/labradoor/status.py): only the gateway's signed requests get an
answer, the answer never holds a secret, and nothing but GET /api/status exists.  python3 -m unittest tools/dev/test_status.py"""
import json
import os
import sys
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import ThreadingHTTPServer

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(REPO, "tools", "agent", "features", "labradoor"))
sys.path.insert(0, os.path.join(REPO, "sdk", "python"))
import labauth  # noqa: E402
import status  # noqa: E402

KEY = "ab" * 32
SECRETS = ("labagent@pve!lab=11111111-2222-3333-4444-555555555555", "sk-ant-test-key")


class StatusTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        d = self.tmp.name
        status.CONF_DIR = d
        status._cache.clear()
        for name, text in (("labradoor.key", KEY + "\n"), ("token", SECRETS[0] + "\n"), ("anthropic.key", SECRETS[1] + "\n"),
                           ("agent.conf", "# choices\nAI=both\nPRIMARY=codex\nAUTH=subscription\nPERMS=ask\nSAFEGUARDS=destructive,secrets\n"
                                          "PVE_ACCESS=readonly\nFEATURES=app,problemlog,labradoor\nNOTES_GIT_REMOTE=\nAGENT_VMID=321\nEVIL=1\n")):
            with open(os.path.join(d, name), "w") as f:
                f.write(text)
        status.cli_version = lambda name: "1.2.3"
        status.unit_active = lambda unit: True
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), status.Handler)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}"

    def tearDown(self):
        self.srv.shutdown()
        self.srv.server_close()
        self.tmp.cleanup()

    def call(self, path="/api/status", role="owner", module="agent", key=KEY, method="GET", header=True):
        req = urllib.request.Request(self.url + path, method=method, data=b"{}" if method != "GET" else None)
        if header:
            req.add_header("X-Lab-Auth", labauth.sign(bytes.fromhex(key), {"u": "ada", "n": "Ada", "r": role, "g": [], "m": module}))
        try:
            with urllib.request.urlopen(req, timeout=5) as r:
                return r.status, r.read().decode()
        except urllib.error.HTTPError as e:
            return e.code, e.read().decode()

    def test_signed_owner_gets_the_setup(self):
        code, body = self.call()
        self.assertEqual(code, 200)
        d = json.loads(body)
        self.assertEqual([a["id"] for a in d["ai"]], ["claude", "codex"])
        self.assertEqual([a["id"] for a in d["ai"] if a["primary"]], ["codex"])
        self.assertEqual((d["mode"], d["proxmox"], d["auth"], d["vmid"]), ("ask", "readonly", "subscription", 321))
        self.assertEqual(d["safeguards"], ["destructive", "secrets"])
        self.assertEqual(d["extras"], ["app", "problemlog", "labradoor"])
        self.assertEqual(d["app"], {"enabled": True, "running": True, "name": "homelab"})
        self.assertNotIn("EVIL", body)

    def test_no_secret_in_the_answer(self):
        _, body = self.call()
        for s in SECRETS + (KEY,):
            self.assertNotIn(s, body)
        self.assertNotIn("token", body.lower())

    def test_admin_yes_guest_no(self):
        self.assertEqual(self.call(role="admin")[0], 200)
        self.assertEqual(self.call(role="guest")[0], 403)

    def test_unsigned_forged_or_other_module_is_refused(self):
        self.assertEqual(self.call(header=False)[0], 401)
        self.assertEqual(self.call(key="cd" * 32)[0], 401)
        self.assertEqual(self.call(module="ai")[0], 401)

    def test_only_get_status_exists(self):
        self.assertEqual(self.call(path="/api/other")[0], 404)
        self.assertEqual(self.call(path="/api/status?x=1")[0], 200)
        for m in ("POST", "PUT", "DELETE"):
            self.assertEqual(self.call(method=m)[0], 405)

    def test_only_the_gateway_address(self):
        with open(os.path.join(self.tmp.name, "labradoor.from"), "w") as f:
            f.write("10.9.9.9\n")
        self.assertEqual(self.call()[0], 403)
        with open(os.path.join(self.tmp.name, "labradoor.from"), "w") as f:
            f.write("127.0.0.1\n")
        self.assertEqual(self.call()[0], 200)

    def test_api_key_setups_have_no_app(self):
        c = status.read_conf()
        c["AUTH"] = "apikey"
        self.assertEqual(status.status(c)["app"]["enabled"], False)
        c.update(AI="codex", AUTH="subscription")
        s = status.status(c)
        self.assertEqual(([a["id"] for a in s["ai"]], s["app"]["enabled"], s["ai"][0]["primary"]), (["codex"], False, True))


if __name__ == "__main__":
    unittest.main()
