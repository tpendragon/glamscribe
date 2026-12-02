# Collaborative OCR: how it could run

The goal is for volunteers (first invited collaborators, later anyone) to lend
their computers to read Princeton's digitized collections. The results are
checked and published as an open dataset.

A working prototype runs today at **`/contribute`** in this app. This document
covers what the prototype does, how it would grow, and the decisions still open.

## 1. The shape of the system

**The coordinator runs no models.** It hands out work, takes results back,
and keeps track of them; the model files come from Hugging Face. Every model (the page
picker, layout and OCR) runs on a volunteer's machine.

```
          ┌────────────────────────────── Phoenix coordinator ──────────────────────────────┐
          │ model files: from Hugging Face (page models pinned in native/llama/weights.json,        │
          │              browser OCR models); the coordinator hosts none                     │
 Figgy ──▶│ offered pages ──"route" task──▶ any volunteer runs the picker (25 ms)            │
 (IIIF)   │      ◀── classification ── routing table (a lookup) ── route = ONE pipeline      │
          │                                                                                  │
          │ routed pages ──"ocr" task──▶ only workers hosting that exact pipeline            │
          │                   └── nobody hosting it? it waits ("nobody running it")          │
          │                                                                                  │
          │ results ──▶ compare (replication) / score (hidden test pages) ──▶ pages.jsonl    │
          └──────────────────────────────────────────────────────────────────────────────────┘
               ▲  HTTPS + bearer token: GET /api/v1/demand, POST /api/v1/leases[/:id]
   ┌───────────┴─────────────────────┬──────────────────────────────────────┐
 browser tab                      command-line worker                 our own machines
 picker + layout, plus any        picker + layout + GGUF/MLX models   the same CLI worker,
 browser model the volunteer      it has weights for (Chandra,        with MLX-only models
 allows, loaded only while        LightOn 4B, Ovis, GLM…)             (Genizah)
 pages wait for it
```

IIIF images come straight from Figgy to the volunteer, so page images never
pass through our server.

## 2. A page's life

1. **Offer.** Everything ingested is offered to volunteers (the Library page,
   or `mix ocr.ingest <figgy-id> [--pages 0-11] [--replication 2]`), and so
   are re-runs from an item page. A re-run marks earlier readings
   `superseded`. An item whose pipeline was picked by hand skips sorting.
2. **Sort (a "route" task).** Any worker that accepts route tasks may get a
   page to sort. It runs the page picker (the 10 MB router ONNX, ~25 ms)
   on a 512 px image, then on the 1600 px image the crop script model
   (5 MB, `router/SCRIPT_MODEL.md`; its scripts and rotation win) and
   PP-DocLayoutV3 (which tells tables from tables of contents,
   `GlamScribe.TableKind`), and sends back the models' raw outputs. The
   coordinator makes every decision from them
   (`GlamScribe.RawClassification`: decode, script vote, table or TOC), so
   workers carry no decision rules. Older workers may still send a ready
   classification (scripts, material, layout, table or TOC, whether there's
   text, rotation), which is accepted as before. The coordinator applies the most-accurate
   routing table to it (`PageRouter.decide/3`, a lookup, not a model), with
   the catalog's script hints. The route names **one pipeline**: the model
   our evals say is most accurate for that kind of page. Where a fast browser
   model is about as accurate, it's the browser model.
3. **Read (an "ocr" task).** Each worker says which pipelines it hosts.
   - A command-line worker hosts the pipelines whose weights it has
     (`Models.hostable_pipelines/0`).
   - A browser hosts at most one of the models its volunteer allows, chosen
     by demand (`GET /api/v1/demand`).

   A page is only leased to a worker hosting its exact pipeline, never a
   stand-in. If nobody online hosts it, it waits, and `/contribute` shows it
   as "nobody running it". The worker runs the same model in its own runtime
   (e.g. Chandra as GGUF on llama-server). Leases expire after 15 minutes.
4. **Submit.** The worker sends back text, regions and provenance: the
   models, weights, runtime, device, timings and the route it ran.
5. **Verify.**
   - With `replication 1` (trusted collaborators), a single reading is accepted.
   - With `replication 2+`, readings are compared pairwise. If they agree
     within 5% CER the page is accepted; otherwise it's marked `disputed`.
6. **Publish.** Accepted text is written to the page, with pipeline
   `volunteer:<pipeline>`. It then appears in the reader, the exports and
   `GET /api/v1/items/:id/pages.jsonl` (schema `glam_scribe.page/1`).

**Hidden test pages ("gold").** A share of leases (`OCR_VOLUNTEER_GOLD_RATE`)
are pages whose correct text we already know. A worker can't tell them apart:
the unit looks the same (test pages are sorted by volunteers like any other
page, and are only served to workers hosting their routed pipeline), the API
answers the same way, and they never appear in the public feed. Gold pages give every volunteer an accuracy score, shown on
the leaderboard, and they're what catches bad readers: a self-registered
volunteer whose gold readings average worse than 0.5 CER over at least 3
gold pages is suspended automatically and everything they contributed is
rolled back, so their pages go back in the queue
(`GlamScribe.Volunteer.auto_flag/1`; `flag_cer`, `flag_min_gold`). In
production 10% of leases are gold (`OCR_VOLUNTEER_GOLD_RATE`), and every
deploy imports the gold pages (`bin/migrate`, `GlamScribe.Release.import_gold/0`).

