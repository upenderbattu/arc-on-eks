# =============================================================================
# GitHub OIDC — the PREFERRED way to give a job AWS credentials.
#
# Jobs exchange GitHub's OIDC token for a role via
# aws-actions/configure-aws-credentials. The runner needs no AWS identity at
# all, and the trust policy is scoped per repository, branch or environment.
#
# Contrast with Pod Identity on the runner (runner-identity.tf): that identity
# is shared by every job that lands on the scale set, so least privilege is
# impossible to express. Use Pod Identity for what the RUNNER needs; use OIDC
# for what a JOB needs.
# =============================================================================

data "aws_caller_identity" "current" {}

# AWS stopped requiring thumbprint verification for well-known IdPs, but the
# argument is still mandatory. Read it from the live endpoint rather than
# pasting a constant that silently goes stale.
data "tls_certificate" "github" {
  count = var.create_github_oidc_provider ? 1 : 0
  url   = "https://token.actions.githubusercontent.com"
}

resource "aws_iam_openid_connect_provider" "github" {
  count = var.create_github_oidc_provider ? 1 : 0

  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = [data.tls_certificate.github[0].certificates[0].sha1_fingerprint]
}

locals {
  github_oidc_provider_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : var.existing_github_oidc_provider_arn
  github_oidc_host         = "token.actions.githubusercontent.com"
}

# -----------------------------------------------------------------------------
# !! THE MISCONFIGURATION THAT MATTERS !!
#
# Both conditions below are load-bearing. Getting either wrong is the single
# most common catastrophic mistake in GitHub-to-AWS OIDC:
#
#   1. Omit the `sub` condition entirely and ANY repository on GitHub — not
#      just yours, anyone's — can assume this role. The OIDC provider only
#      proves "a GitHub Actions job asked"; `sub` is what proves WHICH job.
#
#   2. Omit `aud` and a token minted for a different audience is accepted.
#
# `sub` is matched with StringLike because subjects legitimately need a
# trailing wildcard sometimes (`...:ref:refs/heads/release/*`). That makes a
# wildcard a real grant. `repo:myorg/*` hands the role to every repository in
# the org, including ones created later by anyone with repo-create permission.
#
# Enumerate repositories. Prefer `environment:` subjects, because a GitHub
# environment can require manual approval before the token is minted at all.
# -----------------------------------------------------------------------------
data "aws_iam_policy_document" "github_oidc_assume" {
  statement {
    sid     = "GitHubOIDCScopedToNamedSubjects"
    effect  = "Allow"
    actions = ["sts:AssumeRoleWithWebIdentity"]

    principals {
      type        = "Federated"
      identifiers = [local.github_oidc_provider_arn]
    }

    condition {
      test     = "StringEquals"
      variable = "${local.github_oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }

    condition {
      test     = "StringLike"
      variable = "${local.github_oidc_host}:sub"
      values   = var.oidc_allowed_subjects
    }
  }
}

resource "aws_iam_role" "github_job" {
  name                 = "${var.cluster_name}-gha-job"
  description          = "Assumed by GitHub Actions jobs via OIDC. Scoped by sub claim, not by runner location."
  assume_role_policy   = data.aws_iam_policy_document.github_oidc_assume.json
  max_session_duration = 3600
}

# Deliberately empty of permissions. Attach what a job actually needs, in your
# own code, as narrowly as you can. A role created by the platform and filled
# in by the consumer is the right split — this file should not become the place
# every team's permissions accumulate.
#
# Example:
#   resource "aws_iam_role_policy_attachment" "job_ecr_push" {
#     role       = aws_iam_role.github_job.name
#     policy_arn = aws_iam_policy.ecr_push.arn
#   }
