# Guest PHP extensions match the build

## Problem

The build VM installs PHP extensions from `composer.lock`
(`Toolchain.php_packages_for_lock/1`), but the guest image gets only the
fixed `Package.stack_packages(:laravel)` list plus the project's
`packages` file. That list lacks extensions Laravel itself needs (ctype,
tokenizer, session, dom, fileinfo, pdo) and ones common packages need
(pcntl/posix for Horizon and the runtime's fpm wrapper, sodium, iconv,
simplexml/xmlwriter for spreadsheet libraries). An app builds, then fails
to boot in the guest. Root `composer.json` `ext-*` requirements (which the
lock records under `platform`) are not scanned at all.

## Change

1. `Toolchain.php_extension_packages_for_lock/1`: Alpine packages for every
   `ext-*` in `composer.lock` `packages[].require` and in `platform`
   (the root's requirements; not `platform-dev`, the build is `--no-dev`).
   `php_packages_for_lock/1` = build base + these.
2. More ext → package mappings (ctype, dom, iconv, pcntl, posix, session,
   simplexml, sockets, tokenizer, xmlreader, xmlwriter, opcache, exif,
   redis → php84-pecl-redis, imagick → php84-pecl-imagick, apcu, igbinary,
   sqlite, soap, xsl, ldap, …), each checked to exist in Alpine.
3. `stack_packages(:laravel)` gains what Laravel needs at runtime even when
   no lock entry asks for it: ctype, dom, fileinfo, pdo, session,
   tokenizer, simplexml, xmlwriter, iconv, sodium, opcache, pcntl, posix,
   phar-free. php_plain gains session, ctype, pdo.
4. `write_packages_file/3` for laravel/php_plain: stack defaults + the
   lock's extension packages + the project's `packages` file.

## Tests

`test/build_agent/profiles_test.exs`:
- the lock's `platform` ext requirements are mapped;
- the laravel guest manifest carries Laravel's required extensions;
- the guest manifest carries the lock's extensions (a package's and the
  root's) without a `packages` file;
- every mapped/default package name is in a pinned list known to exist in
  Alpine (no typos ship).
