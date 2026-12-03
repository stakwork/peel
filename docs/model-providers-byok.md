# Model providers: Google added, BYO key, and subscriptions

## Who owns the provider list
- **strut** (`src/aieo/provider.ts`): the runtime list. Already has `anthropic, google, openai, openrouter, xai, maple, numes, tokenfactory`; key env var per provider (`API_KEY_ENV`). Google already works there.
- **mothership** (`data/config.json`): the gateway's keys. Already has a `gemini` provider (`GOOGLE_API_KEY`).
- **peel** (`AgentProvider`): the *picker* a person pastes a key into. Only had Anthropic / OpenAI / OpenRouter. This is the gap Tom hit, so this PR adds **Google** here (picker, key page, `GOOGLE_API_KEY` secret handed to strut, `Google|key|name` sync name, error sniffing, tests).
- stadeum: no provider list of its own.

Caveat: the official Sphinx apps read an unknown `ai_agent_config` provider name as Anthropic (decision 11), so a synced `Google|…` is only honoured by Peel. Same limitation OpenRouter already had.

## Other providers, bring your own key
| Provider | API | Strut path today |
|---|---|---|
| xAI (Grok) | own + OpenAI-compat | native (`xai`) |
| Mistral | OpenAI-compat (`api.mistral.ai/v1`) | generic compat |
| DeepSeek | OpenAI-compat (`api.deepseek.com`) | generic compat |
| Groq | OpenAI-compat (`api.groq.com/openai/v1`) | generic compat |
| Together / Fireworks | OpenAI-compat | generic compat |
| Azure OpenAI | OpenAI-compat + per-resource URL, deployment names | needs base URL field |
| AWS Bedrock | SigV4 / bearer key, region | needs own SDK (`@ai-sdk/amazon-bedrock`) |
| Vertex AI | Google OAuth/service account | later |
| Ollama / LM Studio | local, OpenAI-compat | base URL only |

Most are OpenAI-compatible, so one "Custom (OpenAI-compatible)" provider covers them.

## Proposed BYO-key design
1. **Registry, not enums.** One provider descriptor: `{ id, name, keyPage, keyEnv, baseUrl?, extraFields[], models[] }`. strut's `PROVIDERS`/`API_KEY_ENV` already is this; Peel's Swift enum should become data (served by strut) so a new provider is a data change, not an app release.
2. **Tier 1 (now):** native providers with a key box: Anthropic, OpenAI, Google, xAI, OpenRouter.
3. **Tier 2:** "Custom OpenAI-compatible": name, base URL, key, model id. Covers Mistral, DeepSeek, Groq, Together, Fireworks, Azure (with URL), Ollama. strut already routes unknown `provider/id` via the OpenAI-compat path.
4. **Tier 3:** Bedrock / Vertex, which need multi-field credentials (region, secret, project) – the descriptor's `extraFields`.
5. **Key handling:** stays in the device Keychain / strut secret store, never in the graph or logs; validate with a cheap `GET /models` call before saving.
6. Mothership stays for hosted/metered use; BYO bypasses it (no markup, no governance), and the UI should say so.

## Using people's subscriptions (ChatGPT/Codex, Claude Max)
**Technical:** Codex CLI signs in with ChatGPT OAuth and calls a private backend (`chatgpt.com/backend-api/codex`); Claude Code uses OAuth tokens (`sk-ant-oat…`). Both work only for those first-party clients; tokens are short-lived and refreshed.

**ToS:** Anthropic's terms (2025–26) prohibit using consumer-plan OAuth tokens in third-party products and it actively blocks them; Max is for personal use of Claude/Claude Code. OpenAI explicitly supports "Sign in with ChatGPT" only inside Codex; reusing it elsewhere is unsanctioned and could get accounts banned. (Verify current terms before building; they change.)

**Recommendation**
1. Do **not** build a generic "use my Claude Max / ChatGPT plan" login in strut or Peel; account-ban and ToS risk lands on users, and it can break any day.
2. **Safe route:** run the vendors' own CLIs (Claude Code, Codex) as the agent harness on the user's own machine (Peel on Mac already can), where the user signs in themselves and strut only orchestrates. The subscription is used by the vendor's own client, as intended.
3. For hosted: API keys only. Revisit if Anthropic/OpenAI ship an official third-party OAuth/partner program.
4. Meanwhile, point users who want predictable cost at OpenRouter or a Google/other key.

*Not verified here:* current vendor ToS wording; confirm with legal before shipping anything subscription-related.

## Implemented in this PR: providers are local, editable data
- **Records, not enums.** `AgentProvider` is a record: id, name, API style (`openai` / `anthropic` / `google` / `openrouter`), base URL, key, extra headers, model list. Anthropic, OpenAI, Google and OpenRouter are the built-ins: strut's own providers, so the person gives each a key and models, or removes it ("Restore built-in providers" brings them back), but its name, style and endpoint are fixed (`AgentProvider.fixed`; one edited before reads back fixed). Another endpoint for one of those APIs (a proxy, Azure) is added as a provider of its own. "Add" makes any other: Mistral, DeepSeek, Groq, Together, Fireworks, xAI (OpenAI style, their base URL), Azure OpenAI (OpenAI style, `https://<resource>.openai.azure.com/openai/v1`, header `api-key: <key>`, model = deployment name), Ollama (`http://localhost:11434/v1`, no key).
- **Models** are typed, or fetched from the service's own `GET <base>/models` ("Fetch models"; each style's answer is parsed). A small bundled list only backs the built-ins until a fetch.
- **Storage:** the whole list (keys included) lives in the Keychain item `AgentCredential` already used; the old single-key format still reads.
- **strut:** Peel puts each built-in's key under its own secret (`ANTHROPIC_API_KEY`, …) and the added providers in strut's `STRUT_PROVIDERS` secret (JSON records), and the model as `<id>/<model>`; strut (stakwork/strut#993) builds any record's model, so no strut release is needed per provider. strut refuses a record with a built-in's id (it would take that provider's calls off the gateway) and then ignores the whole list, so a built-in is never sent as a record.
- **Sync:** only the four built-in ids go to `ai_agent_config` (the official apps know no others).
- Not built in this PR: per-provider "test key" and Bedrock/Vertex (multi-field auth).
