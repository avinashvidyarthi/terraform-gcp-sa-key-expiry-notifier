# Specification: Node.js Scanner & Pluggable Notifiers

## 1. Runtime & Dependencies
- **Runtime:** Node.js LTS (`node:22-slim` or current active LTS)
- **Module System:** ES Modules (`"type": "module"` in `package.json`)
- **Dependencies (`package.json`):**
  - `@google-cloud/resource-manager` (folders & projects discovery)
  - `googleapis` (IAM REST/discovery client for listing service accounts and `projects.serviceAccounts.keys.list`, since idiomatic Node IAM client coverage for SA key inspection has gaps)

## 2. Environment Variables
Terraform derives all of the following from the single YAML configuration file; the scanner itself only ever reads environment variables and never touches YAML or Terraform state.

| Variable | Format | Default | Required |
| :--- | :--- | :--- | :--- |
| `TARGET_FOLDER_IDS` | CSV of numeric IDs | `""` | No* |
| `TARGET_PROJECT_IDS` | CSV of project IDs | `""` | No* |
| `EXCLUDE_PROJECT_IDS` | CSV of project IDs | `""` | No |
| `NOTIFICATION_DAYS` | CSV of integers; `0` and negatives allowed | `"10,5,2"` | No |
| `ENABLED_CHANNELS` | CSV of channel keys | `"discord"` | No |
| `ALWAYS_REPORT_CHANNELS` | CSV of channel keys (subset of enabled) | `""` | No |
| `MAX_CONCURRENCY` | Integer | `8` | No |
| `WEBHOOK_STORAGE_MODE` | `secret_manager` \| `env` | `"secret_manager"` | No |
| `${CHANNEL}_WEBHOOK_URL` (e.g. `DISCORD_WEBHOOK_URL`, future `SLACK_WEBHOOK_URL`) | HTTPS URL | — | Yes (one per enabled channel) |

*\*At least one of `TARGET_FOLDER_IDS` or `TARGET_PROJECT_IDS` must be non-empty.*

Channel env-var names are derived by uppercasing the channel key and replacing `-` with `_` (matching the Terraform derivation), then appending `_WEBHOOK_URL`.

## 3. Data Models & Contracts (`src/notifiers/base.js`)
- `ExpiringKey` shape/JSDoc typedef:
  - `projectId` (`string`)
  - `serviceAccountEmail` (`string`)
  - `keyId` (`string` — last segment of `key.name`)
  - `expiresAt` (`Date` — UTC)
  - `daysRemaining` (`number` — negative if expired)
- `BaseNotifier` class:
  - `name` (`string`) — channel key reported in dispatch results.
  - `async send(findings, metadata)` — throws if unimplemented. `metadata` includes `notificationDays` checkpoints and `webhookStorageMode`.

## 4. Traversal & Evaluation (`src/scanner.js`)
1. **Folder Traversal:**
   - Recursively walk `TARGET_FOLDER_IDS` using `FoldersClient` / `ProjectsClient` from `@google-cloud/resource-manager`, collecting `ACTIVE` project IDs.
2. **Project Set Construction:**
   - Merge with `TARGET_PROJECT_IDS`, deduplicate with `Set`, remove `EXCLUDE_PROJECT_IDS`.
3. **Bounded Parallel Scanning:**
   - Use a worker-pool / semaphore of size `MAX_CONCURRENCY` across projects.
   - For each project, list Service Accounts and query `USER_MANAGED` keys via `googleapis` (`iam.projects.serviceAccounts.keys.list`).
   - Parse `validBeforeTime`; ignore missing or year `>= 9999` values.
   - Compute `daysRemaining = Math.floor((expiresAtMs - nowMs) / 86_400_000)`.
   - **Checkpoint matching:** keep an entry only when `notificationDays` contains a value equal to its `daysRemaining`. Sort findings ascending by `daysRemaining` (most urgent / overdue first).
4. **Fault Tolerance:**
   - Catch per-folder and per-project `403` / `404` errors; log structured warning, increment `errors`, and continue.

## 5. Concurrent Multi-Channel Dispatch (`src/notifiers/registry.js`, `src/index.js`)
- The registry maps channel keys to notifier classes (`discord` in v2) and exposes `createNotifiers(enabledChannels)`:
  - Throws/logs a validation error for any enabled channel without an implementation or without a resolved `${CHANNEL}_WEBHOOK_URL` env var; the entrypoint exits `1` before scanning.
- Dispatch contract in `src/index.js`:
  - Every dispatched notifier receives the same `findings` and a shared `metadata` object (scan scope lists, checkpoint days, storage mode, counts), so channels can render execution reports.
  - Dispatch rules: all channels send when `findings.length > 0`; channels listed in `ALWAYS_REPORT_CHANNELS` also send when findings are empty, delivering an execution report; remaining channels are recorded as `skipped`.
  - All dispatched notifiers run **concurrently** via `Promise.allSettled`.
  - Each outcome is recorded per channel (`{ channel, status: ok|failed|skipped, error? }`) in the summary line; failures of a subset of channels never block the others.
  - Exit `0` when there were no findings and no report-only dispatches failed, or when every dispatch fulfilled. Exit non-zero only when **all** dispatched notifiers rejected.

## 6. Discord Notifier (`src/notifiers/discord.js`)
- Uses global `fetch` (Node LTS) to `POST` JSON embeds to `DISCORD_WEBHOOK_URL`.
- Every dispatch opens with a summary embed describing the execution report: projects scanned (count and list), folders traversed, excluded projects, configured checkpoints, keys at checkpoints (or an explicit "no keys near expiration" statement), and scan error count. Blue when findings exist, green for clean runs.
- When findings exist, it follows with one embed per finding, grouped and ordered by checkpoint (e.g. all `10`-day keys, then `5`-day, then `2`-day, then `0`/overdue).
- Color tiers for finding embeds: expired (`daysRemaining <= 0`, red), within the smallest positive checkpoint (orange), otherwise yellow.
- Chunks embeds to stay within Discord webhook limits and retries `429` / `5xx` with exponential backoff.
- Never logs `DISCORD_WEBHOOK_URL` in errors or stdout.

## 7. Entrypoint & Exit Behavior (`src/index.js`)
- Validates config (`NOTIFICATION_DAYS` parse to integers; channel env resolution) and enabled notifiers on startup (exits `1` on invalid config).
- Runs scan and dispatches concurrently to `registry.createNotifiers(enabledChannels)` if `findings.length > 0`.
- Emits one structured JSON summary line to stdout: `projectsScanned`, `scannedProjects`, `expiringKeys`, `notificationDays`, `errors`, `webhookStorageMode`, `alwaysReportChannels`, and `notifierResults` (per-channel ok/failed/skipped status).
- Exits `0` on completion (non-zero if all enabled notifiers fail).
