#!/usr/bin/env python3
"""Provision a bounded local CI cluster and its runner pools."""
import argparse
import base64
import datetime as dt
import getpass
import json
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.parse
from pathlib import Path

ROOT = Path(__file__).resolve().parent
POOLS = json.loads((ROOT / "pools.json").read_text(encoding="utf-8"))
GIB = 1024 ** 3
K3S_UNIT = """[Unit]
Description=K3s CI cluster
Wants=network-online.target
After=network-online.target
[Service]
Type=notify
ExecStart=/usr/local/bin/k3s server
Restart=always
RestartSec=5s
KillMode=process
Delegate=yes
LimitNOFILE=1048576
TasksMax=infinity
[Install]
WantedBy=multi-user.target
"""


class PlatformError(Exception):
    """An unmet prerequisite or unsafe transition."""


def run(args, *, input_text=None, capture=False, timeout=600):
    result = subprocess.run(
        [str(a) for a in args], input=input_text, text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
        timeout=timeout, check=False,
    )
    if result.returncode:
        # Avoid echoing command arguments or stdin: they may contain a token.
        detail = (result.stderr or "").strip()[-1500:] if capture else ""
        raise PlatformError(f"{Path(str(args[0])).name} failed ({result.returncode}). {detail}")
    return result.stdout if capture else ""


def command_exists(name):
    if not shutil.which(name):
        raise PlatformError(f"Missing {name}; install it in the host terminal first.")


def save(path, obj, *, mode=0o600):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2) + "\n", encoding="utf-8")
    path.chmod(mode)


def github_path(url):
    match = re.fullmatch(r"https://github[.]com/([A-Za-z0-9_.-]+)(?:/([A-Za-z0-9_.-]+))?", url)
    if not match:
        raise PlatformError("github_url must be a GitHub organization or repository URL.")
    owner, repo = match.groups()
    return f"repos/{owner}/{repo}" if repo else f"orgs/{owner}"


def load_config(path):
    if not path.is_file():
        raise PlatformError("Run 'init', then fill in the local configuration.")
    cfg = json.loads(path.read_text(encoding="utf-8"))
    github_path(cfg["github_url"])
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,39}", cfg["vm_name"]):
        raise PlatformError("Invalid VM name.")
    if not 4 <= cfg["memory_gib"] <= 24 or not 1 <= cfg["cpus"] <= 12:
        raise PlatformError("VM allocation is outside the supported host envelope.")
    if not re.fullmatch(r"v[0-9]+[.][0-9]+[.][0-9]+[+]k3s[0-9]+", cfg["versions"]["k3s"]):
        raise PlatformError("Pin a K3s release version.")
    return cfg


def gh_json(endpoint, *, paginate=False):
    destination = urllib.parse.urlsplit(endpoint)
    if destination.scheme or destination.netloc or endpoint.startswith("-"):
        raise PlatformError("GitHub API reads require a relative endpoint on github.com.")
    args = ["gh", "api", "--hostname", "github.com"]
    if paginate:
        args += ["--paginate", "--slurp"]
    for attempt in range(3):
        try:
            return json.loads(run(args + [endpoint], capture=True, timeout=120))
        except (PlatformError, subprocess.TimeoutExpired) as error:
            transient = isinstance(error, subprocess.TimeoutExpired) or any(
                marker in str(error).lower() for marker in (
                    "tls handshake timeout", "i/o timeout", "connection reset by peer",
                    "unexpected eof", "context deadline exceeded", "http 429", "http 502",
                    "http 503", "http 504"))
            if not transient or attempt == 2:
                raise
            delay = 2 ** (attempt + 1)
            print(f"GitHub API read temporarily failed; retrying ({attempt + 2}/3) in {delay}s…", flush=True)
            time.sleep(delay)


def gh_pages(endpoint, key=None):
    pages = gh_json(endpoint, paginate=True)
    result = []
    for page in pages:
        result.extend(page[key] if key else page)
    return result


def identity(cfg):
    command_exists("gh")
    login = gh_json("user")["login"]
    expected = cfg.get("expected_github_login")
    if not expected or login != expected:
        raise PlatformError("Set expected_github_login to the verified personal account; identity mismatch.")
    return login


