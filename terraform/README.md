# terraform

The AWS side: identities for runners and for jobs, the GitHub App secret
container, and a build cache bucket.

Deliberately small. Most of what makes this setup work is Kubernetes
configuration, not IAM.

## What it creates

| Resource | Why |
|---|---|
| GitHub OIDC provider | lets jobs exchange a GitHub token for a role |
| `<cluster>-gha-job` role | **job-level** AWS access, scoped by `sub` claim |
| `<cluster>-arc-runner` role | **runner-level** access via Pod Identity — cache only |
| Pod Identity association | binds that role to the trusted runner service account |
| `<cluster>/arc/github-app` secret | container for the GitHub App credentials |
| `<cluster>-arc-github-app-read` policy | attach to your ESO identity |
| `<cluster>-arc-build-cache-<account>` bucket | remote cache; ephemeral runners have none |

## What it assumes already exists

- An EKS cluster with the **EKS Pod Identity Agent** addon installed. Without
  it the association is created and silently does nothing.
- Karpenter, with a node role named `KarpenterNodeRole-<cluster_name>` — see
  `policy/karpenter-nodepools.yaml`.
- External Secrets Operator, with a `ClusterSecretStore` able to read Secrets
  Manager in this account.

## Two identities, and which to use

This is the decision worth understanding before you apply anything.

**`<cluster>-arc-runner`** (Pod Identity) is attached to the runner pod, so
**every job on that scale set inherits it**. Least privilege is therefore
impossible to express: the role has to be the union of what every job needs.
Keep it to what the runner itself needs — here, the build cache.

**`<cluster>-gha-job`** (GitHub OIDC) is assumed by a job, with a trust policy
scoped to a repository, branch or environment. The runner needs no AWS
identity for this to work at all.

**Default to the OIDC role.** In a workflow:

```yaml
permissions:
  id-token: write        # required, and easy to forget
  contents: read
steps:
  - uses: aws-actions/configure-aws-credentials@v4
    with:
      role-to-assume: arn:aws:iam::111122223333:role/ci-runners-euc1-gha-job
      aws-region: eu-central-1
```

Omit `id-token: write` and the job cannot mint an OIDC token. The error does
not mention permissions.

## The untrusted tier is absent on purpose

There is no role, no association and no variable for the untrusted namespace.
An untrusted runner executes pull requests from forks; giving it an AWS
identity defeats the tier. If a job needs AWS access it is a trusted job and
belongs on a different scale set.

## Apply

```bash
cp terraform.tfvars.example terraform.tfvars
# edit — particularly oidc_allowed_subjects
terraform init
terraform plan
terraform apply
```

Then set the GitHub App credentials, which Terraform deliberately does not
manage (state is a plaintext copy of everything it holds):

```bash
aws secretsmanager put-secret-value \
  --secret-id "$(terraform output -raw github_app_secret_name)" \
  --secret-string "$(jq -n \
      --arg id "$APP_ID" \
      --arg inst "$INSTALLATION_ID" \
      --rawfile key ./private-key.pem \
      '{github_app_id:$id, github_app_installation_id:$inst, github_app_private_key:$key}')"

rm ./private-key.pem
```

The App needs **Actions: read** and **Administration: read & write** on the
org. Runner registration sits under Administration, which catches people out.

## Before you apply, read this

`oidc_allowed_subjects` is the one input where a mistake is serious. Omitting
the `sub` condition — or wildcarding it — means **any repository on GitHub**
can assume the job role. The OIDC provider only proves "a GitHub Actions job
asked"; `sub` proves *which* job.

There are two guards in `variables.tf`: an empty list is rejected, and a bare
`*` is rejected. Neither can catch `repo:example-org/*`, which is valid
Terraform and a bad idea — it grants the role to every repository in the org,
including ones created later by anyone with repo-create permission.

Enumerate repositories. Prefer `environment:` subjects, because a GitHub
environment can require manual approval before a token is minted at all.
