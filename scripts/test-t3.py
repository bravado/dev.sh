#!/usr/bin/env python3
"""Exercise the real Bash CLI with a recording container-engine double.

Requires jq and a supported yq. Does not pretend to test the T3 executable,
Docker networking or mobile pairing; use smoke-t3.sh for the live server.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
STATE_HOME = "/home/app/.t3-devsh"


def opt(args, name):
    return args[args.index(name) + 1]


def engine(args):
    state = Path(os.environ["MOCK_STATE"])
    file = state / "engine.json"
    data = json.loads(file.read_text()) if file.exists() else {}
    with (state / "calls.jsonl").open("a") as out:
        print(json.dumps(args), file=out)
    action = args[0]
    if action == "ps":
        for name in data:
            print(name)
    elif action == "inspect":
        if args[-1] not in data:
            return 1
        c = data[args[-1]]
        if "-f" not in args:
            print(json.dumps([c]))
        else:
            fmt = opt(args, "-f")
            label = re.search(r'index .Config.Labels "([^"]+)"', fmt)
            print(c["Config"]["Labels"].get(label[1], "") if label else {
                "{{.Config.Image}}": c["Config"]["Image"],
                "{{.State.Running}}": str(c["State"]["Running"]).lower(),
                "{{.State.Status}}": c["State"]["Status"],
            }[fmt])
    elif action == "create":
        name = opt(args, "--name")
        labels, mounts, env, ports, wd, network, aliases = {}, [], {}, {}, "", "", []
        i = 1
        while i < len(args):
            flag = args[i]
            if flag not in {"--name", "--hostname", "--user", "--group-add",
                            "--network", "--network-alias", "--label", "-e", "-v", "-w", "-p"}:
                break
            value = args[i + 1]
            if flag in ("--label", "-e"):
                key, val = value.split("=", 1)
                (labels if flag == "--label" else env)[key] = val
            elif flag == "-v":
                src, dst, *_ = value.split(":")
                mount = {"Source": src, "Destination": dst,
                         "Type": "bind" if src.startswith("/") else "volume"}
                if mount["Type"] == "volume":
                    mount["Name"] = src
                mounts.append(mount)
            elif flag == "-p":
                host, port, target = value.split(":")
                ports[target + "/tcp"] = [{"HostIp": host, "HostPort": port or str(40000 + len(data))}]
            elif flag == "-w":
                wd = value
            elif flag == "--network":
                network = value
            elif flag == "--network-alias":
                aliases.append(value)
            i += 2
        data[name] = {"Name": "/" + name, "Config": {"Image": args[i], "Labels": labels, "Env": env, "WorkingDir": wd},
                      "Mounts": mounts, "NetworkSettings": {"Ports": ports, "Networks": {network: {"Aliases": aliases}}},
                      "State": {"Running": False, "Status": "created"}, "server": False}
    elif action in ("start", "stop"):
        c = data[args[-1]]
        c["State"] = {"Running": action == "start", "Status": "running" if action == "start" else "exited"}
        if action == "stop":
            c["server"] = False
    elif action == "rm":
        del data[args[-1]]
    elif action == "exec":
        name = next(n for n in args[1:] if n in data)
        c = data[name]
        command = args[args.index(name) + 1:]
        if command[0] == "curl":
            if not c["server"]:
                return 1
            print(json.dumps({"environmentId": c["identity"]}))
        elif command == ["cat", STATE_HOME + "/userdata/environment-id"]:
            if not c["server"]:
                return 1
            print(c["identity"])
        elif "-d" in args:
            assert opt(args, "-w") == c["Config"]["WorkingDir"]
            script = command[2]
            assert "flock -n -o" in script and "--auto-bootstrap-project-from-cwd" in script
            assert "--no-browser" in script and ">/dev/null 2>&1" in script
            assert command[-3:] == [STATE_HOME, "0.0.0.0" if c["NetworkSettings"]["Ports"] else "127.0.0.1", "3773"]
            assert not c["server"]
            c["server"] = True
            c["identity"] = hashlib.sha256(c["Config"]["Labels"]["dev.t3.volume"].encode()).hexdigest()[:32]
        elif command[:4] == ["/usr/local/bin/t3", "auth", "pairing", "create"]:
            assert opt(command, "--ttl") == "5m"
            assert opt(command, "--base-dir") == STATE_HOME
            print("Pair URL: " + opt(command, "--base-url") + "/pair#token=mock-one-time")
        elif command[:2] == ["/usr/local/bin/t3", "connect"]:
            assert opt(command, "--base-dir") == STATE_HOME
            if command[2] == "link":
                assert "--headless" in command and "-it" in args
        elif command[0] == "tmux":
            if command[1] == "list-windows":
                print("@1")
            elif command[1] == "list-panes":
                print("%1")
    elif action in ("network", "container"):
        pass
    else:
        raise AssertionError(args)
    file.write_text(json.dumps(data))
    return 0


class BackendTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = Path(self.tmp.name)
        fake = self.path / "mock-engine"
        fake.write_text(f"#!/bin/sh\nexec {shlex.quote(sys.executable)} {shlex.quote(__file__)} --engine \"$@\"\n")
        fake.chmod(0o755)
        self.env = dict(os.environ, CONTAINER_ENGINE=str(fake), MOCK_STATE=str(self.path),
                        DEVSH_PREFIX="devsh_", HOME=str(self.path))
        self.a = self.project("one", "direct")
        self.b = self.project("two", "connect")

    def project(self, name, connection="direct", extra=""):
        p = self.path / name
        p.mkdir(parents=True, exist_ok=True)
        (p / ".dev.sh.yml").write_text(
            "image: bravado/dev.sh:t3\nx-dev:\n  terminal_backend: t3\n"
            f"  t3:\n    connection: {connection}\n{extra}")
        return p

    def cli(self, *args, ok=True):
        r = subprocess.run([str(ROOT / "bin/dev.sh"), *map(str, args)],
                           env=self.env, capture_output=True, text=True, timeout=100)
        if ok:
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        else:
            self.assertNotEqual(r.returncode, 0, r.stdout + r.stderr)
        return r.stdout + r.stderr

    def data(self):
        return json.loads((self.path / "engine.json").read_text())

    def calls(self):
        return [json.loads(line) for line in (self.path / "calls.jsonl").read_text().splitlines()]

    def test_isolation_lifecycle_and_pairing(self):
        out = self.cli(self.a)
        self.assertIn("Local URL: http://127.0.0.1:", out)
        self.assertNotIn("token=", out)
        self.cli(self.b)
        first, second = (self.data()[n] for n in ["devsh_one", "devsh_two"])
        self.assertNotEqual(first["identity"], second["identity"])
        self.assertNotEqual(first["NetworkSettings"]["Networks"], second["NetworkSettings"]["Networks"])
        self.assertEqual(second["NetworkSettings"]["Ports"], {})
        self.assertEqual(first["Config"]["Env"]["DEVSH_TERMINAL_BACKEND"], "t3")
        self.assertEqual(first["Config"]["Env"]["T3CODE_HOME"], STATE_HOME)
        self.assertEqual(len(first["Mounts"]), 2)
        self.assertIn("devsh_one", self.cli("t3", "ls"))
        self.assertIn("Terminal backend: T3", self.cli("info", "one"))
        self.assertIn(first["identity"], self.cli("one"))
        self.assertIn(first["identity"], self.cli(self.a))
        self.assertEqual(sum(c[:2] == ["exec", "-d"] for c in self.calls()), 2)
        self.assertIn("mock-one-time", self.cli("t3", "pair", "one"))
        self.assertIn("HTTPS", self.cli("t3", "pair", "one", "http://example.com", ok=False))
        self.assertIn("connect-only", self.cli("t3", "pair", "two", ok=False))
        self.cli("t3", "connect", "two")
        self.cli("t3", "connect-status", "two")
        self.cli("t3", "unlink", "two")
        self.cli("stop", "one")
        self.assertIn("stopped", self.cli("t3", "status", "one", ok=False))
        self.assertIn(first["identity"], self.cli("one"))
        self.assertIn(first["identity"], self.cli(self.a, "--rebuild"))
        self.assertEqual(first["Config"]["Labels"]["dev.t3.volume"],
                         self.data()["devsh_one"]["Config"]["Labels"]["dev.t3.volume"])
        self.cli(self.a, "--", "echo", "explicit command")
        self.assertTrue(any(c[-2:] == ["echo", "explicit command"] for c in self.calls()))
        self.assertFalse(any("tmux" in c for c in self.calls() if c[0] == "exec"))
        self.cli("stop", "one")
        self.cli("rm", "one")
        self.assertIn(first["identity"], self.cli(self.a))

    def test_collisions_and_configuration_changes(self):
        self.cli(self.a)
        other = self.project("different/one")
        self.assertIn("different workspace", self.cli(other, ok=False))
        self.assertIn("different workspace", self.cli(other, "--rebuild", "--name", "one", ok=False))
        self.cli(other, "--name", "other-one")
        self.assertNotEqual(self.data()["devsh_one"]["identity"], self.data()["devsh_other-one"]["identity"])
        self.project("one", "connect")
        self.assertIn("settings changed", self.cli(self.a, ok=False))
        self.cli(self.a, "--rebuild")
        self.assertEqual(self.data()["devsh_one"]["NetworkSettings"]["Ports"], {})
        (self.a / ".dev.sh.yml").write_text("image: bravado/dev.sh:master\n")
        self.assertIn("backend changed", self.cli(self.a, ok=False))

    def test_validation_and_default_tmux(self):
        for extra in ("privileged: true\n", "ports: ['3773:3773']\n",
                      "volumes: ['state:/home/app']\n",
                      "volumes: ['/var/run/docker.sock:/var/run/docker.sock']\n"):
            self.project("one", extra=extra)
            self.cli(self.a, "--dry-run", ok=False)
        self.project("one", extra="    host_port: 8443\n")
        command = self.cli(self.a, "--dry-run")
        self.assertIn("127.0.0.1:8443:3773", command)
        self.assertNotIn(".local/share/mise", command)
        self.assertIn("--network dev_default", self.cli(self.a, "--network", "dev_default", "--dry-run"))
        self.cli(self.a, "--network", "host", "--dry-run", ok=False)
        self.cli(self.a, "--tmux-reset", "--dry-run", ok=False)
        (self.a / ".dev.sh.yml").write_text("image: bravado/dev.sh:master\n")
        command = self.cli(self.a, "--dry-run")
        self.assertIn(".local/share/mise", command)
        self.assertNotIn("dev.terminal_backend=t3", command)
        self.cli(self.a, "--", "echo", "legacy")
        self.assertNotIn("dev.terminal_backend", self.data()["devsh_one"]["Config"]["Labels"])
        self.cli("t3", "status", "one", ok=False)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--engine"]:
        sys.exit(engine(sys.argv[2:]))
    unittest.main(verbosity=2)