def lima_state():
    command_exists("limactl")
    output = run(["limactl", "list", "--json"], capture=True, timeout=30)
    instances = [json.loads(line) for line in output.splitlines() if line.strip()]
    for vm in instances:
        if vm.get("status") not in ("Running", "Stopped"):
            raise PlatformError(f"Cannot verify state of VM {vm.get('name')}; refusing capacity decisions.")
        if vm.get("errors"):
            raise PlatformError(f"VM inspection errors for {vm.get('name')}.")
    return instances


def capacity(cfg, instances, host_memory, free_disk):
    other = sum(vm["memory"] for vm in instances
                if vm["status"] == "Running" and vm["name"] != cfg["vm_name"])
    needed = (cfg["memory_gib"] + cfg["reserve_host_gib"]) * GIB + other
    if needed > host_memory:
        raise PlatformError("Insufficient host RAM headroom. Drain idle old workloads first.")
    if free_disk < cfg["min_free_disk_gib"] * GIB:
        raise PlatformError("Insufficient physical disk headroom.")
    return {"other_running_vm_gib": round(other / GIB, 2),
            "new_vm_gib": cfg["memory_gib"],
            "host_reserve_gib": cfg["reserve_host_gib"]}


def preflight(cfg):
    if sys.platform != "darwin":
        raise PlatformError("The Studio host command requires macOS.")
    command_exists("sysctl")
    instances = lima_state()
    memory = int(run(["sysctl", "-n", "hw.memsize"], capture=True))
    if run(["uname", "-m"], capture=True).strip() != "arm64":
        raise PlatformError("The cluster VM requires Apple Silicon.")
    return capacity(cfg, instances, memory, shutil.disk_usage(ROOT).free)


def check_client_version(cfg):
    command_exists("kubectl")
    version = json.loads(run(["kubectl", "version", "--client", "-o", "json"], capture=True))["clientVersion"]
    client = re.match(r"v([0-9]+)[.]([0-9]+)", version["gitVersion"])
    server = re.match(r"v([0-9]+)[.]([0-9]+)", cfg["versions"]["k3s"])
    if (not client or not server or client[1] != server[1]
            or abs(int(client[2]) - int(server[2])) > 1):
        raise PlatformError("kubectl is outside the selected Kubernetes release's supported "
                            "minor-version range. Install a matching client before VM startup.")


def namespace(name):
    return {"apiVersion": "v1", "kind": "Namespace",
            "metadata": {"name": name, "labels": {"ci-platform": "true"}}}


def port_forwards(cfg):
    return [
        {"guestPort": 6443, "hostPort": cfg["api_host_port"],
         "hostIP": "127.0.0.1", "proto": "tcp"},
        # Ignore wildcard listeners as well as interface-specific ones. The
        # default guestIP=127.0.0.1 ignore rule skips wildcard bind addresses.
        {"guestIP": "0.0.0.0", "guestIPMustBeZero": False,
         "guestPortRange": [1, 65535], "proto": "any", "ignore": True},
    ]


def lima_template(cfg):
    kconfig = {
        "node-name": cfg["vm_name"], "disable": ["traefik", "servicelb"],
        "secrets-encryption": True, "write-kubeconfig-mode": "0600",
        "tls-san": ["127.0.0.1", "localhost"],
        "kubelet-arg": [
            "system-reserved=cpu=500m,memory=512Mi",
            "kube-reserved=cpu=500m,memory=512Mi",
            "eviction-hard=memory.available<512Mi,nodefs.available<15%",
            "container-log-max-size=10Mi", "container-log-max-files=3",
        ],
        "node-label": ["ci.platform/host=studio", "ci.platform/persistent=true"],
    }
    script = (
        "#!/bin/bash\nset -euo pipefail\n"
        + "export K3S_VERSION=" + shlex.quote(cfg["versions"]["k3s"]) + "\n"
        + "export K3S_CONFIG_JSON=" + shlex.quote(json.dumps(kconfig)) + "\n"
        + "export K3S_UNIT=" + shlex.quote(K3S_UNIT) + "\n"
        + (ROOT / "guest-bootstrap.sh").read_text(encoding="utf-8")
    )
    return {
        "minimumLimaVersion": "2.2.1", "vmType": "vz", "arch": "aarch64",
        "images": [cfg["guest_image"]], "cpus": cfg["cpus"],
        "memory": f"{cfg['memory_gib']}GiB", "disk": f"{cfg['disk_gib']}GiB",
        "mounts": [], "containerd": {"system": False, "user": False},
        "ssh": {"localPort": cfg["ssh_host_port"], "forwardAgent": False,
                "loadDotSSHPubKeys": False},
        "networks": [{"vzNAT": True}],
        "portForwards": port_forwards(cfg),
        "provision": [{"mode": "system", "script": script}],
        "probes": [{
            "mode": "readiness", "description": "K3s API and node ready",
            "script": "#!/bin/bash\nset -e\nsudo k3s kubectl wait --for=condition=Ready node --all --timeout=180s\n",
        }],
    }


