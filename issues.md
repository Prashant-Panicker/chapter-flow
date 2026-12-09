# ChapterFlow — Code Review Findings

**Scope:** Static review of the main branch, covering translation startup, streaming, lifecycle, caching, navigation, extraction, glossary, library, and architecture. API-key validation and automated tests are intentionally excluded. No runtime reproduction or provider compatibility testing was performed. Findings describe defects or risks; some are conditional or design limitations rather than confirmed runtime failures.

**Fix status:** Checked items have been addressed. References below are from the
original review snapshot, not current line numbers. NV-07 and AR-07 were resolved
by correcting README claims, not adding prefetch or automatic deletion. TR-16 is
an intentional preference semantic now documented: Cancel stops active work.
Cache reuse now checks source text, full/gist mode, and checkpoint version; one
saved variant per URL is retained. Legacy translations remain readable offline,
but unknown-mode output and unversioned checkpoints are not reused in Live Reader.

## P0 — Translation startup and reliability

- [x] TR-01 — Blocking glossary extraction: `ReaderScreen._startTranslation` waits for a non-streaming thinking-mode glossary request (up to 16,000 output tokens; 10-minute receive timeout) before starting chapter translation. Most likely cause of apparent startup hangs. (`reader_screen.dart:224–245`, `translation_service.dart:166–205`)
- [x] TR-02 — Silent API failures: title and glossary extraction swallow exceptions, concealing the reason for failure. (`translation_service.dart:141–143,203–205`)
- [x] TR-03 — Global static translation queue: stalled chapter operations block subsequent translation requests across service instances; cancellation of a queued job does not immediately remove it. (`translation_service.dart:46–49,229–266`)
- [x] TR-04 — No resume/retry button when partial translated text exists; manual retry is available only when translated text is empty. (`reader_screen.dart:559–563,650–659`)
- [x] TR-05 — Concurrent title and glossary requests can contend for provider rate limits; neither goes through the chapter queue. (`reader_screen.dart:108–109,375–390`)
- [x] TR-06 — Duplicate-start race: no in-flight guard before awaiting translator construction; rapid actions or preference initialization may launch overlapping attempts. (`reader_screen.dart:139–166,195–210`)
- [x] TR-07 — Background resume race: if cancellation is still finishing when the app resumes, the resume condition is false and there is no subsequent automatic restart. (`reader_screen.dart:112–137,304–315`)
- [x] TR-08 — Fragile SSE parsing: accepts only lines beginning with `data: `; malformed events and error payloads are silently ignored. (`translation_engine.dart:373–392`)
- [x] TR-09 — Incomplete streams accepted as successful: non-empty output is returned even if the stream ends without a normal completion signal. (`translation_engine.dart:373–398`)
- [x] TR-10 — No finish_reason validation: token-limit truncation or abnormal termination can be saved as completed translation. (`translation_engine.dart:383–398`)
- [x] TR-11 — No explicit output token budget for chapter translation; output depends on provider defaults. (`translation_engine.dart:346–358`)
- [x] TR-12 — Long retry waits: retry headers permit waits of up to 300 seconds per retry; no visible retry countdown/status. (`translation_engine.dart:158–187,261–306`)
- [x] TR-13 — No overall translation deadline; per-request timeouts do not bound the entire chapter operation. (`translation_service.dart:20–28,268–324`)
- [x] TR-14 — Unused `force` argument: forced translation has no distinct behavior. (`reader_screen.dart:195–215`)
- [x] TR-15 — Chunk progress is not initialized before first streamed output; reader displays a generic translating label while waiting. (`translation_service.dart:279–317`, `reader_screen.dart:625–640`)
- [x] TR-16 — Disabling auto-translate does not cancel an active translation; clarify intended toggle semantics. (`reader_screen.dart:341–347`)
- [x] TR-17 — Title requests lack cancellation and can outlive the reader. (`translation_service.dart:87–144`, `reader_screen.dart:375–390`)
- [x] TR-18 — Every content delta builds the cumulative translation string and triggers setState; no throttling or batching. Potential UI lag. (`translation_engine.dart:387–389`, `translation_service.dart:308–314`, `reader_screen.dart:251–258`)

## P1 — Cache and persistence

