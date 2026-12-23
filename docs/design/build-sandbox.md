# Design: isolating untrusted builds

Status: stage 1 implemented (option B: bubblewrap, migration steps 2 and 3;
see `BuildAgent.Sandbox`). Steps 4–6 remain.

## Problem

A build runs code from the repository being built: `mix.exs` and every
dependency's `mix.exs`, Rustler/NIF build scripts, `npm`/`pnpm` lifecycle
scripts, Composer scripts, Python build backends. Today that code runs:

- as **root**,
- **in the same VM** as the build agent BEAM,
- with the agent's **shared, writable caches** (`/build`: asdf installs,
  `MIX_HOME` archives, `.hex`, `.cargo`, the Composer phar, per-project
  `_build`).

The agent itself holds credentials that are far more powerful than one
project's build needs:

| Held by the agent | What it grants |
|---|---|
| Host-daemon Erlang cookie + live distribution link | Arbitrary code on the bare-metal host (`:rpc.call`) |
| Control-plane DB URL (`PgWriter`) | Direct writes, e.g. inserting a "ready" artifact row that the reconciler promotes |
| Control-plane bearer (`OPS_CENTER_BUILD_TOKEN`, the build-worker grant) | The internal build/artifact API |
| `HOST_DAEMON_TOKEN`, `CALLBACK_TOKEN` | Host-daemon HTTP API |
| Every project's deploy key (`/root/.ssh/deploy_key_*`) | Read access to every project's repository |
| `GITHUB_TOKEN` in `/root/.netrc` | Whatever scope that token has |
| Boot token / bundle fallback (`/run/ops/boot-token`, `/var/lib/ops/…`) | The agent's whole secret bundle |

Root can read all of it: environment scrubbing alone cannot help, because
`/proc/<agent-pid>/environ` and the files above are readable by any root
process in the VM.

## Threat model

In scope:

1. **Malicious or compromised dependency** of a project (supply chain):
   runs at build time, wants host access or other projects' secrets.
2. **Compromised project repository** (stolen push credentials, malicious
   contributor): same as 1, plus it controls `mix.lock`, `.tool-versions`,
   package manifests and the guest package list.
3. **Cross-project poisoning**: one project's build modifies shared
   toolchains or caches so that a *later* build of another project is
   backdoored.

Out of scope: a compromised control plane (it already holds everything) and
kernel/hypervisor escapes from a correctly configured microVM.

Security goal: a build can at most (a) produce a bad artifact **for its own
project**, and (b) read that project's own source and build-time secrets.
It must not reach the host daemon, the control-plane database or API with
agent privileges, other projects' keys/artifacts, or shared toolchains.

## Proposed architecture: trusted agent, untrusted builder

Split the current process into two halves.

**Trusted agent** (keeps today's credentials):

- claims jobs, validates the claim (`BuildAgent.ClaimValidation`),
- fetches the source with the project's deploy key and hands the sandbox a
  **checkout**, never the key,
- prepares a read-only toolchain image for the pinned versions,
- receives the build output, computes the content hash itself, and registers
  the artifact with the control plane and host daemon,
- never executes repository code.

**Untrusted builder** (one per build, thrown away afterwards):

- runs as an unprivileged user,
- sees: the checkout (read-write), a per-project cache volume, the
  read-only toolchain, and the project's own build-time secrets,
- network: package registries only (egress allowlist or proxy); no route to
  the control plane, host daemon, the VM bridge gateway or the mgmt network,
- produces a release tarball in an output directory and exits.

### Sandbox options

| Option | Isolation | Cost | Notes |
|---|---|---|---|
| **A. Separate Firecracker microVM per build** | Strong (hypervisor boundary) | Boot time (~1–2 s with a prebaked rootfs), host-daemon support for ephemeral build VMs | Matches the platform's existing primitive; egress enforced by host nftables per tap. Recommended target. |
| **B. bubblewrap / user + mount + net namespaces inside the build VM** | Medium (shared kernel with the agent) | Low; no new host-daemon work | Good interim step: unprivileged user, private `/proc`, no access to agent files, network namespace with a registry proxy. A kernel bug becomes an escape. |
| **C. rootless container (podman) inside the build VM** | Medium | Low–medium | Similar to B with more moving parts; useful if OCI images become the toolchain format. |

Recommendation: implement **B** first (contained in this repo), then move to
**A** when the host daemon can start ephemeral build VMs.

### Credential changes (needed for either option)

- Replace the agent's Erlang-distribution link to the host daemon with an
  authenticated HTTP API scoped to artifact placement and deploy hand-off.
  No host cookie in the build VM.
- Replace direct DB writes (`PgWriter`) with control-plane API calls
  authorised by a build-worker grant scoped to the build-queue and artifact
  routes. No DB URL in the build VM.
- Deploy keys stay with the trusted agent; the sandbox gets a checkout.
- `GITHUB_TOKEN` (if any) stays with the trusted agent.

### Toolchains and caches

- Toolchains (Erlang/Elixir/Node/Rust/PHP/Composer) are installed only by the
  trusted agent into versioned directories, then mounted **read-only** into
  the sandbox.
- Per-project caches (`deps`, `_build`, `node_modules`, Composer/npm caches)
  are separate volumes per project; never shared across projects.
- Hex/npm registries are reached through a caching proxy so caches do not
  need to be shared to stay fast.

### Artifact integrity

- The trusted agent hashes the output itself; the sandbox's own claims about
  hashes are ignored.
- Optional later: sign artifacts with a key held only by the trusted agent
  and verify on the host daemon before assembly.

## Migration path

1. Interim (done on this branch): deny-by-default child environment, literal
   `mix.lock` parsing, claim validation, documented trusted-repository
   limitation.
2. Run builds under an unprivileged user with a private `/proc` and no access
   to `/root`, `/run/ops`, `/var/lib/ops`, `/etc/app.env` (bubblewrap).
3. Per-project cache volumes; read-only toolchain mounts.
4. Network namespace with registry-only egress.
5. Remove the host cookie and DB URL from the build VM (API replacements).
6. Move the untrusted half into an ephemeral microVM per build.

Each step is independently shippable and testable with a hostile test
project (reads `/proc/1/environ`, writes into the toolchain cache, connects
to the host daemon) that must fail.

## Interim mitigations (in place)

- Child builds receive an allowlisted environment
  (`BuildPipeline.inherited_env_unsets/2`): agent tokens, deploy keys, cookies
  and DB URLs are not inherited. This does **not** stop a root build from
  reading the agent's `/proc/<pid>/environ` or files.
- `mix.lock` is parsed as literals (`BuildAgent.MixLock`), never evaluated in
  the agent.
- Claims are validated before values reach git or the filesystem.
- README and SECURITY.md state that the builder must only build trusted
  repositories until steps 2–6 land.