def quota():
    return {"apiVersion": "v1", "kind": "ResourceQuota",
            "metadata": {"name": "runner-budget", "namespace": "arc-runners"},
            "spec": {"hard": POOLS["quota"]}}


def internet_only():
    """Jobs run other people's code. They get DNS and the internet, not the Mac's own pages, the home network or the cluster."""
    private = ["10.0.0.0/8", "100.64.0.0/10", "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16"]
    dns = {"namespaceSelector": {"matchLabels": {"kubernetes.io/metadata.name": "kube-system"}},
           "podSelector": {"matchLabels": {"k8s-app": "kube-dns"}}}
    return {"apiVersion": "networking.k8s.io/v1", "kind": "NetworkPolicy",
            "metadata": {"name": "internet-only", "namespace": "arc-runners"},
            "spec": {"podSelector": {}, "policyTypes": ["Ingress", "Egress"], "egress": [
                {"to": [dns], "ports": [{"protocol": p, "port": 53} for p in ("UDP", "TCP")]},
                {"to": [{"ipBlock": {"cidr": "0.0.0.0/0", "except": private}}]}]}}


def runner_values(cfg, name):
    pool = POOLS["pools"][name]
    values = {
        "githubConfigUrl": cfg["github_url"], "githubConfigSecret": "arc-github-app",
        "runnerScaleSetName": name, "minRunners": 0, "maxRunners": pool["max_runners"],
        "controllerServiceAccount": {"namespace": "arc-system", "name": "arc-controller"},
        "template": {"metadata": {"labels": {"ci-platform-runner": "true"}},
                     "spec": {"nodeSelector": {"ci.platform/host": "studio"},
                              "automountServiceAccountToken": False,
                              "securityContext": {"runAsUser": 1001, "runAsGroup": 1001,
                                                  "fsGroup": 1001},
                              "containers": [{
                                  "name": "runner", "image": POOLS["image"],
                                  "command": ["/home/runner/run.sh"],
                                  "securityContext": {"allowPrivilegeEscalation": False},
                                  "resources": {"requests": pool["requests"], "limits": pool["limits"]},
                                  "volumeMounts": [{"name": "work", "mountPath": "/home/runner/_work"}],
                              }],
                              "volumes": [{"name": "work", "emptyDir": {"sizeLimit": pool["work"]}}]}},
        "listenerTemplate": {"spec": {"containers": [{
            "name": "listener", "resources": {"requests": {"cpu": "100m", "memory": "128Mi"},
                                              "limits": {"memory": "256Mi"}}}]}},
    }
    if cfg.get("runner_group"):
        values["runnerGroup"] = cfg["runner_group"]
    if cfg.get("image_pull_secret"):
        values["template"]["spec"]["imagePullSecrets"] = [{"name": cfg["image_pull_secret"]}]
    return values


def render(cfg, state):
    output = state / "rendered"
    output.mkdir(parents=True, exist_ok=True)
    save(output / "lima.yaml", lima_template(cfg))
    save(output / "quota.yaml", quota())
    save(output / "controller.yaml", {
        "serviceAccount": {"create": True, "name": "arc-controller"},
        "metrics": {"controllerManagerAddr": ":8080", "listenerAddr": ":8080",
                    "listenerEndpoint": "/metrics"},
        "resources": {"requests": {"cpu": "100m", "memory": "128Mi"},
                      "limits": {"memory": "256Mi"}},
    })
    for name in POOLS["pools"]:
        save(output / f"{name}.yaml", runner_values(cfg, name))
    return output


