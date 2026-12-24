# Operations foundation: first delivery

This is the first increment of phases 00 and 01 in [the implementation plan](PROPOSAL_IMPLEMENTATION_PLAN.md). It does not complete the remaining agent, graph, scheduling or inventory extensions. The [progress register](proposal-progress.json) tracks all 57 proposal requirements.

## Delivered

- Migration 019 creates one trusted restaurant context for this existing single-restaurant installation. It does not turn the application into a multi-tenant service.
- Changes to orders/items, payments, QR requests, ingredient counts, stock transactions, tables, shifts and foundation tasks create append-only operational events and projection jobs in the original transaction.
- Payloads contain whitelisted operational fields. Customer details, QR capability tokens, notes, credentials and payment references are not copied.
- Events have source versions, observation/recording times, deduplication keys and correlation references. Stock movements preserve their known actor; events without a verified acting user keep actor_id null. Observation time is not a historical preparation/service time.
- A separate operations worker maintains derived snapshots with leases, five-attempt limits, retry delay and heartbeats. Replay and out-of-order completion cannot regress a newer entity snapshot.
- Foundation task transitions and evidence source/version/freshness metadata are present. Domain-specific task screens, permissions, skills, capacity and executors arrive in later phases.
- Administrators get **System status** in the sidebar, with recent observations, queue health, worker check-ins, history pause/resume and bounded replay.
- Upcoming feature flags cannot be enabled while their `ready` value is false. Model use and automatic execution are not activated.
- OpenRouter additionally requires server-only `RMS_OPENROUTER_ENABLED=true`. It defaults off even if a key is already present. Do not enable it until phase 16.

The ordinary rule-review worker remains separate and continues to use migrations 014-018. The new operations worker does not call models or perform financial/stock mutations.

## Setup order

1. Back up and restore-test a staging copy through the normal database process. This delivery's tests use disposable PGlite; they do not establish that managed Supabase backup/restore has been tested.
2. Verify migrations 001-018 on the target, then apply `supabase/migrations/019_operations_foundation.sql` in staging. It is transactional and additive. Do not edit already applied migration files.
3. Deploy matching web code. The application handles a missing migration with a setup message at `/admin/operations` rather than inventing status data.
4. On a managed Node.js 24 process/container, configure the existing `NEXT_PUBLIC_SUPABASE_URL` and server-only `SUPABASE_SERVICE_ROLE_KEY`. Keep the OpenRouter enable flag absent or false.
5. Run `npm run operations:once` for a one-job smoke check, then supervise `npm run operations:worker` continuously. Vercel deployment of the web app does not start this process. Run it separately from `npm run agents:worker`.
6. Use `npm run operations:status` for a read-only configuration/schema/queue check. Its JSON distinguishes `migration_019_required` from configuration/connectivity failure; npm can normalize nonzero exit codes. No secrets or raw request bodies are printed.
7. Sign in as an administrator and open **System status**. Perform an ordinary test order, table change and stock adjustment in staging; verify events, processing and unchanged transaction semantics.
8. Run regression, concurrency and recovery checks on real staging PostgreSQL before production activation. Apply the same verified deployment ordering to production only through the planned release process.

## Local review

`npm run dev` serves the app. `/preview?view=operations` displays clearly labeled synthetic records, and all preview buttons avoid live mutations. `/admin/operations` uses authenticated, actual database status.

This increment was visually checked in the browser. The Next.js update requires explicitly allowing the loopback development origin; `allowedDevOrigins` includes only `127.0.0.1` and `localhost`. No nonlocal development origin was added.

## Recovery and semantics

- Capturing events starts at migration installation. Existing records are not presented as newly observed historical activity, and projections initially cover changed entities only. Later graph backfills must read authoritative SQL and label baseline snapshots.
- Pause history before emergency investigation if needed. It stops new observations, not sales, stock writes or processing of already saved jobs. Changes made while paused are not reconstructed automatically. Pause/resume is audited.
- Replay resets up to the chosen bounded number of completed/dead projection jobs after a sequence number. It does not replay business transactions. The UI starts with the earliest 100 eligible saved changes; operators can use the guarded RPC with an explicit `p_after` cursor for later ranges.
- Sequence values order observations but are not a contiguous worker checkpoint: transactions can leave sequence gaps, and workers can finish out of order. Each entity projection is guarded by its own source version.
- A job is complete only when its snapshot and completion state commit together. Expired or replaced lease holders cannot finish it. Worker crashes can be recovered after the 60-second lease; failed attempts stop after five.
- System status shows at most 50 recent events and five recent workers. These are not lifetime event totals. Counts apply to the current queue state.
- An old/stopped heartbeat is not proof that all services are healthy. It describes this operations consumer only, not the existing review worker or future graph/model services.
- Use a forward repair or disable capture/stop the worker rather than deleting event history or undoing already completed business transactions. Restore from a verified backup only through the normal recovery process.
- New feature readiness is migration-controlled; no public endpoint can turn an unfinished feature on. The present event consumer is deterministic and supports only `event_projection` jobs.

