# Complete proposal implementation plan

Prepared: 19 December 2026 (Asia/Karachi).

Implementation has started. See [current delivery notes](OPERATIONS_FOUNDATION.md) and the [requirement progress register](proposal-progress.json) for verified work and open gates. This plan's checklists remain acceptance criteria, not completion claims.

Source: `D:/Desktop/UCP/7th semester/Agent Based Modeling/Project/Proposal.pdf`, all three pages.

Repository baseline: `5713925`, branch `codex/rag-agent-workspace`. The preceding assessment found 73 passing tests. That is a baseline for existing behavior, not proof that the proposal is complete or that production matches this checkout.

## 1. Delivery agreement

Implement every capability in the proposal through phases 00-16 below. This document is a plan; its unchecked items are not implementation claims.

- Preserve the existing POS, QR ordering, payments, stock deductions, alerts and desktop application while extending them.
- Keep OpenRouter disabled through phases 00-15. Implement provider interfaces, local extraction, SQL/graph retrieval, algorithms and reproducible simulated-provider tests first.
- Configure the real OpenRouter key only in phase 16. Real generation, real embedding indexing, provider compatibility, cost, latency and answer quality remain pending until that phase passes.
- Deliver working database changes, backend behavior, screens, access checks, tests and operator instructions together in each relevant phase.
- Track implementation, staging verification and production activation separately. A screenshot, preview example or named agent does not establish operational completion.
- Do not mark a requirement complete without the acceptance evidence listed in the coverage register.
- Use additive, versioned migrations after 018. Do not rewrite previously deployed migration files. Assign new migration numbers when implementation begins, after checking the actual repository head.
- Read the relevant installed Next.js guides under `node_modules/next/dist/docs/` before writing application code, as required by `AGENTS.md`.

### Meaning of completion

For every phase, record: source commit, migration identifiers, tests/results, screenshots or recorded walkthrough where appropriate, staging deployment, enabled feature flags, operational limitations and rollback instructions. Mark production status independently. There are no silent deferrals: move an unfinished requirement explicitly to another named phase and retain its acceptance test.

## 2. Target architecture and operating boundaries

| Component | Responsibility | Deployment boundary |
|---|---|---|
| Existing Next.js/TypeScript application | POS, QR menu, operational screens, approved APIs and user access | Existing web deployment; desktop loads the same application |
| Supabase/PostgreSQL | Authoritative orders, inventory, money, staffing, floor state, approvals, evidence metadata and event outbox | Existing database with reviewed migrations and access policies |
| Private object storage | Original documents, versioned extraction artifacts, graph snapshots and simulation exports | Private buckets with authorized short-lived downloads |
| Existing Node worker, extended | Durable operational jobs, seven specialist roles, orchestration and approved action execution | Managed background process with supervision and health monitoring |
| Python semantic service | Local PDF/DOCX/CSV extraction, RDF projection, SHACL validation and bounded graph queries | Private managed service; no public arbitrary query endpoint |
| Python simulation/model jobs | Mesa scenarios, historical backtests and controlled model refresh | Separate queued process; cannot mutate live operations |
| OpenRouter adapter | Grounded explanations and embeddings after final activation | Server and worker only; no browser/desktop secrets |

Use the existing PostgreSQL outbox/lease/retry approach first. Separate job types and concurrency limits so document parsing, forecasts and simulation cannot block urgent kitchen work. Avoid adding another queue system until measured capacity requires it.

Use RDFLib plus SHACL validation as the initial graph implementation. Publish versioned, validated graph snapshots with source sequence numbers; retain the ability to rebuild them from SQL and approved document facts. A dedicated persistent graph database is a later scaling decision, not a prerequisite for demonstrating live typed graph queries. Specify supported RDFS/OWL entailment rules and test them; do not claim unrestricted OWL reasoning.

SQL remains authoritative for transactions. Graphs, embeddings, forecasts and model explanations are derived views with recorded versions and freshness. No business mutation waits for a model, graph rebuild or document embedding request. A failed derived service produces an explicit degraded status and the appropriate deterministic fallback.

### Information flow

1. A validated SQL transaction records an operational change and an outbox event together.
2. Independent consumers update operational projections, graph snapshots, alerts and agent tasks.
3. Agents obtain authorized SQL facts, bounded graph paths, policy excerpts and optional approved API observations.
4. Deterministic algorithms generate feasible candidates; the model may explain or propose within a validated contract.
5. The supervisor creates a versioned plan and identifies required human approvals.
6. An executor rechecks authorization and live preconditions before applying each approved action.
7. Events record execution results and later observed outcomes for evaluation and learning.

## 3. Phase sequence

| Phase | Main result | Required predecessors |
|---|---|---|
| 00 | Baseline, traceability and safe development environments | None |
| 01 | Reliable operational events, task/evidence contracts and metric definitions | 00 |
| 02 | Complete recipe inventory, units, waste and costing | 01 |
| 03 | Kitchen stations, preparation tasks, timings and scheduling baseline | 01, 02 |
| 04 | Staff skills, shifts, tasks and allocation baseline | 01, 03 |
| 05 | Seating, waitlists, cleaning and turnover baseline | 01, 04 |
| 06 | Remaining POS/billing gaps and operational integration | 02-05 |
| 07 | Supplier catalog, receiving and procurement workflow | 02, 06 |
| 08 | Live ontology, graph projection and validation | 01-07 |
| 09 | Private document extraction and semantic mapping review | 02, 07, 08 |
| 10 | Permission-aware SQL/graph/document retrieval and approved API adapter | 08, 09 |
| 11 | Seven operational agents and real structured collaboration | 03-10 |
| 12 | Versioned approvals and controlled execution | 06, 07, 11 |
| 13 | Measured outcomes, forecasting, model refresh and KPI dashboards | 01, 11, 12; sufficient observed history |
| 14 | Mesa digital twin and policy evaluation | 03-05, 11-13 |
| 15 | Integrated usability, security, performance and deployment readiness | 00-14 |
| 16 | OpenRouter key, real-provider evaluation and controlled production pilot | 15 |

Phases can collect history while later development proceeds. Implement in this order by default; concurrency must not bypass dependencies or acceptance gates. Calendar estimates should follow phase 00 sizing and available development capacity.

## 4. Phase work packages

### Phase 00 - Baseline and requirement control

1. Confirm the current code, database migration history, deployed web revision, worker revision and desktop version separately. Reconcile any differences before extending schemas.
2. Capture existing behavior: POS/QR confirmation, edit/void/refund, split tender, receipts, stock deduction, staff access, questions, alerts and agent retries.
3. Run existing tests, lint, type checking and production build. Record pre-existing failures without representing them as new regressions.
4. Establish a staging database/storage environment and sanitized fixture restaurant. Verify backup restoration using a disposable environment.
5. Create a representative dataset: shared ingredients, sizes/extras, multiple stations, qualified/unqualified staff, occupied/cleaning tables, suppliers and competing orders.
6. Adopt the coverage register at the end of this document. Give every requirement an owner, phase, implementation status and evidence link.
7. Create feature switches for operational modules, semantic ingestion, graph reads, individual agents, execution and model use. AI and new automatic execution start disabled.
8. Record deployment decisions and expected workload: actual simultaneous devices, peak orders, documents and retention needs. Size performance tests from these observations.

