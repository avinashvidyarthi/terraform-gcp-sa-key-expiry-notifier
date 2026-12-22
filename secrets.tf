# Per-channel Secret Manager secrets, created only when the YAML selects
# secret_manager storage with secret creation enabled.

resource "google_secret_manager_secret" "webhook" {
  for_each = local.storage_mode == "secret_manager" && local.create_secrets ? toset(local.enabled_channels) : toset([])

  project   = local.host_project_id
  secret_id = "${local.name}-${each.key}-webhook"
  labels    = local.labels

  replication {
    auto {}
  }

  depends_on = [
    terraform_data.config_contract,
    google_project_service.required,
  ]
}

resource "google_secret_manager_secret_version" "webhook" {
  for_each = local.storage_mode == "secret_manager" && local.create_secrets ? toset(local.enabled_channels) : toset([])

  secret      = google_secret_manager_secret.webhook[each.key].id
  secret_data = local.channel_map[each.key].webhook_url

  depends_on = [
    terraform_data.config_contract,
    google_project_service.required,
  ]
}
