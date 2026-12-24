# B-5263: report the app's anonymisation rules with each build

Core (ops-center, B-5263) checks that every personal column of an app's
database has an anonymisation rule, from `.opscenter/anonymise.yml` in the
app's repo. The rules must match the schema of the build that runs, so the
builder sends them with the build it registers.

## Steps (tests first)

1. `BuildAgent.AnonymiseRules.read(dir, sha)`: the file's text at the built
   commit, from git's object store (`git cat-file -s` then `git show
   <sha>:.opscenter/anonymise.yml`). Reading the committed blob means a build
   step can't change what is reported, and a symlink comes back as its
   target path text rather than being followed. `:none` when the file isn't
   there, `{:error, :too_large}` over 256 KiB (core's cap), never raises.
2. Registration: `anonymise_rules` in the HTTP body, and a separate
   best-effort `PgWriter.record_anonymise_rules/1` update after the direct
   insert, like `record_release_tag/1`, so a core without the column still
   registers every build.
