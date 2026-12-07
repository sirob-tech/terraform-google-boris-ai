# Workload Identity Federation: a pool + AWS provider trusting the per-customer
# B.O.R.I.S vendor account, pinned to two roles in it (boris-ai-gcp-access and
# the per-tenant boris-t-<tenant>); a read-only service account; and the
# impersonation bindings that tie them.

resource "google_iam_workload_identity_pool" "boris" {
  project                   = local.hosting_project_id
  workload_identity_pool_id = var.wif_pool_id
  display_name              = "B.O.R.I.S AWS Pool"
  description               = "Allows B.O.R.I.S running on AWS to access this GCP org read-only via WIF."

  depends_on = [google_project_service.required]
}

resource "google_iam_workload_identity_pool_provider" "aws" {
  project                            = local.hosting_project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.boris.workload_identity_pool_id
  workload_identity_pool_provider_id = var.wif_provider_id
  display_name                       = "AWS"
  description                        = "B.O.R.I.S AWS provider"

  aws {
    account_id = var.vendor_aws_account_id
  }

  # aws_role stays normalized because attribute_condition and the impersonation
  # binding both address it. subject and session_name carry the session name so
  # the customer's audit log can tell one conversation from another.
  attribute_mapping = {
    "google.subject"             = local.aws_subject_mapping
    "attribute.aws_role"         = local.aws_role_mapping
    "attribute.aws_session_name" = local.aws_session_name_mapping
  }

  # Account-ID pinning alone trusts EVERY role in the vendor account. Restrict
  # to the two B.O.R.I.S roles, by exact normalized aws_role.
  attribute_condition = join(" || ", [for arn in local.trusted_assumed_role_arns : "attribute.aws_role == '${arn}'"])
}

resource "google_service_account" "boris_reader" {
  project      = local.hosting_project_id
  account_id   = var.service_account_id
  display_name = "B.O.R.I.S Reader"
  description  = "Read-only identity B.O.R.I.S impersonates via Workload Identity Federation."

  # project is a plain string local, so Terraform infers no dependency on the
  # project / API enablement — make it explicit so a first apply with
  # create_project = true does not race ahead of the project or iam API.
  depends_on = [google_project_service.required]
}

# The glue: let each federated principal (scoped to one pinned role, never
# pool-wide) impersonate boris-reader. Without this the whole WIF chain fails.
# The gcp_access key keeps the pre-2.1 binding's address via moved below.
resource "google_service_account_iam_member" "wif_impersonation" {
  for_each = local.wif_principals

  service_account_id = google_service_account.boris_reader.name
  role               = "roles/iam.workloadIdentityUser"
  member             = each.value
}

moved {
  from = google_service_account_iam_member.wif_impersonation
  to   = google_service_account_iam_member.wif_impersonation["gcp_access"]
}