Gold pages are the eval pages marked `"gold": true` in `evals/pages*.json`
(`GlamScribe.Volunteer.import_gold/0` imports exactly those). Their
transcription, every model's output, the diffs and the per-page scores are
admin-only on `/evals`: the public sees "hidden: used to check volunteers" and
the aggregates (run and category means still include them). Items that only
hold gold pages 404 everywhere (item page, downloads, IIIF, collection
exports). Scoring a submission compares at most 2× the reference length
(12 000 characters of reference at most; far longer text fails outright), and
it runs before the database transaction.

**Limits.** A worker holds at most 2 live leases (browser-only tokens; 8 for
trusted ones): a new lease releases its oldest. It is granted at most 900
leases an hour (3600 trusted), renewals included. `/api/v1` allows 600
requests a minute per IP and 240 per account; sign-ups are 10 an hour per IP.
Over a limit the API answers 429 with `Retry-After`, which both workers wait
out. Pages are picked with `FOR UPDATE SKIP LOCKED`, so concurrent leases
never share a page. Settings: `config/config.exs` and the `OCR_*` variables
in `config/runtime.exs`.

## 3. Ways to take part

| who | how | what they read |
|---|---|---|
| **Anyone with a recent Chrome/Edge** | Open `/contribute`, pick a name, press *Start reading*. The model downloads once (~730 MB) and is cached. Close the tab to stop. | English, Spanish (incl. tables), Russian and Greek print, Latin manuscripts (LightOnOCR-3 1B, our own browser build; needs ≥16 GB memory). Opt-in: Japanese woodblock and Chinese tables (LightOnOCR-3 4B, 3.3 GB, needs ≥32 GB), Hebrew print (Chandra OCR 2, 3.3 GB, needs ≥32 GB) |
| **Collaborators with a GPU or Apple Silicon** | `mix ocr.fetch_models chandra2-q4`, then `llama-server --models-preset native/llama/models.ini`, then `OCR_RUNTIME=gguf mix ocr.volunteer --server … --token …`. A `mix release` bundle would drop the Elixir requirement. | The full routed pipeline: layout plus Chandra, LightOn 4B and Ovis, at about the quality of our best local stack (cer_w 0.075) |
| **Our own machines** | The same command-line worker, with the MLX models too | Genizah, disputes, and anything no GGUF model handles |
| **Readers and experts (later)** | Correct text in the viewer | Turns readings into ground truth, and grows the gold set |

