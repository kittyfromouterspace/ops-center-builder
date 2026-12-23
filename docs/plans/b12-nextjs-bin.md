# Next.js artifacts carry the app's `bin/` (B-12)

## Problem

The host starts every non-BEAM guest through the shim contract:
`/opt/app/bin/<slug> daemon|stop`, `/opt/app/bin/migrate` and the optional
`/opt/app/bin/prestart` (ops-center-host `Fusebox.VM.generic_restart_cmd/2`).
Laravel, plain PHP and Flask artifacts copy the whole repository, so a
repository's `bin/` reaches the guest. The Next.js assembly
(`Package.nextjs_tree/3`) copies only `.next/standalone`, `.next/static`,
`public/`, the Prisma files and the bundled worker. A Next.js project
therefore boots with no start script: `app pid never appeared within 60s`,
and no migration runs. Found while onboarding the first Next.js tenant.

## Change

1. `nextjs_tree/3` copies the repository's top-level `bin/` into the
   staging tree when it exists, keeping file modes (the host runs
   `bin/<slug>` and `bin/prestart` only when executable).
2. A `bin/` inside `.next/standalone` (from `outputFileTracingIncludes`)
   is overwritten by the repository's copy: the repository is the source.
3. No `bin/`: unchanged (the build does not invent a shim; the reference
   shim stays documentation, `shim-examples/nextjs.sh`).

## Tests (first, failing)

- `bin/<slug>` and `bin/migrate` from the repository land in the artifact,
  executable bit kept.
- Without a `bin/` the artifact has none.
