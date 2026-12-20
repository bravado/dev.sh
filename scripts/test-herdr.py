#!/usr/bin/env python3
"""CLI regression tests with isolated Docker/Podman and hc command doubles.

These exercise the real Bash CLI, jq, YAML parsing and argv boundaries.
Use smoke-herdr.sh to exercise the real container and Herdr protocol.
"""
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


def option(args, name):
    return args[args.index(name) + 1]


def load(path, default):
    return json.loads(path.read_text()) if path.exists() else default


def save(path, value):
    path.write_text(json.dumps(value))


def mock_engine(args, state):
    path = state / "containers.json"
    containers = load(path, {})
    action = args[0]
    if action == "ps":
        for n in containers:
            print(n)
    elif action == "inspect":
        c = containers[args[-1]]
        if "-f" in args:
            fmt = option(args, "-f")
            label = re.search(r'index .Config.Labels "([^"]+)"', fmt)
            if label:
                print(c["Config"]["Labels"].get(label[1], ""))
            else:
                print({
                    "{{.Id}}": c["Id"], "{{.Config.Image}}": c["Config"]["Image"],
                    "{{.State.Running}}": str(c["State"]["Running"]).lower(),
                    "{{.State.Status}}": c["State"]["Status"],
                }[fmt])
        else:
            print(json.dumps([c]))
    elif action == "network":
        pass
    elif action == "create":
        labels, env, mounts, aliases = {}, {}, [], []
        name, wd, network = option(args, "--name"), "", "dev_default"
        i = 1
        while i < len(args):
            a = args[i]
            if a in {"--name", "--hostname", "--user", "--group-add", "--network",
                     "--network-alias", "--label", "-e", "-v", "-w", "-p"}:
                value = args[i + 1]
                if a == "--label":
                    k, v = value.split("=", 1)
                    labels[k] = v
                elif a == "-e":
                    k, v = value.split("=", 1)
                    env[k] = v
                elif a == "-v":
                    src, dst, *_ = value.split(":")
                    mounts.append({"Type": "bind" if src.startswith("/") else "volume",
                                   "Source": src, "Destination": dst})
                elif a == "-w":
                    wd = value
                elif a == "--network":
                    network = value
                elif a == "--network-alias":
                    aliases.append(value)
                i += 2
            else:
                break
        counter_path = state / "counter.json"
        counter = load(counter_path, 0) + 1
        save(counter_path, counter)
        cid = f"{counter:08x}" + "a" * 56
        containers[name] = {
            "Id": cid, "Name": "/" + name,
            "Config": {"Labels": labels, "Env": env, "Image": args[i], "WorkingDir": wd},
            "State": {"Running": False, "Status": "created"},
            "Mounts": mounts,
            "NetworkSettings": {"Ports": {}, "Networks": {network: {"Aliases": aliases}}},
        }
        save(path, containers)
    elif action in ("start", "stop"):
        c = containers[args[-1]]
        c["State"] = {"Running": action == "start", "Status": "running" if action == "start" else "exited"}
        save(path, containers)
        if action == "stop":
            terminals = load(state / "terminals.json", {})
            terminals.pop(c["Id"], None)
            save(state / "terminals.json", terminals)
    elif action == "rm":
        del containers[args[-1]]
        save(path, containers)
    elif action == "exec":
        if "tmux" in args:
            tmux_args = args[args.index("tmux") + 1:]
            if tmux_args[0] == "list-windows":
                print("@1")
            elif tmux_args[0] == "list-panes":
                print("%1")
    elif action == "container" and args[1:] == ["update", "--help"]:
        pass
    else:
        raise AssertionError(f"unhandled engine args: {args}")


def mock_hc(args, state):
    path = state / "machines.json"
    terminals_path = state / "terminals.json"
    machines = load(path, [])
    terminals = load(terminals_path, {})
    if args[:2] == ["machine", "ls"]:
        print(json.dumps({"machines": machines}))
    elif args[:2] == ["machine", "add"]:
        assert "--install" in args and "--json" in args
        target = option(args, "--via")
        engine, *rest = shlex.split(target)
        assert Path(engine).name in ("docker", "podman")
        assert rest[0:2] == ["exec", "-i"] and rest[3:] == ["sh", "-c"]
        assert len(rest[2]) == 64
        assert any(c["Id"] == rest[2] and c["State"]["Running"]
                   for c in load(state / "containers.json", {}).values())
        name = option(args, "--name")
        used = {m["name"] for m in machines}
        if name in used:
            name = name[:30] + "-2"
        machine = {
            "name": name, "target": target, "via": True,
            "session": option(args, "--session"), "state": "connected",
        }
        machines.append(machine)
        save(path, machines)
        print(json.dumps(machine))
    elif args[:2] == ["machine", "rm"]:
        save(path, [m for m in machines if m["name"] != args[-1]])
    elif args[0] in ("ls", "run"):
        machine = next(m for m in machines if m["name"] == option(args, "--on"))
        cid = shlex.split(machine["target"])[3]
        live = terminals.setdefault(cid, [])
        if args[0] == "ls":
            print(json.dumps({"terminals": live, "machines": []}))
        else:
            assert "--bg" in args and "--no-parent" in args
            name = option(args, "--name")
            assert name not in {t["name"] for t in live}
            assert args[args.index("--") + 1:args.index("--") + 3] == ["/bin/bash", "-lc"]
            live.append({"name": name, "cwd": option(args, "--cwd"),
                         "cmd": args[-1], "address": machine["name"] + "/" + name})
            save(terminals_path, terminals)
    else:
        raise AssertionError(f"unhandled hc args: {args}")


class HerdrTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="devsh-herdr-")
        self.addCleanup(self.tmp.cleanup)
        self.state = Path(self.tmp.name)
        self.bin = self.state / "bin with 'quotes'"
        self.bin.mkdir()
        for name in ("docker", "podman", "hc"):
            (self.bin / name).symlink_to(Path(__file__).resolve())
        home = self.state / "home"
        home.mkdir()
        self.project = self.state / "project one"
        self.project.mkdir()
        # A workspace containing spaces uses an explicit valid container name.
        self.env = dict(os.environ, HOME=str(home), PATH=f"{self.bin}:{os.environ['PATH']}",
                        CONTAINER_ENGINE="docker", DEVSH_PREFIX="test_", MOCK_STATE=str(self.state))
        self.configure()
        self.name = "test_project-one"

    def configure(self, backend="herdr", terminals=None):
        if terminals is None:
            terminals = [{"name": "backend", "cmd": 'printf "%s" "two words"; bash'},
                         {"name": "review", "cmd": "bash"}]
        save(self.project / ".dev.sh.yml",
             {"x-dev": {"terminal": {"backend": backend}, "herdr": {"terminals": terminals}}})

    def cli(self, *args, success=True):
        p = subprocess.run([str(ROOT / "bin/dev.sh"), *map(str, args)], env=self.env,
                           cwd=self.project, stdin=subprocess.DEVNULL, capture_output=True, text=True)
        self.assertEqual(p.returncode == 0, success, p.stdout + p.stderr)
        return p.stdout + p.stderr

    def create(self, *args, success=True):
        return self.cli(".", "--name", "project-one", *args, success=success)

    def machines(self):
        return load(self.state / "machines.json", [])

    def containers(self):
        return load(self.state / "containers.json", {})

    def calls(self):
        path = self.state / "calls.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def test_create_reuse_name_and_explicit_command(self):
        self.create("--alias", "review-workspace")
        c = self.containers()[self.name]
        self.assertEqual(c["Config"]["Labels"]["dev.terminal_backend"], "herdr")
        self.assertEqual(c["Config"]["Env"]["DEVSH_TERMINAL_BACKEND"], "herdr")
        self.assertEqual(len(c["Mounts"]), 1, "must not inject shared mise or host socket")
        self.assertEqual(len(self.machines()), 1)
        cid = c["Id"]
        live = load(self.state / "terminals.json", {})[cid]
        self.assertEqual([t["name"] for t in live], ["backend", "review"])
        self.assertTrue(all(t["cwd"] == str(self.project) for t in live))
        self.assertEqual(live[0]["cmd"], 'printf "%s" "two words"; bash')
        self.create()
        self.cli(self.name)
        self.cli("review-workspace")
        self.assertEqual(len(self.machines()), 1)
        self.assertEqual(sum(a[:2] == ["hc", "run"] for a in self.calls()), 2)
        self.assertIn("Terminal backend: herdr", self.cli("info", self.name))
        before = len([a for a in self.calls() if a[0] == "hc"])
        self.cli(self.name, "--user", "root", "--", "echo", "a b")
        self.assertEqual(before, len([a for a in self.calls() if a[0] == "hc"]))
        self.assertIn(["docker", "exec", "--user", "root", "-it", self.name, "echo", "a b"], self.calls())
        self.assertFalse(any("tmux" in a for a in self.calls()))

    def test_stop_restart_rebuild_remove(self):
        self.create()
        old = self.containers()[self.name]["Id"]
        self.cli("stop", self.name)
        self.assertEqual(self.machines(), [])
        self.cli(self.name)
        self.assertEqual(len(self.machines()), 1)
        self.assertEqual(self.containers()[self.name]["Id"], old)
        self.create("--rebuild")
        new = self.containers()[self.name]["Id"]
        self.assertNotEqual(new, old)
        self.assertEqual(len(self.machines()), 1)
        self.assertIn(new, self.machines()[0]["target"])
        self.cli("rm", self.name, success=False)
        self.assertEqual(len(self.machines()), 1)
        self.cli("rm", "-f", self.name)
        self.assertEqual(self.machines(), [])
        self.assertEqual(self.containers(), {})

    def test_dry_run_and_invalid_settings(self):
        out = self.create("--dry-run")
        self.assertIn("DEVSH_TERMINAL_BACKEND=herdr", out)
        self.assertIn("Herdr: register", out)
        self.assertFalse(self.machines())
        self.assertFalse(self.containers())
        self.assertFalse(any(a[0] == "hc" for a in self.calls()))
        self.create("--tmux-reset", success=False)
        self.configure(backend="invalid")
        self.create(success=False)
        self.configure(terminals=[{"name": "x"}, {"name": "x"}])
        self.create(success=False)
        self.configure(terminals=[{"name": "x", "cmd": False}])
        self.create(success=False)
        self.assertFalse(self.containers())

    def test_podman_and_existing_machine_collision(self):
        self.env["CONTAINER_ENGINE"] = "podman"
        collision = {"name": "test_project-one-00000001", "target": "other@host", "via": False}
        save(self.state / "machines.json", [collision])
        self.create()
        self.assertEqual(len(self.machines()), 2)
        other, added = self.machines()
        self.assertEqual(other, collision)
        self.assertIn("podman", added["target"])
        # Reuse even if upstream/app changed the display name.
        added["name"] = "renamed"
        save(self.state / "machines.json", [other, added])
        self.create()
        self.assertEqual(len(self.machines()), 2)
        self.cli("rm", "-f", self.name)
        self.assertEqual(self.machines(), [collision])

    def test_backend_is_creation_setting(self):
        self.create()
        self.configure("none")
        self.create(success=False)
        self.cli(self.name, success=False)
        self.create("--rebuild")
        self.assertEqual(self.machines(), [])
        self.assertEqual(self.containers()[self.name]["Config"]["Labels"]["dev.terminal_backend"], "none")

    def test_two_projects_and_raw_transport(self):
        self.create()
        a = self.machines()[0]
        raw = "printf \"%s\" \"space and 'quote'\""
        subprocess.run(["sh", "-c", a["target"] + " " + shlex.quote(raw)],
                       env=self.env, check=True, capture_output=True)
        self.assertEqual(self.calls()[-1][-3:], ["sh", "-c", raw])
        other = self.state / "other"
        other.mkdir()
        self.project = other
        self.configure()
        self.cli(".", "--name", "project-two")
        self.assertEqual(len(self.machines()), 2)
        self.assertNotEqual(self.machines()[0]["target"], self.machines()[1]["target"])
        self.create(success=False)  # same container name, different project
        self.assertEqual(len(self.containers()), 2)

    def test_supervisor_bootstrap_only_tmux(self):
        script = ROOT / "etc/supervisor/conf.d/10-tmux-bootstrap.conf"
        command = next(line.split("=", 1)[1] for line in script.read_text().splitlines()
                       if line.startswith("command="))
        tmux = self.bin / "tmux"
        tmux.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$MOCK_STATE/bootstrap.log"\n')
        tmux.chmod(0o755)
        for backend in ("herdr", "none"):
            subprocess.run(shlex.split(command), env=dict(self.env, DEVSH_TERMINAL_BACKEND=backend),
                           check=True)
            self.assertFalse((self.state / "bootstrap.log").exists())
        subprocess.run(shlex.split(command), env=dict(self.env, DEVSH_TERMINAL_BACKEND="tmux"),
                       check=True)
        self.assertIn("has-session", (self.state / "bootstrap.log").read_text())

    def test_no_hc_for_none_and_tmux(self):
        self.configure("none")
        self.create()
        self.cli(self.name)
        self.assertEqual(self.machines(), [])
        self.assertFalse(any(a[0] == "hc" or "tmux" in a for a in self.calls()))
        self.configure("tmux")
        self.create("--rebuild")
        self.assertTrue(any("tmux" in a for a in self.calls()))
        self.assertFalse(any(a[0] == "hc" for a in self.calls()))
        c = self.containers()[self.name]
        self.assertEqual(c["Config"]["Labels"]["dev.terminal_backend"], "tmux")
        self.assertGreater(len(c["Mounts"]), 1, "tmux keeps existing mise mount")


if __name__ == "__main__":
    tool = Path(sys.argv[0]).name
    if tool in ("docker", "podman", "hc"):
        state = Path(os.environ["MOCK_STATE"])
        args = sys.argv[1:]
        with (state / "calls.jsonl").open("a") as f:
            f.write(json.dumps([tool, *args]) + "\n")
        (mock_hc if tool == "hc" else mock_engine)(args, state)
    else:
        for dependency in ("jq", "yq"):
            if not shutil.which(dependency):
                sys.exit(f"missing prerequisite: {dependency}")
        unittest.main()
