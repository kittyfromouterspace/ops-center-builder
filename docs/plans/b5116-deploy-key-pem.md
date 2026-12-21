# B-5116: deploy keys that lost their line breaks

## Problem

ops center's secrets form stored a pasted SSH private key as one line: single
-line inputs drop CR/LF. `materialize_deploy_keys/0` writes the value as it is,
so OpenSSH refuses the key (`error in libcrypto`) and the clone fails. A
textarea fixes new entries but sends CRLF, which OpenSSH refuses too.

## Change

`BuildAgent.BuildPipeline.normalize_pem/1`, used by `materialize_deploy_keys/0`:

- CRLF and lone CR become LF; the result ends in one newline.
- A PEM block (`-----BEGIN X-----` … `-----END X-----`) whose body is not on
  separate lines (collapsed, or with spaces in place of newlines) is
  rewritten: header, base64 body wrapped at 70 columns, footer.
- A well-formed key comes out byte for byte the same. Anything that is not a
  PEM block is only line-ending normalised.

This repairs keys already stored, without re-entry. The core form change is a
separate PR in ops-center.

## Tests

`test/build_agent/deploy_key_pem_test.exs`:
- a good key is unchanged;
- a collapsed key and a space-separated key become the good key;
- a CRLF key becomes the good key;
- a value with no PEM block is only line-ending normalised.

A generated throwaway test key is used, never a real one.
