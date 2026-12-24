# B-55: cron.yml declares command and check-in crons

After B-21, B-42 and B-44 a cron can be `http`, `checkin` or `command`,
with `alert_on_skip` and `grace_s`. `.opscenter/cron.yml` (B-43) still
declares only http crons, so an app that wants a framework scheduler run in
the VM, or a check-in cron, has to add it by hand, next to the file's
entries.

## Format

A job names its kind by the one block it carries, as B-43 reserved:

```yaml
jobs:
  - name: scheduler
    schedule: "* * * * *"
    command: [php, artisan, "schedule:run"]   # argv list, never a shell string
    timeout: 10m
    alert_on_skip: false
  - name: nightly-export
    schedule: "0 3 * * *"
    checkin: { grace: 30m }                    # or checkin: {}
```

- Exactly one of `http`, `command`, `checkin`. An explicit `kind:` is
  accepted when it agrees with the block.
- `command`: 1 to 32 strings, each 1 to 1024 bytes, no control characters
  and no single quote (the rules of core's `CronKind.argv/1`, which the host
  agent checks again).
- `checkin.grace`: a duration of 60 s to 24 h, shipped as `grace_s`.
- `alert_on_skip`: a boolean, on any kind.
- Keys that mean nothing for a kind are refused rather than ignored:
  `secret_env`, `auth_header` and `public` are http-only; `timeout` and
  `retry` are not for check-in crons.

## Core

`OpsCenter.Crons.FileSync` takes `command`, `grace_s` and `alert_on_skip`
from file entries, skips the edge-deny check for kinds without a path, and
gives a command cron without a timeout set_cron's 300 s default. A core
release older than this refuses the new keys as unknown and shows the entry
on /drift, so a newer builder can't half-apply.

## Tests first

Builder `cron_file_test.exs`; core `file_sync` tests for a command and a
check-in entry, and that kind changes in the file update the row.

## Decisions during the build

- The kind comes from the block, as B-43 reserved `command` and `checkin`
  for it. The ticket's `kind:` key is accepted but only as a check that
  agrees with the block, so a file has one way to say it.
- A command item that YAML reads as a number (`[sleep, 5]`) is refused with
  a hint to quote it, rather than converted: what runs should be what the
  file says.
- `grace` is a duration like `timeout` (`30m`), 60 s to 24 h as in core,
  and lives inside `checkin:` because it only means something there.
