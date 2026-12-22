# ReWhoop confidential WHOOP broker — local reference

**Implemented and tested locally with synthetic credentials. Not deployed.**
No hosting, domain, developer registration or account setting was changed.
An official live login still needs the owner's registered WHOOP developer app,
server-side credentials and an exact registered HTTPS callback. The local HTTP
listener and `example.invalid` in tests cannot complete live WHOOP authorization.

The service uses Python standard library only. It handles OAuth tokens, never
fetches, proxies or stores WHOOP health summaries. The mobile app reads the four
v2 collections directly from the official API and stores them on the phone.
Existing BLE records and calculations remain separate.

## Mobile contract

All production requests require HTTPS to the exact configured broker origin.
Request and response bodies are JSON. Timestamps are UTC ISO8601 strings ending
in `Z`. Every response sets `Cache-Control: no-store`; no endpoint enables CORS.
There is no native callback plugin requirement: mobile opens the official
authorization URL in the external browser and polls on foreground/resume.

| Endpoint | Authentication / request | Response |
|---|---|---|
| `POST /v1/auth/sessions` | `Authorization: Bearer OWNER_PAIRING_KEY`; `{code_challenge, code_challenge_method:"S256", scopes:[...]}` | 201 `{session_id, authorization_url, expires_at, poll_interval:3}` |
| `GET /oauth/callback` | WHOOP's `state` and `code` or denial; no mobile credentials | Generic browser message: return to ReWhoop |
| `POST /v1/auth/handoff` | Owner bearer; `{session_id, code_verifier}` | 202 `{status:"pending"}` or one-time 200 `{account_connection_key, broker_session_token, scopes}` |
| `POST /v1/token` | Broker-session bearer; `{}` | 200 `{access_token, expires_at, scopes, token_version}` |
| `POST /v1/token` after upstream 401 | Broker-session bearer; `{force_refresh:true, token_version:PREVIOUS_VERSION}` | Same response shape; newer versions are returned without another rotation |
| `POST /v1/disconnect` | Broker-session bearer; `{}` | 200 `{disconnected:true, revocation_pending:BOOLEAN}` |

`scopes` at session start is a nonempty subset of `read:cycles`, `read:recovery`,
`read:sleep`, `read:workout`. Broker adds `offline`. Profile/email/body-size access
is not requested. `token_version` is an integer starting at one. Mobile never
receives the confidential client secret or WHOOP refresh token.

Generate a random mobile verifier of 43–128 unreserved ASCII characters and send
base64url-without-padding SHA256 as `code_challenge`. Securely persist the pending
session ID, verifier, broker origin and expiry before opening the browser.
Persist the final broker credential immediately after handoff and then delete
the pending verifier. A successful handoff is deliberately not replayable: if its
response is lost, start a new login. After saving, make the first authenticated
`/v1/token` request before the auth-session expiry; it confirms credential
delivery. Until then the grant remains provisional and maintenance revokes it
on expiry, including when the handoff response was lost. Five invalid proofs lock that session;
sessions expire after ten minutes. A valid poll while pending does not consume it.

This S256 proof binds the **broker-to-mobile handoff**. It is not a claim that
WHOOP supports native/public-client PKCE. The upstream exchange uses the
documented confidential-client secret only on the server. State is random,
short-lived, stored as a hash and consumed before exchanging the authorization
code. WHOOP explicitly requires eight generated state characters; the broker
uses eight random base64url characters (48 bits), independently of the 256-bit
session and handoff credentials. Outstanding sessions are owner-authenticated,
limited to five, and expire after ten minutes; production gateway rate limits
remain required. Exact live provider responses still require validation when an
owner registers the app; synthetic tests do not establish provider compatibility.

Errors are `{error:"stable_code"}` with 400 invalid request/state, 401 unauthorized
or reauthorization required, 409 failed authorization, 410 expired/consumed/locked
session, 429 too many outstanding sessions, 502 failed upstream exchange or 503
local service failure. Provider text, codes, request URLs and tokens never appear
in errors. App UI should translate codes, stop polling at expiry, and stop import
on disconnect even while remote revocation is pending.

## Token durability and disconnect

