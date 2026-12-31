#!/usr/bin/env python3
# setup-test: Local runner platform
"""Exercise deployment guards without touching host VMs or GitHub."""
import base64
import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
PLATFORM = ROOT / "infra" / "runner-platform"
spec = importlib.util.spec_from_file_location("runner_platform", PLATFORM / "platform.py")
platform = importlib.util.module_from_spec(spec)
spec.loader.exec_module(platform)
POOL = next(iter(platform.POOLS["pools"]))


class DeploymentTests(unittest.TestCase):
    def setUp(self):
        self.cfg = json.loads((PLATFORM / "config.example.json").read_text())
        self.cfg.update(github_url="https://github.com/acme",
                        expected_github_login="test-admin")

    def test_capacity_refuses_existing_full_allocation(self):
        running = [{"name": "old", "status": "Running", "memory": 24 * platform.GIB}]
        with self.assertRaises(platform.PlatformError):
            platform.capacity(self.cfg, running, 32 * platform.GIB, 172 * platform.GIB)

    def test_capacity_ignores_stopped_not_unknown(self):
        stopped = [{"name": "old", "status": "Stopped", "memory": 24 * platform.GIB}]
        self.assertEqual(platform.capacity(self.cfg, stopped,
                                          32 * platform.GIB, 172 * platform.GIB)["other_running_vm_gib"], 0)
        with patch.object(platform, "command_exists"), patch.object(
            platform, "run", return_value=json.dumps({"name": "old", "status": "Broken"})):
            with self.assertRaises(platform.PlatformError):
                platform.lima_state()

    def test_disk_reserve(self):
        with self.assertRaises(platform.PlatformError):
            platform.capacity(self.cfg, [], 32 * platform.GIB, 49 * platform.GIB)

    def test_incompatible_client_refuses_startup(self):
        with patch.object(platform, "command_exists"), patch.object(
            platform, "run", return_value='{"clientVersion":{"gitVersion":"v1.32.2"}}'):
            with self.assertRaisesRegex(platform.PlatformError, "minor-version"):
                platform.check_client_version(self.cfg)
        with patch.object(platform, "command_exists"), patch.object(
            platform, "run", return_value='{"clientVersion":{"gitVersion":"v1.37.1"}}'):
            platform.check_client_version(self.cfg)

    def test_profile_and_host_isolation(self):
        template = platform.lima_template(self.cfg)
        self.assertEqual(template["memory"], "12GiB")
        self.assertEqual(template["mounts"], [])
        self.assertFalse(template["ssh"]["forwardAgent"])
        self.assertEqual(template["portForwards"][0]["hostIP"], "127.0.0.1")
        self.assertTrue(template["portForwards"][1]["ignore"])
        deny = template["portForwards"][1]
        self.assertEqual(deny["guestIP"], "0.0.0.0")
        self.assertEqual(deny["proto"], "any")
        self.assertFalse(deny["guestIPMustBeZero"])
        script = template["provision"][0]["script"]
        self.assertIn("secrets-encryption", script)
        self.assertIn("container-log-max-size", script)

    def test_initial_node_ready_also_waits_for_system_deployments(self):
        required = ["coredns", "local-path-provisioner", "metrics-server"]
        responses = iter([[], [{"metadata": {"name": name}} for name in required]])
        calls = []
        def kube(state, *args, **kwargs):
            calls.append(args)
            if args[:2] == ("get", "deployments"):
                return json.dumps({"items": next(responses)})
            return ""
        with patch.object(platform, "kube", side_effect=kube), patch.object(platform.time, "sleep") as sleep:
            platform.wait_cluster(Path("/private/state"))
        sleep.assert_called_once_with(2)
        rollouts = [args[2] for args in calls if args[:2] == ("rollout", "status")]
        self.assertEqual(rollouts, ["deployment/" + name for name in required])

    def test_runner_bounds_and_no_host_socket(self):
        for name, pool in platform.POOLS["pools"].items():
            with self.subTest(pool=name):
                values = platform.runner_values(self.cfg, name)
                self.assertEqual(values["runnerScaleSetName"], name)
                self.assertEqual(values["minRunners"], 0)
                self.assertEqual(values["maxRunners"], pool["max_runners"])
                self.assertEqual(values["controllerServiceAccount"]["namespace"], "arc-system")
                spec = values["template"]["spec"]
                self.assertFalse(spec["automountServiceAccountToken"])
                self.assertNotIn("hostPath", json.dumps(spec))
                self.assertFalse(spec["containers"][0]["securityContext"]["allowPrivilegeEscalation"])
                self.assertIn("memory", spec["containers"][0]["resources"]["limits"])
                self.assertEqual(spec["imagePullSecrets"], [{"name": "ci-registry"}])

    def test_secret_uses_stdin_not_process_arguments(self):
        calls = []
        with patch.object(platform, "kube", side_effect=lambda *a, **k: calls.append((a, k))):
            platform.secret(Path("/private/state"), "app", "arc-runners", {"key": "PRIVATE"})
        args, kwargs = calls[0]
        self.assertNotIn("PRIVATE", str(args))
        self.assertIn("data", json.loads(kwargs["input_text"]))

    def test_registry_prompt_sends_token_only_through_secret_stdin(self):
        with patch.object(platform, "load_config", return_value=self.cfg), patch.object(platform.sys.stdin, "isatty", return_value=True), patch.object(
            platform.getpass, "getpass", return_value="REGISTRY-SECRET"), patch.object(platform, "apply_object"), patch.object(
            platform, "secret") as secret:
            self.assertEqual(platform.main(["registry-secret", "--username", "account", "--prompt"]), 0)
            payload = json.loads(secret.call_args.args[3][".dockerconfigjson"])
            self.assertEqual(base64.b64decode(payload["auths"]["ghcr.io"]["auth"]).decode(), "account:REGISTRY-SECRET")

    def test_registry_prompt_refuses_noninteractive_stdin(self):
        with patch.object(platform, "load_config", return_value=self.cfg), patch.object(platform.sys.stdin, "isatty", return_value=False), patch.object(
            platform.getpass, "getpass") as prompt:
            self.assertEqual(platform.main(["registry-secret", "--username", "account", "--prompt"]), 1)
            prompt.assert_not_called()

    def test_deploy_requires_digest_before_reading_credentials(self):
        with tempfile.TemporaryDirectory() as temp:
            with patch.object(platform, "check_node"), patch.dict(platform.POOLS, image="runner:latest"):
                with self.assertRaisesRegex(platform.PlatformError, "immutable"):
                    platform.deploy_arc(self.cfg, Path(temp), Path(temp) / "absent.json")

    def test_deploy_installs_every_pool(self):
        with tempfile.TemporaryDirectory() as temp:
            app = Path(temp) / "app.json"
            platform.save(app, {"github_app_id": 1, "github_app_installation_id": 2,
                                "github_app_private_key": "PRIVATE KEY"})
            with patch.object(platform, "check_node"), patch.object(platform, "run"), patch.object(
                platform, "kube") as kube, patch.object(platform, "install_release") as install, patch("builtins.print"):
                platform.deploy_arc(self.cfg, Path(temp), app)
            applied = [json.loads(call.kwargs["input_text"]) for call in kube.call_args_list if "input_text" in call.kwargs]
            self.assertIn(platform.internet_only(), applied, "jobs are kept off the Mac and the home network")
            self.assertEqual([call.args[1] for call in install.call_args_list],
                             ["arc", *platform.POOLS["pools"]])
            for call in install.call_args_list:
                self.assertTrue(call.args[-1].is_file())

    def test_pagination_combines_pages(self):
        with patch.object(platform, "gh_json", return_value=[
            {"runners": [{"id": 1}]}, {"runners": [{"id": 2}]}]):
            self.assertEqual(platform.gh_pages("endpoint", "runners"), [{"id": 1}, {"id": 2}])

    def test_github_reads_retry_transient_failures_with_paginate_flags(self):
        messages = ["TLS handshake timeout", "i/o timeout", "connection reset by peer",
                    "unexpected EOF", "context deadline exceeded", "HTTP 429", "HTTP 502",
                    "HTTP 503", "HTTP 504"]
        command = ["gh", "api", "--hostname", "github.com", "--paginate", "--slurp", "repos/acme/project/branches"]
        for message in messages:
            with self.subTest(message=message), patch.object(platform, "run", side_effect=[
                    platform.PlatformError(message), '[{"name":"main"}]']) as run, patch.object(
                    platform.time, "sleep") as sleep, patch("builtins.print"):
                result = platform.gh_json(command[-1], paginate=True)
                self.assertEqual(result, [{"name": "main"}])
                self.assertEqual(run.call_count, 2)
                for invocation in run.call_args_list:
                    self.assertEqual(invocation.args, (command,))
                    self.assertEqual(invocation.kwargs, {"capture": True, "timeout": 120})
                sleep.assert_called_once_with(2)

    def test_github_read_timeout_retries_use_bounded_backoff(self):
        timeout = subprocess.TimeoutExpired(["gh", "api"], 120)
        with patch.object(platform, "run", side_effect=[timeout, timeout, '{"ok":true}']) as run, patch.object(
                platform.time, "sleep") as sleep, patch("builtins.print"):
            self.assertEqual(platform.gh_json("endpoint"), {"ok": True})
            self.assertEqual(run.call_count, 3)
            self.assertEqual([call.args for call in sleep.call_args_list], [(2,), (4,)])
            for invocation in run.call_args_list:
                self.assertEqual(invocation.args, (["gh", "api", "--hostname", "github.com", "endpoint"],))

    def test_github_api_destination_cannot_be_overridden_by_endpoint(self):
        for endpoint in ("https://example.invalid/repos/acme/project", "//example.invalid/repos/acme/project",
                         "--hostname=example.invalid"):
            with self.subTest(endpoint=endpoint), patch.object(platform, "run") as run:
                with self.assertRaisesRegex(platform.PlatformError, "relative endpoint"):
                    platform.gh_json(endpoint)
                run.assert_not_called()

    def test_github_read_retries_stop_after_three_failures(self):
        for error in (platform.PlatformError("HTTP 503"),
                      subprocess.TimeoutExpired(["gh", "api"], 120)):
            with self.subTest(error=type(error).__name__), patch.object(platform, "run", side_effect=error) as run, patch.object(
                    platform.time, "sleep") as sleep, patch("builtins.print"):
                with self.assertRaises(type(error)) as raised:
                    platform.gh_json("endpoint")
                self.assertIs(raised.exception, error)
                self.assertEqual(run.call_count, 3)
                self.assertEqual([call.args for call in sleep.call_args_list], [(2,), (4,)])

    def test_github_read_permissions_and_not_found_errors_are_not_retried(self):
        for message in ("HTTP 403: Resource not accessible", "HTTP 404: Not Found"):
            error = platform.PlatformError(message)
            with self.subTest(message=message), patch.object(platform, "run", side_effect=error) as run, patch.object(
                    platform.time, "sleep") as sleep:
                with self.assertRaises(platform.PlatformError) as raised:
                    platform.gh_json("endpoint", paginate=True)
                self.assertIs(raised.exception, error)
                run.assert_called_once()
                sleep.assert_not_called()

    def test_github_read_invalid_json_is_not_retried(self):
        with patch.object(platform, "run", return_value="not valid JSON") as run, patch.object(
                platform.time, "sleep") as sleep:
            with self.assertRaises(json.JSONDecodeError):
                platform.gh_json("endpoint")
            run.assert_called_once()
            sleep.assert_not_called()

    def test_canary_requires_correct_scale_set(self):
        def api(endpoint):
            return {"status": "completed", "conclusion": "success", "html_url": "https://example.org/run"}
        with patch.object(platform, "identity"), patch.object(platform, "gh_json", side_effect=api), patch.object(
            platform, "gh_pages", return_value=[{"labels": ["old"], "conclusion": "success"}]):
            with self.assertRaisesRegex(platform.PlatformError, "runner pools"):
                platform.verify_canary(self.cfg, Path("/unused"), "acme/project", 1)

    def test_canary_records_cleanup(self):
        with tempfile.TemporaryDirectory() as temp:
            with patch.object(platform, "identity"), patch.object(
                platform, "gh_json", return_value={"status": "completed", "conclusion": "success",
                                                  "html_url": "https://example.org/run"}), patch.object(
                platform, "gh_pages", return_value=[{"labels": [POOL],
                                                    "conclusion": "success"}]), patch.object(
                platform, "kube", return_value='{"items": []}'):
                platform.verify_canary(self.cfg, Path(temp), "acme/project", 1)
            self.assertTrue(json.loads((Path(temp) / "canary-evidence.json").read_text())["ephemeral_cleanup"])

    def test_canary_expected_failure_rejects_unrelated_failure(self):
        jobs = [{"labels": [POOL], "conclusion": "failure",
                 "steps": [{"name": "Checkout", "conclusion": "failure"}]}]
        with patch.object(platform, "identity"), patch.object(platform, "gh_json", return_value={
            "status": "completed", "conclusion": "failure"}), patch.object(platform, "gh_pages", return_value=jobs):
            with self.assertRaisesRegex(platform.PlatformError, "intentional"):
                platform.verify_canary(self.cfg, Path("/unused"), "acme/project", 2, "failure")

    def test_queued_cancellation_does_not_count_as_runner_cleanup(self):
        with patch.object(platform, "identity"), patch.object(platform, "gh_json", return_value={
            "status": "completed", "conclusion": "cancelled"}), patch.object(platform, "gh_pages", return_value=[{
                "labels": [POOL], "conclusion": "cancelled", "runner_name": "", "steps": []}]):
            with self.assertRaisesRegex(platform.PlatformError, "before a runner"):
                platform.verify_canary(self.cfg, Path("/unused"), "acme/project", 3, "cancelled")

    def test_failure_and_cancellation_cleanup_keep_each_run_evidence(self):
        with tempfile.TemporaryDirectory() as temp:
            state = Path(temp)
            platform.save(state / "canary-evidence.json", {"run_id": 1, "ephemeral_cleanup": True})
            cases = [(2, "failure", [{"name": "Optional failure", "conclusion": "failure"}]),
                     (3, "cancelled", [{"name": "Set up job", "conclusion": "success"}])]
            for run_id, conclusion, steps in cases:
                with patch.object(platform, "identity"), patch.object(platform, "gh_json", return_value={
                    "status": "completed", "conclusion": conclusion, "html_url": "https://example.org/run"}), patch.object(
                    platform, "gh_pages", return_value=[{"labels": [POOL], "conclusion": conclusion,
                                                       "runner_name": "test-runner", "steps": steps}]), patch.object(
                    platform, "kube", return_value='{"items": []}'):
                    platform.verify_canary(self.cfg, state, "acme/project", run_id, conclusion)
            for run_id in (1, 2, 3):
                self.assertTrue(json.loads((state / f"canary-evidence-{run_id}.json").read_text())["ephemeral_cleanup"])

    def test_render_does_not_contact_hosts(self):
        with tempfile.TemporaryDirectory() as temp:
            with patch.object(platform, "run") as run:
                output = platform.render(self.cfg, Path(temp))
                run.assert_not_called()
            for path in output.glob("*.yaml"):
                json.loads(path.read_text())

    def test_help_does_not_need_config(self):
        result = subprocess.run([sys.executable, str(PLATFORM / "platform.py"), "--help"],
                                text=True, capture_output=True, check=False)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("usage:", result.stdout)


if __name__ == "__main__":
    unittest.main()