**Gate:** reproducible baseline, recoverable staging environment, complete requirement register and no production changes required to start development. The OpenRouter key is absent from test configuration.

### Phase 01 - Operational events, evidence and measurement foundation

1. Establish a restaurant identifier on new records and trusted server context. Backfill existing installation references where needed. Full multi-tenant SaaS is outside this proposal, but new queries must not accept arbitrary restaurant identifiers as authority.
2. Add append-only operational events with event ID, entity/version, restaurant, event type, occurred/recorded times, actor, correlation/causation IDs and deduplication key.
3. Extend the existing transactional outbox with explicit job types, retry limits, leases, dead-letter handling, replay checkpoints and worker heartbeats. Order events are committed atomically with their business changes.
4. Define initial tables/contracts for operational tasks, task events, source references, predictions, decisions and later outcomes. Store only the personal data needed for operations.
5. Define legal state transitions for preparation, staff tasks, seating, cleaning and procurement; reject invalid or repeated transitions on the server.
6. Record evidence source type, record/document version, observation time, authorization scope and expiry. Distinguish evidence quality from a model's self-reported confidence.
7. Define the KPIs in section 7 now, so subsequent features emit the necessary timestamps and denominators.
8. Add indexes, retention policies, bounded list queries and operational health views. Preserve durable business/audit records while allowing policy-based cleanup of transient artifacts.

**Gate:** duplicate/reordered events do not duplicate side effects; replay rebuilds a sample projection; an interrupted worker resumes; unauthorized events/tasks are inaccessible; time-based metrics can be reproduced from fixtures.

### Phase 02 - Recipes, units, stock, waste and costing

1. Extend the existing ingredients and recipe snapshots rather than replacing the confirmation deduction path.
2. Add versioned recipes for base products, sizes/variants and modifier additions/removals. Define whether each modifier replaces or changes a quantity, and block ambiguous recipe configurations from claiming a complete yield estimate.
3. Introduce canonical units and validated conversions within compatible dimensions, including purchase-pack conversions. Convert grams/kilograms and milliliters/liters explicitly. Require an ingredient-specific reviewed factor for count-to-weight or density conversions.
4. Store quantities and monetary amounts using appropriate decimal/integer conventions. Validate positive recipe quantities, precision, yields and conversion factors on the server and in SQL.
5. Keep confirmed-order consumption idempotent and transactionally checked. Decide and document whether any pre-confirmation reservation is needed. If added, expire/release reservations and ensure confirmation consumes or releases them exactly once; never subtract both a reservation and the existing confirmation deduction.
6. Handle edits, substitutions, cancellations, returns and kitchen progress consistently. Before preparation, release unused allocation; after food has been prepared, record consumption/waste instead of automatically returning food ingredients to stock. Refunds alone must not recreate consumed ingredients.
7. Add structured waste/spoilage reasons, quantities, units, actor and links to batches/orders/tasks where relevant. Maintain an auditable stock ledger and physical-count reconciliation.
8. Add ingredient purchase-cost history, recipe yield/loss assumptions and calculated recipe cost. Show unknown or stale cost rather than inventing a margin.
9. Extend the Ingredients screens for stock receipts/adjustments, recipe versions, sizes/extras, waste, low-stock rules and cost coverage.
10. Calculate both independent per-dish yields and feasible mixed baskets. Label independent counts clearly because the same ingredient cannot simultaneously supply every displayed maximum.

**Gate:** competing pizza/burger orders sharing an ingredient cannot oversell; 1 kg and 1,000 g produce equivalent validated requirements; invalid dimension conversion fails; confirmed edits apply the correct delta; prepared cancellation records waste; mixed-basket feasibility never double counts stock; history reconciles opening stock plus movements to the closing balance.

### Phase 03 - Kitchen operations and scheduling baseline

The first increment adds the Kitchen board for administrators and staff. Migration 021 routes confirmed order lines to stations, enforces preparation slots, records preparation and handover timestamps, and alerts the order owner when all dishes are ready. Managers and administrators run preparation for the full queue. Other staff see their own tickets and can record handover. Preview the workflow at `/preview?view=kitchen`. Existing open, inventory-confirmed orders enter the queue at migration time. Prepared ingredients remain consumed after a void. A separate prepared-food waste report and the remaining steps below still need implementation or verification.

Migrations 022, 023 and 025 add priority, same-order prerequisites, prep step snapshots, ordered completion and daily station hours. The operations worker refreshes ready ranges and sends a single delay alert per overdue ticket. Estimates use recent station timings or a clearly labelled estimate configured by an administrator. The board suppresses estimates outside station hours. Restart the operations worker after installing the migrations.

1. Add kitchen stations, equipment/capacity, opening/availability schedules and per-recipe preparation steps/dependencies.
2. Materialize preparation tasks from confirmed recipe snapshots with explicit queued, assigned, started, ready, served and cancelled events. Track partial completion and remake reasons.
3. Build a kitchen display with station queues, priorities, elapsed times, task dependencies and large Start/Ready controls. Preserve printable preparation tickets.
4. Record expected and actual step durations, cook assignment, batch identifiers and interruptions. Do not use order age as a measured preparation duration.
5. Implement a deterministic scheduler using ready dependencies, station/cook capacity, queue age and policy priority. Add only explicitly compatible batching, including allergy/handling constraints where configured.
6. Produce baseline ETAs with uncertainty and data coverage, and revised ETAs after material changes. Keep order acceptance, kitchen readiness and service completion as separate timestamps.
7. Emit ready/delay/service notifications and reconcile after reconnect. Delivery and takeaway use their own handover events.

**Gate:** two tasks cannot occupy one exclusive station slot; a dependent step cannot start early; cancellation frees future capacity; missing duration history is shown; ETA changes have a reason and recorded forecast time; POS confirmation remains responsive while scheduling runs asynchronously.

### Phase 04 - Staff skills, tasks and allocation

Migration 024 adds the first staff workflow at `/admin/tasks` and `/staff/tasks`. Administrators create tasks, set station qualifications and workload limits, and assign or reassign work. The allocator checks active shifts and ranks eligible staff by outstanding estimated effort. Staff see their own work and can accept, start and complete it. Reassignment of work in progress requires a future handover workflow.

Migration 026 lets staff start and end breaks from My tasks. Staff on break are excluded from assignment and cannot begin new tasks. The operations worker alerts administrators when an assigned person goes off shift or a task waits or runs beyond its configured threshold. Repeated checks reuse the same alert for the task version and reason.

