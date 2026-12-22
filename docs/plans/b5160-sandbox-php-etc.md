# B-5160: PHP config inside the build sandbox

## Problem

`BuildAgent.Sandbox` binds only named `/etc` paths, so `/etc/app.env` stays
hidden from build code. Alpine's PHP loads its extensions from
`/etc/phpNN/conf.d/*.ini`; that directory is missing inside the sandbox,
so sandboxed PHP runs as with `php -n` (no phar, mbstring, pdo, ...).
`composer install` fails with "PHP's phar extension is missing". The
Composer installer runs trusted (outside the sandbox), which is why it
worked.

## Change

Add `/etc/php82`, `/etc/php83`, `/etc/php84` and `/etc/php85` to the
read-only system binds (`--ro-bind-try`, so absent ones are skipped). They
hold only PHP configuration.

## Tests

The bwrap argv ro-binds the PHP config dirs, and still binds neither `/etc`
nor `/etc/app.env`.
