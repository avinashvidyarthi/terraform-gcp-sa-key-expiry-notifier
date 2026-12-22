variable "config_path" {
  description = "Path to the single YAML configuration file driving all module resources."
  type        = string
  default     = "config.yaml"

  validation {
    condition     = var.config_path != null && var.config_path != ""
    error_message = "config_path must be a non-empty path to the configuration YAML file."
  }
}
