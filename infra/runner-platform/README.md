# Local runner platform

The ARM64 Linux runners on the Studio: a K3s cluster in the Lima VM `ci-k3s`,
where Actions Runner Controller (ARC) starts a fresh pod for every job. It is
independent of `setup.sh`. Pull requests and pushes in this repository stay on
hosted runners; only manual `ci.yml` dispatches (via `linux_runner`) and
`runner-canary.yml` use the cluster.

| File | What it is |
| --- | --- |
| `pools.json` | The runner image, the budget of all runners together, and every pool's size |
| `platform.py` | Creates the VM and installs the controller and the pools |
| `config.example.json` | The VM's size, versions and ports |
| `check_app.py` | Checks the GitHub App that ARC signs in with |
| `guest-bootstrap.sh` | Installs K3s inside the VM |
| `runner/` | The runner image; see its README |

## Set it up

You need Lima 2.2.1+, Helm, a kubectl within one minor version of K3s, Python 3
and a signed-in `gh`. Run the commands in an ordinary terminal on the Studio.

1. `python3 infra/runner-platform/platform.py init`, then fill in
   `expected_github_login` and `github_url` in `.local/config.json`. That folder
   also gets the cluster's administrator kubeconfig. Keep it private.
2. `platform.py preflight` checks the free memory and disk. `platform.py render`
   writes the VM and Helm values to `.local/rendered` without contacting anything.
3. `platform.py start` creates the VM, or starts the existing one. It refuses one
   of another size: stop it and resize it with Lima first, and never recreate the
   disk to resize it.
4. `platform.py registry-secret --username ACCOUNT --prompt` stores a classic
   token with only `read:packages`, which the pods use to get the image.
5. Create an organization-owned GitHub App with Self-hosted runners read/write
   and Metadata read. Put `github_app_id`, `github_app_installation_id` and
   `github_app_private_key` in a mode-0600 JSON file outside Git.
6. `platform.py deploy-arc --app-file /PRIVATE/app.json` checks the App and
   installs the controller and every pool.

The VM has no host mounts and no SSH agent, and only the Kubernetes API is
forwarded, to port 16443 on loopback. Jobs reach the internet, but not
the Mac's own pages, the home network or the cluster (`internet_only` in
`platform.py`). Keys and tokens reach Kubernetes through stdin, never through
arguments or output.

## Change a pool or the image

Change `pools.json`, then run `deploy-arc` again. The runner-image workflow
builds and tests the image, and publishes it from `main`; `image` takes the
digest it reports, never a tag. Keep the old digest until a canary has passed.

To add a pool, add its name and sizes. Its memory has to fit in `quota` together
with the pools that run at the same time, and `quota` in the VM.

Dispatch `runner-canary.yml`, or `examples/canary.yml` in another repository, and
check it with `platform.py verify-canary --repository OWNER/REPO --run-id ID`.
Add `--expected-conclusion failure` or `cancelled` for those two tests: the first
may only fail at `Optional failure`, and the second must be cancelled after `Set
up job`. Container and service jobs, Docker builds and firmware builds are not
supported on these pools.

## Tests

`python3 tests/infra/test_runner_platform.py`, or `./setup.sh --test` for
everything. They stub every outside command, so they do not prove that a cluster
works; the canary does.
