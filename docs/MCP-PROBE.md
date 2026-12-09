# PR 1: isolated OAuth / MCP interoperability probe

This is an experimental, explicitly opt-in subcommand of pcagent.exe. It exposes exactly one synthetic, read-only tool, check_connection. It cannot inspect the host, access files, execute commands, submit jobs, access existing credentials, or manage Funnel. It is not the production MCP server. Do not use it to bypass a client's tool policies.

## Scope and isolation

- Existing serve, pcctl, port 18787, GUI, Drive keys and credential store are unchanged.
- A separate loopback listener (default 127.0.0.1:18887) is intended for the isolated 8443 test endpoint. The operator alone controls public routing. No automatic Funnel configuration.
- OAuth state is bounded and in memory only. No production keys are read. All grants disappear when the process exits. Persistent storage, ACL validation, GUI management and shared audit integration are later work, after real linking is confirmed.
- The local foreground console is the approval interface for this PR; GUI approval is deferred. There is no HTTP approval API. Enrollment is closed by default; opening it lasts five minutes. Review each exact pending request before approval, even if several clients register.
- The code ports the upstream MIT-licensed discovery/DCR/redirect/PKCE/token flow. See THIRD_PARTY_NOTICES.md.
- Access TTL 1h, refresh TTL 30d, grant absolute TTL 90d (process lifetime is an additional limit); codes 2min and single-use, pending consent 5min. Refresh rotates, and reuse revokes the grant. This may be incompatible with Google's persistent-linking behavior; no silent fallback to non-rotating refresh.
- Discovery compatibility A/B test: PRM (both paths) and AS metadata advertise exactly the upstream scopes mcp:read and mcp:write, in that order. AS metadata omits both revocation advertisement fields. The revocation handler remains available. The third live test reached DCR but requested both scopes at authorization. DCR now registers both by default (or an explicitly requested valid subset); authorization binds the normalized requested scope to local consent, code and grant. Code exchange and refresh reject expansion beyond the authorized scope, and responses report the actual issued access-token scope. A rotated refresh token retains its original grant scope. Omitted authorization scope defaults to mcp:read; omitted exchange or refresh scope preserves the corresponding approved scope. Both labels are supported for compatibility only: no PC write/exec tools exist, and /mcp requires mcp:read (a write-only token receives 403). Do not reuse this experimental scope policy as production authorization. DCR accepts up to six validated Google callback URIs (three hosts × two path forms), rather than four. No redirect host/path validation is relaxed.
- No static master token. Only hashes of issued secrets are retained. The actual granted OAuth scope is recorded in local list output and bound to each token; resource must exactly match the advertised /mcp URL at authorization and code exchange. In PR 2, refresh may omit resource when bound to a single stored grant; an explicitly supplied value must still match. Only documented Google callback hosts and /r/ or /a/ paths (HTTPS, no query/fragment) are accepted. If compatibility fails, inspect the sanitized event reason; do not relax checks indiscriminately.
- Browser compatibility: the previous global Origin check blocked Gemini's DCR before dispatch. Public OAuth/Discovery requests are processed independently of Origin; CORS permits only https://gemini.google.com and the configured public origin. The /mcp transport retains validation of any present Origin, as required by MCP 2025-11-25. Preflight OPTIONS receives 204 for allowed routes/methods/headers without credentials or state changes. No wildcard, cookies, or new admin endpoints.
- No browser approval form, cookies, manual callback replay, or copying authorization codes. The original browser gets a waiting page with a short-lived random ticket, periodically reloads, and receives a normal 302 redirect after local approval. The console lists the request ID, unverified client name, callback and scope. Never approve unexpected requests.

## Acceptance test (operator performs this separately)

Use a CI build of this branch on the isolated test machine, not a replacement of the deployed installation. Run the experimental subcommand in a local interactive console, specifying the exact HTTPS test origin (including 8443); retain the existing production endpoint. Ensure the public test endpoint routes only to the experimental loopback listener before starting enrollment. The program prints the local commands: open, close, list, approve ID, deny ID, revoke ID, quit. The browser's request ID must match the local pending request. Close enrollment immediately after the expected request is accepted; quit ends all test authorization.

In Gemini's official custom-app UI, register the /mcp test URL. Confirm the real registered callback, perform the approval locally and keep the original browser tab. In Developer Mode if available, check the event log and schema. Verify the app persists in the list, appears under @, and the sole synthetic tool returns a fixed connection result in normal chat and Task. Do not expose additional tools in this phase. Test revoke and verify a subsequent call fails. Test refresh separately; CI tests the server behavior, not Google's behavior.

## Evidence

The console emits JSON event rows with time, event, fixed result, client_id, request_id and grant_id. DCR produces distinct IDs; authorization, callback, code exchange and MCP events can be correlated. Do not share raw browser request URLs, authorization headers, tokens, client secrets, verifier, state, callback query, or unsanitized HAR exports. Record only sanitized status/host/path and CSP or browser errors without secret values. The original browser navigation and Google callback status are client-side observations, not proven by a server 302. If token exchange succeeds but no authenticated initialize/tools/list follows, registration is not complete.

For the Discovery follow-up, compare the JSON documents with the upstream implementation, then confirm Gemini attempts DCR. For the DCR follow-up, confirm that OPTIONS /oauth/register (if the browser sends it) receives 204, then POST /oauth/register receives 201 while enrollment is open. The new cors_preflight_<route> events record ok, origin_rejected, method_rejected, or header_rejected without recording raw Origin/header values. A successful preflight is not a successful DCR or authorization. If another Origin/header is observed, capture only its non-secret name and status; do not enable arbitrary origins.

Expected trace: resource_metadata / authorization_metadata -> register -> authorize pending -> consent approve -> callback_redirect approve -> token code_exchanged -> mcp_initialize -> mcp_initialized -> mcp_tools_list -> mcp_tools_call. The client may retry discovery or register multiple clients; only the corresponding client/request/grant IDs count.

## Known limits

No browser or Gemini real-world test is performed by CI. No persistent grants or production operation integration. The probe supports Streamable HTTP JSON POST, initialize (2025-03-26, 2025-06-18, 2025-11-25), notifications, ping, tools/list and tools/call; authenticated GET returns 405 and no SSE session is created. A new schema should be versioned or registered separately. The strict resource and redirect requirements and rotating refresh are explicit compatibility hypotheses to verify, not proven Gemini support.

References:
- https://developers.google.com/connected-apps/mcp/oauth
- https://developers.google.com/connected-apps/mcp/server-optimization
- https://github.com/kuraneko1/gemini-desktop-commander-mcp/tree/c47a6a8496ab16252b587a8db16ce51964c2d896

PR 3 adds real operations to the explicitly enabled **serve** mode only; the standalone **mcp-probe** remains synthetic-only. See [MCP-OPERATIONS.md](MCP-OPERATIONS.md). Older probe-only grants retain the same capability after upgrade.
