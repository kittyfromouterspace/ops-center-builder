# B-5127: secret files are 0600 from the first byte

## Problem

The build agent writes deploy keys (`/root/.ssh/deploy_key_<slug>`), the ssh
config and `/root/.netrc` (GitHub token) with `File.write!` and only then
`chmod 0600`. In between the secret sits in a file with umask permissions
(usually 0644), readable by any process on the build VM, including the build
of another project.

## Fix

`BuildAgent.SecureFile.write!/3`:

1. create an empty temp file next to the target, exclusively (`O_EXCL`: an
   existing file or symlink of that name is an error, never followed);
2. `chmod` it to the requested mode (0600) while it is still empty;
3. write the content;
4. rename it over the target (atomic; an existing target, whatever its
   mode, is replaced).

The temp file is removed if any step fails. The BEAM cannot pass a mode to
`open(2)`, hence create-empty-then-chmod.

Used for deploy keys, the ssh config and `.netrc`. Public files (pinned
known_hosts, gitconfig, allowed signers) keep their current writes.

## Tests

- `SecureFile`: final mode 0600; the temp file is 0600 and holds the
  content just before the rename (test hook); an existing 0644 target ends
  up 0600; no temp file is left behind, also when a step fails. (The temp
  name is random and created with `O_EXCL`, so an existing file or symlink of
  that name makes the write fail instead of being followed.)
- Deploy keys through `clone_url/2`: key file 0600, ssh config 0600.