- [x] CP-01 — Cache identity is URL-only; source revisions and settings are not represented. (`chapter.dart:6–7`, `storage_service.dart:120–125`)
- [x] CP-02 — Full and gist mode share cached translations, so switching modes can show incompatible cached content. (`reader_screen.dart:139–166,187–192`)
- [x] CP-03 — Checkpoints have no source-text or chunking version/hash; resuming changed source text may skip or duplicate content. (`chapter.dart:31–45`, `translation_service.dart:279–286`)
- [x] CP-04 — Library and offline navigation open partial checkpoints as ordinary offline chapters, without a way to resume translation. (`library_screen.dart:235–245`, `offline_reader_screen.dart:106–118,134–148`)
- [x] CP-05 — Throttled checkpoint writes can lose recent completed chunks on abrupt termination. (`reader_screen.dart:259–279`)
- [x] CP-06 — Generic translation errors do not flush the latest checkpoint. (`reader_screen.dart:304–315`)
- [x] CP-07 — In-memory checkpoints are cleared before final save succeeds, reducing recovery options if persistence fails. (`reader_screen.dart:290–293`)
- [x] CP-08 — Saving a new Chapter object without preserving existing scrollPosition resets reading progress. (`reader_screen.dart:392–419`, `chapter.dart:57`)

## P1 — Navigation and chapter loading

- [x] NV-01 — Live Prev/Next navigation does not check cached chapters before retranslation. (`reader_screen.dart:439–481`)
- [x] NV-02 — Offline-to-browser handoff only persists a URL and switches tabs; the already-mounted Browser WebView is not instructed to load that URL. (`offline_reader_screen.dart:120–132`, `browser_screen.dart:40–64`, `main.dart:156–169`)
- [x] NV-03 — Chapter number is not updated when navigating to a new chapter. (`reader_screen.dart:458–479`)
- [x] NV-04 — English chapter title is cleared but title translation is not restarted after navigation; book title can also remain stale if the series changes. (`reader_screen.dart:458–480,375–390`)
- [ ] NV-05 — Navigation polling is limited to 25 attempts at 400 ms intervals (about 10 seconds plus JS overhead), risking failures on slow pages. (`reader_screen.dart:443–488`)
- [ ] NV-06 — Extraction starts once page progress reaches 80%; dynamic content can still be incomplete. (`reader_screen.dart:447–457`)
- [x] NV-07 — Next chapter background prefetch described in README is not implemented by the current navigation flow. (`README.md`, `reader_screen.dart:422–489`)
- [x] NV-08 — Live navigation does not restore the saved reading position for the destination chapter. (`reader_screen.dart:458–481,513–521`)

## P1/P2 — Glossary and translation quality

- [ ] GL-01 — Glossary sampling is limited to the first 12,000 characters, missing terms introduced later. (`translation_service.dart:60,171–175`)
- [x] GL-02 — Newly extracted terms are appended to the active glossary before deduplication/conflict resolution; persistence deduplicates later. (`reader_screen.dart:234–239`, `storage_service.dart:81–115`)
- [x] GL-03 — Glossary is persisted only after successful chapter completion; interrupted chapters can lose newly extracted terms. (`reader_screen.dart:294–303`)
- [ ] GL-04 — First-write-wins glossary has no correction mechanism; incorrect entries can persist and influence later chapters. (`storage_service.dart:71–115`)
- [x] GL-05 — Extracted terms are not checked against the actual source sample; hallucinated entries can be accepted. (`translation_service.dart:199–224`, `glossary_entry.dart:39–71`)
- [x] GL-06 — Failed glossary extraction returns an empty result and is marked ready; a resumed attempt can skip extraction. (`translation_service.dart:203–205`, `reader_screen.dart:224–242`)
- [x] GL-07 — Missing book title falls back to hostname, allowing unrelated novels on one site to share a series key/glossary. (`reader_screen.dart:349–353`, `chapter.dart:74–80`)
- [x] GL-08 — Oversized paragraphs are split at a character boundary instead of a sentence/dialogue boundary. (`translation_engine.dart:56–68`)
- [ ] GL-09 — Only 400 characters of previous translated context are supplied; longer narrative context may be lost. (`translation_engine.dart:35,137–145`, `translation_service.dart:298–300`)

## P1/P2 — Website extraction

- [ ] EX-01 — First matching selector with enough text wins; a generic container may be selected before the actual chapter body. (`extraction_js.dart:30–43`)
- [ ] EX-02 — Minimum text length is only 40 characters; error pages, navigation text, and incomplete chapter content can pass. (`browser_screen.dart:114–122`, `reader_screen.dart:455–457`)
- [x] EX-03 — Text extraction from a detached cloned DOM node may fall back to textContent and lose paragraph boundaries. (`extraction_js.dart:15–28`)
- [ ] EX-04 — Largest-element fallback can select broad wrapper elements containing unrelated website content; repeatedly cloning nested candidates is also expensive. (`extraction_js.dart:45–56`)
- [x] EX-05 — URL validation occurs after resolution, so fragment-only links can become absolute URLs and escape the fragment check; schemes are not allowlisted. (`extraction_js.dart:9–13,208–229`)
- [x] EX-06 — CAPTCHA/challenge detection is used for browser error handling but not as a gate for chapter extraction/translation. (`browser_screen.dart:101–148,172–191`, `extraction_js.dart:249–287`)
- [ ] EX-07 — Extracted website content is included directly in model prompts without robust separation or validation; prompt injection can interfere with translation output. (`translation_engine.dart:332–358`, `translation_service.dart:187–198`)

