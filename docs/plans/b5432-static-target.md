# Plan: static sites need only their pages (B-5432)

## Why

The `static` stack is only half a target today:

- The repository must ship its own `bin/<slug>` start script. The reference
  script starts `python3 -m http.server`, which lists folders and serves the
  start script and the artifact's dot files (`.fusebox-packages`,
  `.opscenter/version`). Sites therefore write their own nginx script.
- Nothing inside a static VM sends the in-VM heartbeat. The control plane
  holds an HTTP project with no app heartbeat at `await_heartbeat` (the B-284
  guard), so a static site never converges.

Phoenix, Node, PHP and Python apps get their heartbeat from the runtime
packages. A static site has no code to put a package in.

## Change

`Profiles.Package.assemble/3` for `:static`, after copying the tree:

- When the artifact has no executable `bin/<release>` (release name, else the
  project slug), write the platform start script there, mode 0755. A
  repository's own script is kept as it is.
- The script implements the guest contract the host already uses
  (`daemon`, `stop`, pid in `/run/app.pid`):
  - nginx on `$PORT` (default 8080), root `/opt/app`, `index.html`,
    `location = /health` answering `ok`, no folder listings, `404` for
    `/bin/` and for any dot path, `server_tokens off`.
  - A heartbeat loop: ask `http://127.0.0.1:$PORT/health`; only when nginx
    answers, POST the standard payload (`project_slug`, `server_name`,
    `vm_name`, `placement_name`, `health`, `draining`) to
    `HEARTBEAT_ENDPOINT` with `Authorization: Bearer $HEARTBEAT_TOKEN`.
    Every 3 s until the first answer, then every 30 s. A dead nginx sends
    nothing, so the B-284 guard still sees a dead site. Without
    `HEARTBEAT_ENDPOINT`/`HEARTBEAT_TOKEN` there is no loop.
  - `stop` ends the loop (and the sleep it waits in) and nginx.
- `stack_packages(:static)` becomes `nginx curl` (was `python3`).

The script lives in `priv/static_site/start.sh` so it can be read, linted and
tested as a shell file.

No core or host change: the control plane already sends
`HEARTBEAT_ENDPOINT`, `HEARTBEAT_TOKEN`, `HEARTBEAT_PROJECT_SLUG` and
`SERVER_NAME` to every stack, and the host already runs `bin/<release>`.
A follow-up in core updates the reference shim and the stack docs.

## Tests first (`test/build_agent/profiles_test.exs`)

- A static tree with only `index.html` gets an executable `bin/demo` holding
  the platform script.
- A tree with its own executable `bin/demo` keeps it byte for byte.
- `stack_packages(:static) == ["nginx", "curl"]`.
- The script parses (`sh -n`), names `/health`, hides `/bin/` and dot paths,
  probes `/health` before it posts, and `stop` ends the loop.

Outside the suite: the script run in an Alpine container with nginx and a
stand-in heartbeat receiver (page served, hidden paths 404, heartbeat only
while `/health` answers, `stop` leaves nothing running, a second start keeps
one loop).

## Rollout

Rides the next release. Existing static projects that ship their own script
see no change. A static project without one switches from the Python server
to nginx on its next build.
