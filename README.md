# ops-center-builder (build_agent)

The build agent for [OpsCenter](https://github.com/kittyfromouterspace/ops-center).
It runs in its own VM, claims queued builds from the control plane, runs the
project's build for its stack profile (Phoenix/OTP, Laravel, plain PHP,
Next.js, Flask, static), registers a content-addressed artifact, and hands
the artifact to the host daemon for placement.

> **Builds run sandboxed by default.** Repository code (`mix.exs`,
> dependency build scripts, npm/Composer/Python scripts, asset builds,
> release assembly) runs under bubblewrap as an unprivileged user, without
> the agent's files, environment, keys or toolchain write access. The
> sandbox shares the build VM's kernel and network, so it is not yet a
> substitute for reviewing what you build: read [SECURITY.md](SECURITY.md)
> and [docs/design/build-sandbox.md](docs/design/build-sandbox.md) before
> pointing the builder at code you do not control.

## How it talks to the rest of the system

There is no HTTP listener: the agent is a pull-mode worker. It talks to
the control plane over its internal API (bearer token):

- `POST /api/internal/build-queue/claim` — claim the next queued build
- `POST /api/internal/build-queue/:id/done` / `:id/failed` — report the outcome
- `POST /api/internal/artifacts` (+ `:hash/present_on`, `:hash/status`) — artifact registration

and to the host daemon (Fusebox, `ops-center-host`) over Erlang distribution
RPC to fingerprint and place the artifact. Liveness is reported through the
OpsCenter runtime heartbeat.

Every claim is validated before any value reaches git or the filesystem
(`BuildAgent.ClaimValidation`): project slug, branch, ref and repository URL
(https, `ssh://` or scp-style ssh only).

## Configuration

Runtime configuration comes from the environment (the sealed secret bundle
on a managed VM, or `/etc/app.env`):

| Variable | Required | Purpose |
|---|---|---|
| `OPS_CENTER_URL` | yes (unless discovered via the host daemon) | Control-plane base URL. Plaintext `http` is only expected on loopback or a private network; anything else logs a warning at boot. |
| `OPS_CENTER_BUILD_TOKEN` | yes | This worker's build-worker grant for the internal API. The shared `INTERNAL_API_TOKEN` is not read in its place. |
| `FUSEBOX_DEFAULT_NODE` | yes | Host-daemon node name, e.g. `fusebox@10.0.0.1`. |
| `RELEASE_COOKIE` | yes | Erlang cookie shared with the host daemon. |
| `SERVER_NAME` | recommended | Name of the host this builder runs on (recorded as the artifact's first location). |
| `HOST_DAEMON_URL`, `HOST_DAEMON_TOKEN` | if used | Host-daemon HTTP API. |
| `BUILD_VM_IP` | if used | This VM's address as seen by the host (for host→VM copies). |
| `GITHUB_ORG` | if private GitHub deps | Organisation whose private repos are routed to per-repo deploy keys. |
| `EXTRA_KNOWN_HOSTS` | optional | Extra `known_hosts` lines for git servers other than github.com (GitHub's published keys are pinned). |
| `BUILD_SANDBOX` | optional | `on` (default) or `off`. On: untrusted build steps run in a bubblewrap sandbox; if `bwrap` (or, for a root agent, `setpriv`) is missing they are refused. `off` runs them with the agent's privileges (logged as a warning on every build). |
| `BUILD_SANDBOX_UID`, `BUILD_SANDBOX_GID` | optional | Unprivileged uid/gid sandboxed steps run as when the agent is root (default `10001`). |
| `DEPLOY_KEY_<SLUG>` | per project | Deploy key for a project's repository; written to `/root/.ssh/deploy_key_<slug>`. |

Child builds receive an allowlisted environment: the agent's own tokens,
keys, cookies and database URLs are not inherited.

Next.js builds also get the project's plain config keys named
`NEXT_PUBLIC_*` (string or number values; e.g. `NEXT_PUBLIC_EXAMPLE_KEY`),
because Next.js inlines them into the browser bundle at build time. They are
public by definition. A build fails, naming the key, when such a key is not a
valid env var name, when its value is not a string or number, or when a build
secret carries the prefix (it would ship to every browser).

## Local development

```sh
mix deps.get
mix test
iex -S mix
```

## Quality gate

```sh
scripts/quality.sh gate
```

The gate is this repo's merge guard (compile, the shared check set and the
full suite). See
[deps/ops_center_runtime/docs/quality-gate.md](deps/ops_center_runtime/docs/quality-gate.md)
for how it works and
[deps/ops_center_runtime/docs/agent-workflow.md](deps/ops_center_runtime/docs/agent-workflow.md)
for the agent workflow conventions.

## Production

The build VM runs this OTP release. The builder can build and deploy itself
like any other project: push gated code to the configured branch and the
pipeline (webhook → build → artifact → reconciler swap) converges the running
release.