## Checks and remaining gates

- Baseline: 73 tests and type checking passed. Repository-wide lint had 77 errors and 26 warnings in pre-existing files; the current scope has not suppressed those rules.
- A security audit identified vulnerable Next.js/transitive dependencies. Next.js and matching ESLint config were updated from 16.4.4 to 16.5.3; compatible transitive fixes were applied. `npm audit` reports zero vulnerabilities at this delivery.
- Run `npm test`, `npm run typecheck`, `npm run build`, `npm run proposal:status`, and targeted lint on changed code. A full lint run still reports the baseline defects.
- Verification for this increment: 92 tests, type checking, production build and changed-file lint pass. The local API returns 401 without a session, the admin URL redirects to sign-in, and the clearly labeled development preview is accessible. The requirement checker finds all 17 phases and 57 IDs.
- New tests exercise real SQL migrations and worker consumption in a disposable database, including forbidden browser access, atomic rollback, safe payloads, replay, stale leases, retry limits, task timestamps and explicit provider opt-in.
- A disposable database archive is restored into a separate PGlite instance and checked for stock, event/job/projection preservation and access restrictions. This is a local recovery test, not a managed Supabase restore verification.
- Migration 019 was applied to the RMS project on 19 December 2026. The SQL dashboard confirmed nine tables with row security and nine enabled capture triggers. The configured app credentials can access the foundation and the local worker registered a heartbeat. OpenRouter use was off.
- Migrations 020–027 were applied together in one transaction through the RMS SQL editor. The schema check confirmed waste, kitchen stations, forecasts, preparation steps, staff limits, station hours, breaks and floor sessions. Migration 028 was applied separately and its guest bill plan table was verified. The project's CLI migration history was absent during preflight. Keep these versions in the deployment record when reconciling CLI history. The matching web revision and hosted worker still require rollout.
- Migrations 029–036 were also applied and verified in the SQL editor. They cover purchasing, validated graph snapshots, private document review, approved reference search, specialist handoffs, task approvals, outcomes and graph citations. The OpenRouter smoke test used synthetic facts and returned seven roles with citations. A staging and production pilot remains open.

### Run the simulation locally

Install the pinned dependencies from `simulation/requirements.txt`, then run `python -m simulation.restaurant --scenario peak-burgers --trials 10 --seed 80`. The JSON includes assumptions, paired seeds and per-trial results. Run `python -m unittest simulation.test_restaurant` to check reproducibility and inventory conservation. The admin comparison uses the six synthetic examples generated by `python -m simulation.export_examples`.

Use `python -m simulation.restaurant --help` to set service duration, arrival rate, staffing, stock, delivery, outage and cleaning time. Export a custom run with `python -m simulation.restaurant --scenario late-delivery --cooks 4 --delivery-time 90 --trials 10 --seed 82 > custom-run.json`. Open the JSON in **System status → Test a plan** to compare the paired results locally in the browser.

### Hosted workers

Migration 037 adds short-lived dispatch tickets and advisory pilot records. After deploying the web route `/api/internal/worker`, apply `supabase/hosted/schedule_workers.sql` to the RMS project. Supabase Cron checks for work every 30 seconds. Operations refresh at least once a minute. The agent worker runs when a pilot or eligible review is waiting. It reuses the existing durable order review queue and respects the existing review settings. Keep the standalone processes off when using the managed schedule.

Verify the schedule in Supabase Cron and call `rms_worker_health()` from the SQL editor to check dispatch completion and the role names, citations and embedding status of recent pilots. The report excludes order identifiers, evidence excerpts and dispatch tickets. A synthetic pilot can be requested by inserting a row with `kind='synthetic'` into `rms_review_pilots` from the trusted SQL console. Live shadow samples use `kind='shadow'` with an active order ID and expire after 15 minutes. Their results stay in the pilot table and cannot trigger an operational action. Use `cron.alter_job` with `active := false` on `rms-production-workers` to stop new dispatches.

Once the synthetic pilot succeeds, `supabase/hosted/shadow_pilot.sql` opens a seven-day window. It selects up to five newly created eligible orders, at most one per hour. The window closes automatically. A review that can no longer match its active-order snapshot is recorded separately. No restaurant impact can be measured until enough real results are available.

On 22 December 2026, the hosted worker and enrollment jobs were active. The synthetic run completed with all seven roles, seven citations and verified embeddings. The advisory window ends 29 December 2026 at 12:06:30 UTC. A native PostgreSQL CI job now checks concurrent stock, checkout and seating transactions and restores a disposable database archive. Managed staging and recovery of a managed backup remain open. See `proposal-progress.json` for the current implementation gates and any verification still needed.

## OpenRouter activation changes

In phase 16, set both `OPENROUTER_API_KEY` and `RMS_OPENROUTER_ENABLED=true` privately on the web and review-worker hosts. Recheck provider/model capabilities, pricing, privacy routing and embedding dimensions, then use `npm run agents:verify` on synthetic facts before enabling AI reviews. Existing UI library controls still apply. Do not treat this enable flag as approval for automatic business actions.
