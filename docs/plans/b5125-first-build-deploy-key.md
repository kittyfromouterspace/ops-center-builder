# B-5125: the first build on a fresh builder VM clones without the deploy key

## Problem

`clone_or_pull/1` decides between the bare `git@github.com:` URL and the
deploy-key alias `git@github-<slug>:` by checking whether
`/root/.ssh/deploy_key_<slug>` exists. That file (and the alias's ssh_config
block and pinned known_hosts) is only written by `materialize_deploy_keys/0`
and `setup_github_ssh_auth/0` inside `build_env/1`, which first runs with the
clone command itself, after the decision. On a fresh builder VM (every
builder release) the first build of each private project clones the bare URL
and fails with `Host key verification failed`; the retry works because the
failed attempt left the key behind.

## Fix

- `clone_url/2` (public): prepare SSH auth (materialize keys, aliases, pinned
  known_hosts, git insteadOf), then pick the URL. `clone_or_pull/1` uses it.
- `materialize_deploy_keys` and `setup_github_ssh_auth` take the ssh directory
  and gitconfig path as options (default `/root/.ssh`, `/root/.gitconfig`),
  so the order can be tested in a temporary directory.
- `build_env/1` keeps calling them (idempotent).

## Test

With `DEPLOY_KEY_APP` in the environment and an empty ssh directory,
`clone_url/2` returns `git@github-app:org/app.git`, and the key file, the
`Host github-app` block (strict, pinned known_hosts) exist afterwards.
