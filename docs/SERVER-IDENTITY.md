# Server destination binding

## Threat and scope

A Funnel/client routing fault may send a request intended for A to B while preserving A's HTTP Host. The old Host-signed request could succeed if both installations share a credential. This change rejects the wrong destination before file/job handlers run. It does not fix Funnel routing itself, guarantee availability, defend against a compromised authorized client, or authenticate a server independently of HTTPS. OAuth bearer tokens retain their existing resource/grant validation and get an additional HTTP Host gate; they do not use REST signatures.

## Identity

First server start creates data/server-id.txt, a cryptographically random 128-bit lowercase hex identifier plus LF. A fully flushed temporary file is published with an exclusive hard link (NTFS/common Linux local filesystems; unsupported filesystems fail startup). Concurrent initialization cannot overwrite the first ID. A malformed existing identity fails startup instead of silently rotating. The ID is non-secret, independent of credential and grant stores; preserve it in upgrades and backups. Do not clone it to a second PC: a second installation must generate its own ID. If the file is lost, the next startup generates a new ID and existing pinned clients fail closed until explicitly reconfigured. Restrict the local data directory to trusted accounts.

## REST migration: strict cutover, no legacy fallback

The canonical string is pcagent/2, with server_id as the final line, and a required single X-Server-Id request header. Existing /v1 paths and credential/key/token formats are unchanged. The server rejects missing, duplicate, invalid or mismatching destination IDs before nonce consumption or any operation. An attacker changing only the header cannot preserve the signature. Authenticated responses carry the local X-Server-Id; status includes full server_id and protocol. The client checks both for status, and the header for all successful calls. This is not a signed response protocol.

Stop the server, replace pcagent/pcctl and GUI scripts together, preserve existing settings, keys, data and Drive files, then start. From the intended PC itself read data/server-id.txt, or use the GUI connection-information copy (full ID; title shows the first 12 hex characters). Add server_id to that PC's pcctl config.json next to the existing url; retain optional key_id. Repeat independently for each PC. Never fetch or accept a new pin automatically from an external response, including a status failure. No rekey or OAuth re-enrollment is required. If the ID file is missing/invalid, GUI handoff and local key validation fail until local recovery. Old pcctl will be rejected and new pcctl will not silently fall back to old server. Strict cutover is necessary: accepting old signatures would retain the cross-host replay path this change is meant to eliminate.

## MCP/OAuth

When enabled, the integrated server checks the actual received Host (HTTP authority) against the configured HTTPS origin before Discovery, OAuth, wait pages, MCP, preflight or token processing. DNS case and explicit/implicit default 443 are equivalent; other ports must match. No forwarded-host, Origin, localhost or authentication bypass. GUI's local discovery probe sends the configured public Host explicitly. Wrong Host returns 421 host_mismatch. Existing OAuth metadata, grants, scopes, enrollment and refresh behavior are unchanged. The standalone synthetic probe is not the deployed server and is unchanged.

Audit rows for REST admissions/rejections and MCP operations include received host and local server_id; REST rows also include validated-format target_server_id (untrusted until signature verified). MCP ingress records received host for all guarded requests including rejected mismatches; labels are fixed so wait tickets/query strings are never logged. Existing protocol-specific audit rows remain. Received Host is evidence, not proof of original TLS SNI or external routing, and the audit remains best effort. No secrets are added.

## Acceptance

CI uses two local stores with the same credential, submits a signed A request to B while preserving Host and checks rejection/no write; changing the target header is rejected as bad_signature. Test old signatures, ID persistence/corruption/concurrent creation, client pin requirement and successful responses, MCP Host mismatch even with forwarded-host, valid host and alternate port, and local GUI key verification. Actual two-PC Funnel and Gemini acceptance must be performed by the operator; no deployment or Funnel changes in this PR.
