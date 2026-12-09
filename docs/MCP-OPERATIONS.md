# PR 3: existing operation integration

Stacked on PR #15 (400aead7). Operator confirmed PR 2 CI 48364569355: linux, windows, package-windows success. PR 1 real Gemini linking, normal-chat invocation and grant revocation are recorded in MCP-OAUTH-STORE.md. Actual Gemini refresh and interactive Task tool invocation remain unverified. No main merge, real-device deployment or Funnel change is included.

## Explicit authorization boundary

MCP remains disabled unless serve is explicitly started with --mcp-public-url. Enabling that flag now makes the complete existing operation catalog available to **newly approved** grants. Existing PR 1/2 grants were consented to for synthetic read-only testing; even dual-scope old grants retain only check_connection, including after refresh/restart. New consent is required to use PC operations. The original waiting page and local admin list disclose actual capabilities and requested scope before approval. The grant's capability is persisted through code exchange and rotation. The standalone mcp-probe remains synthetic-only. Downgrading to PR 2 after issuing new operation grants is unsupported (older strict schema readers may reject the new field); do not restore stale credentials as a downgrade.

The operator explicitly selected the same trusted remote-administration model as pcctl: all existing operations, authenticated and auditable, not a sandbox or a per-directory allowlist. The MCP bearer credential grants substantial PC authority. In particular, exec runs with the server account's permissions; the file-path guard is not a command sandbox. A compromised authorized client may modify accessible host files or processes. Do not expose this to untrusted clients, do not bypass a client's confirmation or tool policies, and do not deploy until the local data ACL/security acceptance is complete.

## Catalog and authorization

| Tool | Scope | Existing handler |
| --- | --- | --- |
| check_connection | mcp:read | Synthetic (unchanged) |
| pc_status | mcp:read | POST /v1/status |
| pc_ls | mcp:read | POST /v1/files/list |
| pc_read | mcp:read | POST /v1/files/read |
| pc_write | mcp:write | POST /v1/files/write |
| pc_delete | mcp:write | POST /v1/files/delete |
| pc_exec | mcp:read and mcp:write | POST /v1/exec |
| pc_jobs | mcp:read | GET /v1/jobs |
| pc_job | mcp:read | GET /v1/jobs/{id} |
| pc_cancel | mcp:write | POST /v1/jobs/{id}/cancel |

Exec is both reading and mutating; its tool description and annotations disclose this. Both scopes are already negotiated by the tested Gemini client. Single-scope access cannot expand through token exchange or refresh. Tools/list shows only tools permitted by the current access token; calls also check scope, including when a client ignores tools/list. Full dual-scope operation grants can use every existing operation. No arbitrary HTTP proxy or management endpoint exists.

The fixed catalog maps validated JSON arguments to the existing operation handlers in process, without synthetic Ed25519 credentials, a network hop, or duplicated file/exec implementations. The existing REST authentication wrapper is untouched. The OAuth transaction authenticates and commits before dispatch; no filesystem or command work takes place under its lock. The same existing path protection, job reservation, output caps, job store, concurrency, process-tree cancellation, default timeout and shutdown machinery apply. MCP arguments use the existing 1 MiB request limit, with a bounded JSON-RPC envelope allowance; OAuth and standalone probe limits remain unchanged.

Tool results contain the existing REST JSON response as MCP text content; non-2xx operation responses set isError true (including job_id_conflict). The transport itself still uses JSON-RPC and existing OAuth error statuses. No changes to pcctl or its wire protocol.

## Jobs

pc_exec requires a client-chosen stable job_id (8–64 characters using A–Z/a–z/digits/underscore/hyphen), command as an executable plus argument array, optional cwd, and optional timeout in seconds. It submits a job and returns the existing job record promptly, rather than blocking for completion. Repeating the same ID and same request returns the existing record, including across REST and MCP; a different request with the same ID fails. Poll pc_job for the final state/output; use pc_jobs or pc_cancel as in the existing system. No separate MCP task queue or runner.

The existing REST job store is deliberately shared, including visibility and cancellation by authorized clients; no new ownership restrictions are added. Grant revocation prevents subsequent requests but does not retroactively undo already accepted work or implicitly cancel its jobs, matching existing pcctl credential semantics. Use the existing explicit cancellation mechanism or server shutdown to stop running jobs. A full-operation grant is not isolated from other clients' jobs.

## Audit and acceptance

Use existing audit.jsonl. MCP operation admission/result records carry grant_id, client_id, tool name, validated job_id (when applicable) and connection address; async completion carries the originating principal and job ID. Raw command arguments, file content and OAuth secrets are not written to the new MCP audit entries. As before, existing jobs.json contains the job command and output and is sensitive. Audit remains best-effort as in PR 2 and the REST implementation.

Tests cover new consent, legacy probe grants, scoped listing/calls, real temp-directory file operations and protection, dual authentication isolation, shared job dedup/conflict/visibility, harmless subprocess output, timeout, cancellation, revocation and audit correlation. CI is not live Gemini acceptance. In later real-device acceptance use only the operator's test endpoint and explicitly approved operations, observe the client tool policy and confirmations, and test existing pcctl alongside MCP. No production operation or credential is exercised by CI. GUI controls are PR 4.

## PR 4 GUI

See MCP-GUI.md for the compact management interface, exact machine Funnel origin and stopped-only configuration. The operation catalog, authorization and job machinery remain unchanged.
