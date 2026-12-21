# B-4: per-project GitHub token for the clone

## Problem

A queued build can clone a private repo only with a deploy key
(`DEPLOY_KEY_<SLUG>`, a bundle binding on build_agent). The HTTPS route,
`maybe_write_netrc/1` reading `build.secrets["GITHUB_TOKEN"]`, never runs for
queued builds, because `QueuePoller.payload_to_params/1` sets `secrets: %{}`.
When a repo admin can't add the deploy key yet, there's no stopgap. A
project-level `GITHUB_TOKEN` binding would also land in the app VM's runtime
env, which is the wrong place for a clone credential.

## Change

- `GITHUB_TOKEN_<SLUG>` (slug upper-cased, `-` → `_`): a bundle binding on
  **build_agent**, the same delivery path as `DEPLOY_KEY_<SLUG>`. It's meant
  for a fine-grained, read-only, short-lived token.
- `BuildPipeline.clone_source/2` returns `{url, git_env}` for the project's
  clone and fetch:
  - With a deploy key: the `github-<slug>` alias and no extra env. The deploy
    key always wins.
  - Otherwise, with a token: the `https://github.com/<org>/<repo>.git` form of
    `repo_url`, plus git config passed through the environment
    (`GIT_CONFIG_COUNT`/`GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n`). This sets
    `http.<that exact repo URL>.extraHeader = Authorization: Basic …`, so only
    that repo's requests carry the token, and `GIT_TERMINAL_PROMPT=0`.
  - Otherwise: `repo_url` unchanged.
- `clone_or_pull/1` passes `git_env` to its git commands only: clone, set-url,
  fetch, checkout and reset.

The token is never written to disk (`.git/config` keeps the plain https URL),
never put on a command line (`ps`, the "Running:" log line), and never sent to
another repo or host.

Not in scope: removing the dead netrc path, and private dependencies over
HTTPS (those keep using deploy keys).

## Tests (red first)

`test/build_agent/clone_source_test.exs`:
- A token and no key give the https URL plus an extraHeader scoped to exactly
  that URL. The header carries basic auth for `x-access-token`.
- `git@`, `ssh://` and `https://` repo forms all normalise.
- With both a key and a token, the key wins and there's no token env.
- With neither, the URL is unchanged and there's no env.
- A blank token is ignored.
- Another project's token is ignored.
- A slug with `-` reads `GITHUB_TOKEN_MY_APP`.
- A non-GitHub repo_url is never given the token.
- The token doesn't appear in the URL.
