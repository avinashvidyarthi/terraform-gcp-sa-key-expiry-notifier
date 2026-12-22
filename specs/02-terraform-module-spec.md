# Specification: Terraform Module Interface & Single-YAML Contract

## 1. Requirements
- **Terraform:** `>= 1.5.0`
- **Provider:** `hashicorp/google` (`>= 5.0`)
- **Operator prerequisites:** `gcloud` CLI authenticated to the host project; additionally a running local Docker daemon when `build.mode == "local"` (the module shells out to `docker build`/`docker push`). Pipelines such as GitHub Actions instead build and push the image and feed the module a pinned `image_uri` (`build.mode: prebuilt`).
- **Module inputs:** exactly one variable, `config_path` (`string`, default `"config.yaml"`), pointing at the single configuration YAML.
- **Deployment UX:** a single `terraform apply` provisions APIs, Artifact Registry repository (optional), builds and pushes the scanner image via local Docker or Cloud Build (selectable), secrets, service accounts, IAM, the Cloud Run Job, and the Cloud Scheduler trigger. No manual `docker push` step exists in any mode.
- **Required GCP APIs** (enabled by the module when `manage_apis` is on, which is the default):
  - `run.googleapis.com`, `cloudscheduler.googleapis.com`, `cloudresourcemanager.googleapis.com`, `iam.googleapis.com`
  - `secretmanager.googleapis.com` (when `notifications.storage == "secret_manager"`)
  - `artifactregistry.googleapis.com` (when `build.mode == "local"` and no pinned `image_uri` is present)

## 2. Channel Model
Channels are identified by lowercase keys (`discord`, future `slack`, `pagerduty`, ...) constrained to `^[a-z][a-z0-9-]*$`. Terraform derives per-channel identifiers from these keys:
- Secret ID: `${local.name}-${channel}-webhook`
- Runtime env var: `${upper(replace(channel, "-", "_"))}_WEBHOOK_URL` (e.g. `discord` → `DISCORD_WEBHOOK_URL`, future `pagerduty-routing` → `PAGERDUTY_ROUTING_WEBHOOK_URL`)

Channel blocks are map entries under `notifications.channels`, so enabling an additional channel never requires structural changes to the module.

## 3. Single Configuration File (`config.yaml`)

```yaml
name: sa-key-expiry-notifier
host_project_id: my-platform-host-proj
region: asia-south1

build:
  mode: local              # local (docker build+push during apply) | prebuilt (use image_uri)
  image_tag: latest        # latest rebuilds+pushes on every apply; other tags build once
  force_rebuild: false     # true rebuilds even when the tag already exists
  deployer_principals:     # identities running terraform apply; receive AR writer access
    - "serviceAccount:<deployer>@<host-project>.iam.gserviceaccount.com"
  artifact_registry:
    create: true               # create the repository; false references repository_id
    repository_id: sa-key-notifier-images
    location: asia-south1      # defaults to the top-level region
# image_uri: <required only when build.mode is prebuilt>

scan:
  folder_ids: ["111222333444"]
  project_ids: ["standalone-proj-1"]
  exclude_project_ids: ["sandbox-temp"]

notifications:
  days: [10, 5, 2]             # checkpoints; 0/negative entries = expiry-day / overdue reminders
  storage: secret_manager
  create_secrets: true
  secret_version: latest
  channels:
    discord:
      enabled: true
      report_always: true
      webhook_url: https://discord.com/api/webhooks/...
      existing_secret: null

schedule:
  cron: "0 9 * * *"
  time_zone: Asia/Kolkata

job:
  max_concurrency: 8
  timeout: 900s
  max_retries: 1
  cpu: "1"
  memory: 512Mi

manage_apis: true
resource_names: {}
labels: {}
```