## P2 — Architecture, performance and security

- [x] AR-01 — Dio clients created per translation service are not explicitly closed/disposed. (`translation_service.dart:14–44,62–66`)
- [ ] AR-02 — Provider-specific request parameters are not fully isolated; both providers use a shared thinking parameter shape and hard-coded model IDs. Verify compatibility rather than assuming an API rejection. (`translation_service.dart:68–85`, `ai_provider.dart:20–37`)
- [x] AR-03 — No common request scheduler for chapter, glossary, and title requests; rate limiting and cancellation are fragmented. (`translation_service.dart:87–144,166–206,229–266`)
- [ ] AR-04 — Entire chapter is rendered as a single large text widget; long chapters may incur expensive layout/rebuild costs. (`reader_screen.dart:671–689`, `offline_reader_screen.dart:212–230`)
- [x] AR-05 — Library title backfill continues after switching away from Library and has no cancellation. (`library_screen.dart:40–99`)
- [x] AR-06 — Failed library title lookups are marked attempted before success, preventing retries during the same screen session. (`library_screen.dart:55–95`)
- [x] AR-07 — Retention cleanup is manual only, despite README describing automatic cleanup; storage may grow indefinitely. (`storage_service.dart:57–59,143–161`, `settings_screen.dart:130–159`)
- [ ] AR-08 — Android cleartext traffic is enabled globally; unnecessary exposure for HTTPS AI endpoints, although some novel sites may require HTTP. (`android/app/src/main/AndroidManifest.xml`)
- [ ] AR-09 — ReaderScreen tightly couples translation orchestration, glossary management, checkpoints, navigation, and lifecycle state. This increases race conditions and makes failures harder to isolate. (`reader_screen.dart`)

## Suggested implementation order

1. Remove the blocking glossary request from the critical startup path or bound it tightly while preserving glossary consistency.
2. Correct the translation state machine, duplicate-start prevention, cancellation, resume, queueing, and visible progress.
3. Validate streaming completion and surface actionable errors; bound timeouts and retries.
4. Make checkpoints durable and versioned; distinguish complete and partial content and cache variants.
5. Repair live/offline navigation and cache reuse.
6. Improve glossary validation and chapter extraction.
7. Batch UI updates, manage network resources, and separate orchestration responsibilities.

## Remaining findings: disposition

- **NV-05/NV-06:** Mitigated by waiting for full page progress and stable
  extraction on consecutive polls, with a 30-second polling window. Sites may
  still load later; a universal readiness guarantee needs site-specific signals.
- **EX-01:** Specific chapter selectors now precede generic containers. Selection
  remains heuristic; additional changes need representative failing pages.
- **EX-02/EX-04:** Text length and largest-container fallbacks cannot reliably
  distinguish every error page or wrapper. Challenge pages are now gated, but
  raising the minimum alone would reject legitimate short chapters.
- **EX-07:** Source text is now JSON-separated and system instructions explicitly
  reject embedded commands. This mitigates prompt injection, not a guarantee of
  model behavior; no live adversarial provider evaluation has been performed.
- **GL-01/GL-09:** Sample/context limits are bounded cost and quality tradeoffs,
  not demonstrated correctness failures. Broader sampling needs quality evidence.
- **GL-04:** A glossary editor/correction policy is a feature decision; established
  bindings remain first-write-wins to preserve consistency.
- **AR-02:** Provider parameter compatibility needs current provider evidence or
  a live compatibility test; no credentials or real translation requests were used.
- **AR-04:** Large-text layout cost needs profiling. Stream-driven UI updates are
  now batched to at most roughly ten per second, plus completion notifications.
- **AR-08:** HTTP remains available for source sites that require it. AI endpoints
  are HTTPS; globally prohibiting HTTP would change supported-site behavior.
- **AR-09:** A broader ReaderScreen decomposition is deferred. This pass fixes the
  concrete state/persistence defects without a large architectural rewrite.

**Validation:** Focused Flutter tests cover cancellation/resume, checkpoint
ordering, cache compatibility and migration, glossary failures, SSE completion,
and batched output. Local browser fixtures check paragraph preservation,
selector preference, and navigation URL filtering. Provider compatibility and
real-site readiness remain unverified.

**Settings smoke-test failure (fixed):** The app smoke test failed on Flutter
3.44.8 with a `ListTile`/`DecoratedBox` Material-ancestor assertion that also
occurred on the unchanged baseline. Settings section cards now paint through
`Material`, so ListTile ink is visible. The full suite now passes.
