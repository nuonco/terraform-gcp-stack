# terraform-gcp-stack

Terraform module for provisioning a [Nuon](https://nuon.co) install stack in GCP. It is meant to be applied by a customer against their own GCP project. It provisions a dedicated VPC network and a Compute Engine instance to host the Nuon runner. The runner polls the Nuon control plane for jobs and executes them locally by impersonating scoped service accounts.

## Usage

Import the Nuon Stack provider, then provide an install ID.
Provide the required inputs and secrets, and optionally enable or disable roles.

```hcl
provider "google" {
  project = "my-project"
  region  = "us-central1"
}

provider "stack" {}

module "gcp_stack" {
  source  = "nuonco/stack/gcp"
  version = "~> 1.0"

  install_id = var.install_id

  inputs = {
    machine_type = "e2-standard-4"
  }

  secrets = {
    license_key = { value = var.license_key }
  }

  roles = {
    "break-glass" = true
  }
}
```

The stack is provisioned into whatever project and region the `google` provider is configured with, and that target is reported back to Nuon by phone home. The `project_id` and `region` variables exist only to override it, which is rarely what you want: pointing them somewhere other than the provider provisions into one project while naming another in the outputs and phone-home payload.

## Architecture

![GCP install stack architecture](https://raw.githubusercontent.com/nuonco/terraform-gcp-stack/main/docs/architecture.svg)

## Resources

- **APIs** (`services.tf`) – Enables the project services the stack and its workloads need (Compute, IAM, Secret Manager, GKE, Cloud DNS, Artifact Registry, Cloud SQL, Storage, and more). None are disabled on destroy: the customer may have enabled them independently of Nuon.
- **VPC & subnets** (`modules/network`) – A dedicated custom-mode VPC with regional public, private, and runner subnets (all with Private Google Access enabled), a Cloud Router, and a Cloud NAT covering all subnets for outbound internet access.
- **Firewall rules** (`modules/network`) – All TCP/UDP/ICMP traffic allowed from `10.128.0.0/16` (a superset of the three subnets); all egress allowed to `0.0.0.0/0`. Telemetry ingress (`telemetry.tf`) adds TCP 4318 to the runner from `telemetry_ingress_source_ranges` and Google health checks. No inbound-from-internet rule exists.
- **Runner** (`modules/runner`) – An instance template + single-instance managed instance group (zone `<region>-a`, proactive replace on update) running Ubuntu 24.04 with a 30 GB pd-balanced boot disk and no external IP. The instance runs as the runner service account with `cloud-platform` scope. Set `runner_enabled = false` to skip these resources.
- **IAM** (`iam.tf`) –
  - **Runner service account** with a custom role granting `compute.instances.get`, so the control plane can verify the instance's identity during runner auth. The runner holds no standing workload permissions itself.
  - **Operation service accounts**, each granting the runner `roles/iam.serviceAccountTokenCreator` so it can impersonate them per-job. Permissions come from custom roles (one per named policy) and/or predefined roles (e.g. `roles/editor`). Each is created only if the app config grants it permissions:
    - **provision** – used by provision workflows and secret syncs
    - **maintenance** – used by everything else (the default)
    - **deprovision** – used by deprovision workflows
  - **Break-glass service accounts** – optional, created from the roles the control plane serves and gated on `enabled`.
  - **Custom service accounts** – optional app-operation roles, same shape and gating as break-glass roles.
  - **Workload identity service accounts** – optional, from `workload_identities`. Created like custom service accounts and reported under `workload_identities` in phone home, but the runner is never granted permission to impersonate them; the app binds them to Kubernetes service accounts. A key in `workload_identities` takes over the custom role with the same key without recreating its service account.
  - **GKE node pool service account** – a least-privilege SA for GKE nodes (logging, monitoring, Artifact Registry read), created by default; pass `gke_node_pool_sa_email` to use an existing one instead, or set `has_gke_node_pool = false` to skip it.
- **Secrets** (`secrets.tf`) – Secret Manager entries named `<install-id>-<name>` for auto-generated secrets (63-char random values) and customer-provided secrets, plus an **empty** `<install-id>-telemetry-export-config` secret whose value the customer uploads out-of-band.
- **Custom stacks** (`custom_stacks.tf`) – Instantiates supported curated modules selected by the app config. Module parameters are validated before apply, and outputs are reported under `custom_nested_stacks.<name>.outputs`.
- **Phone home** (`phone_home.tf`) – A `stack_phone_home` resource that reports provisioning results and the effective install inputs back to Nuon. Its preconditions are where unknown or missing inputs, secrets, and roles fail the plan.

> [!NOTE]
> Because service account IDs are capped at 30 characters and don't support labels, the break-glass and custom SAs are named by a deterministic hash of the install ID and role name; the legible role name lives in the SA's display name and description.

## Custom stack upgrades

Migrate Terraform state before moving an existing curated stack from the classic `install-stacks/gcp` module to this module. The inner address remains `module.custom_bucket["<name>"].google_storage_bucket.main`, but its caller-module prefix changes. Use a root-module `moved` block or `terraform state mv` with the addresses from `terraform state list`.

Custom buckets default `force_destroy` to `false`, so a missed state migration cannot silently delete a non-empty bucket. Renaming a stack or changing its curated module is a replacement and requires an explicit data-migration plan.

## Custom stack catalog

| Module            | Parameters                                             | Outputs                                  |
| ----------------- | ------------------------------------------------------ | ---------------------------------------- |
| `bucket`          | `location`, `force_destroy`, `versioning`              | `name`, `url`, `self_link`               |
| `cloudsql`        | `tier`, `database_version`, `disk_size`, `db_name`, `db_user`, `deletion_protection`, `availability_type` | `DBEndpoint`, `DBPort`, `DBUser`, `DBName`, `connection_name`, `instance_name` |
| `dns`             | `dns_name`, `visibility`, `description`, `force_destroy` | `name`, `name_servers`, `managed_zone_id` |
| `kms`             | `location`, `rotation_period`                          | `id`, `key_ring`, `name`                 |
| `service_account` | `display_name`, `description`                          | `email`, `unique_id`, `name`             |

An empty `custom_stacks` list is an explicit no-op and creates no curated-module resources.

Cloud SQL uses the install's `db_password` Secret Manager secret for the database user. That value is not a stack parameter and is never included in module outputs.

Cloud KMS key rings and keys cannot be deleted from GCP. The `kms` module gives each apply a state-backed suffix so an
install can be destroyed and applied again without an `AlreadyExists` failure, but previously created KMS resources
remain in the project. Their output IDs must not be treated as stable across a destroy and re-apply.

Rendered config parameters are applied first and install-input parameters override them. Terraform cannot turn a runtime stack `index` into per-instance graph edges: a `for_each` module cannot reference earlier instances of itself, and references in both directions between module collections form a cycle even when a runtime condition selects only one direction. This catalog currently has no output name that matches another module's accepted parameter name, so it does not add fake sequential dependencies or implicit output wiring.

## Network topology

| Network        | CIDR            | Scope    | Notes                                          |
| -------------- | --------------- | -------- | ---------------------------------------------- |
| VPC            | custom mode     | global   | no auto-created subnets                        |
| Public subnet  | `10.128.0.0/24` | regional | for internet-facing resources (load balancers) |
| Private subnet | `10.128.1.0/24` | regional | for workload infra (e.g. GKE)                  |
| Runner subnet  | `10.128.2.0/24` | regional | hosts the runner instance                      |

- Unlike AWS, GCP subnets are **regional**, so there is one subnet per tier rather than one per availability zone. Zonal redundancy comes from GCP's regional fabric, not from subnet layout.
- A single **Cloud NAT** (auto-allocated IPs) attached to the Cloud Router provides outbound internet access for **all** subnets — there is no public/private routing split; "public" vs "private" is a naming convention consumed by downstream components.
- All subnets have **Private Google Access** enabled, so instances without external IPs can still reach Google APIs (Secret Manager, Compute, Artifact Registry) directly.
- The network module gates its `runner_subnet_id` output on the Cloud NAT, so the runner instance cannot boot before its outbound route exists.
- The runner requires no inbound connectivity; for the outbound destinations it must reach, see [Runners](https://docs.nuon.co/concepts/runners).

## Private telemetry ingress

A private OTLP/HTTP load balancer on port 4318 is created by default when `runner_enabled = true`. Set `enable_telemetry_ingress = false` to opt out. Nuon's install telemetry setting must also be enabled for collection.

Clients must be in the same region. The firewall accepts them from `telemetry_ingress_source_ranges` (`10.0.0.0/8` by default), which covers GKE Pods: their traffic keeps its Pod IP, and GKE assigns Pod ranges from `10.0.0.0/8` outside the stack subnets. To narrow it, set the variable to the cluster's Pod range; the stack subnets stay allowed. Set it too if your Pod range is outside `10.0.0.0/8`.

The endpoint uses plaintext HTTP without authentication, so any workload in an allowed range can send to it.

Use `module.gcp_stack.telemetry_endpoint`, or `{{ .nuon.install_stack.outputs.telemetry_endpoint }}` in Nuon app components, as `OTEL_EXPORTER_OTLP_ENDPOINT` with protocol `http/protobuf`. The URL is stable across runner replacements and empty when ingress or the runner is disabled.

## Runner authentication

On GCP, the runner authenticates with its **instance identity**. The init script runs `runner mng fetch-token`, which POSTs a Google-signed identity token to `/v1/runner-auth/gcp`. No API token is provisioned or stored in instance metadata.

The bootstrap process is as follows.

1. The startup script exports `NUON_RUNNER_ID`, `NUON_RUNNER_API_URL`, and `NUON_INSTALL_ID`, then downloads and runs the init script, retrying until it succeeds (the script is idempotent).
1. The same values are also set as instance metadata (`nuon_runner_id`, `nuon_runner_api_url`, `nuon_install_id`) — the GCP mirror of the AWS module's instance tags.
1. The runner service account holds `compute.instances.get` so the control plane can independently read the instance's `nuon_runner_id` metadata when verifying the runner's identity.

## License

[MIT](./LICENSE)
