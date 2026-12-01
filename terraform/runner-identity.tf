# =============================================================================
# EKS Pod Identity for the TRUSTED runner service account.
#
# Scope: what the RUNNER itself needs, not what jobs need. Right now that is
# read/write on the build cache bucket and nothing else. Anything a job needs
# belongs on the OIDC job role in github-oidc.tf.
#
# There is deliberately NO equivalent for the untrusted namespace. The
# untrusted tier has no association, no role and no mounted service account
# token — see docs/isolation.md.
# =============================================================================

# Pod Identity trust policy. Two things people get wrong:
#   - the principal is the service pods.eks.amazonaws.com, NOT an OIDC
#     federated principal (that is IRSA, a different mechanism)
#   - sts:TagSession is REQUIRED alongside sts:AssumeRole. Omit it and the
#     association exists, the pod gets no credentials, and the error surfaces
#     deep in the SDK rather than anywhere obvious.
data "aws_iam_policy_document" "pod_identity_assume" {
  statement {
    sid     = "EKSPodIdentity"
    effect  = "Allow"
    actions = ["sts:AssumeRole", "sts:TagSession"]

    principals {
      type        = "Service"
      identifiers = ["pods.eks.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "runner" {
  name               = "${var.cluster_name}-arc-runner"
  description        = "Trusted ARC runner pods. Build cache access only; job permissions live on the OIDC job role."
  assume_role_policy = data.aws_iam_policy_document.pod_identity_assume.json
}

resource "aws_eks_pod_identity_association" "runner" {
  cluster_name    = var.cluster_name
  namespace       = var.runner_namespace
  service_account = var.runner_service_account
  role_arn        = aws_iam_role.runner.arn
}

# -----------------------------------------------------------------------------
# Build cache bucket.
#
# Ephemeral runners mean a cold layer cache on every job — that is the price of
# the isolation, and the answer is a remote cache rather than persistent
# runners. Persistence is exactly what you gave up to get one-job-per-pod.
# -----------------------------------------------------------------------------
resource "aws_s3_bucket" "cache" {
  bucket = "${var.cluster_name}-arc-build-cache-${data.aws_caller_identity.current.account_id}"
}

resource "aws_s3_bucket_public_access_block" "cache" {
  bucket                  = aws_s3_bucket.cache.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_server_side_encryption_configuration" "cache" {
  bucket = aws_s3_bucket.cache.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

# No versioning: this is a cache. Versioning would retain every superseded
# layer and quietly turn a cache into a bill.
resource "aws_s3_bucket_lifecycle_configuration" "cache" {
  bucket = aws_s3_bucket.cache.id

  rule {
    id     = "expire-cache"
    status = "Enabled"
    filter {}

    expiration {
      days = var.cache_retention_days
    }

    abort_incomplete_multipart_upload {
      days_after_initiation = 1
    }
  }
}

data "aws_iam_policy_document" "runner_cache" {
  statement {
    sid       = "ListCacheBucket"
    effect    = "Allow"
    actions   = ["s3:ListBucket"]
    resources = [aws_s3_bucket.cache.arn]
  }

  statement {
    sid    = "ReadWriteCacheObjects"
    effect = "Allow"
    actions = [
      "s3:GetObject",
      "s3:PutObject",
      "s3:DeleteObject",
      "s3:AbortMultipartUpload",
    ]
    # Objects only. Scoping to /* and not the bucket ARN keeps bucket-level
    # operations out of reach.
    resources = ["${aws_s3_bucket.cache.arn}/*"]
  }
}

resource "aws_iam_policy" "runner_cache" {
  name        = "${var.cluster_name}-arc-runner-cache"
  description = "Read/write the ARC build cache bucket objects."
  policy      = data.aws_iam_policy_document.runner_cache.json
}

resource "aws_iam_role_policy_attachment" "runner_cache" {
  role       = aws_iam_role.runner.name
  policy_arn = aws_iam_policy.runner_cache.arn
}
