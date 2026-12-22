# B-5164: refuse symlinks that leave the app tree at packaging

## Problem

`Common.copy_tree!/3` recreates every symlink of the project tree in the
staged artifact. It relativises absolute links that point inside the tree and
keeps every other link as it is. A committed link to a path outside the app
(for example an absolute path on a developer's machine) therefore ships in the
artifact. The build reports success, and the deploy fails later, when the host
agent unpacks the tarball and refuses the link.

The relativised form is also wrong for links below the tree root: the target
is made relative to the tree root, but a relative symlink resolves from the
link's own directory, so `public/storage -> <root>/storage/app/public` became
`storage/app/public`, which points at `public/storage/app/public`.

## Change

- `Common.copy_tree!/3`: an absolute link into the tree becomes a link
  relative to the link's own directory (`public/storage ->
  ../storage/app/public`).
- `Package.create/1`: after assembling the staging tree, check every symlink.
  A link whose target, resolved from the link's own directory, leaves the
  staging tree (absolute targets included) fails the tarball step with one
  line per link: `<path> -> <target> leaves the app tree; make it relative or
  remove it`.
- Links that stay inside the tree pass, `..` included
  (`public/media -> ../storage/app/public/media`).
- Package errors are returned as strings: the pipeline's step handler formats
  the reason with `to_string/1`.

## Tests

- Absolute link outside the tree: packaging fails and names the link.
- Relative `..` link that stays inside: packaging passes.
- Absolute link inside, below the root: relativised from the link's directory.
- Relative link that climbs out of the tree: refused.

## Not in scope

The host agent's unpack check (B-5165) must accept `..` links that stay
inside the tree; until it ships, such links still fail at deploy.
