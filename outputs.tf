output "cloud_run_job_name" {
  description = "Name of the deployed Cloud Run Job."
  value       = google_cloud_run_v2_job.scanner.name
}

output "runtime_service_account_email" {
  description = "Email of the scanner runtime service account."
  value       = google_service_account.run.email
}

output "scheduler_service_account_email" {
  description = "Email of the Cloud Scheduler trigger service account."
  value       = google_service_account.scheduler.email
}

output "scheduler_job_name" {
  description = "Name of the Cloud Scheduler job triggering the scan."
  value       = google_cloud_scheduler_job.trigger.name
}

output "enabled_channels" {
  description = "Notification channels the scanner dispatches to concurrently."
  value       = local.enabled_channels
}

output "notification_days" {
  description = "Configured day-remaining notification checkpoints."
  value       = local.notification_days
}

output "secret_ids" {
  description = "Map of enabled channel to its effective Secret Manager secret ID (empty in env mode)."
  value       = local.secret_ids
}

output "image_uri" {
  description = "Container image deployed to the Cloud Run Job (built via Cloud Build or pinned prebuilt URI)."
  value       = local.image_uri
}

output "artifact_registry_repository" {
  description = "Artifact Registry repository resource name used for image builds (empty when build mode is prebuilt)."
  value       = local.ar_repository_resource
}