1. Add skill/qualification records, station/section eligibility, availability, shift breaks and configurable task limits.
2. Implement operational tasks with priority, eligible role, duration estimate, assignment, acceptance, start/completion times and escalation rules.
3. Build staff-facing My tasks, Kitchen tasks and Alerts views with a small set of clear actions. Administrators see workload, coverage and assignment history.
4. Implement an initial allocator using skill eligibility, current shifts, existing tasks, station needs and section coverage.
5. Model fatigue only from declared work/break/task-duration rules; label it as a workload proxy. Make fairness rules explicit and compare work effort as well as raw task counts.
6. Allow manual reassignment with an explanation, preserve the original proposal and prevent reassignment of safety-critical/in-progress work without a valid handover.
7. Generate coverage alerts, overdue-task reminders and acknowledgements without alert storms. Staff read permissions cover only their authorized tasks and necessary operational context.

**Gate:** off-shift or unqualified staff are never automatically assigned; simultaneous claims create one owner; a shift ending triggers coverage review; manual overrides are audited; response and completion timings are measurable.

### Phase 05 - Seating, waitlists, cleaning and turnover

Migration 027 adds the Floor service workspace for managers and staff. The waitlist uses numbered parties, and seating suggestions account for capacity, holds, section preference and on-shift coverage. Payment, departure and cleaning are recorded separately. Completing a cleaning task makes the table available, and release estimates appear after five completed same-table visits. Combined tables and moves with an open check remain open.

1. Add parties, party size, waitlist entries, seating sessions, section ownership and table-event history. Minimize guest identity collection.
2. Define the floor lifecycle: available, held/reserved, seated, awaiting service, billing, vacated, needs cleaning, cleaning and available. Preserve compatible current table statuses through migration/adapters.
3. Connect seating to orders, service, payment and departure events. A paid order alone must not mark a still-occupied table available.
4. Generate cleaning tasks after departure, assign eligible staff and require completion before table reuse according to policy.
5. Implement deterministic seating suggestions based on capacity, section coverage, holds, fairness and table-combination policy.
6. Estimate table release from measured sessions with explicit uncertainty and insufficient-history behavior. Show queue position and estimates without promising an exact time.
7. Add floor/waitlist/cleaning screens and notifications. Handle cancellations, no-shows, table moves and manually confirmed release.

**Gate:** two parties cannot occupy the same table; oversized parties are not assigned to inadequate capacity; a table awaiting cleaning is excluded; payment/departure/cleaning are distinguishable; staff can complete the workflow after reconnect.

### Phase 06 - Complete POS, billing and order integration

Migration 028 supports equal shares and item quantities, including quantities of the same item assigned to different guests. PostgreSQL stores the bill snapshot and allocates the original totals in cents. Each share can be paid separately and has a printable receipt. Stock-aware substitutions, preferences and hosted checkout testing remain open.

1. Preserve and regression-check dine-in, takeaway, delivery, QR self-ordering, menu/status display, taxes, service charges, discounts, payment records and receipts.
2. Add true split bills by selected items, quantities, customer share and equal division. Retain existing split tender by payment method.
3. Define deterministic rounding, proportional discounts/taxes/service charges, shared items, partial settlement and remaining balances. Prevent the same item quantity from appearing in multiple payable allocations.
4. Version the financial bill snapshot; protect against simultaneous checkout, stale prices and duplicate settlement requests. Define how corrections/refunds affect already issued receipts.
5. Connect order screens to kitchen preparation, staff service tasks and floor sessions without conflating their states.
6. Add stock- and policy-feasible alternative suggestions; require staff confirmation and preserve allergy/dietary restrictions. Never silently substitute an ingredient.
7. Show administrators human-readable reasons for unavailable items, delays and exception requests.
8. Add minimal, validated customer/order preferences where operators choose to collect them: explicit consent where applicable, source/last-confirmed time, correction/deletion controls and staff confirmation for dietary/allergen constraints. Do not infer sensitive preferences from names or present an upsell as allergy-safe without validated ingredient information.

**Gate:** split subtotals and allocated taxes/discounts sum exactly to the original bill; retries do not double-charge recorded payments or stock; simultaneous checkout rejects stale allocation; every original sales workflow still works. Integrated external card capture is a separate provider integration unless explicitly selected; recorded payment handling satisfies the proposal's payment baseline.

### Phase 07 - Suppliers and procurement

1. Add suppliers, ingredient-to-supplier catalogs, supplier item codes, pack sizes, price/currency, minimum quantities, order multiples, lead times, availability and effective dates.
2. Add per-ingredient reorder policies, safety stock, target coverage and preferred/fallback suppliers. Make missing lead times visible.
3. Add purchase drafts, approvals, approved purchase records, expected deliveries, partial receiving, discrepancies and cancellations.
4. Receive stock with authoritative unit/pack conversion, ledger entries and cost updates. Prevent duplicate receipt processing. Add batch/expiry data where relevant to waste and availability.
5. Produce initial reorder drafts from current stock, confirmed commitments, open inbound orders and baseline demand. Do not count received/inbound quantities twice.
6. Build Suppliers, Purchases, Receive stock and Reorder suggestions screens with clear approval states and printable/exportable drafts.
7. Keep purchases human-authorized. Any external supplier submission needs a separately configured approved connector and an idempotent delivery protocol; do not treat creation of a draft as a sent order.

**Gate:** lead times/minimum packs affect the draft correctly; partial delivery leaves the correct balance; duplicate receiving cannot increase stock twice; a supplier price change invalidates an obsolete approval; unapproved purchases cannot be submitted.

### Phase 08 - Live ontology, graph projection and SHACL

1. Extend the existing RDF/OWL vocabulary and mapping for every operational entity in the proposal plus recipe versions, preparation tasks, seating sessions, supplier offers, evidence and approved plans.
2. Mint stable restaurant-scoped entity identifiers and version mappings. Express Order -> OrderLine -> MenuItem -> Recipe -> Ingredient paths and staff qualification/station/supplier relationships explicitly.
3. Build event-driven graph projection from SQL plus separately approved document-derived facts. Tag every materialized relation with source/version/time and publication sequence.
4. Validate candidate graph snapshots with SHACL and deterministic business checks before publishing. Quarantine invalid records with useful reasons; never overwrite valid SQL to make a graph pass.
5. Implement bounded named query operations: required ingredients, ingredient-sharing products, suppliers for shortages, qualified staff for stations, affected orders and policies applying to a proposed action.
6. Support replay, restart recovery, archived/deleted source invalidation, reconciliation against SQL and full rebuild. Define graph lag thresholds for each decision type.
7. Add an administrator data-quality view that explains missing recipe links, inconsistent units, rejected graph facts and sync health using plain language.

**Gate:** a changed recipe appears in a newer validated graph version; deletion/archive removes active retrieval; an invalid relationship is rejected with a SHACL report; queries are authorized and bounded; stale graph evidence cannot authorize a stock-sensitive action; restart/replay yields the same valid graph.

### Phase 09 - Documents, extraction and semantic review

