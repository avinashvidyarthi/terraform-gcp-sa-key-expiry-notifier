# Specification: GCP Service Account Key Expiry Notifier (v3 - Node.js)

## 1. Overview
A Terraform-managed GCP module that deploys a scheduled **Cloud Run Job** running a **Node.js** scanner. It traverses target GCP projects and folders (recursively) to detect `USER_MANAGED` Service Account (SA) keys approaching expiration and posts alerts to one or more **pluggable notification channels** (Discord in v3; Slack, Email, PagerDuty as future channel classes), dispatched **concurrently**.

**All deployment configuration lives in a single YAML file** consumed by the module. There are no `.tfvars` files and no module input variables beyond the path to that YAML.

## 2. Goals & Non-Goals

### Goals (v3)
- Single-file configuration: one YAML document drives resource names (Cloud Run Job, service accounts, secrets), region, image source, scan scope, notification checkpoints, channels, schedule, and job sizing. Terraform exposes only `config_path`.
- **One-command deployment:** a single `terraform apply` enables the required GCP APIs, optionally creates the Artifact Registry repository, builds and pushes the scanner image with local Docker during apply (or consumes an image pushed by an external pipeline such as GitHub Actions via a pinned `image_uri`), and deploys secrets, service accounts, IAM, the Cloud Run Job, and the Cloud Scheduler trigger.
- Traverse explicit `project_ids` and/or recursively walk `folder_ids` to discover `ACTIVE` projects.
- Inspect `USER_MANAGED` service account keys using least-privilege IAM permissions.
- **Multi-day notification checkpoints:** fire an alert when a key's `daysRemaining` exactly matches any configured checkpoint (e.g. `10`, `5`, `2` days), producing escalating alerts as a key approaches expiry without repeating the same alert on every run.
- Checkpoints may include `0` (expiry day) and negative values (overdue reminders, e.g. `-3`).
- **Concurrent multi-channel notifications:** any subset of implemented channels (v3 ships `discord`) can be enabled at once; findings fan out to all enabled channels in parallel. Adding a channel requires only a new notifier class plus a new YAML channel block, with no scanner changes.
- Support two webhook storage modes configured in the same YAML, applied **per channel**:
  - `secret_manager`: Optionally create Secret Manager secrets (or reference existing ones) and mount each via `value_source.secret_key_ref`.
  - `env`: Inject each channel's webhook URL directly as a plain Cloud Run Job environment variable (`${CHANNEL}_WEBHOOK_URL`, e.g. `DISCORD_WEBHOOK_URL`).
- Pluggable notifier interface in Node.js (`BaseNotifier` + registry) so future channels (Slack, Email, PagerDuty) can be added without refactoring the scanner.

### Non-Goals (Explicitly Excluded in v3)
- Alert deduplication or state storage (no GCS bucket / Firestore). Checkpoint matching is purely stateless (see §6).
- Unused key detection (no Recommender or Monitoring API queries).
- Flagging legacy non-expiring keys (`validBeforeTime` unbounded / `9999-12-31`).
- Automatic key disabling/deletion.
- Label-based multi-channel routing (all enabled channels receive the same findings).
- Secret Manager / Certificate Manager / API Key expiry checks.
- Multiple YAML files / per-environment config overlays (one file per deployment root; manage environments as separate module instances, each with its own YAML).

## 3. Configuration Model
- Consumers instantiate the module once and set `config_path` to their YAML file (default `config.yaml` relative to the module root / consumer working directory).
- Terraform decodes the file once (`yamldecode(file(var.config_path))`) into typed `locals` with defaults merged; every resource reads only from these locals.
- Contract enforcement (storage-mode values, non-empty scan scope, per-channel webhook/secret presence, channel-name pattern, integer checkpoints) is implemented as `check` blocks / resource `precondition`s on the decoded locals, because variable validation does not apply to file-derived configuration.

## 4. Webhook Storage Modes (per channel)
| Mode (`notifications.storage`) | Secret Manager Resource Created? | IAM `secretAccessor` Bound? | Runtime Env Injection | Trade-off |
| :--- | :--- | :--- | :--- | :--- |
| `secret_manager` | Controlled by `notifications.create_secrets` (`true` creates a secret + version per enabled channel; `false` uses the channel's `existing_secret`) | Yes (on each effective channel secret) | `value_source.secret_key_ref` | Recommended; avoids plaintext webhook URLs in Job specs/state |
| `env` | No | No | Plain `env` entry per channel (`${CHANNEL}_WEBHOOK_URL`) | Simpler/faster setup; webhook URLs appear in Terraform state/plan/env |

## 5. Multi-Channel Notification Flow
1. Terraform passes `ENABLED_CHANNELS` (CSV) and per-channel webhook env vars / secret refs to the Cloud Run Job, all derived from the YAML channel blocks.
2. On startup the scanner validates that every enabled channel has a notifier implementation **and** its resolved webhook configuration; it exits `1` otherwise.
3. If findings exist, the entrypoint resolves a notifier instance per enabled channel from the registry and dispatches `send(findings, metadata)` to all of them **concurrently** (`Promise.allSettled`).
4. Per-channel dispatch outcomes are logged and reported in the structured summary; the job exits non-zero only when **every** enabled channel fails.

## 6. Stateless Checkpoint Semantics & Limitations
- `daysRemaining` is computed with `Math.floor((expiresAtMs - nowMs) / 86_400_000)`, so a once-daily schedule decrements it by exactly 1 per run and each checkpoint is hit exactly once.
- The Scanner schedule cadence must therefore be **at least daily**; with a sparser cadence, checkpoints can be skipped (mitigate by adding adjacent checkpoints, e.g. `[10, 9, 5, 4, 2, 1]`, or by relying on Cloud Run Job retries).
- Because no state is stored, already-expired keys are only reported when `0` or negative checkpoints are configured (e.g. `notifications.days = [10, 5, 2, 0, -7]` sends an expiry-day alert and a one-week-overdue reminder).

## 7. Repository Layout
```text
terraform-gcp-sa-key-expiry-notifier/
├── specs/
│   ├── 01-architecture.md
│   ├── 02-terraform-module-spec.md
│   └── 03-scanner-spec.md
├── config.yaml                  # example single-file configuration
├── main.tf                      # Cloud Run Job and Cloud Scheduler trigger
├── apis.tf                      # GCP API enablement
├── build.tf                     # Artifact Registry repository + Cloud Build image build
├── iam.tf                       # service accounts and IAM bindings
├── secrets.tf                   # per-channel Secret Manager secrets
├── locals.tf                    # YAML decoding, defaults, derived names, contract checks
├── variables.tf                 # only config_path
├── outputs.tf
├── versions.tf
└── scanner/
    ├── Dockerfile
    ├── package.json
    ├── src/
    │   ├── index.js
    │   ├── scanner.js
    │   └── notifiers/
    │       ├── base.js
    │       ├── discord.js
    │       └── registry.js
```
Resource naming follows the YAML `name` field with derived suffixes (Cloud Run Job `name`, runtime SA `${name}-run`, scheduler SA `${name}-sched`, per-channel secret `${name}-${channel}-webhook`), each individually overridable via `resource_names` overrides.
Future channels are added as sibling files under `src/notifiers/` (e.g. `slack.js`) plus a registry entry and a YAML channel block; no other scanner file changes.
