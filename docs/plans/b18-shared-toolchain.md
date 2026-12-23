# The build agent uses the shared toolchain code (B-18)

## Why

The build agent and the coding agent install target repos' toolchains. Until
now each carried its own pieces: the build agent's PHP helpers lived only
here, and the coding agent skipped the asdf bootstrap. opscenter-runtime
1.1.5 holds both (`Toolchain.ensure/2`, `Toolchain.PHP`,
pins from package files), so a fix there reaches both services.

## Change

- Depend on opscenter-runtime v1.1.5.
- `BuildPipeline.ensure_toolchain/1` and `ensure_staged_tools/2` call
  `Toolchain.ensure/2` instead of the three steps by hand. Same order, same
  results: the default pins always include an Elixir, so Hex and rebar still
  install; staged PHP/Node pins have none, so they still do not.
- `Profiles.Toolchain` drops its copies of the PHP lists and calls
  `Toolchain.PHP` (`default_version/0`, `packages_for_lock/2`,
  `extension_packages_for_lock/2`, `ext_package_names/1`,
  `verify_composer_installer/2`). The apk, Composer download and uv steps
  stay here: they have side effects only this service performs.
- Pins read package files too (`package_files: true`). Only a constraint
  that names one version line counts (`composer.json` `"php": "8.3.*"` pins
  8.3; `"^8.2"` keeps the default 8.4), so existing builds keep their PHP
  unless a project names one exact line. The coding agent reads the same
  rule, so it tests a project on the PHP its build ships.

## Tests first

- The moved PHP tests leave this repo (they run in opscenter-runtime); the
  build agent's own tests (`php_prefix/1`, staged pins, guest packages,
  "every package name exists in Alpine") stay and use the shared module.
- `php_prefix/1`: `composer.json` `"php": "8.3.*"` gives `php83`;
  `"^8.2"` gives `php84`.
- `ensure_toolchain/1` and `ensure_staged_tools/2` still report asdf,
  install and Hex failures with the same messages.
