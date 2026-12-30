##
## Module inputs.
##
## Almost everything this module needs is read from the Nuon control plane via
## the stack_config data source (see stack.tf). Only the values below cannot
## come from the API, or are deliberate caller-side overrides.
##

variable "install_id" {
  type        = string
  description = "Nuon install ID. Identifies which install's configuration to read; not a credential — the stack provider's api_token authorizes the read."

  validation {
    condition     = var.install_id != ""
    error_message = "install_id must be set; it identifies which install's configuration to fetch."
  }
}

##
## GCP target.
##
## Both default to whatever the google provider is configured with, which is
## also where the resources are actually created. Setting either to something
## else provisions into one project or region while naming another in the
## outputs and phone-home payload, so leave them unset unless you specifically
## need that split.
##

variable "project_id" {
  type        = string
  default     = ""
  description = "GCP project to provision the stack in. When empty, taken from the google provider, then the Nuon control plane."
}

variable "region" {
  type        = string
  default     = ""
  description = "GCP region to provision the stack in. When empty, taken from the google provider, then the Nuon control plane."

  # Catches a typo'd region before the google provider fails mid-apply with a
  # less obvious error. "" is allowed: it means "read from the control plane".
  validation {
    condition = var.region == "" || contains([
      "africa-south1",
      "asia-east1",
      "asia-east2",
      "asia-northeast1",
      "asia-northeast2",
      "asia-northeast3",
      "asia-south1",
      "asia-south2",
      "asia-southeast1",
      "asia-southeast2",
      "asia-southeast3",
      "australia-southeast1",
      "australia-southeast2",
      "europe-central2",
      "europe-north1",
      "europe-north2",
      "europe-southwest1",
      "europe-west1",
      "europe-west2",
      "europe-west3",
      "europe-west4",
      "europe-west6",
      "europe-west8",
      "europe-west9",
      "europe-west10",
      "europe-west12",
      "me-central1",
      "me-central2",
      "me-west1",
      "northamerica-northeast1",
      "northamerica-northeast2",
      "northamerica-south1",
      "southamerica-east1",
      "southamerica-west1",
      "us-central1",
      "us-east1",
      "us-east4",
      "us-east5",
      "us-south1",
      "us-west1",
      "us-west2",
      "us-west3",
      "us-west4",
    ], var.region)
    error_message = "region must be a valid GCP region (e.g. us-central1, europe-west1, asia-east1), or empty to take it from the google provider."
  }
}

##
## Runner.
##

variable "runner_enabled" {
  type        = bool
  default     = true
  description = "Whether to provision the runner module (instance template, managed instance group). Set to false to skip the runner and only create networking, IAM, and secrets."
}

variable "enable_telemetry_ingress" {
  type        = bool
  default     = true
  description = "Expose a private OTLP/HTTP endpoint on port 4318 for the runner Collector. Set to false to disable. Requires runner_enabled; does not enable the Collector itself."
}

variable "telemetry_ingress_source_ranges" {
  type        = list(string)
  default     = ["10.0.0.0/8"]
  description = "CIDR ranges allowed to reach the runner's OTLP/HTTP port (4318), in addition to the stack subnets. Must cover the Pod range of any GKE cluster that sends telemetry; the default covers ranges GKE assigns automatically."

  validation {
    condition     = length(var.telemetry_ingress_source_ranges) > 0
    error_message = "telemetry_ingress_source_ranges must not be empty: GCP treats a firewall rule without sources as open to all. Set enable_telemetry_ingress = false to disable telemetry ingress."
  }
}

variable "runner_machine_type" {
  type        = string
  default     = ""
  description = "Optional override for the runner's GCE machine type. When empty, the type is read from the Nuon app runner config, falling back to e2-medium."
}

##
## GKE.
##

variable "has_gke_node_pool" {
  type        = bool
  default     = true
  description = "Whether to create a least-privilege service account for GKE node pools. Ignored when gke_node_pool_sa_email names an existing one."
}

variable "gke_node_pool_sa_email" {
  type        = string
  default     = ""
  description = "Email of an existing GKE node pool service account. When set, no node-pool service account is created and this email is reported to Nuon instead."
}

##
## Inputs, secrets, and roles.
##

variable "inputs" {
  type        = map(string)
  default     = {}
  description = "Customer-facing install input values keyed by name. Layered over the values the Nuon control plane holds — any value set here wins — and reported back via phone home, where it becomes the install's current inputs. Keys must match inputs the app declares; unknown keys fail the plan, as does a required input that resolves to no value."
}

variable "secrets" {
  type = map(object({
    description = optional(string)
    required    = optional(bool)
    value       = optional(string)
  }))
  default     = {}
  sensitive   = true
  description = "Secret overrides keyed by name, layered over the stack_config data source. Any field set here wins. Use this to supply secret values the control plane does not hold. A secret the app declares required fails the plan if it resolves to no value, as does a key naming a secret the app does not declare."
}

variable "workload_identities" {
  type = map(object({
    policies         = optional(map(list(string)), {})
    permissions      = optional(list(string), [])
    predefined_role  = optional(string, "")
    predefined_roles = optional(list(string), [])
    enabled          = optional(bool, true)
  }))
  default     = {}
  description = "Service accounts for workloads running in the install (bound to Kubernetes service accounts by the app). Same shape as custom_roles and enabled by default, but the runner is never granted permission to impersonate them. A key here takes precedence over the same key served in custom_roles."
}

variable "roles" {
  type        = map(bool)
  default     = {}
  description = "Per-role enable/disable overrides. Break-glass and custom roles are keyed by role name — the full served name or the name without its leading <install-id>- prefix — and a value set here wins over the control plane's enabled flag. The reserved keys provision, maintenance, and deprovision disable an operation role; disabling one prevents Nuon from performing that operation on the install until it is re-enabled and applied. Unknown keys fail the plan."
}