### Field Reference
| YAML path | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `name` | `string` | *(required)* | Base name; derived: Job `name`, runtime SA `${name}-run`, scheduler SA `${name}-sched`, per-channel secret `${name}-${channel}-webhook`, AR tag component. |
| `host_project_id` | `string` | *(required)* | Project hosting every resource, including the Artifact Registry repository and Cloud Build builds. |
| `region` | `string` | `"asia-south1"` | GCP region for Cloud Run Job and Cloud Scheduler. |
| `image_uri` | `string` | `null` | Fully qualified prebuilt image URI. Required when `build.mode == "prebuilt"`. When set together with `build.mode: cloud_build`, the module treats it as a pinned image and skips building. |
| `build.mode` | `string` | `"local"` | `local` builds/pushes the image with Docker on the apply machine; `prebuilt` consumes `image_uri` as-is (the intended mode when a pipeline such as GitHub Actions builds and pushes the image). |
| `build.image_tag` | `string` | `"latest"` | Artifact Registry tag applied to the built image. When set to `"latest"`, the builder pushes on every apply and the Cloud Run Job template carries a rollover annotation so each apply re-resolves the tag to its current digest. Any other tag is built once and skipped on later applies while the tag exists (unless `force_rebuild`). |
| `build.force_rebuild` | `bool` | `false` | Rebuild even when the tagged image already exists in the repository. |
| `build.deployer_principals` | `list(string)` | `[]` | IAM principals that run `terraform apply`; granted Artifact Registry writer on the repository so they can push the locally built image and look up existing tags. Required (unless `image_uri` pins an image) for `local` mode. |
| `build.artifact_registry.create` | `bool` | `true` (in `cloud_build` mode) | Create the Docker repository; `false` references `repository_id`. |
| `build.artifact_registry.repository_id` | `string` | `"${name}-images"` | Artifact Registry repository ID (created or referenced). |
| `build.artifact_registry.location` | `string` | top-level `region` | Artifact Registry location. Must be a region that supports Artifact Registry. |
| `scan.folder_ids` | `list` | `[]` | Numeric folder IDs to traverse recursively. |
| `scan.project_ids` | `list` | `[]` | Explicit project IDs to include. |
| `scan.exclude_project_ids` | `list` | `[]` | Project IDs to skip after discovery. |
| `notifications.days` | `list(number)` | `[10, 5, 2]` | Day-remaining checkpoints matched exactly against each key's `daysRemaining`. |
| `notifications.storage` | `string` | `"secret_manager"` | `"secret_manager"` or `"env"`. Applies to all channels. |
| `notifications.create_secrets` | `bool` | `true` | Create a new secret per enabled channel; `false` uses each channel's `existing_secret`. |
| `notifications.secret_version` | `string` | `"latest"` | Secret version mounted when referencing existing secrets. |
| `notifications.channels` | `map` | `{}` | Channel blocks keyed by channel name. |
| `notifications.channels.<c>.enabled` | `bool` | `false` | Whether the channel is dispatched. At least one must be `true`. |
| `notifications.channels.<c>.report_always` | `bool` | `false` | When `true`, the channel also receives an execution report (scan scope summary) even when no keys are at the notification checkpoints. Requires `enabled: true`. |
| `notifications.channels.<c>.webhook_url` | `string` | `null` | Channel webhook URL; populates created secrets or plain env vars. |
| `notifications.channels.<c>.existing_secret` | `string` | `null` | Existing secret ID / resource name for this channel. |
| `schedule.cron` | `string` | `"0 9 * * *"` | Cloud Scheduler cron expression. |
| `schedule.time_zone` | `string` | `"Asia/Kolkata"` | Cloud Scheduler time zone. |
| `job.max_concurrency` | `number` | `8` | Parallel project scan concurrency inside Node.js. |
| `job.timeout` | `string` | `"900s"` | Cloud Run Job timeout. |
| `job.max_retries` | `number` | `1` | Cloud Run Job retry count. |
| `job.cpu` | `string` | `"1"` | Cloud Run Job CPU limit. |
| `job.memory` | `string` | `"512Mi"` | Cloud Run Job memory limit. |
| `manage_apis` | `bool` | `true` | Let the module enable the required GCP APIs on the host project. |
| `resource_names.<key>` | `string` | derived from `name` | Optional overrides for `cloud_run_job`, `runtime_service_account`, `scheduler_service_account`. |
| `labels` | `map` | `{}` | Labels applied to Terraform-managed resources. |

Channel blocks for channels with `enabled: false` (or absent) are ignored; blocks for not-yet-implemented channels may be present for forward configuration but fail validation only if enabled.

### Contract Checks (enforced via `precondition`s on decoded locals)
- `build.mode` is one of `["local", "prebuilt"]`.
- `build.deployer_principals` is non-empty when `build.mode == "local"` and no pinned `image_uri` is present (the module must grant the apply identity Artifact Registry push access).
- `image_uri` is non-null/non-empty when `build.mode == "prebuilt"`.
- `notifications.storage` is one of `["secret_manager", "env"]`.
- `scan.folder_ids` and `scan.project_ids` are not both empty.
- `notifications.days` is non-empty and contains only integers.
- At least one channel has `enabled: true`; enabled channel keys match `^[a-z][a-z0-9-]*$` (map keys are inherently unique).
- Every enabled channel satisfies, depending on mode:
  - `storage: env`, or `storage: secret_manager` with `create_secrets: true`: non-null/non-empty `webhook_url`.
  - `storage: secret_manager` with `create_secrets: false`: non-null/non-empty `existing_secret`.
- Any enabled channel must be an implemented channel key (`discord` in v3).
- Every channel with `report_always: true` also sets `enabled: true`.
- Required top-level fields (`name`, `host_project_id`) are present and non-empty.
- Derived runtime/scheduler service account names are valid GCP account IDs (6–30 chars, lowercase alphanumeric with hyphens).

