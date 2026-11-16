# Agent and cost design references

Reviewed 2026-11-16. These repositories informed specific mechanisms; their
complete runtimes are not dependencies of Doppiko.

| Source | Mechanism adopted in Doppiko | Boundary |
| --- | --- | --- |
| [openai/codex](https://github.com/openai/codex) | Durable ordered rollout, acknowledged checkpoint before mutation, explicit unfinished task | Doppiko implements its own JSONL state journal and native tools. |
| [aaif-goose/goose](https://github.com/aaif-goose/goose) | Bounded conversational context and explicit pending state | No Python runtime or extra model call for routing/summarization. |
| [openclaw/openclaw](https://github.com/openclaw/openclaw) | Distinguish durable compaction from prompt pruning; keep call/result pairs and ownership fences | A cancelled or resumed task cannot replay an uncertain operation blindly. |
| [rtk-ai/rtk](https://github.com/rtk-ai/rtk) | Structured local result projection | The default engine/proxy include BUSL-1.1 components; not embedded. Apache filters are separate. |
| [openai/tiktoken](https://github.com/openai/tiktoken) | Token accounting reference | No universal exact token claim for images, audio or unverified model encodings; billing uses API usage. |
| [microsoft/LLMLingua](https://github.com/microsoft/LLMLingua) | Reviewed, not adopted | Model-based lossy deletion is unsuitable for exact edited text, file paths and undo. |

Original objectives, pending mutations, native edit backups and exact command
arguments are preserved separately from short prompt previews. Recent tool calls
always retain their matching results. Local history compaction is deterministic,
uses no OpenAI call, and has a synthetic size-reduction regression. The regression
measures Doppiko's fixture bytes, not a universal percentage of billed tokens.

The stable system instructions and sorted tool schemas lead the cached prompt.
Tool selection stays fixed for one goal. Web search is offered for ordinary
knowledge requests and explicit online work; known local/game/drawing tasks omit
it unless requested, avoiding search overhead on every game frame. Speech uses a
bounded local PCM cache. Wake-word detection stays offline.

Official API references:

- [Pricing](https://developers.openai.com/api/docs/pricing)
- [Prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching)
- [GPT-5 nano capabilities](https://developers.openai.com/api/docs/models/gpt-5-nano.md)
- [GPT-6 Luna capabilities](https://developers.openai.com/api/docs/models/gpt-6-luna.md)
- [Model shutdown dates](https://developers.openai.com/api/docs/deprecations)
- [Web search](https://developers.openai.com/api/docs/guides/tools-web-search)

As of review, Nano is the cheapest compatible Standard model ($0.05 input,
$0.005 cached input, $0.40 output per million tokens). Its announced shutdown is
2026-12-11. Doppiko moves the retired choice to Luna from that date, and Luna can
also be selected manually. There is no hidden automatic upgrade to Terra or Sol.
The request explicitly uses Standard processing, avoiding a project-level Fast
override. OpenAI cache hits remain provider-dependent and are not guaranteed.
