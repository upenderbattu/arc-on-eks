# =============================================================================
# Secrets Manager container for the GitHub App credentials ARC authenticates
# with. Terraform creates the CONTAINER; the value is set out of band.
#
# The private key is a credential, and credentials do not belong in Terraform
# state — state is a plaintext copy of everything it manages. `ignore_changes`
# on the value means Terraform never reads it back and never diffs on it.
#
# Set it once, manually, after the first apply:
#
#   aws secretsmanager put-secret-value \
#     --secret-id <output: github_app_secret_name> \
#     --secret-string "$(jq -n \
#         --arg id "$APP_ID" \
#         --arg inst "$INSTALLATION_ID" \
#         --rawfile key ./private-key.pem \
#         '{github_app_id:$id, github_app_installation_id:$inst, github_app_private_key:$key}')"
#
# Then delete the .pem. .gitignore already refuses to commit it, but a file on
# a laptop is still a file on a laptop.
#
# From there External Secrets Operator syncs it into the runner namespaces as
# `arc-github-app`. ARC resolves githubConfigSecret in the RUNNER's namespace,
# so with one shared controller and several runner namespaces it must exist in
# each — a ClusterExternalSecret selecting namespaces by label does that
# without copying material around by hand.
#
# App permissions required on the org: Actions (read), Administration
# (read & write). Self-hosted runner registration lives under Administration,
# which surprises people.
# =============================================================================

resource "aws_secretsmanager_secret" "github_app" {
  name        = "${var.cluster_name}/arc/github-app"
  description = "GitHub App credentials for ARC. Value set out of band; Terraform manages the container only."

  # A short window, not 0. Immediate deletion removes the ability to undo a
  # mistaken destroy, and this secret is cheap to keep for a week.
  recovery_window_in_days = 7
}

resource "aws_secretsmanager_secret_version" "github_app_placeholder" {
  secret_id = aws_secretsmanager_secret.github_app.id

  # Placeholder so ESO has something to read on first sync rather than erroring
  # on a secret with no versions. Replaced by the put-secret-value above.
  secret_string = jsonencode({
    github_app_id              = "PLACEHOLDER"
    github_app_installation_id = "PLACEHOLDER"
    github_app_private_key     = "PLACEHOLDER"
  })

  lifecycle {
    ignore_changes = [secret_string]
  }
}

# IAM policy ESO's service account needs to read it. Attach to whatever
# identity your ESO ClusterSecretStore uses — intentionally not wired here,
# because that identity is part of your ESO installation, not of ARC.
data "aws_iam_policy_document" "github_app_read" {
  statement {
    sid       = "ReadARCGitHubApp"
    effect    = "Allow"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:DescribeSecret"]
    resources = [aws_secretsmanager_secret.github_app.arn]
  }
}

resource "aws_iam_policy" "github_app_read" {
  name        = "${var.cluster_name}-arc-github-app-read"
  description = "Read the ARC GitHub App secret. Attach to the External Secrets Operator identity."
  policy      = data.aws_iam_policy_document.github_app_read.json
}
