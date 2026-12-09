# v0.2.0 final source audit and release gate

Baseline: v0.1.8 main cd38924c; stacked #14 d4553225, #15 400aead7, #16 23eeab00, #17 0ac34e28. Original CI runs 48357921802, 48364569355, 48368912940 and 48371144406 all passed linux, windows and package-windows.

## Cross-cutting findings

- REST wrappers still check Bearer hash, Ed25519 signature, credential ID, expiry and nonce. MCP routes are separately mounted only under explicit opt-in; OAuth never receives REST credentials. Shared handlers are reached through a fixed catalog after validated grant/scope and committed OAuth transaction. No public management API. The REST client and wire protocol are unchanged.
- Local consent binds request, code, client, exact redirect, PKCE, resource, scope and capability. Existing synthetic-only grants do not acquire operation capability on upgrade. Refresh rotates, spent hashes survive restart, replay revokes the grant; exact stored resource is required if explicitly supplied, omission is allowed only at refresh. Revoke rejects later requests, not already admitted jobs. No compatibility fallback. Real Gemini refresh remains unobserved.
- OAuth state is separated from REST credentials and stored hashes only; browser state remains in memory. OS locks serialize updates and release even on forced stop. Failed store writes do not emit token/success responses. Short cross-process lock collisions now get a bounded 500 ms retry, without weakening failure behavior or removing a lock.
- Real MCP operation admission and completion use grant/client/job IDs and fixed tool names. The shared audit is best effort, not tamper-proof; IP attribution is subject to trusted local proxy behavior. Recent-connection GUI now includes admitted MCP operations, excluding discovery/enrollment/reject/async completion. Existing REST rows are unchanged.
- Existing full-operation trust model retained. File guard is a lexical install-directory check, not a symlink-safe sandbox; arbitrary execution is explicitly trusted and may access the same account's data or alter host state. Even single-scope file access is not a security sandbox against hostile local files or later execution. Do not grant to untrusted clients. NTFS ACL is a real-device acceptance item, not asserted by CI.
- GUI remains compact and opt-in, setting survives key relink, exact machine HTTPS 443 origin is used. Additional startup check refuses publishing an already running MCP-enabled/unknown server when setting says disabled. No automatic restart; no alteration of existing Funnel commands. GUI layout actual display remains unverified.

## Release gate

Final fixes are appended to #17 before merging the stack in order using merge commits. Validate the final tree and CI; publish only the exact final main push with the explicit v0.2.0 marker after all three CI jobs. Version v0.2.0 is a feature release, retaining the existing Windows amd64 zip and SHA-256 sidecar distribution. Include upstream MIT notice and no configuration secrets. Existing release v0.1.8 remains available.

## Operator acceptance (not performed by this PR)

- Real GUI display, enrollment, approval, grant revocation, stop/start continuity and disabled state.
- Verify NTFS permissions of data directory and oauth.json; preserve existing settings/data/keys/Drive material on upgrade.
- Existing pcctl and new MCP coexist on 443; complete real Gemini registration and approved operations using device browser.
- Observe actual Gemini refresh; interactive Task execution unverified; scheduled task creation lacks custom-app attachment in operator's test.
- No remote deployment, process changes, or Funnel changes are part of the source release.