1. Add private uploads for PDF, DOCX and CSV alongside existing text/Markdown. Store the original, digest, uploader, source type, version, access scope and lifecycle state.
2. Validate real file content and size limits. Disable macros, external document references and parser network access; bound decompression, pages, cells, CPU, memory and parse time. Add malware screening appropriate to accepted uploads.
3. Extract PDF text/tables, DOCX paragraphs/tables and CSV rows locally. Handle scanned PDFs through a local bounded OCR job or an explicit Needs OCR state; never report an unreadable document as successfully indexed.
4. Preserve page/section/table/row anchors, extraction method, timestamps and source versions. Chunk by structure with bounded overlap rather than arbitrary whole-file prompts.
5. Extract candidate recipe lines, supplier offers and policy facts. Normalize terminology and compatible units, match entities through reviewed aliases, and identify unresolved/duplicate candidates.
6. Create an approve/edit/reject mapping screen. Ambiguous ingredient, supplier, unit, price or recipe mappings require review before becoming authoritative facts or active graph relationships.
7. Separate raw text extraction, approved structured facts, lexical indexing and embedding indexing. All local stages must work without OpenRouter; embeddings remain Pending provider until phase 16.
8. Version documents, handle replacements/archives and invalidate current retrieval. Preserve approved historical citation snapshots only according to access and retention rules.

Use local table/CSV templates, dictionaries, reviewed aliases and deterministic unit rules for initial structured extraction. Optional model-assisted extraction can be added after phase 16 activation, but no model is required to complete the reviewable local ingestion pipeline.

**Gate:** each required file format produces correctly anchored text/facts; two differently named aliases map to the intended ingredient only after the required review; an ambiguous conversion cannot alter stock/recipes; hostile text stays data; failed extraction cannot be silently marked ready; an unauthorized user cannot obtain original files, chunks or mapping candidates.

### Phase 10 - Hybrid retrieval, questions and approved external data

1. Expand Ask a question to use a typed query plan over allowed live SQL summaries, named graph queries, authorized policy/recipe/supplier passages and optional approved API facts.
2. Authorize each source before retrieval and again before returning it. Define which operational roles can access which source classes; default the general question interface to administrators and expose staff-safe subsets deliberately.
3. Implement lexical retrieval now and the vector adapter behind a provider interface. Use synthetic fixture vectors only for integration tests; do not present them as real semantic search.
4. Implement hybrid ranking, entity/time filters, deduplication and a bounded optional reranking step. Distinguish policy statements from evidence of current stock or staff state.
5. Cite SQL record snapshots, graph paths/versions and document anchors. Surface source age, missing information and conflicts. Abstain or ask a clarifying question when required evidence is absent.
6. Persist authorized question/answer history, retrieval traces, model/retriever versions, feedback and redacted errors. Prevent other users from reading private histories without permission.
7. Add an external-data connector registry: approved purpose/origin/path, secret reference, response schema, timeout, cache/freshness and source attribution. Block arbitrary user/model URLs, private-network targets and uncontrolled redirects.
8. Test a connector end to end against a controlled contract fixture. For live operation, activate a specifically approved supplier/operational API if available; otherwise label external data Not configured and retain its deployment dependency in the coverage register. Do not invent a live feed.
9. Expand the simple question screen with suggested questions, answer status, expandable sources and a visible Last checked time. Never display hidden reasoning or implementation jargon as required navigation.

**Gate:** SQL-only, graph-only, policy-only and combined questions select appropriate evidence; private/archived sources do not leak through citations, caches or history; unsupported answers abstain; a failed model still yields an honest source lookup; approved connector schema/freshness checks run before facts enter reasoning.

### Phase 11 - Seven agents and structured collaboration

1. Keep the current deterministic rules and migrate the seven review roles behind explicit specialist interfaces. An LLM reply alone is not a scheduler, forecaster or allocator.
2. Define an A2A envelope with message/task/parent IDs, restaurant, sender/recipient, objective, evidence links/versions, constraints, confidence kind/value, status, timestamps, deadline and correlation ID.
3. Support request_facts, facts_available, propose, reject_infeasible, revise, escalate, approve_request and complete messages. Record them durably with bounded rounds, task budgets, cancellation and deduplication.
4. Trigger the appropriate agents on order/stock/recipe/task/shift/table/supplier changes. Allow the supervisor to request another specialist pass when evidence or feasibility changes.
5. Implement the seven work packages below using the operational data and baseline algorithms already delivered. OpenRouter explanations remain simulated or disabled until phase 16.
6. Represent each suggestion as typed proposed actions, hard preconditions, expected benefit, evidence and unresolved assumptions. Validate actual feasibility outside the model.
7. Reconcile conflicts with explicit policy priorities and objective weights: safety/access first, then feasibility, then approved service/inventory/workload/margin tradeoffs. Preserve minority findings and explain why a proposal was rejected.
8. Show a simple plan summary, affected orders/team, required approvals and expandable evidence/collaboration history. Do not imply an action executed merely because an agent proposed it.

| Agent | Implementation work | Required acceptance example |
|---|---|---|
| Order coordination | Menu/service policy, actual wait and kitchen load, stock-feasible alternatives, priority/approval-ready proposals | Peak burger order with insufficient buns produces an exception and feasible alternatives without unauthorized rejection |
| Kitchen scheduling | Dependencies, qualified capacity, compatible batches, order age, revised sequence and ETA | Station disruption triggers a feasible revised sequence and ETA, including a staff-coverage request |
| Inventory/procurement | Recipe graph, current stock/inbound/commitments, baseline demand, lead times, order multiples, purchase drafts | Shared-ingredient shortage yields a correctly sized supplier-aware draft and impact on affected dishes |
| Staff allocation | Skills, active shifts/breaks, task load, sections/stations, fairness/fatigue proxies | Coverage request finds an eligible worker or explicitly escalates no feasible allocation |
| Table turnover/seating | Party size, section coverage, seating/service/bill/departure/cleaning, release estimates | Waitlisted party receives a feasible table suggestion only after capacity and cleaning checks |
| Sales/menu optimization | Historical time-of-day demand, current recipe cost/margin, availability, validated opt-in preferences | Suggestion has a known margin basis, respects stock/dietary constraints and creates a proposal rather than changing prices |
| Supervisor | Goal/constraint registry, structured delegation, evidence requests, conflict reconciliation, plan and escalation | Bun shortage + busy station + staff gap produces one coherent plan with reasons, approvals and unresolved uncertainties |

**Gate:** all seven roles can participate in a scenario with durable messages; a specialist can reject an infeasible action and obtain revision; missing facts prevent false certainty; stale input causes re-evaluation; maximum rounds/deadlines stop loops. Rule-only operation is explicitly labeled, not presented as live Gemini output.

### Phase 12 - Approvals, execution and action governance

