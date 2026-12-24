# B-5: deploy-key URL rewrites must not catch another repo

## Problem

`git_insteadof_config/2` writes, for every deploy key `deploy_key_<name>`:

    [url "git@github-<name>:<org>/<name>"]
        insteadOf = https://github.com/<org>/<name>
        insteadOf = git@github.com:<org>/<name>
        insteadOf = ssh://git@github.com/<org>/<name>

git matches `insteadOf` by prefix, with no end anchor. A key for `web`
therefore also rewrites `https://github.com/<org>/webapp.git` to
`git@github-web:<org>/webapp.git`. That fetch uses `web`'s key, GitHub
refuses it, and the build fails. It also bypasses the B-4 token path for
`webapp`. When both repos have keys, git's longest-match rule picks the right
one. The failure only happens when the longer-named repo has no key of its own
(public, or cloned with a `GITHUB_TOKEN_<SLUG>`).

## Fix

1. Rewrite only the `.git` forms:

       [url "git@github-<name>:<org>/<name>.git"]
           insteadOf = https://github.com/<org>/<name>.git
           insteadOf = git@github.com:<org>/<name>.git
           insteadOf = ssh://git@github.com/<org>/<name>.git

   `<name>.git` is not a prefix of `<other>.git` for any other repo name,
   except a repo literally named `<name>.git<more>`. GitHub allows that, but
   it is not worth a special case.
   mix's `github: "org/name"` always resolves to `https://github.com/org/name.git`.
2. The project's own clone no longer depends on the global rewrite.
   `clone_url/2` turns any GitHub URL shape (https, `git@`, `ssh://`, with
   or without `.git`) into `git@github-<slug>:<org>/<repo>.git` when the
   project has a deploy key. Before, only the `git@` shape was rewritten
   directly and the https shape relied on the prefix rule.
3. A private `git:` dep written without `.git` no longer routes through a
   deploy key. It must be spelled with `.git`. The module doc says so.

## Tests (first, failing)

- Real git, no network: write the generated config to a temp
  `GIT_CONFIG_GLOBAL` and resolve URLs with `git ls-remote --get-url`:
  - with keys `web` only: `.../webapp.git` stays unchanged in all three shapes;
  - `.../web.git` goes to `git@github-web:<org>/web.git` in all three shapes;
  - with keys `web` and `webapp`, each repo goes to its own alias.
- `clone_url/2` with an https `repo_url` and a key → the alias URL with `.git`;
  without `.git` in the input → still the alias URL with `.git`.
- Update the existing string tests to match.
