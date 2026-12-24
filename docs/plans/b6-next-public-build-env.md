# Plan: guarded NEXT_PUBLIC_* build env for Next.js (B-6)

## Why

Next.js inlines `NEXT_PUBLIC_*` values into the client bundle at build
time. B-12 already passes the project's plain config keys with that prefix
to `npm run build` (`Profiles.Assets.nextjs_build_env/1`), but:

- a numeric value is dropped silently, so the app falls back to its default
  and the build still succeeds;
- a key name is not checked, so a malformed name reaches the environment;
- nothing stops a build secret named `NEXT_PUBLIC_*` from ending up in the
  browser bundle. Build secrets are part of every build command's env
  (`build_env/1`), `npm run build` included, so Next.js would inline such a
  secret whether or not the config has the same key.

## What marks a key as secret-bound

The claim payload carries no list of secret names: core sends `config`
(plain, operator-visible) and the poller sets `build.secrets` to an empty
map today. So `build.secrets` is the only marker. The guard checks every
key of `build.secrets` (string or atom), so it starts working as soon as
build-time secrets are delivered.

## Change

`nextjs_build_env/1` returns `{:ok, env}` or `{:error, message}`:

- every `build.config` key matching `NEXT_PUBLIC_[A-Za-z0-9_]+` passes
  through; a string value as is, a number stringified;
- a key with the prefix but an invalid name, or a value that is neither a
  string nor a number (map, list, boolean, nil): the build fails, naming
  the key;
- a build secret whose name starts with `NEXT_PUBLIC_`: the build fails,
  naming the key and saying it would be inlined into the browser bundle;
- keys without the prefix never pass through; the builder's own
  `NODE_OPTIONS`, `NEXT_TELEMETRY_DISABLED` and `SKIP_ENV_VALIDATION` still
  win.

Error messages name keys only, never values, and nothing logs values.
`Assets.run/1` validates for the `:nextjs` stack before it looks at the
project tree, so a bad config fails the build before any npm command runs.

Docs: the nextjs line in the `Profiles.Assets` moduledoc and a short
section in the README (the repo keeps no CHANGELOG).

## Tests first (`test/build_agent/profiles_test.exs`)

- string and number values pass through, numbers stringified;
- non-prefixed keys never pass; builder-owned keys win;
- an invalid name and a non-string/non-number value each fail, naming the
  key, without the value in the message;
- a `NEXT_PUBLIC_*` secret (string or atom key) fails, naming the key and
  never the value, also when the config has the same key;
- a non-public secret does not fail;
- `Assets.run/1` returns the error for a `:nextjs` build without touching
  the filesystem.