1. Introduce versioned plans, plan actions, approval requests/decisions, executor attempts and action/outcome links. Keep the existing acknowledgement/dismissal workflow distinct from authorization to act.
2. Require human authorization for purchases, price changes, refunds and order rejection, as specified in the proposal. Check actor role, active status, policy and action scope at approval and execution.
3. Bind each approval to a specific action, amount/limit, source versions, constraints and expiry. Changed supplier prices, stock, capacity or plan content invalidate the affected approval.
4. Build explicit deterministic executors for supported actions: assign/reassign tasks, revise kitchen schedule, dispatch cleaning, confirm seating and approved business actions. Reuse guarded transaction paths instead of bypassing existing validations.
5. Recheck live SQL preconditions under appropriate locks. Use action idempotency keys, unique constraints and status transitions. A model cannot execute SQL, select arbitrary tools or supply authority.
6. For multi-action plans, declare dependency order and failure behavior. Apply independent safe steps only when policy permits; roll back local transactions where possible and record explicit compensating actions for completed business effects. Do not erase audit history.
7. Reconcile uncertain external submission results before retrying. Distinguish draft created, internally approved, externally submitted and confirmed receipt.
8. Present Approve, Reject, Request change and Why? actions in plain language. Display proposed, approved, executing, completed, failed, expired and cancelled states separately.
9. For price/promotion executors, validate effective dates, affected products, discount/price limits, margin evidence and receipt/price-snapshot behavior. For refunds/rejection, re-use existing financial/order authority checks and explicitly resolve preparation, stock and customer-notification consequences.

**Gate:** no required-human-approval action executes without a valid approval; stale/expired/replayed approval fails; duplicate executor delivery has one effect; partial plan failure is visible and recoverable; pause/kill switches stop new actions; every completed action links to actor, evidence and audit records.

### Phase 13 - Outcomes, learning and KPI reporting

1. Link each prediction/recommendation/approval to its observed outcome and override reason. Schedule outcome collection instead of assuming success at execution time.
2. Build demand and service-time datasets from measured events. Account for stockouts suppressing observed sales, closures, cancellations, waste and missing data; record training cutoffs.
3. Start with transparent baselines: recent comparable-period demand, seasonal naive demand and station/menu duration summaries. Compare additional statistical/ML models against those baselines before promotion.
4. Evaluate time-separated holdouts/backtests. Avoid future data in features; report sample sizes, coverage, uncertainty and performance for cold-start items.
5. Refresh models on a scheduled or drift-triggered job with dataset/model versions, backtest artifacts, champion/challenger comparison and an explicit rollback path. A refresh is not an automatic permission to change operational policy.
6. Improve stockout/purchase forecasts, preparation/release ETAs and workload estimates only when the data supports them. Preserve deterministic fallback for insufficient history or model failure.
7. Capture administrator feedback and overrides without treating every override as ground truth. Review systematic reasons before changing objective weights or policy.
8. Build dashboards for all metrics in section 7, with baseline/pilot comparisons, filters, denominator definitions and missing-data indicators.

**Gate:** forecasts are reproducible by dataset/model version; backtests include an honest baseline; a weak candidate is not promoted; completed/failed actions both receive outcome status; learning changes affect later proposals only through governed model/policy versions. If real history is insufficient, this phase stays Partially validated even when pipeline tests pass.

Each specialist needs an explicit adaptation target rather than a generic Feedback button:

| Agent | Observed feedback | Governed update |
|---|---|---|
| Order | actual acceptance/wait, exception resolution, alternative acceptance | priority/alternative policy evaluation and revised wait estimates |
| Kitchen | actual step/batch duration, station delay and remakes | duration models, batching eligibility and schedule-policy evaluation |
| Inventory | observed demand, blocked demand, shortage/waste, actual supplier lead time | demand/lead-time estimates and reviewed reorder parameters |
| Staff | task acceptance/completion, workload spread, coverage and override reasons | task-effort estimates and reviewed allocation weights; qualifications remain explicitly verified |
| Tables | actual occupied/cleaning/idle durations, wait and seat acceptance | release-time estimates and reviewed seating/cleaning policy |
| Sales | observed conversion/sales, realized cost/margin, preference corrections | demand/menu proposal ranking; price changes still require approval |
| Supervisor | plan outcomes, failures, overrides and cross-domain KPI changes | reviewed objective weights, conflict rules and escalation thresholds |

Pipelines and simulations may be implemented against explicitly labeled fixtures while real history accumulates. Their empirical-validation items remain open; insufficient history must not be hidden by synthetic backtest success or prevent unrelated implementation work from proceeding.

### Phase 14 - Mesa digital twin and policy testing

1. Implement a separate restaurant simulation with customer/order, station/cook, staff, inventory/supplier and table/cleaning entities. These simulation entities are distinct from the seven operational decision agents.
2. Model order arrivals, preparation dependencies/capacity, ingredient consumption, shifts/breaks, party seating, cleaning, lead times and replenishment.
3. Calibrate measured distributions from historical data where available. Label assumed/synthetic values and document their sensitivity; do not present assumed simulations as observed business improvement.
4. Let the same bounded scheduling/allocation/policy contracts evaluate simulated snapshots through an isolated adapter. Simulation workers have no live write credentials.
5. Create scenarios for peak burger demand/bun shortage, absent cook, late delivery, station outage, cleaning backlog and a demand surge.
6. Run baseline and candidate policies with paired seeds and repeated trials. Report distributions, service/stock/waste/fairness tradeoffs and uncertainty rather than one favorable run.
7. Save scenario version, inputs, model versions, policy, seeds, results and limitations. Add a simple Test a plan view with Baseline / Proposed comparison and exportable academic results.
8. Require documented simulation and staging evidence before moving materially changed policies into a pilot. Real-world pilot results remain necessary.

**Gate:** runs reproduce with the same inputs/seeds; inventory and capacity conservation hold; simulation never alters live data; the proposal's peak-service scenario completes with measurable comparisons; conclusions clearly separate assumptions from measured calibration.

### Phase 15 - Integration, usability, performance, security and deployment readiness

1. Walk through complete admin, POS, kitchen, staff, floor and desktop flows with ordinary-language labels and consistent navigation. Add empty/loading/error/offline/retry states, keyboard/focus support and touch-friendly controls.
2. Group navigation by work: Restaurant, Kitchen & floor, Stock & purchases, Team, Help desk and Reports. Keep complex technical traces behind optional details; do not force users to understand RAG or RDF.
3. Run the acceptance scenarios in section 8 on a staging deployment with the OpenRouter key absent. Verify all deterministic operations, local extraction, graphs, approvals and simulation.
4. Review new routes/RPCs/storage/graph endpoints for role and source authorization, CSRF/origin protections, input/file/URL limits, rate limits, secret isolation and audit coverage. Verify unauthorized and cross-user requests fail at server/database boundaries.
5. Validate secure transport and established encryption/storage controls using supported platform configurations. Do not invent custom cryptography. Confirm secrets are absent from client/desktop bundles, logs and repository history introduced by this work.
6. Measure database plans, lock contention, query counts, page rendering and worker lag under the phase 00 workload. Add targeted indexes, pagination, authorization-safe caches and incremental projections based on evidence.
7. Set provisional staging objectives: p95 ordinary reads <=500 ms and confirmation/settlement <=1 s at measured peak load, plus a documented service-ready update target. Measure server/cold-start/network components separately; revise objectives explicitly if hosting constraints require it. Never promise zero delay or include model latency in POS transaction time.
8. Exercise worker shutdown/restart, service outage, duplicate events, dead jobs, graph lag, storage failures and queue backlog. Verify derived-service failure cannot block checkout or make stock inconsistent.
9. Automate lint/typecheck/tests/build and applicable Python/SQL/graph/simulation checks. Run migration upgrades against real staging PostgreSQL as well as disposable PGlite, since their runtime capabilities differ.
10. Prepare ordered deployment: backups and additive schema first, matching web/worker/semantic versions next, backfills and health checks, then incremental feature enablement. Use compatible migrations and forward repairs where data changes make rollback unsafe.
11. Document web, worker and Python service hosting; private service authentication; storage buckets; environment configuration; monitoring; restore; retention; and feature shutdown. Vercel web deployment alone does not start long-running workers.
12. Check desktop navigation, sign-in/update banner and new screens against the hosted app. Only issue a desktop binary update if native-shell changes are required; preserve the existing release/update workflow.
13. Freeze the pre-activation coverage register. Mark real embeddings/generation and actual business-impact measurements Pending phase 16 rather than passing them on mocks.

