# B-5157: a `php` command for PHP 8.4 builds

## Problem

On Alpine 3.21 the `php84` package installs only `/usr/bin/php84`. The
`php` command comes from `php83`, the distribution default. The Laravel and
plain-PHP profiles install `php84` and then run `php` (Composer installer,
`composer.phar install`, `php -l`), so the toolchain step fails with
`:enoent`. Composer scripts that call `php` would fail the same way.

## Change

1. `Profiles.Toolchain`: after the PHP packages are installed, when no `php`
   is on the PATH and `php84` is, link `/usr/local/bin/php` to it. An
   existing `php` is left alone.
2. `php_cmd/0` resolves the executable once; the Composer installer,
   `composer.phar` and lint use it.

## Tests

- The link is made when only `php84` exists, and not when `php` exists
  (directories passed in, so the test needs no Alpine).
- `php_cmd/0` falls back to `php84`.

The guest image gets the same link from Fusebox (ops-center-host, same
ticket).