The store directory must belong to the process owner with mode `0700`; DB and
lock files must be regular owner-only `0600` files, without symlinks/hardlinks.
An exclusive OS lock permits one process. SQLite DELETE journaling, FULL sync,
transactions and a process lock serialize rotation and pair persistence. Server
session credentials are stored as SHA256 hashes; **WHOOP tokens are plaintext
inside this restricted SQLite file**, not encrypted at rest. Do not put this
directory in a repo, ordinary backup/export, shared volume or CI artifact.
Encrypted disk and a proper secret store remain deployment choices for later.

Before calling WHOOP refresh, the broker durably marks rotation in progress.
Only a successfully committed new pair can be returned. A crash between WHOOP
rotation and local persistence cannot be repaired atomically across two systems:
restart or ambiguous refresh failure requires reauthorization and never replays
the uncertain refresh token. A failed save blocks further use in the running
process too. Two mobile 401 retries for the same token version cause one rotation.
If WHOOP issues a grant while both local persistence and best-effort remote
revocation fail, the owner may need manual revocation in WHOOP. There is no
distributed transaction or guarantee that a failed exchange left no remote grant.
Ctrl-C shutdown drains accepted HTTP work and joins maintenance before closing
the DB; abrupt SIGTERM/process loss instead follows the crash-recovery rules.

Disconnect durably disables token serving before remote work and issues WHOOP's
documented `DELETE /developer/v2/user/access`. On success tokens are erased; the
same disconnect credential can idempotently confirm success. On failure the DB
keeps only the credentials needed for durable revocation retry, and the response
honestly reports `revocation_pending:true`. Maintenance retries every minute and
revokes expired browser flows whose handoff was never claimed. If a refresh was
already uncertain or WHOOP continues refusing revocation, the owner may need to
revoke in WHOOP's account settings; the broker cannot claim remote success.
Revocation may affect another device connected to the same WHOOP app/account.
Deleting imported phone history is a separate user choice.

## Local checks

No real credentials are needed for tests:

```sh
cd server/whoop_oauth
python3 -m unittest -v test_broker.py
python3 -m py_compile broker.py main.py
```

The suite uses temporary SQLite files, fake WHOOP responses and one temporary
loopback HTTP server. It exercises state/proof/session expiry/replay, bearer
separation, concurrent refresh, version deduplication, disk failure, process
restart, revocation retry, orphan cleanup and HTTP no-cache/no-query-log behavior.

To check startup locally, provision the four environment variables through a
local secret manager or private shell environment, without printing them:
`WHOOP_PUBLIC_ORIGIN`, `WHOOP_CLIENT_ID`, `WHOOP_CLIENT_SECRET`,
`WHOOP_OWNER_PAIRING_KEY`. The pairing key needs at least 32 random characters;
do not use an example/default. Run `python3 main.py --data-dir /private/path`.
It binds `127.0.0.1:8787` by default. Placeholder server credentials test startup
only; do not press a live OAuth flow with fake credentials.

Optional local container build (not a deployment):

```sh
docker build -t rewhoop-whoop-broker:local server/whoop_oauth
docker volume create rewhoop-broker-local
docker run --rm -p 127.0.0.1:8787:8787 \
  --mount source=rewhoop-broker-local,target=/data \
  -e WHOOP_PUBLIC_ORIGIN -e WHOOP_CLIENT_ID -e WHOOP_CLIENT_SECRET \
  -e WHOOP_OWNER_PAIRING_KEY rewhoop-whoop-broker:local
```

The image runs as UID 10001; new named-volume permissions must allow that owner.
Its build context excludes DB/env/tests. Image construction was not executed
here; Docker is optional. No secrets are baked into image layers.

This stdlib HTTP adapter is a local reference, not an Internet deployment recipe.
Before deployment choose TLS termination, request/header/query log redaction at
every proxy, gateway rate limits, secret provisioning, disk encryption/backup
policy, monitoring and owner key rotation. HTTP URL/query logging must remain
disabled even if a proxy's default would log WHOOP callback codes. No deploy
command, public ingress or registered callback is created by this change.

Primary sources checked 2026-11-01:
[WHOOP OAuth and token rotation](https://developer.whoop.com/docs/developing/oauth/),
[WHOOP server-only client secret and exact redirect registration](https://developer.whoop.com/docs/developing/getting-started/),
[WHOOP v2 read scopes and revoke endpoint](https://developer.whoop.com/api/).
