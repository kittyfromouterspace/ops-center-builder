# Deploy keys through the shared SshKey module (B-5143)

The repair of pasted deploy keys (B-5116: line breaks lost in a single-line
form field, or CRLF) moved to opscenter-runtime 1.1.3 as
`OpsCenter.Runtime.SshKey`, so OpsCenter and the agents add-on repair keys
the same way. `materialize_deploy_keys` calls `SshKey.normalize/1`; the
local `normalize_pem/1` and its unit tests are gone (they live in the
runtime now). `deploy_key_pem_test` checks the key file on disk for a
collapsed, a space-separated and a CRLF key.
