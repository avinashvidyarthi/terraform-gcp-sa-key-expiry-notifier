# Cloud Run Job and Cloud Scheduler trigger derived from config.yaml.

resource "google_cloud_run_v2_job" "scanner" {
  project  = local.host_project_id
  location = local.region
  name     = local.resource_names.cloud_run_job
  labels   = local.labels
  # Allow module consumers to destroy/recreate the job without disabling
  # deletion protection in the GCP console first.
  deletion_protection = false

  template {
    parallelism = 1
    task_count  = 1

    annotations = {
      "sa-key-notifier/image-tag"   = local.build_image_tag
      "sa-key-notifier/source-hash" = local.scanner_source_hash
    }

    template {
      service_account = google_service_account.run.email
      timeout         = local.job_timeout
      max_retries     = local.job_max_retries

      containers {
        image = local.image_uri

        resources {
          limits = {
            cpu    = local.job_cpu
            memory = local.job_memory
          }
        }

        env {
          name  = "TARGET_FOLDER_IDS"
          value = local.env_target_folder_ids
        }
        env {
          name  = "TARGET_PROJECT_IDS"
          value = local.env_target_project_ids
        }
        env {
          name  = "EXCLUDE_PROJECT_IDS"
          value = local.env_exclude_project_ids
        }
        env {
          name  = "NOTIFICATION_DAYS"
          value = local.env_notification_days
        }
        env {
          name  = "ENABLED_CHANNELS"
          value = local.env_enabled_channels
        }
        env {
          name  = "ALWAYS_REPORT_CHANNELS"
          value = local.env_always_report_channels
        }
        env {
          name  = "MAX_CONCURRENCY"
          value = local.env_max_concurrency
        }
        env {
          name  = "WEBHOOK_STORAGE_MODE"
          value = local.storage_mode
        }

        # Per-channel webhook injection: plain env var (env mode) or Secret
        # Manager mount (secret_manager mode), keyed as ${CHANNEL}_WEBHOOK_URL.
        dynamic "env" {
          for_each = toset(local.webhook_env_channels)

          content {
            name  = "${upper(replace(env.value, "-", "_"))}_WEBHOOK_URL"
            value = local.storage_mode == "env" ? local.channel_map[env.value].webhook_url : null

            dynamic "value_source" {
              for_each = local.storage_mode == "secret_manager" ? [1] : []

              content {
                secret_key_ref {
                  secret  = local.secret_env_names[env.value]
                  version = local.secret_version
                }
              }
            }
          }
        }
      }
    }
  }

  depends_on = [
    terraform_data.config_contract,
    google_project_service.required,
    terraform_data.image_build_local,
    google_secret_manager_secret_iam_member.run_secret_accessor,
  ]
}

resource "google_cloud_scheduler_job" "trigger" {
  project          = local.host_project_id
  region           = local.region
  name             = local.scheduler_job_name
  description      = "Triggers the ${local.name} Cloud Run Job scan."
  schedule         = local.schedule_cron
  time_zone        = local.schedule_time_zone
  attempt_deadline = "320s"

  http_target {
    http_method = "POST"
    uri         = "https://${local.region}-run.googleapis.com/apis/run.googleapis.com/v1/namespaces/${local.host_project_id}/jobs/${local.resource_names.cloud_run_job}:run"

    # The Run Jobs :run endpoint is a Google API frontend: it authenticates
    # OAuth2 bearer tokens (cloud-platform scope), not audience-bound OIDC ID
    # tokens. Minting still requires the scheduler service agent's
    # serviceAccountTokenCreator grant on the scheduler SA (iam.tf).
    oauth_token {
      service_account_email = google_service_account.scheduler.email
      scope                 = "https://www.googleapis.com/auth/cloud-platform"
    }
  }

  depends_on = [
    google_cloud_run_v2_job.scanner,
    google_cloud_run_v2_job_iam_member.scheduler_invoker,
    google_service_account_iam_member.scheduler_token_creator,
    google_project_service.required,
  ]
}
