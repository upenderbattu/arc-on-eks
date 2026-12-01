output "github_job_role_arn" {
  description = "Role for GitHub Actions jobs to assume via OIDC. Use with aws-actions/configure-aws-credentials."
  value       = aws_iam_role.github_job.arn
}

output "runner_role_arn" {
  description = "Role attached to trusted runner pods via EKS Pod Identity."
  value       = aws_iam_role.runner.arn
}

output "github_oidc_provider_arn" {
  description = "GitHub OIDC provider ARN, whether created here or passed in."
  value       = local.github_oidc_provider_arn
}

output "github_app_secret_name" {
  description = "Secrets Manager secret to put the GitHub App credentials into. See github-app-secret.tf."
  value       = aws_secretsmanager_secret.github_app.name
}

output "github_app_read_policy_arn" {
  description = "Attach to your External Secrets Operator identity so it can read the GitHub App secret."
  value       = aws_iam_policy.github_app_read.arn
}

output "cache_bucket" {
  description = "Build cache bucket. Point your remote cache backend at this."
  value       = aws_s3_bucket.cache.bucket
}
