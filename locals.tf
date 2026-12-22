# Single-YAML configuration decoding, defaults, derived names, and contract checks.

locals {
  raw_cfg = yamldecode(file(var.config_path))

  # Optional YAML sections, normalized so attribute lookups never fail.
  scan_cfg     = try(local.raw_cfg.scan, {})
  notif_cfg    = try(local.raw_cfg.notifications, {})
  schedule_cfg = try(local.raw_cfg.schedule, {})
  job_cfg      = try(local.raw_cfg.job, {})
  rn_cfg       = try(local.raw_cfg.resource_names, {})
  build_cfg    = try(local.raw_cfg.build, {})
  ar_cfg       = try(local.build_cfg.artifact_registry, {})

  # Top-level required / defaulted fields.
  name            = try(local.raw_cfg.name, null)
  host_project_id = try(local.raw_cfg.host_project_id, null)
  region          = try(local.raw_cfg.region, "asia-south1")
  labels          = try(local.raw_cfg.labels, {})
  manage_apis     = try(local.raw_cfg.manage_apis, true)

  # Image source: local Docker build+push during apply, or a pinned prebuilt URI
  # pushed by an external pipeline (e.g. GitHub Actions).
  build_mode      = try(local.build_cfg.mode, "local")
  build_image_tag = try(local.build_cfg.image_tag, "latest")
  build_force     = try(local.build_cfg.force_rebuild, false)
  # Principals (e.g. "serviceAccount:...@....iam.gserviceaccount.com") that run
  # terraform apply and push the locally built image to Artifact Registry.
  build_deployer_principals = tolist(try(local.build_cfg.deployer_principals, []))
  ar_location               = try(local.ar_cfg.location, local.region)
  ar_repository_id          = try(local.ar_cfg.repository_id, "${local.name}-images")
  ar_create                 = try(local.ar_cfg.create, local.build_mode == "local")
  build_enabled             = local.build_mode == "local" && try(local.raw_cfg.image_uri, null) == null
  # Hash of all scanner source files (excluding node_modules). The build trigger
  # uses this so the image is only rebuilt and pushed when scanner source
  # actually changes — no rebuild on infra-only applies.
  scanner_source_hash = sha1(join("", [
    for f in sort(fileset("${path.module}/scanner", "**")) :
    filesha1("${path.module}/scanner/${f}")
    if !can(regex("(^|/)node_modules/", f))
  ]))
  image_uri = try(local.raw_cfg.image_uri, null) != null ? local.raw_cfg.image_uri : (
    local.build_mode == "local" ? "${local.ar_location}-docker.pkg.dev/${local.host_project_id}/${local.ar_repository_id}/${local.name}:${local.build_image_tag}" : null
  )
  # Repository resource name, resolved from the created repository or referenced by id.
  ar_repository_resource = local.build_enabled ? (
    local.ar_create ? try(google_artifact_registry_repository.scanner["scanner"].id, "projects/${local.host_project_id}/locations/${local.ar_location}/repositories/${local.ar_repository_id}") : "projects/${local.host_project_id}/locations/${local.ar_location}/repositories/${local.ar_repository_id}"
  ) : ""

  # GCP APIs the deployment depends on, per configured modes. The module always
  # manages enablement unless manage_apis is set to false in config.yaml.
  required_services = distinct(concat(
    [
      "run.googleapis.com",
      "cloudscheduler.googleapis.com",
      "cloudresourcemanager.googleapis.com",
      "iam.googleapis.com",
      "iamcredentials.googleapis.com",
      "serviceusage.googleapis.com",
    ],
    local.storage_mode == "secret_manager" ? ["secretmanager.googleapis.com"] : [],
    local.build_enabled ? ["artifactregistry.googleapis.com"] : []
  ))

  # Scan scope.
  scan_folder_ids          = tolist(try(local.scan_cfg.folder_ids, []))
  scan_project_ids         = tolist(try(local.scan_cfg.project_ids, []))
  scan_exclude_project_ids = tolist(try(local.scan_cfg.exclude_project_ids, []))

  # Notification settings.
  notification_days = tolist(try(local.notif_cfg.days, [10, 5, 2]))
  storage_mode      = try(local.notif_cfg.storage, "secret_manager")
  create_secrets    = try(local.notif_cfg.create_secrets, true)
  secret_version    = try(local.notif_cfg.secret_version, "latest")
  channel_map       = try(local.notif_cfg.channels, {})
  enabled_channels  = sort([for channel, block in local.channel_map : channel if try(block.enabled, false)])
  # Channels that also receive an execution report when there are no findings.
  always_report_channels = sort([for channel, block in local.channel_map : channel if try(block.report_always, false)])
  implemented_channels   = ["discord"]

  # Schedule settings.
  schedule_cron      = try(local.schedule_cfg.cron, "0 9 * * *")
  schedule_time_zone = try(local.schedule_cfg.time_zone, "Asia/Kolkata")

  # Cloud Run Job sizing.
  job_max_concurrency = try(local.job_cfg.max_concurrency, 8)
  job_timeout         = try(local.job_cfg.timeout, "900s")
  job_max_retries     = try(local.job_cfg.max_retries, 1)
  job_cpu             = try(local.job_cfg.cpu, "1")
  job_memory          = try(local.job_cfg.memory, "512Mi")

  # Derived resource names, individually overridable.
  resource_names = {
    cloud_run_job             = try(local.rn_cfg.cloud_run_job, local.name)
    runtime_service_account   = try(local.rn_cfg.runtime_service_account, "${local.name}-run")
    scheduler_service_account = try(local.rn_cfg.scheduler_service_account, "${local.name}-sched")
  }
  scheduler_job_name = "${local.name}-trigger"

  # Effective per-channel secret identifiers: channel -> secret ID/resource name,
  # only populated when Secret Manager storage is selected and a resolvable id exists.
  secret_managed_channels = local.storage_mode == "secret_manager" ? local.enabled_channels : []
  raw_secret_ids = {
    for channel in local.secret_managed_channels : channel => local.create_secrets ? "${local.name}-${channel}-webhook" : tostring(try(local.channel_map[channel].existing_secret, ""))
  }
  secret_ids = { for channel, id in local.raw_secret_ids : channel => id if id != "" }
  # Full resource names (projects/<project>/secrets/<id>) for IAM bindings.
  secret_full_names = {
    for channel, id in local.secret_ids : channel => can(regex("^projects/", id)) ? id : "projects/${local.host_project_id}/secrets/${id}"
  }
  # Bare secret names for Cloud Run env secret_key_ref (which expects the secret name only).
  secret_env_names = {
    for channel, id in local.secret_ids : channel => regex("([^/]+$)", id)[0]
  }
  # Channels that receive a webhook env var: plain env injection covers every
  # enabled channel; Secret Manager injection only channels with a resolved secret id.
  webhook_env_channels = local.storage_mode == "env" ? local.enabled_channels : [for channel, id in local.secret_ids : channel]

  # Scanner env var values (CSVs / strings), all derived from the YAML.
  env_target_folder_ids      = join(",", local.scan_folder_ids)
  env_target_project_ids     = join(",", local.scan_project_ids)
  env_exclude_project_ids    = join(",", local.scan_exclude_project_ids)
  env_notification_days      = join(",", [for day in local.notification_days : tostring(day)])
  env_enabled_channels       = join(",", local.enabled_channels)
  env_always_report_channels = join(",", local.always_report_channels)
  env_max_concurrency        = tostring(local.job_max_concurrency)
}