**Measured browser accuracy** (50-page eval set, q4 in Chromium):
LightOnOCR-3 1B is within ~0.01 CER of the accurate pick on English, Spanish,
Russian and Greek print, Spanish tables and Latin manuscripts (well ahead on
posters). The route tells the browser how to read each page: Russian, Spanish
and manuscripts at 1540 px, Greek region by region (layout crops), the rest at
1024 px (`PageRouter.browser/1`). For volunteers with big machines,
LightOnOCR-3 4B adds Japanese woodblock and Chinese tables (0.024 vs 0.028 for
Chandra 2; Chinese tables of contents stay on OvisOCR3, 0.023 vs the 4B's 0.052)
and Chandra OCR 2 adds Hebrew print
(0.054 vs 0.033 for the accurate pick: short of the bar, but the best a
browser does there). Typescript, handwriting, Arabic-script, Chinese text and tables of
contents, Hebrew manuscripts and Genizah pages go to command-line volunteers.
The contribute page shows the two queues apart (read in a browser / queued for
the command-line worker) with the router's reasons, and the evals matrix shows
where each category is routed today (`Evals.routes/0`).

**The routing table comes from the evals, with a review step.** The
accurate and volunteer picks per kind of page (`GlamScribe.RoutingPolicy`
cells: "Chinese table", "English print", …) are proposed from eval results:
the lowest character-weighted CER on that kind's eval pages for the accurate
pick, and a browser model for volunteers when one is within the bar (0.01).
Browser benches join the evidence with `mix ocr.evals.import_browser`
(`--all` imports the ones behind the current routes). Proposals change
nothing until approved on `/evals/routing` (or `mix ocr.routing approve`).
Approvals are database rows (`routing_approvals`: who, when, on what
evidence), in force at once on every node; the checked-in
`priv/routing/approved.json` is the read-only baseline shipped with the code,
and `mix ocr.routing export` folds approvals back into it for review in git.
Proposals on two eval pages, or within 0.01 of the runner-up, are flagged. LightOnOCR-2 1B and GLM-OCR were retired.
Details are in `browser_worker/FINDINGS.md`.

**Throughput.** One browser reads a page roughly every 15–30 s. So 100
volunteers giving 2 hours a day would read about 25,000–50,000 pages a day.
That's on the order of the whole digitized-print backlog in weeks rather than
years, with no GPU bill.

## 4. Trust, growing in phases

| phase | who can work | accepted when | protections |
|---|---|---|---|
| **0 — now (local prototype)** | anyone on the dev server | 1 reading | gold scoring, leases, hashed tokens |
| **1 — invited collaborators** | configured tokens (`OCR_VOLUNTEER_TOKENS`) | 1 reading; 10% gold | revoke a token, re-run their pages |
| **2 — open sign-up (production default)** | anyone with a name (`OCR_VOLUNTEER_REGISTRATION=closed` turns it off) | 1 reading (reading every page twice would halve what volunteers get done) | 10% gold; a bad gold score auto-suspends the volunteer and rolls back their readings, which puts the pages back in the queue; an untrusted "no text" needs a second sorter; per-IP and per-token rate limits |
| **3 — anonymous** | no account; an anonymous token issued per browser | 2-of-3 agreement, at least one from a trusted reader | gold-gated: a browser must pass N gold pages before its readings count; per-IP limits |

Workers never see whether a page was a test, so they can't read the test
pages carefully and the rest badly without being caught on the tests: at
10% gold, a volunteer has read about three gold pages after thirty pages.
Until they're caught their readings are published, and rolling back
removes them. Items that need more assurance can still ask for agreeing
readings (`replication: 2`, or `untrusted_replication: 2` for every
self-registered reading).

## 5. What the prototype has (and doesn't)

**Done and tested.**
- Lease and submit API with bearer tokens, lease expiry and replication.
- CER agreement and disputed status.
- Hidden gold pages that are indistinguishable from real work.
- Self-registration with hashed tokens.
- Everything ingested or re-run is offered to volunteers.
- A live `/contribute` page: totals, the activity feed, a leaderboard with gold
  accuracy, open items with progress and dataset links, and a one-click
  browser worker that remembers its token.
- The command-line volunteer client, and the public JSONL dataset endpoint.

- **Routing on volunteers' machines.** "route" tasks; the coordinator only
  applies the table. Pages go only to workers hosting the routed pipeline,
  and wait when nobody does. `/contribute` and `GET /api/v1/demand` show
  what's waiting per model and how many readers are online for it. Browsers
  load a model only while pages are waiting for it.
- **Model hosting.** Hugging Face. Browsers fetch the router, script and
  layout ONNX files from `tpendragon/ocr-runner-page-models` at the commit
  pinned in `native/llama/weights.json`, and the browser OCR models from their own
  repos. `mix ocr.volunteer` downloads the layout model from the same commit
  if missing, checking its SHA-256; GGUF weights come from Hugging Face too
  (`mix ocr.fetch_models`).
- **Script filter.** A lease request can also say which scripts the worker
  reads (`{"scripts": ["latin"]}`).
- Server-side cleanup of known model quirks in browser output.
- **Layout in the browser.** Browsers run PP-DocLayoutV3 (an fp16 copy of
  the ONNX the CLI uses: a 68 MB download, same accuracy, ~1.3 s a page on
  WASM) and submit regions with the text, so
  browser readings have the same segmentation as command-line ones. The
  coordinator keeps only well-formed regions.

**Next steps, in rough order.**
1. **Check the sorters.** One volunteer's classification decides who reads a
   page. A wrong or malicious one can only cost accuracy, which hidden test
   pages and replication catch, but a second classification for disagreeing or
   low-confidence pages would be cheap (25 ms).
2. **Region-level reading in the browser.** Text is still read from the whole
   page; with layout in hand, a browser could crop regions and read them
   separately (better on tables and multi-column pages).
3. **Escalation of disputes** to trusted command-line workers, automatically.
4. **Hosting.** Phoenix on Princeton infrastructure or Fly. Move to Postgres
   once it's public. Model files are served from Hugging Face.
5. **Dataset releases.** Nightly JSONL dumps per collection, with a dataset card
   (models, accuracy by category, licence), on the Hugging Face Hub or the
   Princeton data repository.
6. **Human correction**, feeding back into gold and fine-tuning data.

## 6. Decisions only you can make

- **Where it's hosted**, and whether it's public or behind Princeton login at first.
- **Rights.** Each Figgy item has a rights statement. Which collections may be
  offered, and under what licence the OCR text is published (CC0 is the norm
  for OCR of public-domain material).
- **Model hosting.** Our generated files (the layout ONNX, a Genizah GGUF)
  need a public home, e.g. a Princeton or personal Hugging Face org.
- **Volunteer privacy.** We store a chosen name and a token hash. Browser
  provenance no longer includes the user-agent string. Is crediting the name
  in public provenance acceptable?
- **Recognition.** Should volunteer names be credited in the dataset, or kept
  internal?

## Try it locally

```sh
mix phx.server                     # dev: registration open, 20% hidden test pages
MIX_BUILD_PATH=_build/adhoc mix ocr.ingest <figgy-id> --pages 0-11   # or the Library page
open http://localhost:4000/contribute      # browser volunteer: sorts and reads print

# command-line volunteer (reads what browsers can't)
llama-server --models-preset native/llama/models.ini --port 8090 &
OCR_RUNTIME=gguf MIX_BUILD_PATH=_build/adhoc mix ocr.volunteer \
  --server http://localhost:4000 --token <token from /contribute>
```
