# Image pipeline: Artifact Registry repository plus the local Docker builder.
# Images can also be supplied prebuilt (build.mode "prebuilt" with a pinned
# image_uri), which is how external pipelines such as GitHub Actions feed the
# module: the workflow builds and pushes the tagged image, Terraform deploys it.
# Gated resources use for_each with singleton keys instead of count/indexing.

# Host project number: required to derive the Cloud Scheduler service agent
# identity used by the scheduler token-creator binding in iam.tf.
data "google_project" "host" {
  for_each = toset(["host"])

  project_id = local.host_project_id
}

resource "google_artifact_registry_repository" "scanner" {
  for_each = local.build_enabled && local.ar_create ? toset(["scanner"]) : toset([])

  project       = local.host_project_id
  location      = local.ar_location
  repository_id = local.ar_repository_id
  format        = "DOCKER"
  labels        = local.labels

  depends_on = [google_project_service.required]
}

# Apply-time identities push the locally built image themselves; writer access
# also covers the existing-tag lookup (gcloud artifacts docker images describe).
resource "google_artifact_registry_repository_iam_member" "deployer_writer" {
  for_each = local.build_enabled && length(local.build_deployer_principals) > 0 ? toset(local.build_deployer_principals) : toset([])

  project    = local.host_project_id
  location   = local.ar_location
  repository = local.ar_repository_resource
  role       = "roles/artifactregistry.writer"
  member     = each.key

  depends_on = [google_project_service.required]
}

# Local Docker builder: builds the scanner image on the machine running
# terraform apply and pushes it with credentials configured via gcloud.
# Skipped when the tagged image already exists, unless build.force_rebuild is
# true. Requires the local Docker daemon to be running.
resource "terraform_data" "image_build_local" {
  for_each = local.build_enabled ? toset(["build"]) : toset([])

  triggers_replace = {
    image_uri   = local.image_uri
    source_hash = local.scanner_source_hash
    force       = tostring(local.build_force)
  }

  provisioner "local-exec" {
    command = <<-EOT
      set -euo pipefail
      command -v docker >/dev/null 2>&1 || { echo "docker CLI not found; install Docker or use build.mode: prebuilt with image_uri."; exit 1; }
      docker info >/dev/null 2>&1 || { echo "Docker daemon is not running; start Docker Desktop before terraform apply, or use build.mode: prebuilt with image_uri."; exit 1; }
      sleep 10
      if [ "${tostring(local.build_force)}" != "true" ] && [ "${local.build_image_tag}" != "latest" ] && gcloud artifacts docker images describe "${local.image_uri}" --project="${local.host_project_id}" >/dev/null 2>&1; then
        echo "Tagged scanner image already exists and source unchanged; skipping local build."
      else
        gcloud auth configure-docker "${local.ar_location}-docker.pkg.dev" --quiet
        docker build --platform linux/amd64 --tag "${local.image_uri}" "${path.module}/scanner"
        docker push "${local.image_uri}"
      fi
    EOT
  }

  depends_on = [
    google_project_service.required,
    google_artifact_registry_repository.scanner,
    google_artifact_registry_repository_iam_member.deployer_writer,
  ]
}
