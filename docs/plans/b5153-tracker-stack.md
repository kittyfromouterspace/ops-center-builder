# B-5153: the build keeps its stack and config

## Problem
`BuildTracker.handle_call({:create, params}, ...)` builds the `%BuildTracker{}`
from an explicit field list that leaves out `stack` and `config`. A claimed
build of a Laravel, Next.js, Flask, PHP or static project therefore has
`stack: nil`, `Profiles.Common.stack_of/1` falls back to `:phoenix`, and the
pipeline runs `mix deps.get` ("Could not find a Mix.Project"). The operator
config from the claim (`db_engine`, `flask_app`, ...) is lost the same way.

## Plan
1. Test first:
   - a claim payload with `stack: "laravel"` and a `config` map, taken through
     `QueuePoller.prepare/1` and `BuildTracker.create_build/1`, keeps both;
   - every param `prepare/1` produces that is a field of the struct arrives in
     the build unchanged (catches the next field that gets dropped).
2. Fix: copy `stack` and `config` in `BuildTracker` `:create`.
3. Full quality gate, then release with the next builder version.

## Not in scope
The stack profiles themselves (B-4732) are unchanged.