**Gate:** critical regressions pass; migrations and rollback/recovery procedures are exercised; ordinary workflows pass without a key; performance results and exceptions are documented; each process has a health signal and owner; no unresolved authorization or stock/money-integrity defect remains.

### Phase 16 - OpenRouter activation and controlled production pilot

1. Ask the operator to set `OPENROUTER_API_KEY` and `RMS_OPENROUTER_ENABLED=true` privately only now: local `.env.local`, the web host's server environment and the separate worker host. Add these settings to any approved ingestion process that actually makes embedding calls. Never put secrets in Git, a `NEXT_PUBLIC_` variable, browser configuration or a desktop binary.
2. Recheck currently available low-cost Gemini generation and embedding models, supported structured outputs, dimensions, provider privacy/routing and current prices against official metadata. Benchmark candidate models on the acceptance dataset before choosing. The adapter currently hardcodes `google/gemini-3.1-flash-lite`, `google/gemini-embedding-001` and 768 dimensions; treat those as existing configuration to verify, not a permanent guarantee.
3. Make model choice/version server-configurable with validated defaults and a controlled allowlist. Record the effective model/provider on every run. Changing an embedding model/dimension requires a separate versioned index/re-embedding process; do not mix incompatible vectors.
4. Configure time/token/request/concurrency limits, daily spend limits, indexing allowance and authorized cache keys. Preserve privacy restrictions; if compliant routing is unavailable, degrade explicitly rather than silently weakening the configured policy.
5. Run `npm run agents:verify` with synthetic facts, then exercise real structured generation, embedding indexing and hybrid retrieval on the staging dataset. These calls are the first required real-provider validation and can incur provider charges.
6. Index approved documents using real embeddings and record coverage/errors. Evaluate the RAG question set for citation correctness, source authorization, answerability/abstention, conflicting information, freshness, injection resistance, cost and latency.
7. Run all seven agents on the real provider with typed handoffs, approvals, provider timeout/429/5xx, invalid JSON and key/budget exhaustion tests. Verify the rule fallback and that live business transactions remain independent.
8. Deploy verified versions and configuration to production, start/verify every managed process, and enable in read-only/shadow mode first. Keep model-proposed sensitive actions behind required human approval.
9. Conduct a small, documented pilot with baseline/control or matched time periods; account for staffing, order volume and other confounders. Agree duration from the actual traffic/sample requirement rather than declaring success after one demo.
10. Review all proposal KPIs, user feedback, failure rates and costs. Promote policies incrementally only after the pilot meets recorded criteria; otherwise retain/revert the baseline.
11. Publish the final coverage register, deployment inventory, screenshots, test evidence, known limitations and academic evaluation results. Any unavailable external API or insufficient-history evaluation remains an explicit open item, not an assumed completion.

**Gate:** real generation/embeddings, seven-agent collaboration, grounded questions, approvals/execution, outcomes, simulation evidence and deployment health are verified. A complete proposal claim additionally requires the remaining real-data/pilot and external-integration dependencies to be closed with evidence.

## 5. Planned database and API surface

Names below are design candidates, not instructions to create duplicate tables. Reuse/extend current ingredients, orders, shifts, alerts, `agent_jobs`, `agent_runs`, knowledge documents/chunks and review records after schema inspection.

| Domain | Candidate additions/extensions | API and screens |
|---|---|---|
| Common | operational_events, outbox job types, evidence_versions, source_permissions | health/status, audit and source access |
| Inventory | recipe_versions/lines, variant/modifier recipes, unit_conversions, waste_events, ingredient_costs, stock ledger extensions | Ingredients, Recipes, Waste, Stock history |
| Kitchen | kitchen_stations, preparation_steps/dependencies, kitchen_tasks, task_events, duration estimates | Kitchen display, station setup, task transitions |
| People | employee_skills, staff_availability/breaks, operational_tasks, assignments | My tasks, coverage, reassignment |
| Floor | parties, waitlist_entries, seating_sessions, table_events, cleaning tasks | Floor, Waitlist, Clean table |
| Billing/customer context | bill_groups, line/share allocations, financial snapshots, settlement idempotency, reviewed preference records | Split bill, partial settlement, receipts, preference correction |
| Procurement | suppliers, supplier_offers, reorder_policies, purchase_drafts/orders/lines, receipts | Suppliers, Purchases, Receive stock |
| Semantics | projection checkpoints, graph versions/validation reports, entity_aliases, mapping_candidates | Data checks and mapping review |
| Documents | file/version metadata, extraction jobs/artifacts, anchored chunks, approved facts, embedding versions | Saved documents, Review extracted data |
| Retrieval | query/retrieval traces, source snapshots, connector registry/observations | Ask a question, expandable evidence |
| Agents/actions | agent_tasks/messages, action_plans/actions, approvals, execution_attempts | Review desk, approvals and plan status |
| Learning | predictions/outcomes, model/dataset versions, backtests, metric aggregates | Forecasts and performance reports |
| Simulation | simulation_scenarios/runs/results, policy_versions | Test a plan, compare results |

All mutation APIs need typed validation, role/resource checks, bounded input, expected entity/version checks, appropriate rate limits and audit context. Money/stock/task-state invariants also belong in guarded transactional SQL, not only in UI validation.

## 6. Configuration and data prerequisites