# Contract enforcement for file-derived configuration (variable validation does
# not apply here). Preconditions hard-fail at plan/apply time.
resource "terraform_data" "config_contract" {
  lifecycle {
    precondition {
      condition     = (local.name != null && local.name != "") && (local.host_project_id != null && local.host_project_id != "")
      error_message = "config.yaml must provide non-empty top-level fields: name, host_project_id."
    }

    precondition {
      condition     = contains(["local", "prebuilt"], local.build_mode)
      error_message = "build.mode must be one of [\"local\", \"prebuilt\"]."
    }

    precondition {
      condition     = local.build_mode != "local" || local.build_deployer_principals != [] || try(local.raw_cfg.image_uri, null) != null
      error_message = "build.mode \"local\" requires build.deployer_principals (identities that run terraform apply) so the module can grant them Artifact Registry push access, unless image_uri pins a prebuilt image."
    }

    precondition {
      condition     = local.build_mode != "prebuilt" || (local.image_uri != null && local.image_uri != "")
      error_message = "image_uri must be a non-empty prebuilt image URI when build.mode is \"prebuilt\" (or use build.mode: local to build during apply)."
    }

    precondition {
      condition     = contains(["secret_manager", "env"], local.storage_mode)
      error_message = "notifications.storage must be one of [\"secret_manager\", \"env\"]."
    }

    precondition {
      condition     = length(local.scan_folder_ids) + length(local.scan_project_ids) > 0
      error_message = "At least one of scan.folder_ids or scan.project_ids must be non-empty."
    }

    precondition {
      condition     = length(local.notification_days) > 0 && alltrue([for day in local.notification_days : day == floor(day)])
      error_message = "notifications.days must be a non-empty list of integers (0 and negative values allowed for expiry-day / overdue reminders)."
    }

    precondition {
      condition     = length(local.enabled_channels) > 0
      error_message = "At least one notifications.channels.<name> block must set enabled: true."
    }

    precondition {
      condition     = alltrue([for channel in keys(local.channel_map) : can(regex("^[a-z][a-z0-9-]*$", channel))])
      error_message = "Channel keys must match ^[a-z][a-z0-9-]*$ (lowercase alphanumeric, may contain hyphens)."
    }

    precondition {
      condition     = length(setsubtract(toset(local.enabled_channels), toset(local.implemented_channels))) == 0
      error_message = "Enabled channels must be implemented by the scanner. Implemented channels: ${join(", ", local.implemented_channels)}."
    }

    precondition {
      condition = (local.storage_mode == "env" || local.create_secrets) ? alltrue([
        for channel in local.enabled_channels : try(local.channel_map[channel].webhook_url, null) != null && local.channel_map[channel].webhook_url != ""
      ]) : true
      error_message = "Every enabled channel must set a non-empty webhook_url when notifications.storage is \"env\", or is \"secret_manager\" with create_secrets: true."
    }

    precondition {
      condition = (local.storage_mode == "secret_manager" && !local.create_secrets) ? alltrue([
        for channel in local.enabled_channels : try(local.channel_map[channel].existing_secret, null) != null && local.channel_map[channel].existing_secret != ""
      ]) : true
      error_message = "Every enabled channel must set a non-empty existing_secret when notifications.storage is \"secret_manager\" with create_secrets: false."
    }

    precondition {
      condition     = length(setsubtract(toset(local.always_report_channels), toset(local.enabled_channels))) == 0
      error_message = "Every channel with report_always: true must also set enabled: true."
    }

    precondition {
      condition = alltrue([
        for sa_name in [local.resource_names.runtime_service_account, local.resource_names.scheduler_service_account] :
        can(regex("^[a-z][a-z0-9-]{5,29}$", sa_name))
      ])
      error_message = "Runtime and scheduler service account names must be 6-30 chars, lowercase alphanumeric with hyphens (derived from name plus -run/-sched unless overridden via resource_names)."
    }
  }
}
