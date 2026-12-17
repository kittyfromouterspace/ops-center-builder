# Security

## Reporting a vulnerability

Please report vulnerabilities privately through GitHub's "Report a
vulnerability" (Security Advisories) on this repository rather than in a
public issue. Include the affected version, a description and, if possible,
steps to reproduce. We aim to acknowledge reports within a few working days.

## Build isolation

The build agent runs each project's build code (`mix.exs`, dependency build
scripts, npm/Composer/Python scripts, NIF builds, asset builds, release
assembly). Since the build sandbox (`BUILD_SANDBOX=on`, the default), every
such step runs under [bubblewrap](https://github.com/containers/bubblewrap):

- as an unprivileged uid (`BUILD_SANDBOX_UID`, default 10001) with no
  capabilities and `no_new_privs`;
- in its own pid/ipc/uts namespaces with a fresh `/proc`, `/dev` and `/tmp`:
  the agent BEAM, its environment and its Erlang cookie are not visible;
- with a cleared environment: only the build env and the project's own
  build-time secrets;
- seeing only the system directories and toolchains (read-only), the
  project's checkout (its `.git` read-only), the project's own build cache,
  a per-project home and an output directory. Not `/root` (deploy keys,
  `.netrc`), `/run/ops`, `/var/lib/ops`, `/etc/app.env` or other projects'
  checkouts and caches;
- without deploy keys: the agent fetches private git dependencies into
  read-only mirrors and the sandbox clones from those.

Toolchains and Mix archives are installed only by the agent and cannot be
modified by a build. Artifacts are written by the sandbox and collected by
the agent only if they are regular files (a symlink to an agent file is
refused); the agent computes the artifact hash itself.

If bubblewrap (or, for a root agent, `setpriv`) is missing, the agent
refuses to run build steps. `BUILD_SANDBOX=off` restores the old behaviour
(build code runs as root next to the agent's credentials) and logs a warning
on every build; use it only for repositories you trust as much as your
infrastructure.

### What the sandbox does not cover yet

See [docs/design/build-sandbox.md](docs/design/build-sandbox.md):

- **Network**: sandboxed steps share the build VM's network. They can reach
  anything the VM can reach (with no credentials of the agent's). Limit the
  build VM's network access to package registries, the control plane and the
  host daemon.
- **Shared kernel**: a kernel vulnerability can escape the sandbox. Per-build
  microVMs are the planned stronger boundary.
- **Agent credentials in the VM**: the host-daemon cookie and the control-plane
  database URL are still held by the agent in the build VM; the sandbox cannot
  read them, but an escape could.
- **A project can still ship a malicious artifact for itself**, and read its
  own source and build-time secrets: review what you build.

Keep the build VM on its own network segment and restrict its access to the
host daemon and control plane to what the deployment requires.
