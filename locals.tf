locals {
  # Deterministic, customer-derived hosting-project ID so a re-apply adopts the
  # same project instead of orphaning a new one. GCP project IDs are 6-30 chars,
  # lowercase; the first 16 hex of the (dash-stripped) customer UUID gives 64
  # bits of entropy (collision-safe at any realistic customer count) while
  # staying within the length limit (prefix is bounded to <=13 chars).
  derived_project_id = "${var.project_id_prefix}-${substr(replace(lower(var.customer_id), "-", ""), 0, 16)}"

  # The project that hosts the WIF pool + service account.
  hosting_project_id = var.project_id != "" ? var.project_id : local.derived_project_id

  # Deny-policy ID, scoped per customer. Deny policies attach to the ORG, and
  # their IDs are unique per attachment point, so a fixed literal would collide
  # whenever two separately-contracted customers target the same org (an
  # enterprise with independent business units). That failure is not benign: the
  # org read bindings and impersonation binding are additive and would apply
  # successfully, so the second customer's boris-reader could end up with
  # org-wide read access while the deny-policy create fails — read access
  # without its guardrail. A customer-derived suffix removes the collision.
  deny_policy_id = "${var.deny_policy_id_prefix}-${substr(replace(lower(var.customer_id), "-", ""), 0, 8)}"

  # Project NUMBER (not ID) — required for the WIF principalSet member.
  hosting_project_number = var.create_project ? google_project.hosting[0].number : data.google_project.hosting[0].number

  # The assumed-role ARNs the provider trusts, as Google's attribute.aws_role
  # mapping presents them (session name dropped). attribute_condition and the
  # impersonation bindings pin exactly these two, never the whole account.
  assumed_role_arn = "arn:aws:sts::${var.vendor_aws_account_id}:assumed-role/${var.gcp_access_role_name}"

  # B.O.R.I.S signs live requests as a per-tenant role, boris-t-<tenant>, where
  # <tenant> is the first 12 hex of the dash-stripped customer_id. Deriving it
  # here keeps the exact-ARN pin without a new input for you to look up.
  tenant_role_name          = "boris-t-${substr(replace(lower(var.customer_id), "-", ""), 0, 12)}"
  tenant_assumed_role_arn   = "arn:aws:sts::${var.vendor_aws_account_id}:assumed-role/${local.tenant_role_name}"
  trusted_assumed_role_arns = [local.assumed_role_arn, local.tenant_assumed_role_arn]
  trusted_role_names        = [var.gcp_access_role_name, local.tenant_role_name]

  # CEL mapping applied to the AWS WIF provider. Google's standard
  # attribute.aws_role mapping: the assumed-role ARN normalized to drop the
  # session name, so every session of the role maps to one stable value.
  #
  # This one must keep dropping the session name. It is what attribute_condition
  # pins and what the impersonation bindings' principalSets address — fold the
  # session name in here and every B.O.R.I.S call stops matching.
  aws_role_mapping = "assertion.arn.contains('assumed-role') ? assertion.arn.extract('{account_arn}assumed-role/') + 'assumed-role/' + assertion.arn.extract('assumed-role/{role_name}/') : assertion.arn"

  # The subject, by contrast, keeps the session name. google.subject is what
  # lands in your Cloud Audit Logs, so this is the whole of the attribution:
  # without it every read from every conversation is one indistinguishable
  # principal. Nothing keys off the subject — not the condition, not the
  # bindings — so widening it here changes what is logged and nothing else.
  #
  # google.subject is capped at 127 bytes. "arn:aws:sts::<12 digits>:assumed-role/"
  # is 39 bytes and a "/" follows the role, so the session name gets
  # 127 - 40 - length(role name): 68 for boris-ai-gcp-access, 67 for the 20-byte
  # tenant role — both above the 64 AWS itself allows.
  aws_subject_mapping = "assertion.arn"

  # Session name on its own, so a condition or log filter can address it without
  # re-parsing the ARN. Extracted against each pinned role name, which is exact —
  # the generic "everything after assumed-role/" form would also capture the role.
  aws_session_name_mapping = join(" : ", concat(
    [for r in local.trusted_role_names : "assertion.arn.contains('assumed-role/${r}/') ? assertion.arn.extract('assumed-role/${r}/{session_name}')"],
    ["''"],
  ))

  # One federated principal per trusted role (never pool-wide). principalSet
  # matches an attribute value exactly, so each role needs its own binding.
  wif_principals = {
    gcp_access = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.boris.name}/attribute.aws_role/${local.assumed_role_arn}"
    tenant     = "principalSet://iam.googleapis.com/${google_iam_workload_identity_pool.boris.name}/attribute.aws_role/${local.tenant_assumed_role_arn}"
  }

  # Required APIs on the hosting project. STS is required for the WIF token
  # exchange; serviceusage is required to read enabled-API state.
  #
  # cloudcli and container back the live-access tools: cloudcli is the Cloud CLI
  # Execution API behind run_gcloud_command, and container hosts the GKE managed
  # MCP server behind the live Kubernetes reads. Both are onboarding gates — the
  # tools return a permission error, not a feature-disabled message, when they
  # are missing.
  #
  # Enablement is eventually consistent, ~1 minute observed during the spike, and
  # a stale denial looks exactly like a missing grant. Treat the first live call
  # after an apply as settle-and-retry rather than a verdict.
  #
  # cloudcli is a Preview API and is not covered by the Cloud TOS — see the
  # "Live access" section of the README before enabling it in a regulated estate.
  required_apis = [
    "cloudasset.googleapis.com",
    "cloudcli.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "container.googleapis.com",
    "iam.googleapis.com",
    "iamcredentials.googleapis.com",
    "sts.googleapis.com",
    "serviceusage.googleapis.com",
  ]

  # Sensitive data-plane permissions blocked by the org deny policy. The base set
  # is var.denied_permissions (overridable, defaulted in variables.tf) plus any
  # customer-supplied additions.
  denied_permissions = concat(var.denied_permissions, var.additional_denied_permissions)

  # Full org-role set granted to boris-reader.
  org_roles = concat(var.org_viewer_roles, var.additional_org_roles)

  # A trailing slash is a natural paste, and would otherwise render the
  # registration URL with a double slash. Gateways commonly 404 that path, and a
  # 404 is terminal in the retry loop below — so a stray character would surface
  # as "registration was rejected, check the module inputs" rather than as the
  # typo it is.
  registration_endpoint = trimsuffix(var.registration_endpoint, "/")

  # The declared regions in the form B.O.R.I.S itself stores: deduplicated and
  # sorted. The endpoint canonicalises anyway, so this changes nothing about
  # what is registered — it makes the value *stable*, which matters because it
  # is also a registration trigger. Without it, reordering the list in your
  # tfvars would re-fire the PUT and re-register identical values.
  #
  # sort and distinct cannot introduce a character the variable's per-element
  # validation did not already allow, so what was validated and what is sent
  # here are the same set of strings. That equivalence is the whole of the
  # shell-safety argument for this field — see the validation in variables.tf.
  active_regions = sort(distinct(var.active_regions))

  # Registration request body. The organization is NOT in here: it is the tenant
  # and travels in the path, so duplicating it would create two sources for one
  # value. Built with jsonencode rather than a hand-written string so quoting is
  # the encoder's problem, and single-quoted in the shell command — jsonencode
  # emits double quotes and never single ones, so the two cannot collide.
  #
  # That last point does not extend to the *values*. jsonencode escapes a double
  # quote and leaves a single quote alone, so a single quote inside any value
  # would close the shell string early. Every value here is therefore
  # constrained by variable validation to a charset that has no single quote in
  # it — for active_regions, which is customer-supplied free text in a way the
  # others are not, that validation is the only such control.
  registration_body = jsonencode({
    project_number        = local.hosting_project_number
    service_account_email = google_service_account.boris_reader.email

    # The hosting project's ID, not its number. B.O.R.I.S publishes it as
    # execution_project, which its live GCP tools require: those tools bill and
    # attribute API calls to a project, and the number is not accepted there.
    # Optional on the endpoint, because modules older than this one do not send
    # it and requiring it would break their next apply — but a registration
    # without it cannot be used for live access, so send it.
    hosting_project_id = local.hosting_project_id

    # Where you actively deploy workloads. Required by the endpoint, with at
    # least one entry: it scopes what the memory scrape retains, and it does not
    # restrict what B.O.R.I.S reads. A JSON array rather than the
    # comma-separated string the AWS module sends — the published document is a
    # cross-repo contract, and JSON carries the structure there.
    active_regions = local.active_regions
  })
}