def kube(state, *args, input_text=None, capture=False, timeout=600):
    command_exists("kubectl")
    return run(["kubectl", "--kubeconfig", state / "kubeconfig", *args],
               input_text=input_text, capture=capture, timeout=timeout)


def apply_object(state, obj):
    kube(state, "apply", "-f", "-", input_text=json.dumps(obj))


def get_kubeconfig(cfg, state):
    raw = run(["limactl", "shell", cfg["vm_name"], "sudo", "cat",
               "/etc/rancher/k3s/k3s.yaml"], capture=True)
    # Avoid a PyYAML dependency. kubectl can consume and emit JSON kubeconfig.
    with tempfile.TemporaryDirectory() as temp:
        path = Path(temp) / "kubeconfig"
        path.write_text(raw, encoding="utf-8")
        path.chmod(0o600)
        doc = json.loads(run(["kubectl", "--kubeconfig", path, "config", "view",
                              "--raw", "-o", "json"], capture=True))
    cluster = doc["clusters"][0]
    cluster["name"] = cfg["vm_name"]
    cluster["cluster"]["server"] = f"https://127.0.0.1:{cfg['api_host_port']}"
    doc["users"][0]["name"] = cfg["vm_name"] + "-admin"
    doc["contexts"][0] = {"name": cfg["vm_name"], "context": {
        "cluster": cluster["name"], "user": doc["users"][0]["name"]}}
    doc["current-context"] = cfg["vm_name"]
    save(state / "kubeconfig", doc)


def helm(state, *args):
    command_exists("helm")
    run(["helm", "--kubeconfig", state / "kubeconfig", *args], timeout=900)


def install_release(state, name, namespace_name, chart, version, values):
    helm(state, "upgrade", "--install", name, chart, "--namespace", namespace_name,
         "--create-namespace", "--version", version, "--values", values,
         "--wait", "--timeout", "10m")


def secret(state, name, ns, values, secret_type="Opaque"):
    # JSON via stdin keeps private key/password out of process arguments and disk.
    apply_object(state, {"apiVersion": "v1", "kind": "Secret",
                        "metadata": {"name": name, "namespace": ns},
                        "type": secret_type, "data": {
                            key: base64.b64encode(value.encode()).decode()
                            for key, value in values.items()}})


def start(cfg, state):
    check_client_version(cfg)
    print(json.dumps(preflight(cfg), indent=2))
    output = render(cfg, state)
    instances = lima_state()
    existing = next((v for v in instances if v["name"] == cfg["vm_name"]), None)
    if existing:
        if (existing["cpus"] != cfg["cpus"]
                or existing["memory"] != cfg["memory_gib"] * GIB
                or existing["disk"] != cfg["disk_gib"] * GIB):
            raise PlatformError("Existing VM differs. Drain/stop, back up and explicitly resize it first.")
        run(["limactl", "start", "--tty=false", cfg["vm_name"]])
    else:
        run(["limactl", "validate", output / "lima.yaml"])
        run(["limactl", "start", "--tty=false", "--name", cfg["vm_name"], output / "lima.yaml"],
            timeout=1200)
    get_kubeconfig(cfg, state)
    wait_cluster(state)


def wait_cluster(state):
    kube(state, "wait", "--for=condition=Ready", "node", "--all", "--timeout=180s")
    required = {"coredns", "local-path-provisioner", "metrics-server"}
    # K3s can report a Ready node before its bundled manifests are applied.
    deadline = time.monotonic() + 90
    while True:
        deployments = json.loads(kube(state, "get", "deployments", "-n", "kube-system", "-o", "json", capture=True))
        existing = {item["metadata"]["name"] for item in deployments["items"]}
        if required <= existing:
            break
        if time.monotonic() >= deadline:
            raise PlatformError("K3s system deployments are missing: " + ", ".join(sorted(required - existing)))
        time.sleep(2)
    for name in sorted(required):
        kube(state, "rollout", "status", "deployment/" + name, "-n", "kube-system", "--timeout=180s")


