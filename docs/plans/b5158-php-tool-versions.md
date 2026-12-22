# PHP version from `.tool-versions` (B-5158)

## Problem

The Laravel and plain-PHP profiles hard-code Alpine's `php84` package set
for the build VM and the guest image. Phoenix projects pin their toolchain
in `.tool-versions`; PHP projects cannot pin PHP. B-5157 linked `php` to
`php84` only.

## Change

Uses `OpsCenter.Runtime.Toolchain` 1.1.4, which manages `php` (Alpine
`phpNN` staged under asdf, with a minimal local plugin so the shim exists).

- `BuildPipeline.project_pins/2`: PHP stacks always carry a `php` pin (the
  project's, else 8.4), so `ASDF_PHP_VERSION` is set and the `php` shim
  resolves; other stacks carry none. `toolchain_env/2` takes the stack.
- `Profiles.Toolchain`: `php_version/1`, `php_prefix/1` (`php83` for 8.3);
  base and `composer.lock` extension packages use that prefix;
  `staged_pins/2` stages `php`, plus `nodejs` when there is a `package.json`
  (before this a Node pin in a PHP repo was never staged).
  `BuildPipeline.ensure_staged_tools/2` runs the runtime's asdf install.
  B-5157's `/usr/local/bin/php` link is replaced by the shim.
- `Profiles.Package.stack_packages/2`: guest packages use the same prefix.
- Runtime dependency: v1.1.4.

## Tests

- Pins: PHP stacks default to 8.4, a pin wins, Phoenix has no php;
  `ASDF_PHP_VERSION` in the env.
- Prefix from the pin, refusal of a bad pin, packages per prefix, guest
  manifest for an 8.3 pin, staged pins with and without `package.json`.
- Every package name exists in Alpine 3.21/3.22 for php82, php83, php84.