| Requirement | When required | Handling |
|---|---|---|
| Existing Supabase URL/anon/server credentials and authentication configuration | 00 onward | Verify existing configuration; server-role credentials stay server-only |
| Staging database, private buckets, backup/restore access | 00, 09 | Separate staging data and scoped storage policies |
| Managed Node worker and private Python runtime | 01, 08 onward | Supervision, restart policy, service authentication, logs and health checks |
| Units, recipes, sizes/extras, actual counts and cost records | 02 onward | Administrator setup/import with review and reconciliation |
| Stations, durations, staff qualifications and shifts | 03-04 | Initial operator configuration, then measured actual events |
| Sections, tables, cleaning policy and waitlist policy | 05 | Admin setup with clear defaults and override rules |
| Supplier offers, lead times, pack sizes and purchase authority | 07 | Reviewed records; mark missing terms as unknown |
| Approved recipes, SOPs, policies and supplier files | 09 | Private upload, source permissions and mapping review |
| Approved external API contract and credentials, if live feed is used | 10/16 | Implement adapter without credentials; activate a chosen feed only when configured |
| Historical order/task/table/waste outcomes | 13-16 | Start collecting in 01; do not replace real evaluation with synthetic history |
| OpenRouter key and provider allowance | 16 only | Operator enters secrets outside chat and Git; verify server and worker independently |

No OpenRouter key is needed for phases 00-15. Other existing database/hosting credentials and operator data are still needed for staging integration; deferring the model key does not create those resources automatically.

## 7. Metric definitions and evidence collection

| Proposal metric | Required events/data | Definition and reporting rule |
|---|---|---|
| Order acceptance latency | QR submission/order request and confirmation/rejection | Report confirmed and rejected separately; define POS start as the confirm request, not first cart edit |
| Mean/P90 preparation time | kitchen start and ready events | Define task and order aggregates; order ready follows all required tasks; show sample size and missing timings |
| Stockout rate | shortage/rejected demand, item availability and demand attempts | Count defined shortage-affected demand divided by eligible demand; distinguish blocked confirmations from stockout exposure time |
| Ingredient waste | reasoned waste quantities, units and contemporaneous costs | Aggregate comparable units per ingredient and cost; show waste share only with a defined consumption denominator |
| Task response time | task offered/assigned and accepted/started | Report acknowledgement delay separately from work duration; retain reassignment history |
| Table turnover | seating, departure, cleaning start/end, next seating | Report occupied, cleaning and idle intervals; do not infer departure from payment |
| Forecast error | timestamped forecast horizon and later actuals | Use time-separated MAE/WAPE where denominators permit, plus bias and interval coverage; handle zero-demand periods explicitly |
| Accepted recommendations | shown proposal, approval, execution | Show reviewed/approved/executed rates separately; an acknowledgement is not an executed recommendation |
| Override rate | proposal, human change/rejection and reason | Define eligible reviewed proposals; separate safety rejection, changed facts and preference overrides |

Also monitor service errors, queue lag, dead jobs, graph/index freshness, source-access failures, agent abstention, token spend and model latency. These operational measurements support safe rollout but do not replace the proposal's outcome metrics.

## 8. Mandatory integrated acceptance scenarios

1. **Peak burger scenario from the proposal:** incoming order -> recipe graph identifies bun constraint -> kitchen revises a feasible schedule -> staff agent checks coverage -> supervisor cites SQL/graph/SOP evidence -> administrator approves -> allowed actions execute once -> outcome is recorded.
2. **Shared ingredient competition:** pizza and another dish request the same chicken simultaneously; committed use, recipe versions and mixed yields remain consistent.
3. **Sizes, extras and units:** large pizza plus extra chicken uses its correct recipe; kg/g and pack conversions reconcile; uncertain conversions require review.
4. **Prepared cancellation/refund:** pre-start cancellation releases allocation; prepared food becomes consumption/waste; refund does not silently recreate raw stock.
5. **Kitchen interruption:** station outage and an absent cook cause a feasible revised plan or an explicit inability to meet the target, with no invented ETA.
6. **Floor lifecycle:** waitlisted party -> eligible table -> seating/service -> payment/departure -> cleaning task -> release; capacity and task permissions are enforced.
7. **Supplier workflow:** low stock -> forecast/lead-time-aware draft -> human approval -> approved order -> partial delivery -> receipt/cost update; duplicate receipt has one effect.
8. **Item/person split bill:** shared dish and discount/tax allocations settle in separate payments with exact totals; concurrent requests cannot over-settle.
9. **Document semantics:** PDF recipe, DOCX SOP and CSV supplier prices are extracted with anchors; aliases/units are reviewed; conflicting versions are handled and archived sources leave current retrieval.
10. **Grounded question:** administrator asks how many mixed dishes can be made and what to purchase; answer cites current authorized stock, recipe paths, supplier facts and policy; unknown facts are explicit.
11. **Agent disagreement:** sales proposes a promotion that inventory/kitchen reject; supervisor requests revision and generates an approvable alternative or escalation.
12. **Approval change:** stock/price/plan version changes after approval; executor refuses obsolete authority and asks for renewed review.
13. **Outage/retry:** no key, provider outage, graph lag, parser crash, restarted worker and duplicate event all preserve POS operation and financial/stock integrity.
14. **Authorization/untrusted input:** direct URL/API access cannot bypass role/source checks; uploaded prompt instructions cannot issue actions, expose private sources or change policy.
15. **Adaptation/simulation:** saved historical predictions are evaluated, a weaker model is rejected, a policy is compared in repeated Mesa runs and a pilot report distinguishes simulated from actual results.
16. **Usability/desktop:** a nontechnical operator can confirm an order, start/finish a task, receive stock, read an alert, ask a question and approve/reject a plan without technical vocabulary.

## 9. Proposal coverage register

Initial delivery-verification status of every row: **Planned**. Existing features should be reused and verified, not rebuilt merely because their verification row starts here. Add implementation/test/production evidence as work proceeds. A compound row is complete only when each named element is covered; split it into smaller tracked tasks during implementation when needed.

