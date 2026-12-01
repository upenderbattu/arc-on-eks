variable "region" {
  description = "AWS region the EKS cluster lives in."
  type        = string
}

variable "cluster_name" {
  description = "EKS cluster name. Used for Pod Identity associations and resource naming."
  type        = string
}

variable "github_org" {
  description = "GitHub organisation that owns the repositories allowed to assume the job role."
  type        = string
}

variable "runner_namespace" {
  description = <<-EOT
    Namespace holding the TRUSTED runners. Must match the Argo CD destination in
    argocd/runner-sets-appset.yaml.

    The untrusted namespace is deliberately absent from this file: it gets no
    Pod Identity association and no role, which is the point of the tier.
  EOT
  type        = string
  default     = "arc-runners"
}

variable "runner_service_account" {
  description = "Service account the trusted runner pods use. Must match helm/runner-set/values.yaml."
  type        = string
  default     = "arc-runner-sa"
}

variable "oidc_allowed_subjects" {
  description = <<-EOT
    Exact `sub` claims permitted to assume the GitHub OIDC job role. These are
    matched with StringLike, so a `*` here is a real grant — read the warning in
    github-oidc.tf before adding one.

    Format:
      repo:<org>/<repo>:ref:refs/heads/main          a branch
      repo:<org>/<repo>:environment:production       a GitHub environment
      repo:<org>/<repo>:pull_request                 any PR in that repo

    Prefer `environment:` where you can: it lets you require manual approval on
    the GitHub side before the token is ever minted.
  EOT
  type        = list(string)

  validation {
    condition     = length(var.oidc_allowed_subjects) > 0
    error_message = "At least one subject is required. An empty list would mean no one can assume the role, which is almost certainly not what you meant."
  }

  validation {
    condition     = !contains(var.oidc_allowed_subjects, "*")
    error_message = "A bare '*' permits ANY repository on GitHub to assume this role. Refusing."
  }
}

variable "create_github_oidc_provider" {
  description = <<-EOT
    Create the GitHub OIDC provider in this account. An account can only have
    ONE provider per URL, so set this false if something else already created it
    (common in shared accounts) and pass the existing ARN instead.
  EOT
  type        = bool
  default     = true
}

variable "existing_github_oidc_provider_arn" {
  description = "ARN of an existing GitHub OIDC provider. Required when create_github_oidc_provider is false."
  type        = string
  default     = ""
}

variable "cache_retention_days" {
  description = "Days before build cache objects expire. Cache, not backups — keep it short."
  type        = number
  default     = 14
}
