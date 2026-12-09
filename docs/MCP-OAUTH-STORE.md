# PR 2: persistent OAuth / read-only MCP foundation

## PR 1 real-device acceptance (operator report, 2026-12-10 JST)

On ProDesk, using the isolated Funnel 8443 endpoint and Gemini's iPhone in-app browser:
- Discovery, DCR, pending consent, local approval, redirect, code exchange, authenticated initialize and tools/list all succeeded.
- The custom app remained in Gemini's linked-app list; normal chat @mention invoked check_connection and returned the expected synthetic result. Grant revocation caused the next call to return 401.
- A separate client confirmed refresh rotation and reuse rejection. Missing resource was rejected in PR 1 without consuming the refresh token. Real Gemini refresh has **not** been observed. Scheduled-task creation UI had no @mention; interactive Task tool execution remains unverified. Cloud browser could not reach Funnel (ERR_CONNECTION_REFUSED); use the device browser for acceptance.
- Operator removed both test rigs, disabled 8443, and left production 443 unchanged. This record is operator-reported, not independently repeated by CI.

## Scope

This stacked PR builds on PR #14. It reuses its HTTP protocol, discovery, DCR, local consent and fixed synthetic tool. It does not expose any real host operations. The existing REST API and Ed25519 authentication are unchanged. No Funnel or GUI changes, no production deployment. The standalone mcp-probe command remains ephemeral.

MCP/OAuth routes in serve are **off by default**. The explicit startup flag --mcp-public-url HTTPS_ORIGIN enables the routes on the same loopback listener as REST; it does not configure HTTPS or publish anything. The exact origin, including any port, is bound to the store and each grant. Do not reuse the same store on a different origin. Disable by restarting without the flag; existing grants remain stored but inaccessible while disabled. Revoke before reenabling if a grant should no longer be trusted. GUI flags/approval will be wired in a later PR.

## Local management

In a separate local terminal, the existing admin command supports mcp --data-dir DIR --public-url HTTPS_ORIGIN followed by open, close, list, approve ID, deny ID, or revoke ID. Flags precede the action. The server must already have initialized the store. No HTTP admin API exists, and localhost is not treated as proof of owner identity. The admin command relies on local filesystem access; restrict that access to the PC owner and trusted server process.

The local list includes pending request IDs, unverified client names, callback, requested scope, grant ID, expiry and revoked state, not token values. Review exact browser request ID before approving. Enrollment is off on each start and opens for five minutes only via explicit local command. Close after the expected request; outstanding approved transactions can complete. Restart discards pending consent and unused codes. No need to copy callback URLs or replay approval forms.

## Store and security boundary

data/oauth.json (version 1) is independent of credentials.json, existing Drive keys, and jobs. It contains client-secret, wait-ticket, code, access and refresh hashes; spent-refresh hashes are retained through grant expiry. The grant records exact resource, scope, client and expiry, and revocation. OAuth state and raw secrets are never saved to disk. Browser state remains in server memory; only pending metadata needed for cross-process approval is persisted. Neither raw private keys nor the old pcctl token are read.

Local admin and HTTP transactions acquire the same directory lock (oauth.json.lock), reload and validate the versioned document, prune, write a unique same-directory temporary file, flush, replace, then release the response. An invalid/missing runtime store, wrong origin, lock conflict or failed write fails closed (HTTP 503); no silent reset. oauth.json.server.lock prevents two MCP-enabled servers from owning browser state for one store. Both locks are removed on normal shutdown; on crash a stale lock blocks access. Only after confirming that no process owns the store may the operator remove stale lock directories. Do not restore an old backup containing unrevoked grants or spent tokens: after recovery from suspected rollback, revoke/re-enroll. The design is process-crash oriented; power-loss guarantees depend on the local filesystem. Never put this store on a synchronized/cloud folder or shared network volume.

POSIX mode checks require a private data directory and private regular state file. Windows uses inherited NTFS ACLs, not POSIX mode bits; before any real deployment, verify owner/service identity and restrict data directory ACLs to trusted local accounts. Automated ACL enforcement and real Windows fault-injection are not claimed. Do not run on an untrusted writable directory. Existing pcctl is a trusted administrative interface and can already execute commands as the PC owner; the MCP probe does not acquire that capability.

Events append to existing audit.jsonl with method OAUTH or MCP, fixed path/event labels, client/request/grant IDs, time and result. No raw URL or secrets. State commits precede successful audit events and HTTP replies. Audit append failure is reported locally (same best-effort model as existing audit logging); it is not a transactional audit journal.

## Tokens and compatibility

Keep the tested 1-hour access, 30-day refresh, 90-day absolute grant, single-use code, refresh rotation and reuse-detecting grant revocation. No silent non-rotating fallback. If real Gemini cannot handle rotation, stop and ask the operator to choose a compatibility policy.

Authorization and code exchange still require exact resource. Refresh may omit resource only because the stored grant is bound to a single exact resource and store origin. Explicit empty/wrong resource is rejected before consuming the refresh token. Client authentication, expiry, grant binding and scope checks still apply. Keep tested dual-scope labels and Discovery metadata (including omission of revocation advertisement), but the only tool remains check_connection, and read scope is required. Production operation permissions are a separate future PR.

## Acceptance

CI covers default-disabled routes, origin-bound store, cross-process-equivalent admin transactions, hash-only persistence, restart continuity, pending invalidation, missing/corrupt/busy store, expiry, rotation/reuse after restart, grant-specific revocation, resource omission and mismatches, concurrent refresh, and existing REST regressions. CI does not prove actual Gemini refresh or device-level ACL/rollback behavior.

Use a separate test data directory and loopback port with a test build, not the deployed 443 installation, if the operator chooses to repeat real-device acceptance. Use the device browser. Confirm grant survives a graceful restart and is immediately rejected after local revoke, and observe real refresh if possible without disclosing credentials. Scheduled tasks and interactive Task availability must be reported separately.

## PR 3 follow-up

The integrated server's operation catalog and new-grant consent are now described in [MCP-OPERATIONS.md](MCP-OPERATIONS.md). This PR 2 document describes the read-only foundation at the PR 2 baseline. The standalone probe and legacy probe-only grants remain synthetic-only. No real operations are granted on upgrade without fresh consent.

## PR 4 follow-up: forced-stop compatibility

The Windows GUI uses the existing forced process-tree stop. PR 4 replaces the two OAuth directory locks with OS-owned exclusive file locks, automatically released on process exit (including forced termination). The zero-length lock files remain on disk; do not delete them. A legacy lock directory from an earlier unmerged development build is rejected, not silently removed. Verify no process owns the store before manually removing any such legacy directory. Crash recovery and restart are tested with a killed helper process. The transaction/commit-before-response model is unchanged.
