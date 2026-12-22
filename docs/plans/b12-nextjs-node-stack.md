# Next.js stack: prove and fix migrations, worker bundling and public build env

## Problem

Reading the `:nextjs` profile shows three gaps that no test covers:

1. **Migrations.** The artifact is the standalone tree plus `.next/static` and
   `public/`. It holds neither `prisma/schema.prisma`, nor `prisma/migrations`,
   nor the Prisma CLI. The reference shim (`shim-examples/nextjs.sh` in core)
   runs `npx prisma migrate deploy`, which therefore has nothing to run with in
   the guest.
2. **Queue worker.** `queue-worker.ts` is bundled with `esbuild --bundle`.
   `@prisma/client` loads a native query engine from a path relative to its
   own package; bundled into `dist/queue-worker.js`, it may not find it.
3. **Public build env.** Next.js inlines `NEXT_PUBLIC_*` at build time. The
   assets step passes no project env to `npm run build`, so these values are
   empty in the client bundle (a Stripe publishable key, the app URL).

## Approach

Test first, with a fixture app (Next.js 15, standalone output, Prisma with
one migration, a `queue-worker.ts` that queries through Prisma, a page that
prints a `NEXT_PUBLIC_` value):

- build it with the profile's exact steps in a musl container (as in the build
  VM), assemble it with `Package.assemble/3`, and run the artifact in a bare
  Alpine guest with only `nodejs` and `openssl`;
- record which of the three gaps are real, then fix them in the builder and
  add tests that fail without the fix.

The fixture test is tagged and runs where a container runtime exists; unit
tests cover the packaging rules everywhere.
