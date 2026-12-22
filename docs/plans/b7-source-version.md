# Plan: the source tag in the artifact (B-7)

## Why

Many apps show their release version, and their old deploy scripts write it
at deploy time from `git describe --tags --abbrev=0` (e.g. Laravel's
`APP_VERSION` in `.env`). On OpsCenter there is no `.env`, and nothing
carries the source tag into the artifact, so these apps show a stale
default.

## Change

`Profiles.Package.create/1` writes `.opscenter/version` into every non-BEAM
artifact:
- The content is the nearest tag reachable from the built commit
  (`git describe --tags --abbrev=0`), without a leading `v`, plus a newline.
  This is the same rule the deploy scripts use.
- No tag, git failing, or a name outside `[0-9A-Za-z._+-]{1,64}`: no file.
  The tag name comes from the repository, and an app's start script reads the
  file into its environment.

The clone is full and reset to the exact `source_ref`, so the tags are
there. The app's start script decides what to do with the file, e.g.
`APP_VERSION=$(cat /opt/app/.opscenter/version)`. No core change and no env
regeneration: the version is part of the artifact it describes.

## Tests first (`test/build_agent/profiles_test.exs`)

On a throwaway git repo:
- with tag `v2.12.0` the file holds `2.12.0`;
- the nearest reachable tag wins (a tag on a later commit is not used);
- without tags, no file;
- with an unsafe tag name, no file;
- with no git repo, no file and no crash.