| ID | Proposal requirement | Delivery phases | Minimum completion evidence |
|---|---|---|---|
| P01 | POS; dine-in, takeaway and delivery | 00, 06, 15 | Regression walkthrough and guarded order tests |
| P02 | QR self-ordering; digital menu; status | 00, 06, 15 | Guest-to-staff confirmation scenario |
| P03 | Tax; service charges; discounts; payments; receipts | 00, 06 | Reconciled financial tests and receipts |
| P04 | Split billing | 06 | Item/person/equal split plus partial/mixed tender |
| P05 | Kitchen display; preparation tickets; live queues | 03 | Live station display and printed ticket |
| P06 | Table occupancy; seating; waitlist | 05 | Concurrent seating/waitlist scenario |
| P07 | Cleaning workflow; service notifications | 03-05 | Dispatched/completed tasks and authorized notifications |
| P08 | Recipe ingredients; stock movements | 02 | Shared-ingredient ledger reconciliation |
| P09 | Reorder policies; waste logging | 02, 07 | Waste reasons and reorder parameter tests |
| P10 | Supplier catalog; purchasing recommendations | 07, 11 | Supplier-aware purchase draft |
| P11 | Availability control | 02, 06, 11 | Confirmation shortage guard and clear catalog state |
| P12 | Employee roles; shifts; tasks | 01, 04 | Eligibility and task lifecycle tests |
| P13 | Workload; performance metrics | 04, 13 | Coverage, response and effort dashboard |
| P14 | Sales reporting; menu performance | 06, 11, 13 | Time-window demand/cost/margin report |
| P15 | Permissions; alerts; audit trails | All phases, 15 | Negative access tests and action audit trace |
| K01 | SQL, uploads and trusted APIs | 09, 10, 16 | Each configured source proven; unavailable live API remains open |
| K02 | Shared restaurant/order/menu/ingredient/recipe/station/staff/table/supplier/policy entities | 08 | Versioned vocabulary and working mappings |
| K03 | Typed relationships and linked live graph | 08 | Authorized named graph queries after live changes |
| K04 | RDF/OWL semantics | 08 | Documented, tested entailment scope |
| K05 | SHACL/business validation | 02-08 | Invalid snapshot quarantine and transaction guards |
| K06 | PDF/DOCX/CSV upload and extraction | 09 | All formats plus unreadable/scanned-file behavior |
| K07 | Extracted structured facts and chunks | 09 | Source-anchored artifacts and approved fact records |
| K08 | Entity resolution; terminology/unit alignment | 02, 09 | Alias/quantity mapping and ambiguity tests |
| K09 | Provenance; citations; timestamps | 01, 08-10 | SQL, graph and document evidence examples |
| K10 | Confidence; uncertain mapping human review | 09, 11, 13 | Recorded confidence basis and review decision |
| K11 | SQL + graph + vector grounded RAG | 10, 16 | Real embedding query with all source types |
| K12 | Approved API reasoning inputs | 10, 16 | Contract, authorization, freshness and selected live feed evidence |
| A01 | Smart Order Coordination | 03, 06, 11 | Policy/load/wait/stock-aware priority and alternative |
| A02 | Kitchen Scheduling | 03, 04, 11, 13 | Feasible station/sequence/batch/ETA proposal |
| A03 | Predictive Inventory & Procurement | 02, 07, 11, 13 | Evaluated shortage forecast and supplier-aware draft |
| A04 | Dynamic Staff Allocation | 04, 11, 13 | Skill/shift/fairness/workload allocation and override |
| A05 | Table Turnover & Seating | 05, 11, 13 | Measured release forecast, dispatch and seating |
| A06 | Sales & Menu Optimization | 02, 06, 11, 13 | Margin/demand/availability/preferences-based safe proposal |
| A07 | Supervisor/orchestrator | 11, 12 | Delegated, reconciled, approved coordinated plan |
| A08 | Typed A2A task/sender/objective/evidence/confidence/constraints/status | 01, 11 | Validated durable envelope across all seven roles |
| A09 | Fact requests; proposals; infeasibility rejection; escalation | 11 | Bounded multi-round disagreement scenario |
| A10 | Each agent learns from outcomes | 01, 13 | Agent-relevant outcome links and governed policy/model updates |
| A11 | Peak burger example, capture through outcome | 11-16 | Integrated scenario 1 with real evidence |
| G01 | No direct LLM business writes | 10-12, 15 | Restricted adapter and executor authorization tests |
| G02 | Human approvals for purchases/prices/refunds/rejection | 06, 07, 12 | Version-bound negative/positive execution tests |
| G03 | Source-level controls; freshness | 01, 08-10, 15 | Archived/private/stale-source failure tests |
| G04 | Audit; idempotency; retries; fallback | 01, 12, 15, 16 | Retry/outage/duplicate-action evidence |
| L01 | Predictions; decisions; approvals; outcomes | 01, 12, 13 | Complete trace from forecast to measurement |
| L02 | Demand and service-time refresh | 13 | Temporal backtest, versioned refresh and rollback |
| L03 | Restaurant digital twin; Mesa | 14 | Reproducible isolated scenarios and comparisons |
| L04 | Test policies before rollout | 14, 16 | Simulation, staging and pilot promotion record |
| T01 | Next.js/TypeScript; Supabase/PostgreSQL | 00, 15 | Compatible build and staging migration evidence |
| T02 | Object storage; pgvector | 09, 10, 16 | Private original upload and real embedding retrieval |
| T03 | Graph query service | 08, 15 | Private health, rebuild and named query tests |
| T04 | Event-driven worker; queue; A2A contracts | 01, 11, 15 | Managed processes, replay and durable messages |
| E01 | Acceptance latency | 01, 13, 16 | Defined/observed metric with baseline |
| E02 | Mean/P90 preparation | 03, 13, 16 | Timestamp-based distribution |
| E03 | Stockout rate; ingredient waste | 02, 13, 16 | Defined numerator/denominator and cost/quantity data |
| E04 | Task response; table turnover | 04, 05, 13, 16 | Actual event-based metrics |
| E05 | Forecast error | 13, 16 | Time-separated baseline comparison |
| E06 | Accepted recommendations; override rate | 12, 13, 16 | Review/approval/execution distinctions and reasons |
| E07 | Baselines and controlled pilots | 13, 14, 16 | Confounders, sample limits and actual outcome report |

## 10. Final sign-off checklist

- [ ] Every coverage row has an implementation commit, a meaningful verification and an explicit production/configuration status.
- [ ] Every proposed database migration is applied and verified in order on staging before production.
- [ ] Admin, staff, waiter/floor, kitchen, guest and desktop workflows pass with their intended permissions.
- [ ] Stock, money, task capacity and seating invariants hold under retries and concurrent requests.
- [ ] All seven agents produce operationally feasible, evidence-backed proposals and can request/reject/revise/escalate through durable messages.
- [ ] Sensitive actions require current, version-bound human approval and execute idempotently.
- [ ] PDF/DOCX/CSV ingestion, mapping review, source controls and all required retrieval paths are demonstrated.
- [ ] Live graph projection, documented reasoning and SHACL validation run outside design files.
- [ ] Real OpenRouter generation/embeddings and rule fallback pass after final key setup.
- [ ] Forecast/model updates, measured outcomes and Mesa scenarios are reproducible and separated from synthetic demo claims.
- [ ] All proposal KPIs and controlled-pilot results have documented evidence, sample limits and unresolved dependencies.
- [ ] Hosting, environment configuration, health monitoring, backup/restore, pause controls and operator instructions are handed over.

## 11. Technical references verified while planning

These describe platform capabilities; they do not verify this application's implementation. Recheck supported versions and provider prices when implementing/activating.

- [Supabase vector columns](https://supabase.com/docs/guides/ai/vector-columns): PostgreSQL/pgvector storage and embedding dimensions.
- [RDFLib documentation](https://rdflib.readthedocs.io/en/stable/): RDF graphs and SPARQL query support.
- [W3C SHACL](https://www.w3.org/TR/shacl/): validation of data graphs against shapes.
- [Mesa documentation](https://mesa.readthedocs.io/stable/): Python agent-based modeling and data collection.
- [OpenRouter models](https://openrouter.ai/docs/guides/overview/models): model selection and supported capabilities.
- [OpenRouter structured outputs](https://openrouter.ai/docs/guides/features/structured-outputs): provider/model-dependent JSON schema responses.
- [OpenRouter provider selection](https://openrouter.ai/docs/guides/routing/provider-selection): configured routing and data-handling restrictions.