def check_node(cfg, state):
    nodes = json.loads(kube(state, "get", "nodes", "-o", "json", capture=True))
    if not any(n["metadata"]["name"] == cfg["vm_name"] and any(
            c["type"] == "Ready" and c["status"] == "True"
            for c in n["status"]["conditions"]) for n in nodes["items"]):
        raise PlatformError("Managed node is not Ready.")


def deploy_arc(cfg, state, app_file):
    check_node(cfg, state)
    if not re.fullmatch(r".+@sha256:[0-9a-f]{64}", POOLS["image"]):
        raise PlatformError("Set image in pools.json to the built custom image's immutable ARM64 digest.")
    if app_file.stat().st_mode & 0o077:
        raise PlatformError("ARC App credential file must be mode 0600.")
    app = json.loads(app_file.read_text())
    values = {k: str(app[k]) for k in (
        "github_app_id", "github_app_installation_id", "github_app_private_key")}
    if not values["github_app_id"] or "PRIVATE KEY" not in values["github_app_private_key"]:
        raise PlatformError("Invalid App credentials.")
    scope = github_path(cfg["github_url"])
    run([sys.executable, ROOT / "check_app.py", "--app-file", app_file,
         "--organization", scope.split("/")[1], "--scope",
         "organization" if scope.startswith("orgs/") else "repository"])
    for ns in ("arc-system", "arc-runners"):
        apply_object(state, namespace(ns))
    if cfg.get("image_pull_secret"):
        kube(state, "get", "secret", cfg["image_pull_secret"], "-n", "arc-runners", capture=True)
    secret(state, "arc-github-app", "arc-runners", values)
    output = render(cfg, state)
    apply_object(state, quota())
    apply_object(state, internet_only())
    install_release(state, "arc", "arc-system",
                    "oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller",
                    cfg["versions"]["arc"], output / "controller.yaml")
    for name in POOLS["pools"]:
        install_release(state, name, "arc-runners",
                        "oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set",
                        cfg["versions"]["arc"], output / f"{name}.yaml")
    kube(state, "get", "autoscalingrunnersets", "-n", "arc-runners")
    print("ARC installed. Run the canary workflow before routing real jobs.")


def verify_canary(cfg, state, repository, run_id, expected_conclusion="success"):
    identity(cfg)
    record = gh_json(f"repos/{repository}/actions/runs/{run_id}")
    if record["status"] != "completed" or record["conclusion"] != expected_conclusion:
        raise PlatformError("Canary has not completed with the expected " + expected_conclusion + " result.")
    jobs = gh_pages(f"repos/{repository}/actions/runs/{run_id}/jobs?per_page=100", "jobs")
    expected = next((name for name in POOLS["pools"] if jobs and all(
        name in j.get("labels", []) and j["conclusion"] == expected_conclusion for j in jobs)), None)
    if not expected:
        raise PlatformError("Canary did not run with the expected result on one of the runner pools.")
    if expected_conclusion == "failure":
        for job in jobs:
            failed = [step["name"] for step in job.get("steps", []) if step.get("conclusion") == "failure"]
            if failed != ["Optional failure"]:
                raise PlatformError("Failure was not confined to the intentional canary failure step.")
    elif expected_conclusion == "cancelled":
        if not all(job.get("runner_name") and any(
                step["name"] == "Set up job" and step.get("conclusion") == "success"
                for step in job.get("steps", [])) for job in jobs):
            raise PlatformError("Canary was cancelled before a runner started; this does not test running-job cleanup.")
    # Require observable cleanup, not just a workflow success.
    for _ in range(30):
        pods = json.loads(kube(state, "get", "pods", "-n", "arc-runners",
                              "-l", "ci-platform-runner=true", "-o", "json", capture=True))
        if not pods["items"]:
            evidence = {
                "run_id": run_id, "url": record["html_url"], "scale_set": expected,
                "expected_conclusion": expected_conclusion,
                "verified_at": dt.datetime.now(dt.timezone.utc).isoformat(),
                "ephemeral_cleanup": True}
            latest = state / "canary-evidence.json"
            if latest.exists():
                previous = json.loads(latest.read_text())
                if "run_id" in previous:
                    save(state / f"canary-evidence-{int(previous['run_id'])}.json", previous)
            save(state / f"canary-evidence-{run_id}.json", evidence)
            save(latest, evidence)
            print("Canary " + expected_conclusion + " and ephemeral cleanup verified.")
            return
        time.sleep(2)
    raise PlatformError("Runner pods are still present; cleanup/scale-to-zero unverified.")


