"""Runs the #1386 live exchange: one independent peer against one released peer.

usage: run_live.py OUT_DIR AGENT_PYTHON [SCENARIO ...]
"""
import json, pathlib, signal, socket, subprocess, sys, time
from concurrent.futures import ThreadPoolExecutor

OUT, PY = pathlib.Path(sys.argv[1]).resolve(), sys.argv[2]
HERE = pathlib.Path(__file__).resolve().parent
REPO = str(HERE.parents[2])   # a v1.9.0 checkout that contains Examples/WireTrialPeer
AGENT = HERE.parent / "implementation" / "agent.py"
IMAGE = "axoloty-dev:swift-6.4.4-pin"
TYPE, CHANNEL = "trial.sensor.Node", "trial-readings"
PROVIDER, OBSERVER = "aaaaaaaa-0000-4000-8000-000000000001", "bbbbbbbb-0000-4000-8000-000000000002"
OBJECT = "cccccccc-0000-4000-8000-000000000003"
LEASE = 6000


def port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Trial:
    def __init__(self, name):
        self.name, self.dir = name, OUT / name
        self.dir.mkdir(parents=True)
        self.port, self.namespace = port(), f"trial-{name}"
        self.procs, self.containers = [], []
        self.marks = open(self.dir / "marks.jsonl", "a", buffering=1)

    def mark(self, what):
        self.marks.write(json.dumps({"wall_ms": int(time.time() * 1000), "mark": what}) + "\n")
        print(f"[{self.name}] {what}", flush=True)

    def docker(self, tag, *command):
        name = f"wire1386-{self.name}-{tag}"
        log = open(self.dir / f"{tag}.log", "ab")
        proc = subprocess.Popen(["docker", "run", "--rm", "--init", "--name", name, "--network", "host",
                                 "-v", f"{REPO}:/workspace:ro", "-e", "LD_LIBRARY_PATH=/workspace/.build/trial/deps/c/lib",
                                 IMAGE, *command], stdout=log, stderr=log)
        self.containers.append(name)
        return name, proc

    def router(self):
        self.router_name, self.router_proc = self.docker(
            "router", "/workspace/.build/trial/deps/router/zenohd", "-l", f"tcp/127.0.0.1:{self.port}", "--no-multicast-scouting")
        deadline = time.time() + 20
        while time.time() < deadline:
            with socket.socket() as s:
                if s.connect_ex(("127.0.0.1", self.port)) == 0:
                    return
            time.sleep(0.1)
        raise RuntimeError("router did not listen")

    def kill(self, handle, sig="KILL"):
        name, proc = handle
        if name is None:
            proc.send_signal(getattr(signal, "SIG" + sig))
        else:
            # The peer is a child of docker's init, so signal it by name inside.
            subprocess.run(["docker", "exec", name, "sh", "-c", f"kill -{sig} $(pgrep -x WireTrialPeer || pgrep -x zenohd)"], check=False)
        proc.wait(20)

    def agent(self, tag, *command):
        log = open(self.dir / f"{tag}.log", "ab")
        proc = subprocess.Popen([PY, *map(str, command)], stdout=log, stderr=log)
        self.procs.append(proc)
        return None, proc

    def sniff(self):
        self.agent("sniffer", HERE / "sniffer.py", f"tcp/127.0.0.1:{self.port}", self.namespace, self.dir / "capture.jsonl", 600)

    def common(self, source):
        return ["--endpoint", f"tcp/127.0.0.1:{self.port}", "--namespace", self.namespace, "--source-id", source,
                "--object-type", TYPE, "--channel", CHANNEL, "--duration-s", "600"]

    def provider(self, side, tag, epoch):
        extra = ["--object-id", OBJECT, "--interval-ms", "500", "--lease-ms", str(LEASE)]
        if side == "python":
            return self.agent(tag, AGENT, "provider", *self.common(PROVIDER), *extra, "--owner-epoch", epoch,
                              "--journal", self.dir / f"{tag}.jsonl")
        return self.docker(tag, "/workspace/.build/trial/swift/out/Products/Debug-linux-x86_64/WireTrialPeer", "provider", *self.common(PROVIDER), *extra)

    def observer(self, side, tag):
        if side == "python":
            return self.agent(tag, AGENT, "observer", *self.common(OBSERVER), "--journal", self.dir / f"{tag}.jsonl")
        return self.docker(tag, "/workspace/.build/trial/swift/out/Products/Debug-linux-x86_64/WireTrialPeer", "observer",
                           *self.common(OBSERVER), "--lease-ms", str(LEASE))

    def wait_frame(self, family, source, after):
        # Phases start at the first captured frame of a peer, not at its launch.
        deadline = time.time() + 30
        while time.time() < deadline:
            for line in open(self.dir / "capture.jsonl") if (self.dir / "capture.jsonl").exists() else []:
                r = json.loads(line) if line.endswith("\n") else {}
                if r.get("wall_ms", 0) >= after and (family == "ready" and r["kind"] == "ready"
                        or f"/{family}" in r.get("route", "") and source in r["route"]):
                    return
            time.sleep(0.05)
        raise RuntimeError(f"no {family} frame from {source or 'sniffer'} within 30 s")

    def close(self):
        for proc in self.procs:
            if proc.poll() is None:
                proc.kill()
                proc.wait(10)
        for name in self.containers:
            subprocess.run(["docker", "rm", "-f", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def exchange(trial, provider_side, observer_side, late):
    trial.router()
    trial.sniff()
    trial.wait_frame("ready", "", 0)

    def provider():
        now = time.time() * 1000
        handle = trial.provider(provider_side, "provider-1", 1001)
        trial.wait_frame("ADV:", PROVIDER, now)
        trial.mark("provider up")
        return handle

    def observer():
        now = time.time() * 1000
        trial.observer(observer_side, "observer")
        trial.wait_frame("DSC", OBSERVER, now)
        trial.mark("observer up")

    if late:
        handle = provider()
        time.sleep(2)
        observer()
    else:
        observer()
        handle = provider()
    time.sleep(8)
    return handle


def scenario(name, provider_side, observer_side):
    kind = name.split("-")[0]
    trial = Trial(name)
    try:
        provider = exchange(trial, provider_side, observer_side, late=kind == "late")
        if kind in ("crash", "late"):
            trial.mark("provider killed")
            trial.kill(provider)
            time.sleep(LEASE / 1000 + 3)
            now = time.time() * 1000
            provider = trial.provider(provider_side, "provider-2", 1002)
            trial.wait_frame("ADV:", PROVIDER, now)
            trial.mark("provider restarted")
            time.sleep(8)
        else:
            trial.mark("router killed")
            trial.kill((trial.router_name, trial.router_proc))
            time.sleep(12 if kind == "outage" else 2)
            trial.router()
            trial.mark("router restarted")
            time.sleep(15)
        trial.mark("provider asked to stop")
        trial.kill(provider, "TERM")
        time.sleep(2)
        trial.mark("end")
    finally:
        trial.close()


ALL = {f"{kind}-{p[:2]}-{o[:2]}": (p, o) for kind in ("crash", "late", "outage", "blip")
       for p, o in (("python", "swift"), ("swift", "python"), ("swift", "swift"))}
def main():
    names = sys.argv[3:] or list(ALL)
    # Scenarios share nothing: each has its own router, port, namespace and containers.
    with ThreadPoolExecutor(max_workers=4) as pool:
        runs = {name: pool.submit(scenario, name, *ALL[name]) for name in names}
    failed = {name: run.exception() for name, run in runs.items() if run.exception()}
    for name, error in failed.items():
        print(f"FAILED {name}: {error!r}")
    sys.exit(bool(failed))


if __name__ == "__main__":
    main()
