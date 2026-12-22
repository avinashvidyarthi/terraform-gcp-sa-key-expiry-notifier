# Service accounts and least-privilege IAM bindings derived from config.yaml.

resource "google_service_account" "run" {
  project      = local.host_project_id
  account_id   = local.resource_names.runtime_service_account
  display_name = "Runtime SA for SA key expiry notifier scanner (${local.name})"

  depends_on = [google_project_service.required]
}

resource "google_service_account" "scheduler" {
  project      = local.host_project_id
  account_id   = local.resource_names.scheduler_service_account
  display_name = "Scheduler SA for SA key expiry notifier trigger (${local.name})"

  depends_on = [google_project_service.required]
}

# Folder traversal: recursive project discovery under scan.folder_ids.
resource "google_folder_iam_member" "run_browser" {
  for_each = length(local.scan_folder_ids) > 0 ? toset(local.scan_folder_ids) : toset([])

  folder = each.value
  role   = "roles/browser"
  member = "serviceAccount:${google_service_account.run.email}"

  depends_on = [google_project_service.required]
}

resource "google_folder_iam_member" "run_service_account_viewer" {
  for_each = length(local.scan_folder_ids) > 0 ? toset(local.scan_folder_ids) : toset([])

  folder = each.value
  role   = "roles/iam.serviceAccountViewer"
  member = "serviceAccount:${google_service_account.run.email}"

  depends_on = [google_project_service.required]
}

# Explicit scan projects.
resource "google_project_iam_member" "run_service_account_viewer" {
  for_each = length(local.scan_project_ids) > 0 ? toset(local.scan_project_ids) : toset([])

  project = each.value
  role    = "roles/iam.serviceAccountViewer"
  member  = "serviceAccount:${google_service_account.run.email}"

  depends_on = [google_project_service.required]
}

# Secret access, bound only in secret_manager mode on each effective channel secret.
resource "google_secret_manager_secret_iam_member" "run_secret_accessor" {
  for_each = local.secret_full_names

  secret_id = each.value
  role      = "roles/secretmanager.secretAccessor"
  member    = "serviceAccount:${google_service_account.run.email}"

  depends_on = [google_project_service.required]
}

# Scheduler invocation of the Cloud Run Job. Must bind after the job exists,
# which is guaranteed by depending on the job resource (whose creation in turn
# waits on the image build).
resource "google_cloud_run_v2_job_iam_member" "scheduler_invoker" {
  project  = local.host_project_id
  location = local.region
  name     = local.resource_names.cloud_run_job
  role     = "roles/run.invoker"
  member   = "serviceAccount:${google_service_account.scheduler.email}"

  depends_on = [
    google_project_service.required,
    google_cloud_run_v2_job.scanner,
  ]
}

# Cloud Scheduler signs the trigger's OIDC token as the scheduler SA. Token
# minting is only allowed when the project's Cloud Scheduler service agent holds
# serviceAccountTokenCreator on that SA; without this grant the trigger fails
# with 401 ERROR_AUTHENTICATION.
resource "google_service_account_iam_member" "scheduler_token_creator" {
  service_account_id = google_service_account.scheduler.name
  role               = "roles/iam.serviceAccountTokenCreator"
  member             = "serviceAccount:service-${data.google_project.host["host"].number}@gcp-sa-cloudscheduler.iam.gserviceaccount.com"

  depends_on = [google_project_service.required]
}
