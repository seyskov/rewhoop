# AI providers in ReWhoop

ReWhoop connects directly to a provider using the user's own API key. The same
Dart setup and transport code serves Android and iOS. No key is included in the
application, and no provider is connected until the user supplies their settings.

## Set up OpenAI

1. Create a personal API key in the [OpenAI API dashboard](https://platform.openai.com/api-keys)
   and arrange API billing/access in that account. Enter the key **in ReWhoop**;
   do not send it in chat or put it in the repository.
2. Open the coach settings, choose **OpenAI**, and keep the base URL
   `https://api.openai.com/v1` and **Responses** API format.
3. Paste the key and select **List models**. This refreshes public OpenAI model
   metadata and makes an authenticated `GET /v1/models` request. Neither request
   contains health records or conversation content. Reopening settings with a
   saved readable key automatically refreshes availability.
4. Choose a listed model, then save. For official OpenAI, the list is the
   intersection of account availability and the current featured text models
   whose official cards confirm Responses and function calling. Search/manual
   input cannot bypass that list. No model is selected automatically.

## Updating the official OpenAI catalogue

The application fetches the fixed public
[model index](https://developers.openai.com/api/docs/models.md), reads only its
**Featured models** section, and validates each linked official model card.
It does not scrape the historical/full catalogue or infer capabilities from a
model's name. At verification on **2026-11-01**, the eligible aliases were
`gpt-6-luna`, `gpt-6.1-terra`, `gpt-6.1-sol`, and `gpt-6-astra`. These names are
examples from that verification, **not a compiled allowlist**. A future eligible
family can appear without an APK update. Models are ordered by published input
price, then output price, with unknown prices last; no charge is triggered by
listing or sorting them.

Public metadata is cached in local preferences using snapshot schema **1**, its
source URI and verification timestamp. Opening settings reuses metadata younger
than **24 hours**; **List models** explicitly forces a refresh. If public metadata
cannot be refreshed, the last verified catalogue remains available with its date
and a visible stale warning. It is retained across transient failures so an
existing conversation is not silently disabled. With no valid cache, the app
cannot claim current model availability and refuses official OpenAI requests;
it never falls back to the raw historical `/models` list. A selected model removed
from a newly verified catalogue requires an explicit new selection. The app does
not replace the saved model with a more expensive model.

The public-doc client has no API-key argument or Authorization header. It refuses
redirects, limits each document to 64 KiB, total metadata to 1 MiB, candidates to
12 and concurrent card requests to four, under one 20-second deadline. Refreshes
are atomic: a partial or malformed catalogue does not overwrite the last good
snapshot. Account availability and public metadata remain separate.

Official OpenAI uses Responses for these current models, including previously
saved Chat Completions overrides. The adapter omits unsupported sampling/logprob
parameters and preserves opaque reasoning output across tool calls. See the
[current GPT-family migration guide](https://developers.openai.com/api/docs/guides/latest-model).
Custom compatible providers retain their existing explicit transport and model-ID
behaviour.

The key field is obscured and disables suggestions/autocorrection. The key is
stored with `flutter_secure_storage` (platform Keychain/Keystore); the endpoint,
API format and model ID use local preferences. A cloud draft without a key may
be saved, but is not shown as ready and cannot list models. Moving to another
endpoint origin clears the draft key rather than forwarding an existing key.

Starting a coach conversation can send the question, conversation and requested
health summaries to the selected provider. Confirmation dialogs for proposed
local writes do not prevent these read requests from leaving the phone. Provider
fees and data handling depend on that account. Responses requests
set `store: false`; this is not a promise of zero provider-side retention. See
[OpenAI data controls](https://developers.openai.com/api/docs/guides/your-data).
No real health data is needed to verify initial key/model access.

## Compatibility

| Provider / preset | Base URL | Transport | Status and limits |
| --- | --- | --- | --- |
| OpenAI | `https://api.openai.com/v1` | Responses | Dynamic featured-model/capability filtering, account intersection, tool calls and opaque reasoning replay have synthetic tests. Requires a personal key and explicit model selection. |
| OpenRouter | `https://openrouter.ai/api/v1` | Chat Completions by default; Responses can be selected | Uses the common compatibility transport. Tool support depends on the selected upstream model/provider. Requires a personal key. |
| Anthropic | `https://api.anthropic.com/v1` | Official OpenAI Chat Completions compatibility layer; native Models listing headers | No native Messages adapter. Compatibility has provider-specific limitations, including ignored strict tool-schema enforcement. This setup does not expose an Anthropic workspace-ID header; use an appropriately scoped key. |
| Ollama | `http://localhost:11434/v1` | OpenAI-compatible Chat Completions | Local/LAN endpoints can be keyless. Requires a running reachable server and a model supporting tools. Cloud endpoints may require credentials. |
| LM Studio | `http://localhost:1234/v1` | OpenAI-compatible Chat Completions | Requires its local server to be enabled and a suitable model loaded. Local/LAN endpoints can be keyless. |
| Custom compatible server | User supplied | Explicit Chat Completions or Responses selection | No model-name guessing. An implementation of `/models` alone does not establish tool or Responses compatibility. |

These are configuration paths, not a statement that a user's accounts or servers
have been connected. No guessed model IDs are presented as verified availability.
An empty valid model list stays empty; a malformed response is an error. The model
ID can be entered manually for other compatible providers when their server does
not provide a useful catalogue. Official OpenAI requires a verified listed model.

On a physical phone, `localhost` refers to **the phone**, not the development Mac.
For a server on another device, use its LAN address and ensure the server listens
on that interface. Android/iOS network permissions and the server firewall still
apply. The current iOS app has no ATS/local-network exceptions: plain HTTP LAN
servers are **not verified on iOS** and may require a separate, narrowly scoped
network configuration. The selected direct OpenAI HTTPS path needs no such
exception. Public remote endpoints require HTTPS and a nonempty key. Private LAN,
loopback and supported tailnet address ranges retain the existing keyless local
flow; address classification does not establish who operates the server.

## Error and verification contract

- Invalid URLs, credentials embedded in URLs, query/fragment base URLs, insecure
  public HTTP endpoints and missing remote keys fail before model discovery.
- HTTP errors show a fixed status-based explanation. Raw provider response bodies
  are not copied into the UI: they may echo a key or prompt.
- Model lists are discarded if the endpoint or key changed while loading.
- Model discovery is bounded and rejects malformed IDs and repeating pagination
  cursors instead of fabricating availability or returning a partial list.
- Automated tests use synthetic HTTP responses and synthetic keys only. A device
  build is not proof of live provider authentication or end-to-end health coaching.

Relevant tests are `coach_model_discovery_test.dart`, `coach_setup_api_test.dart`,
`coach_provider_response_test.dart`, the `coach_responses*` suites, and
`coach_openai_tool_flow_test.dart` / `coach_openai_compatibility_test.dart`.

## Primary protocol references

- [OpenAI model listing](https://developers.openai.com/api/reference/resources/models/methods/list)
- [OpenAI function calling and Responses reasoning-item replay](https://developers.openai.com/api/docs/guides/function-calling)
- [Anthropic OpenAI compatibility](https://platform.claude.com/docs/en/cli-sdks-libraries/libraries/openai-sdk)
- [Anthropic model listing](https://platform.claude.com/docs/en/api/models/list)
- [OpenRouter API](https://openrouter.ai/docs/api_reference/overview)
- [Ollama OpenAI compatibility](https://docs.ollama.com/api/openai-compatibility)
