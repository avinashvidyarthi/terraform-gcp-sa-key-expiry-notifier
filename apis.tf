# GCP API enablement for every service this module deploys or calls.
# Managed unless manage_apis is set to false in config.yaml.

resource "google_project_service" "required" {
  for_each = local.manage_apis ? toset(local.required_services) : toset([])

  project            = local.host_project_id
  service            = each.key
  disable_on_destroy = false
}