def parser():
    p = argparse.ArgumentParser(
        description="Deploy the local ARM64 K3s CI cluster and its runner pools.",
        epilog="Examples: platform.py init; platform.py --config PATH preflight; "
               "platform.py --config PATH render")
    p.add_argument("--config", type=Path, default=ROOT / ".local" / "config.json")
    sub = p.add_subparsers(dest="command", required=True)
    sub.add_parser("init", help="Create an editable private configuration.")
    registry = sub.add_parser("registry-secret", help="Store a private registry read credential via stdin.")
    registry.add_argument("--username", required=True)
    token_source = registry.add_mutually_exclusive_group(required=True)
    token_source.add_argument("--token-file", type=Path)
    token_source.add_argument("--prompt", action="store_true", help="Read the token from a hidden terminal prompt.")
    sub.add_parser("preflight", help="Check the host's memory and disk headroom.")
    sub.add_parser("render", help="Write the VM and Helm values without contacting anything.")
    sub.add_parser("start", help="Create or start the cluster VM.")
    child = sub.add_parser("deploy-arc", help="Install the controller and every pool in pools.json.")
    child.add_argument("--app-file", type=Path, required=True)
    child = sub.add_parser("verify-canary", help="Check a canary run and that its runner is gone.")
    child.add_argument("--repository", required=True)
    child.add_argument("--run-id", type=int, required=True)
    child.add_argument("--expected-conclusion", choices=("success", "failure", "cancelled"), default="success",
                       help="Expected lifecycle test result; cancellations must have started a runner.")
    return p


def main(argv=None):
    args = parser().parse_args(argv)
    state = args.config.resolve().parent
    try:
        if args.command == "init":
            if args.config.exists():
                raise PlatformError("Configuration already exists; refusing to overwrite it.")
            save(args.config, json.loads((ROOT / "config.example.json").read_text()))
            print(f"Fill in {args.config}; do not commit it.")
            return 0
        cfg = load_config(args.config)
        if args.command == "registry-secret":
            if not cfg.get("image_pull_secret"):
                raise PlatformError("Configure image_pull_secret first.")
            if args.prompt:
                if not sys.stdin.isatty():
                    raise PlatformError("Hidden token prompt requires an interactive terminal.")
                token = getpass.getpass("Registry PAT (read:packages only): ").strip()
            else:
                if args.token_file.stat().st_mode & 0o077:
                    raise PlatformError("Registry token file must be mode 0600.")
                token = args.token_file.read_text().strip()
            if not token:
                raise PlatformError("Empty registry token.")
            auth = base64.b64encode((args.username + ":" + token).encode()).decode()
            apply_object(state, namespace("arc-runners"))
            secret(state, cfg["image_pull_secret"], "arc-runners",
                   {".dockerconfigjson": json.dumps({"auths": {"ghcr.io": {"auth": auth}}})},
                   "kubernetes.io/dockerconfigjson")
        elif args.command == "preflight":
            print(json.dumps(preflight(cfg), indent=2))
        elif args.command == "render":
            print(render(cfg, state))
        elif args.command == "start":
            start(cfg, state)
        elif args.command == "deploy-arc":
            deploy_arc(cfg, state, args.app_file)
        elif args.command == "verify-canary":
            if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", args.repository):
                raise PlatformError("Invalid repository name.")
            verify_canary(cfg, state, args.repository, args.run_id, args.expected_conclusion)
        return 0
    except (PlatformError, OSError, ValueError, KeyError, subprocess.TimeoutExpired) as error:
        print(f"Error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())

