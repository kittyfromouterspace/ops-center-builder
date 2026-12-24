# B-43: ship `.opscenter/cron.yml` with the artifact

Core design: ops-center docs/plans/cron-design.md (phase 3) and
docs/plans/b43-cron-file.md.

- New step `cron_file` right after clone (and tag verification): read
  `.opscenter/cron.yml` from the checkout, before any of the app's own code
  runs. Missing file: nothing to ship.
- Strict validation (`BuildAgent.CronFile`): known keys only, five-field cron
  expressions or the @hourly/@daily/... aliases (@reboot refused), names,
  paths, methods, durations and the kinds this version supports. Any error
  fails the build with the file name, the job and the reason.
- The normalised file goes onto the artifact: `PgWriter.record_cron_file/1`
  (separate statement, so an OpsCenter without the column still registers)
  and `cron_file` in the HTTP fallback body. NULL = no file.
- Time zones are checked for shape only here (no tz database in the
  builder); core re-validates on sync and shows a refused entry on /drift.

Tests first: parser accept/reject cases, the step fails the build, the
registration payload carries the file.
