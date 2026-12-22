# GCP Service Account Key Expiry Notifier

A Terraform-managed module that scans GCP projects and folders for `USER_MANAGED` service account keys approaching expiration and sends alerts to notification channels (Discord today; Slack, PagerDuty, Email are drop-in additions).

Everything — resource names, scan scope, notification channels, schedule, job sizing, image build, and Terraform state backend — is driven from a single `config.yaml` file. There are no `.tfvars` files. A single `terraform apply` deploys the entire stack.

---

## Table of Contents

1. [How It Works](#1-how-it-works)
2. [Architecture](#2-architecture)
3. [Repository Layout](#3-repository-layout)
4. [Prerequisites](#4-prerequisites)
5. [Deployer Permissions](#5-deployer-permissions)
6. [Quick Start](#6-quick-start)
7. [Using as a Terraform Module](#7-using-as-a-terraform-module)
8. [Configuration Reference](#8-configuration-reference)
9. [Config Examples](#9-config-examples)
10. [Notification Channels](#10-notification-channels)
11. [Terraform State (GCS Backend)](#11-terraform-state-gcs-backend)
12. [Image Build Modes](#12-image-build-modes)
13. [Day Checkpoint Semantics](#13-day-checkpoint-semantics)
14. [Adding a New Notification Channel](#14-adding-a-new-notification-channel)
15. [Outputs](#15-outputs)
16. [Operational Runbook](#16-operational-runbook)
12. [Day Checkpoint Semantics](#12-day-checkpoint-semantics)
13. [Adding a New Notification Channel](#13-adding-a-new-notification-channel)
14. [Outputs](#14-outputs)
15. [Operational Runbook](#15-operational-runbook)

---

## 1. How It Works

```
Cloud Scheduler (cron)
        │  OAuth2 token (scheduler SA)
        ▼
Cloud Run Job API  ──► triggers ──► Cloud Run Job (scanner container)
                                            │
                              ┌─────────────┼─────────────┐
                              ▼             ▼             ▼
                        Folder A      Project B     Project C
                      (recursive)   (IAM list SA) (IAM list SA)
                              │             │             │
                              └─────────────┴─────────────┘
                                            │
                                   Filter by checkpoint
                                   (daysRemaining in [10,5,2])
                                            │
                                   findings? ──no──► report-only channels
                                            │            (if report_always)
                                           yes
                                            │
                              ┌─────────────┴─────────────┐
                              ▼                           ▼
                       Discord webhook             (future channels)
                    (findings + summary)
```

1. **Cloud Scheduler** fires a POST to the Cloud Run Jobs API on the configured cron. The request carries an OAuth2 bearer token minted as the scheduler service account.
2. **Cloud Run Job** starts the Node.js scanner container.
3. The **scanner** resolves the full project list by recursively walking any configured folder IDs (using the Resource Manager API) and merging in explicit project IDs, then removing excluded ones.
4. For each project, it lists all service accounts and their `USER_MANAGED` keys via the IAM API, computing `daysRemaining = floor((expiresAt - now) / 86400000)`.
5. A key becomes a **finding** only when its `daysRemaining` exactly matches one of the configured checkpoints (e.g. `10`, `5`, or `2`). This means each checkpoint fires exactly once per key per day, with no duplicate alerts.
6. Findings (and optionally execution reports for `report_always` channels) are dispatched **concurrently** to all enabled notification channels.
7. The scanner emits a structured JSON summary line to stdout and exits `0` on success.

---

## 2. Architecture

### GCP Resources Created

| Resource | Name (derived) | Purpose |
| :--- | :--- | :--- |
| Cloud Run Job | `${name}` | Runs the Node.js scanner container |
| Cloud Scheduler Job | `${name}-trigger` | Fires the Cloud Run Job on a cron schedule |
| Service Account (runtime) | `${name}-run` | Identity the scanner container runs as |
| Service Account (scheduler) | `${name}-sched` | Identity the Scheduler uses to trigger the job |
| Artifact Registry Repository | `${build.artifact_registry.repository_id}` | Stores the scanner Docker image |
| Secret Manager Secrets | `${name}-${channel}-webhook` | Stores webhook URLs (secret_manager mode only) |

### IAM Bindings Applied

| Principal | Role | Resource | Why |
| :--- | :--- | :--- | :--- |
| Runtime SA | `roles/browser` | Each scan folder | Enumerate child folders and projects |
| Runtime SA | `roles/iam.serviceAccountViewer` | Each scan folder | List service accounts in folder projects |
| Runtime SA | `roles/iam.serviceAccountViewer` | Each scan project | List service accounts in explicit projects |
| Runtime SA | `roles/secretmanager.secretAccessor` | Each channel secret | Read webhook URLs at runtime (secret mode) |
| Scheduler SA | `roles/run.invoker` | Cloud Run Job | Authorize the `:run` API call |
| Cloud Scheduler service agent | `roles/iam.serviceAccountTokenCreator` | Scheduler SA | Mint OAuth2 tokens for the trigger request |
| Deployer principal(s) | `roles/artifactregistry.writer` | AR repository | Push the built scanner image |

### Why OAuth2 (not OIDC) for the Scheduler Trigger

Cloud Run **Services** accept OIDC ID tokens. Cloud Run **Jobs** are triggered via the Cloud Run Admin API (`/jobs/:run`) which is a Google API frontend — it authenticates OAuth2 bearer tokens with `cloud-platform` scope, not audience-bound OIDC tokens. Using OIDC here produces a persistent `401 UNAUTHENTICATED`.

### Stateless by Design

No state is stored between runs. The checkpoint matching (`daysRemaining == checkpoint`) is the deduplication mechanism — with a daily schedule each checkpoint fires exactly once. There is no GCS bucket or Firestore for alert history.

---

## 3. Repository Layout

```
.
├── config.yaml.example      # template; copy to config.yaml (gitignored)
├── backend.tf               # GCS backend declaration (partial block)
├── apis.tf                  # google_project_service resources
├── build.tf                 # Artifact Registry + local Docker image build
├── iam.tf                   # service accounts + all IAM bindings
├── locals.tf                # YAML decoding, defaults, derived names, preconditions
├── main.tf                  # Cloud Run Job + Cloud Scheduler trigger
├── outputs.tf               # module outputs
├── secrets.tf               # per-channel Secret Manager secrets
├── variables.tf             # single variable: config_path
├── versions.tf              # required_version + provider constraints
└── scanner/
    ├── Dockerfile
    ├── package.json
    └── src/
        ├── index.js         # entrypoint: config validation, scan, dispatch, summary
        ├── scanner.js       # folder traversal, project scanning, key evaluation
        └── notifiers/
            ├── base.js      # BaseNotifier class + JSDoc typedefs
            ├── discord.js   # Discord webhook notifier
            └── registry.js  # channel key → notifier class map
```

---

## 4. Prerequisites

| Tool | Minimum version | Purpose |
| :--- | :--- | :--- |
| Terraform | 1.5.0 | Infrastructure provisioning |
| Google Cloud SDK (`gcloud`) | any recent | Auth, AR credential helper |
| Docker Desktop / Docker Engine | any recent | Building the scanner image (`build.mode: local`) |
| Node.js | 22 LTS | Local development / syntax checks only |

The deployer account must be authenticated:

```bash
gcloud auth login
gcloud auth application-default login
gcloud config set project <host_project_id>
```

---

## 5. Deployer Permissions

The identity running `terraform apply` needs the following roles on the **host project**. These are the minimum required; Owner/Editor also works but is broader than necessary.

### Required project-level roles

| Role | Why it is needed |
| :--- | :--- |
| `roles/iam.serviceAccountAdmin` | Create and manage the runtime and scheduler service accounts |
| `roles/resourcemanager.projectIamAdmin` | Bind project-level IAM roles (e.g. `serviceAccountViewer` on scan projects) |
| `roles/run.admin` | Create and update the Cloud Run Job; bind `run.invoker` |
| `roles/cloudscheduler.admin` | Create and update the Cloud Scheduler job |
| `roles/serviceusage.serviceUsageAdmin` | Enable required GCP APIs |
| `roles/artifactregistry.admin` | Create the Artifact Registry repository and manage its IAM |
| `roles/secretmanager.admin` | Create secrets and secret versions (`secret_manager` mode only) |
| `roles/storage.objectAdmin` on the state bucket | Read and write Terraform state to GCS |

### Required folder-level roles (when scanning folders)

| Role | Resource | Why |
| :--- | :--- | :--- |
| `roles/resourcemanager.folderIamAdmin` | Each folder in `scan.folder_ids` | Bind `browser` and `serviceAccountViewer` on the folder for the runtime SA |

### Granting the minimum roles via gcloud

```bash
PROJECT=my-host-project
DEPLOYER=deployer@example.com   # or serviceAccount:sa@project.iam.gserviceaccount.com

for role in \
  roles/iam.serviceAccountAdmin \
  roles/resourcemanager.projectIamAdmin \
  roles/run.admin \
  roles/cloudscheduler.admin \
  roles/serviceusage.serviceUsageAdmin \
  roles/artifactregistry.admin \
  roles/secretmanager.admin; do
  gcloud projects add-iam-policy-binding $PROJECT \
    --member="user:${DEPLOYER}" \
    --role="${role}"
done

# State bucket access
gcloud storage buckets add-iam-policy-binding gs://my-tfstate-bucket \
  --member="user:${DEPLOYER}" \
  --role="roles/storage.objectAdmin"
```

> **Note:** `roles/resourcemanager.projectIamAdmin` is a sensitive role because it allows granting any project-level role. In hardened environments, replace it with a custom role that permits only the specific role bindings this module creates.

---

## 6. Quick Start

### 1. Clone the repository

```bash
git clone https://github.com/avinashvidyarthi/terraform-gcp-sa-key-expiry-notifier
cd terraform-gcp-sa-key-expiry-notifier
```

### 2. Create your config.yaml

Copy the example and fill in your values. `config.yaml` is gitignored.

```bash
cp config.yaml.example config.yaml
```

See [§8 Config Examples](#8-config-examples) for complete examples.

### 3. Initialise Terraform with GCS backend

```bash
terraform init \
  -backend-config="bucket=<your-tfstate-bucket>" \
  -backend-config="prefix=sa-key-expiry-notifier/terraform/state"
```

If you have already initialised with a local backend and want to migrate state:

```bash
terraform init -reconfigure \
  -backend-config="bucket=<your-tfstate-bucket>" \
  -backend-config="prefix=sa-key-expiry-notifier/terraform/state"
```

Terraform will prompt you to copy the existing local state to GCS. Answer `yes`.

### 4. Plan

```bash
terraform plan
```

### 5. Apply

```bash
terraform apply
```

The apply will:
1. Enable required GCP APIs.
2. Create the Artifact Registry repository (if `build.artifact_registry.create: true`).
3. Build the scanner Docker image locally (`--platform linux/amd64`) and push it.
4. Create Secret Manager secrets for webhook URLs (if `notifications.storage: secret_manager`).
5. Create the runtime and scheduler service accounts.
6. Apply all IAM bindings.
7. Deploy the Cloud Run Job.
8. Create the Cloud Scheduler trigger.

### 6. Verify

Trigger the job manually to confirm end-to-end flow:

```bash
gcloud scheduler jobs run <name>-trigger \
  --location=<region> \
  --project=<host_project_id>
```

Check the execution logs:

```bash
gcloud logging read \
  'resource.type="cloud_run_job" AND resource.labels.job_name="<name>"' \
  --project=<host_project_id> \
  --limit=10 \
  --format='value(timestamp,textPayload,jsonPayload.message)'
```

---

## 7. Using as a Terraform Module

If you already have a Terraform repository managing your GCP infrastructure, you can call this module from within it rather than running it as a standalone root module. This lets you manage the notifier alongside your other resources, share provider configuration, and apply it as part of your existing workflow.

### How the module interface works

The module exposes a single input variable:

| Variable | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `config_path` | `string` | `"config.yaml"` | Path to the YAML configuration file, relative to the directory where `terraform` is run. |

All other configuration is read from that YAML file. There are no other input variables.

### Directory layout in your repo

```
your-terraform-repo/
├── main.tf                        # or any .tf file in your root/workspace
├── sa-key-notifier-config.yaml    # config for this module instance
└── modules/                       # optional — if you vendor modules locally
```

### Referencing the module

#### From GitHub (recommended)

Pin to a specific Git tag or commit SHA so your deployments are reproducible:

```hcl
module "sa_key_expiry_notifier" {
  source = "github.com/avinashvidyarthi/terraform-gcp-sa-key-expiry-notifier?ref=v1.0.0"

  config_path = "${path.module}/sa-key-notifier-config.yaml"
}
```

Pin to a commit SHA for even tighter reproducibility:

```hcl
module "sa_key_expiry_notifier" {
  source = "github.com/avinashvidyarthi/terraform-gcp-sa-key-expiry-notifier?ref=abc1234"

  config_path = "${path.module}/sa-key-notifier-config.yaml"
}
```

#### From a local path (monorepo or vendored)

If the notifier lives inside the same repository:

```hcl
module "sa_key_expiry_notifier" {
  source = "./modules/gcp-sa-key-expiry-notifier"

  config_path = "${path.module}/sa-key-notifier-config.yaml"
}
```

#### From Terraform Registry (if published there)

```hcl
module "sa_key_expiry_notifier" {
  source  = "your-org/sa-key-expiry-notifier/google"
  version = "~> 1.0"

  config_path = "${path.module}/sa-key-notifier-config.yaml"
}
```

### Complete caller example

```hcl
# main.tf in your existing Terraform repo

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 5.0"
    }
  }
}

provider "google" {
  project = "my-platform-project"
  region  = "asia-south1"
}

module "sa_key_expiry_notifier" {
  source = "github.com/avinashvidyarthi/terraform-gcp-sa-key-expiry-notifier?ref=v1.0.0"

  config_path = "${path.module}/sa-key-notifier-config.yaml"
}
```

The companion config file sitting next to `main.tf`:

```yaml
# sa-key-notifier-config.yaml

name: sa-key-expiry-notifier
host_project_id: my-platform-project
region: asia-south1

build:
  mode: local
  image_tag: latest
  deployer_principals:
    - "serviceAccount:terraform-deploy@my-platform-project.iam.gserviceaccount.com"
  artifact_registry:
    create: true
    repository_id: sa-notifier-images

scan:
  folder_ids: ["123456789012"]
  project_ids: []
  exclude_project_ids: ["sandbox-project"]

notifications:
  days: [10, 5, 2]
  storage: secret_manager
  create_secrets: true
  channels:
    discord:
      enabled: true
      report_always: true
      webhook_url: https://discord.com/api/webhooks/YOUR_ID/YOUR_TOKEN

schedule:
  cron: "0 9 * * *"
  time_zone: Asia/Kolkata

job:
  max_concurrency: 8
  timeout: 900s
```

### Using module outputs

The module exposes outputs you can reference elsewhere in your configuration:

```hcl
# Reference the runtime SA in another resource, e.g. granting it access
# to a secret managed outside this module.
resource "google_secret_manager_secret_iam_member" "extra_secret_access" {
  secret_id = "my-other-secret"
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${module.sa_key_expiry_notifier.runtime_service_account_email}"
}

# Output the scheduler job name for visibility in your stack.
output "notifier_scheduler_job" {
  value = module.sa_key_expiry_notifier.scheduler_job_name
}

# Output the image that was built and deployed.
output "notifier_image_uri" {
  value = module.sa_key_expiry_notifier.image_uri
}
```

All available outputs are listed in [§15 Outputs](#15-outputs).

### Running terraform init

After adding the module source, run `terraform init` to download it. If you are also using the GCS backend, combine both:

```bash
terraform init \
  -backend-config="bucket=my-tfstate-bucket" \
  -backend-config="prefix=my-stack/terraform/state"
```

For a module referenced via GitHub, Terraform downloads it into `.terraform/modules/`. Add `.terraform/` to your `.gitignore`.

### Multiple environments from one repo

Manage staging and production as separate workspaces or separate directories, each with its own YAML config:

```
your-terraform-repo/
├── environments/
│   ├── prod/
│   │   ├── main.tf                    # calls the module
│   │   └── sa-key-notifier.yaml       # prod config
│   └── staging/
│       ├── main.tf                    # calls the same module source
│       └── sa-key-notifier.yaml       # staging config (different projects, channels, schedule)
```

```hcl
# environments/prod/main.tf
module "sa_key_expiry_notifier" {
  source      = "github.com/avinashvidyarthi/terraform-gcp-sa-key-expiry-notifier?ref=v1.0.0"
  config_path = "${path.module}/sa-key-notifier.yaml"
}
```

```hcl
# environments/staging/main.tf
module "sa_key_expiry_notifier" {
  source      = "github.com/avinashvidyarthi/terraform-gcp-sa-key-expiry-notifier?ref=v1.0.0"
  config_path = "${path.module}/sa-key-notifier.yaml"
}
```

Each environment gets its own state prefix:

```bash
# prod
cd environments/prod
terraform init -backend-config="bucket=my-tfstate-bucket" \
               -backend-config="prefix=notifier/prod/state"

# staging
cd environments/staging
terraform init -backend-config="bucket=my-tfstate-bucket" \
               -backend-config="prefix=notifier/staging/state"
```

### Important: `path.module` and the scanner Dockerfile

When this module is called from another directory, `path.module` inside the module's own `.tf` files always resolves to the module's source directory — not the caller's directory. The Docker build step uses `${path.module}/scanner` as the build context, so the `scanner/` directory must be present in the module source (it is, when pulling from GitHub or a local path). The caller only needs to provide the `config_path` YAML.

### Provider inheritance

The module does not declare a `provider` block; it inherits the `google` provider configured by the caller. If your root module configures the provider with `default_labels`, `user_project_override`, or impersonation, those settings apply to all resources the module creates.

If you need the notifier to deploy to a **different project** than your root module's default provider, pass a provider alias:

```hcl
provider "google" {
  alias   = "notifier_host"
  project = "dedicated-notifier-project"
  region  = "asia-south1"
}

module "sa_key_expiry_notifier" {
  source = "github.com/avinashvidyarthi/terraform-gcp-sa-key-expiry-notifier?ref=v1.0.0"

  config_path = "${path.module}/sa-key-notifier-config.yaml"

  providers = {
    google = google.notifier_host
  }
}
```

---

## 8. Configuration Reference

All configuration lives in `config.yaml`. Terraform reads it at plan/apply time via `yamldecode(file(var.config_path))`. The module exposes a single input variable `config_path` (default `"config.yaml"`).

### Top-level fields

| Field | Type | Default | Required | Description |
| :--- | :--- | :--- | :--- | :--- |
| `name` | string | — | Yes | Base name for all derived resource names. Must be a valid GCP resource name component (lowercase alphanumeric + hyphens). |
| `host_project_id` | string | — | Yes | GCP project that hosts all resources. |
| `region` | string | `asia-south1` | No | Region for Cloud Run Job, Cloud Scheduler, and Artifact Registry. |
| `image_uri` | string | null | Conditionally | Full image URI. Required when `build.mode: prebuilt`. |
| `manage_apis` | bool | `true` | No | Whether the module enables required GCP APIs. Set `false` if APIs are managed separately. |

### `build` section

| Field | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `mode` | string | `local` | `local` — Docker build + push on the apply machine. `prebuilt` — use `image_uri` as-is (CI/CD pipeline path). |
| `image_tag` | string | `latest` | AR tag for the built image. The module tracks a hash of scanner source files; the image rebuilds only when source changes (or `force_rebuild: true`). |
| `force_rebuild` | bool | `false` | Force a rebuild and push on every apply regardless of source hash. |
| `deployer_principals` | list(string) | `[]` | IAM principals that run `terraform apply`. Granted `roles/artifactregistry.writer` on the repository. Required for `local` mode. |
| `artifact_registry.create` | bool | `true` | Create the Docker repository. Set `false` to reference an existing one. |
| `artifact_registry.repository_id` | string | `${name}-images` | Repository ID to create or reference. |
| `artifact_registry.location` | string | `region` | AR location. |

### `scan` section

| Field | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `folder_ids` | list(string) | `[]` | Numeric GCP folder IDs to traverse recursively. The scanner walks the full subtree collecting ACTIVE projects. |
| `project_ids` | list(string) | `[]` | Explicit project IDs to scan directly. |
| `exclude_project_ids` | list(string) | `[]` | Projects to exclude from the final scan set (applied after folder traversal). |

At least one of `folder_ids` or `project_ids` must be non-empty.

### `notifications` section

| Field | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `days` | list(number) | `[10, 5, 2]` | Day-remaining checkpoints. A key alerts only when `daysRemaining` exactly equals one of these values. Add `0` for expiry-day alerts. Add negative values (e.g. `-7`) for overdue reminders. |
| `storage` | string | `secret_manager` | `secret_manager` — webhook URLs stored in Secret Manager, mounted via `secret_key_ref`. `env` — webhook URLs injected as plain env vars (appear in Terraform state). |
| `create_secrets` | bool | `true` | Create new secrets (requires `webhook_url`). `false` uses `existing_secret` per channel. |
| `secret_version` | string | `latest` | Secret version mounted when referencing existing secrets. |

### `notifications.channels.<name>` block

| Field | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `enabled` | bool | `false` | Dispatch findings to this channel. |
| `report_always` | bool | `false` | Also send an execution report when there are no findings (scan scope, counts). Requires `enabled: true`. |
| `webhook_url` | string | null | Webhook URL. Required when `storage: env` or `storage: secret_manager` with `create_secrets: true`. |
| `existing_secret` | string | null | Secret ID or full resource name. Required when `storage: secret_manager` with `create_secrets: false`. |

Channel keys must match `^[a-z][a-z0-9-]*$`. The runtime env var is derived as `${UPPER(channel)}_WEBHOOK_URL`.

### `schedule` section

| Field | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `cron` | string | `0 9 * * *` | Standard cron expression (Cloud Scheduler format). |
| `time_zone` | string | `Asia/Kolkata` | IANA time zone name. |

Schedule cadence must be at least daily for checkpoint matching to work correctly.

### `job` section

| Field | Type | Default | Description |
| :--- | :--- | :--- | :--- |
| `max_concurrency` | number | `8` | Maximum projects scanned in parallel inside the Node.js worker pool. |
| `timeout` | string | `900s` | Cloud Run Job task timeout. |
| `max_retries` | number | `1` | Cloud Run Job retry count on failure. |
| `cpu` | string | `1` | CPU limit for the job container. |
| `memory` | string | `512Mi` | Memory limit for the job container. |

### `resource_names` section (optional overrides)

| Field | Type | Description |
| :--- | :--- | :--- |
| `cloud_run_job` | string | Override the Cloud Run Job name (default: `name`). |
| `runtime_service_account` | string | Override the runtime SA account ID (default: `${name}-run`). |
| `scheduler_service_account` | string | Override the scheduler SA account ID (default: `${name}-sched`). |

### `backend` section

| Field | Type | Description |
| :--- | :--- | :--- |
| `bucket` | string | GCS bucket name for Terraform state. |
| `prefix` | string | Object prefix / path within the bucket. |

The `backend` section is documentation only inside `config.yaml` — Terraform does not read it automatically. Pass the values explicitly to `terraform init` via `-backend-config` flags (see [§10](#10-terraform-state-gcs-backend)).

### `labels`

A `map(string)` applied to all Terraform-managed resources.

---

## 9. Config Examples

### Minimal — single project, env webhook storage

```yaml
name: sa-key-expiry-notifier
host_project_id: my-project
region: us-central1

build:
  mode: local
  image_tag: latest
  deployer_principals:
    - "user:deployer@example.com"
  artifact_registry:
    create: true
    repository_id: sa-key-notifier-images

scan:
  project_ids: ["my-project"]

notifications:
  days: [10, 5, 2]
  storage: env
  channels:
    discord:
      enabled: true
      webhook_url: https://discord.com/api/webhooks/YOUR_ID/YOUR_TOKEN

schedule:
  cron: "0 9 * * *"
  time_zone: UTC
```

---

### Folder scan with Secret Manager webhook storage

```yaml
name: sa-key-notifier-prod
host_project_id: platform-host-project
region: asia-south1

build:
  mode: local
  image_tag: latest
  force_rebuild: false
  deployer_principals:
    - "serviceAccount:terraform-deploy@platform-host-project.iam.gserviceaccount.com"
  artifact_registry:
    create: true
    repository_id: sa-notifier-images
    location: asia-south1

scan:
  folder_ids: ["123456789012"]   # traverse entire org folder recursively
  project_ids: []
  exclude_project_ids:
    - "sandbox-throwaway"
    - "dev-temp-project"

notifications:
  days: [30, 14, 7, 3, 1]       # more frequent alerts for a stricter org policy
  storage: secret_manager
  create_secrets: true
  channels:
    discord:
      enabled: true
      report_always: true
      webhook_url: https://discord.com/api/webhooks/YOUR_ID/YOUR_TOKEN

schedule:
  cron: "0 8 * * *"
  time_zone: Asia/Kolkata

job:
  max_concurrency: 16            # more parallelism for large folder trees
  timeout: 1800s
  memory: 1Gi

labels:
  team: platform
  env: prod
```

---

### Multiple notification checkpoints with expiry-day and overdue reminders

```yaml
name: sa-key-expiry-notifier
host_project_id: my-project
region: europe-west1

build:
  mode: local
  image_tag: latest
  deployer_principals:
    - "user:ops@example.com"
  artifact_registry:
    create: true
    repository_id: sa-notifier-images

scan:
  project_ids: ["project-a", "project-b", "project-c"]
  exclude_project_ids: []

notifications:
  days: [14, 7, 3, 1, 0, -7]   # 0 = expiry day, -7 = one week overdue
  storage: env
  channels:
    discord:
      enabled: true
      report_always: false       # only alert when keys are near expiry
      webhook_url: https://discord.com/api/webhooks/YOUR_ID/YOUR_TOKEN

schedule:
  cron: "0 6 * * *"
  time_zone: Europe/London
```

---

### Prebuilt image from CI pipeline (GitHub Actions)

```yaml
name: sa-key-notifier
host_project_id: platform-project
region: asia-south1

build:
  mode: prebuilt

image_uri: asia-south1-docker.pkg.dev/platform-project/sa-notifier/scanner:v2.1.0

scan:
  folder_ids: ["987654321098"]
  project_ids: ["standalone-proj"]
  exclude_project_ids: []

notifications:
  days: [10, 5, 2]
  storage: secret_manager
  create_secrets: false          # secret was created separately / by a previous apply
  channels:
    discord:
      enabled: true
      report_always: true
      existing_secret: "sa-key-notifier-discord-webhook"

schedule:
  cron: "0 9 * * 1-5"           # weekdays only
  time_zone: Asia/Kolkata

job:
  max_concurrency: 8
  timeout: 900s

labels:
  managed-by: terraform
  component: security-monitoring
```

---

### Mixed folder + explicit projects, multiple environments with resource name overrides

```yaml
name: sa-key-notifier-staging
host_project_id: ops-staging
region: asia-south1

build:
  mode: local
  image_tag: latest
  deployer_principals:
    - "serviceAccount:staging-deploy@ops-staging.iam.gserviceaccount.com"
  artifact_registry:
    create: false                # share the prod repository
    repository_id: sa-notifier-images
    location: asia-south1

scan:
  folder_ids: ["111000111000"]
  project_ids: ["extra-staging-proj"]
  exclude_project_ids: ["sandbox-stg"]

notifications:
  days: [7, 3, 1]
  storage: env
  channels:
    discord:
      enabled: true
      report_always: true
      webhook_url: https://discord.com/api/webhooks/STAGING_ID/STAGING_TOKEN

schedule:
  cron: "30 9 * * *"
  time_zone: Asia/Kolkata

resource_names:
  cloud_run_job: sa-notifier-stg
  runtime_service_account: sa-notifier-stg-run
  scheduler_service_account: sa-notifier-stg-sched

labels:
  env: staging
```

---

## 10. Notification Channels

### Discord

The Discord notifier posts embeds to a webhook URL.

**Every dispatch** opens with a summary embed:
- Title: "Service account key expiry scan report"
- Colour: green (no findings) or blue (findings exist)
- Fields: projects scanned (count + list), folders traversed, excluded projects, configured checkpoints, keys at checkpoints, scan errors

When findings exist, one embed per finding follows:
- Colour: red (expired or expiry day), orange (closest positive checkpoint), yellow (earlier checkpoints)
- Fields: project, service account email, key ID, expiry timestamp

The notifier chunks embeds to stay within Discord's 10-embed-per-message limit and retries `429` and `5xx` responses with exponential backoff. The webhook URL is never logged.

**Creating a Discord webhook:**
1. Open Discord → Server Settings → Integrations → Webhooks → New Webhook.
2. Choose the target channel, copy the URL.
3. Paste it into `config.yaml` under `notifications.channels.discord.webhook_url`.

### Adding a future channel (Slack, PagerDuty, etc.)

1. Create `scanner/src/notifiers/slack.js` extending `BaseNotifier`.
2. Register it in `scanner/src/notifiers/registry.js`.
3. Add a channel block to `config.yaml`:
   ```yaml
   notifications:
     channels:
       slack:
         enabled: true
         webhook_url: https://hooks.slack.com/services/...
   ```
4. Run `terraform apply` — the module derives the secret name, env var (`SLACK_WEBHOOK_URL`), and IAM bindings automatically from the channel key.

No Terraform file changes are needed.

---

## 11. Terraform State (GCS Backend)

State is stored in GCS using a partial backend configuration. The bucket and prefix are supplied at `terraform init` time via `-backend-config` flags, keeping them out of committed code.

### First-time initialisation

```bash
terraform init \
  -backend-config="bucket=my-tfstate-bucket" \
  -backend-config="prefix=sa-key-expiry-notifier/terraform/state"
```

### Migrating from local to GCS state

If you have an existing `terraform.tfstate` locally:

```bash
terraform init -reconfigure \
  -backend-config="bucket=my-tfstate-bucket" \
  -backend-config="prefix=sa-key-expiry-notifier/terraform/state"
```

Terraform prompts: `Do you want to copy existing state to the new backend?` — answer `yes`. After migration you can delete the local `terraform.tfstate` and `terraform.tfstate.backup` files.

### Multiple environments

Each environment gets its own prefix:

```bash
# production
terraform init -backend-config="bucket=my-tfstate-bucket" \
               -backend-config="prefix=sa-key-notifier/prod/state"

# staging
terraform init -backend-config="bucket=my-tfstate-bucket" \
               -backend-config="prefix=sa-key-notifier/staging/state"
```

### Bucket permissions for the deployer

The deployer identity needs `roles/storage.objectAdmin` on the bucket (or the bucket-level equivalent):

```bash
gcloud storage buckets add-iam-policy-binding gs://my-tfstate-bucket \
  --member="user:deployer@example.com" \
  --role="roles/storage.objectAdmin"
```

---

## 12. Image Build Modes

### `local` (default)

Terraform shells out to `docker build` and `docker push` on the machine running `terraform apply`.

- Builds with `--platform linux/amd64` so images built on Apple Silicon run on Cloud Run.
- Tracks a SHA1 hash of all files under `scanner/` (excluding `node_modules`). The image only rebuilds when the hash changes — infra-only applies (IAM tweaks, schedule changes, etc.) are instant no-ops.
- Use `force_rebuild: true` to override and always rebuild.

```
First apply (new source hash)  → docker build + docker push + job update
Second apply (no source change) → No changes. Your infrastructure matches.
Edit scanner/src/scanner.js    → docker build + docker push + job update
Edit config.yaml (cron only)   → schedule update only, no image rebuild
```

### `prebuilt`

Terraform does not build anything. Set `image_uri` to the full image URI pushed by your pipeline.

A typical GitHub Actions workflow:

```yaml
- name: Build and push scanner image
  run: |
    gcloud auth configure-docker asia-south1-docker.pkg.dev
    docker build --platform linux/amd64 \
      -t asia-south1-docker.pkg.dev/$PROJECT/sa-notifier/scanner:${{ github.sha }} \
      ./scanner
    docker push asia-south1-docker.pkg.dev/$PROJECT/sa-notifier/scanner:${{ github.sha }}

- name: Terraform apply
  run: |
    echo "image_uri: asia-south1-docker.pkg.dev/$PROJECT/sa-notifier/scanner:${{ github.sha }}" \
      >> config.yaml
    terraform apply -auto-approve
```

---

## 13. Day Checkpoint Semantics

`daysRemaining` is computed as:

```
floor((key.validBeforeTime - now) / 86_400_000)
```

A key alerts **only** when its `daysRemaining` is in the `notifications.days` list. With a daily schedule each checkpoint is hit exactly once — no duplicate alerts on subsequent runs.

| `notifications.days` value | When it alerts |
| :--- | :--- |
| `10` | Exactly 10 whole days before expiry |
| `5` | Exactly 5 whole days before expiry |
| `2` | Exactly 2 whole days before expiry |
| `0` | The day the key expires |
| `-7` | 7 days after the key expired |

**Important:** the schedule cadence must be daily or finer. A weekly schedule would skip checkpoints. If you must run less frequently, add adjacent checkpoint values (e.g. `[10, 9, 8, 5, 4, 3, 2, 1]`) to cover missed days.

Non-expiring keys (`validBeforeTime` absent or year ≥ 9999) are silently ignored.

---

## 14. Adding a New Notification Channel

**Step 1 — Write the notifier class**

```js
// scanner/src/notifiers/slack.js
import { BaseNotifier } from './base.js';

export class SlackNotifier extends BaseNotifier {
  constructor() {
    super('slack');
    const webhookUrl = process.env.SLACK_WEBHOOK_URL;
    if (!webhookUrl) throw new Error('SLACK_WEBHOOK_URL is not set.');
    this.webhookUrl = webhookUrl;
  }

  async send(findings, metadata) {
    // build Slack blocks from findings + metadata and POST to this.webhookUrl
  }
}
```

**Step 2 — Register it**

```js
// scanner/src/notifiers/registry.js
import { DiscordNotifier } from './discord.js';
import { SlackNotifier } from './slack.js';

const implementations = {
  discord: DiscordNotifier,
  slack:   SlackNotifier,       // ← add this line
};
```

**Step 3 — Add the YAML channel block**

```yaml
notifications:
  channels:
    discord:
      enabled: true
      webhook_url: https://discord.com/api/webhooks/...
    slack:
      enabled: true
      report_always: true
      webhook_url: https://hooks.slack.com/services/...
```

**Step 4 — Apply**

```bash
terraform apply
```

The module automatically:
- Derives the env var `SLACK_WEBHOOK_URL`
- Creates a Secret Manager secret `${name}-slack-webhook` (if `storage: secret_manager`)
- Grants the runtime SA `secretAccessor` on the new secret
- Passes `ENABLED_CHANNELS=discord,slack` to the job

No Terraform file changes required.

---

## 15. Outputs

After `terraform apply`:

| Output | Description |
| :--- | :--- |
| `cloud_run_job_name` | Name of the deployed Cloud Run Job |
| `runtime_service_account_email` | Email of the scanner runtime SA |
| `scheduler_service_account_email` | Email of the trigger SA |
| `scheduler_job_name` | Name of the Cloud Scheduler job |
| `enabled_channels` | List of enabled notification channel keys |
| `notification_days` | Configured day-remaining checkpoints |
| `secret_ids` | Map of channel → Secret Manager secret ID (empty in `env` mode) |
| `image_uri` | Full URI of the deployed scanner image |
| `artifact_registry_repository` | AR repository resource name (empty in `prebuilt` mode) |

---

## 16. Operational Runbook

### Manually trigger a scan

```bash
gcloud scheduler jobs run <name>-trigger \
  --location=<region> \
  --project=<host_project_id>
```

### View the latest execution logs

```bash
gcloud logging read \
  'resource.type="cloud_run_job" AND resource.labels.job_name="<name>"' \
  --project=<host_project_id> \
  --limit=20 \
  --format=json | \
  python3 -c "
import sys, json
for e in json.load(sys.stdin):
    tp = e.get('textPayload')
    jp = e.get('jsonPayload')
    print(e['timestamp'], tp or json.dumps(jp))
"
```

### Add a new project to scan

Edit `config.yaml`:

```yaml
scan:
  project_ids: ["existing-project", "new-project"]
```

Then run:

```bash
terraform apply
```

The module adds the `serviceAccountViewer` binding on the new project and updates the job's `TARGET_PROJECT_IDS` env var.

### Rotate the Discord webhook

1. Generate a new webhook URL in Discord Server Settings → Integrations → Webhooks.
2. Update `config.yaml`:
   ```yaml
   notifications:
     channels:
       discord:
         webhook_url: https://discord.com/api/webhooks/NEW_ID/NEW_TOKEN
   ```
3. Run `terraform apply`.
   - `env` mode: the job env var is updated immediately.
   - `secret_manager` mode: a new secret version is created; the old version is not destroyed automatically (delete it manually in Secret Manager if required).

### Switch webhook storage from `env` to `secret_manager`

```yaml
notifications:
  storage: secret_manager
  create_secrets: true
  channels:
    discord:
      enabled: true
      webhook_url: https://discord.com/api/webhooks/...  # used to populate the secret
```

Run `terraform apply`. The module creates the secret, grants the runtime SA access, and switches the job's env injection from a plain value to a `secret_key_ref` mount. The webhook URL no longer appears in Terraform state after this change.

### Force a full image rebuild without changing source

```yaml
build:
  force_rebuild: true
```

Run `terraform apply`, then set it back to `false`.

### Scale up for a large folder tree

```yaml
job:
  max_concurrency: 32
  timeout: 1800s
  memory: 1Gi
```

```bash
terraform apply
```