## 4. Resource Wiring

File ownership: `locals.tf` (decoding, defaults, names, checks), `apis.tf` (API enablement), `build.tf` (Artifact Registry + image build), `secrets.tf` (channel secrets), `iam.tf` (service accounts + IAM bindings), `main.tf` (Cloud Run Job + Scheduler trigger).

### Locals (`locals.tf`)
- Single `yamldecode(file(var.config_path))` read; defaults deep-merged so resources never nil-check.
- Build locals: `build_enabled` (`build.mode == "local"` without a pinned `image_uri`), resolved repository id/location, deployer principals, and `image_uri` (`image_uri` when provided, otherwise `${ar_location}-docker.pkg.dev/${host_project}/${repository}/${name}:${tag}`).
- `required_services`: base APIs plus Secret Manager and Cloud Build/Artifact Registry entries per mode; gated by `manage_apis`.
- Derived names honor `resource_names` overrides.
- `enabled_channel_set` and `effective_secret_ids` as in §2; secret maps exclude channels without a resolvable secret id.

### API enablement (`apis.tf`)
- `google_project_service` `for_each` over `required_services` with `disable_on_destroy = false`; every downstream resource depends on these bindings.

### Artifact Registry & image build (`build.tf`)
- `google_artifact_registry_repository` (format `DOCKER`) is created when the local builder runs and repository creation is on; otherwise the configured `repository_id` is referenced by name.
- Local Docker mode: deployer principals are granted `roles/artifactregistry.writer` on the repository (writer access also covers the existing-tag lookup, which runs as the deployer). A `terraform_data` resource runs `gcloud auth configure-docker`, then `docker build --platform linux/amd64 --tag <resolved image_uri> <module>/scanner` and `docker push`. With a pinned non-`latest` tag the step skips when the tag already exists unless `force_rebuild`; with the `latest` tag it rebuilds and pushes on every apply, and the job template's rollover annotation changes per plan so Cloud Run updates to the tag's newly pushed digest. The amd64 pin keeps images built on Apple Silicon machines runnable on Cloud Run. Requires a running local Docker daemon.
- Prebuilt mode: no build resources run and no repository is created by the module; the pinned `image_uri` may point at this module's Artifact Registry repository (populated by an external pipeline such as GitHub Actions) or any registry Cloud Run can pull.
- The Cloud Run Job depends on the local builder when it runs, so a single apply always deploys a job whose image exists.

### Secret Manager (`secrets.tf`)
- Secret + version resources iterate enabled channels when `storage == "secret_manager" && create_secrets`, as in §2.

### IAM (`iam.tf`)
- Runtime SA: `roles/browser` + `roles/iam.serviceAccountViewer` on each scan folder, `roles/iam.serviceAccountViewer` on each scan project, and `roles/secretmanager.secretAccessor` on each effective channel secret in secret mode.
- Scheduler SA: `roles/run.invoker` on the Cloud Run Job, plus `roles/iam.serviceAccountTokenCreator` granted to the project's Cloud Scheduler service agent (`service-${project_number}@gcp-sa-cloudscheduler.iam.gserviceaccount.com`) on the scheduler SA so the trigger's auth tokens can be minted.

### Cloud Run Job (`google_cloud_run_v2_job`) & Scheduler
- Non-secret env vars:
  - `TARGET_FOLDER_IDS`, `TARGET_PROJECT_IDS`, `EXCLUDE_PROJECT_IDS` (CSVs from `scan`)
  - `NOTIFICATION_DAYS` (CSV of integers from `notifications.days`)
  - `ENABLED_CHANNELS` (CSV of enabled channels), `ALWAYS_REPORT_CHANNELS` (CSV of channels with `report_always: true`), `MAX_CONCURRENCY` (from `job.max_concurrency`)
  - `WEBHOOK_STORAGE_MODE` (`secret_manager` | `env`)
- Job sizing from `job.*`, labels from `labels`, image from `local.image_uri` (built or pinned), and webhook injection per channel as described in §2.
- Cloud Scheduler job uses `schedule.cron` / `schedule.time_zone` and invokes the Job's Run Jobs API `:run` endpoint. The trigger authenticates with an OAuth2 bearer token (`cloud-platform` scope) minted as the scheduler SA, because the Jobs control-plane endpoint accepts OAuth rather than audience-bound OIDC ID tokens; this relies on the token-creator grant above plus `roles/run.invoker` on the job.

## 5. Outputs (`outputs.tf`)
- `cloud_run_job_name`, `runtime_service_account_email`, `scheduler_service_account_email`, `scheduler_job_name`, `enabled_channels`, `notification_days`, `secret_ids`, `image_uri`, and `artifact_registry_repository` (repository resource name when the module creates/references one, else empty).
