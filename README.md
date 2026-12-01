# arc-on-eks

**Self-hosted GitHub Actions runners on EKS — ephemeral, scaled to zero, and safe to point at pull requests from forks.**

GitHub's hosted runners are fine until you need one of three things: access to private network resources, control over the machine image, or AWS credentials that aren't long-lived secrets in a repository. At that point you run your own, and Actions Runner Controller (ARC) is how you run them on Kubernetes.

The ARC quickstart gets you a runner in ten minutes. It does not tell you what to do about the fact that **a self-hosted runner executing a pull request from a fork is arbitrary code from a stranger running inside your VPC.** That question is most of this repository.

---

## Architecture

```
GitHub Actions service
        │  (long-poll, outbound only — no inbound webhook, no public endpoint)
        ▼
┌──────────────────────────────────────────────────────────────────┐
│ EKS cluster                                                      │
│                                                                  │
│  ns: arc-systems                                                 │
│    gha-runner-scale-set-controller ──┐                           │
│                                      │ creates ephemeral pods    │
│  ns: arc-runners-trusted             │                           │
│    listener ──────────────────────────┤                          │
│    runner pod (1 job, then destroyed) │                          │
│      ├─ Pod Identity → scoped AWS role                           │
│      └─ Karpenter NodePool: trusted (on-demand, taint)           │
│                                      │                           │
│  ns: arc-runners-untrusted           │                           │
│    listener ──────────────────────────┘                          │
│    runner pod (1 job, then destroyed)                            │
│      ├─ NO AWS identity                                          │
│      ├─ NetworkPolicy: egress to GitHub + ECR only               │
│      ├─ IMDS blocked                                             │
│      └─ Karpenter NodePool: untrusted (separate nodes, taint)     │
└──────────────────────────────────────────────────────────────────┘
```

Two properties fall out of this shape and both matter:

**Outbound only.** The scale-set listener long-polls GitHub. There is no inbound webhook, no public load balancer, no ingress rule. The cluster's attack surface from GitHub's side is zero.

**One job per pod.** Scale-set runners are ephemeral by default — a pod accepts exactly one job and is then destroyed. No state, no credentials, no cached layers survive between jobs, so one repository's job cannot leave anything behind for the next.

---

## What's in here

```
helm/
  controller/            umbrella chart pinning gha-runner-scale-set-controller
  runner-set/            umbrella chart pinning gha-runner-scale-set
    values.yaml          shared base — containerMode, security context, hooks
    values-small.yaml    ─┐
    values-medium.yaml    │ one release per size; the release name becomes
    values-large.yaml     │ the runs-on label
    values-xlarge.yaml   ─┘
    values-untrusted.yaml   fork PRs — no cloud identity, no containerMode
argocd/
  runner-sets-appset.yaml   matrix ApplicationSet: cluster x size
policy/
  namespaces.yaml           Pod Security Standards per tier
  networkpolicy-untrusted.yaml   default-deny egress + allowlist
  karpenter-nodepools.yaml  tainted node tiers; IMDS hop limit
.github/workflows/
  isolation-test.yml        asserts the untrusted tier is actually isolated
docs/
  gotchas.md                five things that cost real time — read this one
  isolation.md              the threat model, attacker-ordered
```

Plus `terraform/` — the two IAM identities, the GitHub App secret container, and a build cache bucket. See [`terraform/README.md`](terraform/README.md).

**Still to come** (listed so the gap is explicit): cold-start measurements.

---

## Quick start

Prerequisites: an EKS cluster, Karpenter, and a GitHub App with `Actions: read` and `Administration: read & write` on the target org.

```bash
# 1. Controller
helm install arc \
  --namespace arc-systems --create-namespace \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller \
  -f helm/controller/values.yaml

# 2. GitHub App credentials (one secret per runner namespace)
kubectl create secret generic github-app \
  --namespace arc-runners-trusted \
  --from-literal=github_app_id=$APP_ID \
  --from-literal=github_app_installation_id=$INSTALLATION_ID \
  --from-file=github_app_private_key=./private-key.pem

# 3. Trusted scale set — the Helm release name becomes the runs-on label
helm install trusted \
  --namespace arc-runners-trusted \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  -f helm/trusted/values.yaml
```

```yaml
# then, in any workflow in the org:
jobs:
  build:
    runs-on: arc-small
```

---

## Runner sizes

Rather than one runner shape and hoping, there's a size ladder. A developer picks capacity with `runs-on:` and never thinks about nodes.

| `runs-on:` | min | max | CPU req → limit | Memory req → limit | Work PVC |
|---|---:|---:|---|---|---:|
| `arc-small` | 1 | 50 | 500m → 1 | 512Mi → 1Gi | 10Gi |
| `arc-medium` | 1 | 30 | 1 → 2 | 2Gi → 4Gi | 20Gi |
| `arc-large` | 0 | 20 | 2 → 4 | 4Gi → 8Gi | 30Gi |
| `arc-xlarge` | 0 | 10 | 4 → 8 | 8Gi → 16Gi | 50Gi |

Two deliberate choices in that table.

**`minRunners` is 1 for small and medium, 0 for large and xlarge.** The cheap sizes keep a warm runner so the common case has no cold start. The expensive sizes scale to zero, because an idle xlarge costs more than the cold start it saves.

**`maxRunners` falls as size rises.** It's the real cost ceiling — an xlarge pins most of a node, so ten of them is already a lot of compute. Requests control packing; `maxRunners` controls the bill.

Adding a size is one entry in the ApplicationSet's list plus one values file. Adding a cluster is one entry. Neither touches the chart.

---

## The isolation model

This is the part worth reading.

### The threat

`pull_request` from a fork is relatively safe: `GITHUB_TOKEN` is read-only and repository secrets are not exposed. The danger is **`pull_request_target`**, which runs in the *base* repository's context with secrets available and a writable token. It checks out the base ref by default — but a workflow that explicitly checks out `github.event.pull_request.head.sha` under `pull_request_target` executes the contributor's code with full access to your secrets. This is the "pwn request" pattern and it is depressingly common.

On GitHub-hosted runners the blast radius is one throwaway VM. On a self-hosted runner inside your VPC, it is your VPC.

### The controls

**1. Separate scale sets on separate nodes.** Fork PRs target a different `runs-on` label, in a different namespace, on a dedicated Karpenter `NodePool` with a taint only untrusted runners tolerate. A container escape lands the attacker on a node with no trusted workloads on it.

**2. No AWS identity on the untrusted set.** No Pod Identity association, no IRSA annotation, no service account token that maps to anything. Jobs that need AWS access are by definition trusted jobs.

**3. Block IMDS.** This is the control people miss. A pod on an EC2 node can reach `169.254.169.254` and request credentials for the **node instance role** — which in a Karpenter cluster can pull from ECR, describe instances, and more. Two layers:

- Set `httpPutResponseHopLimit: 1` on the node's instance metadata options, so a request originating in a pod (one network hop further out) is dropped by IMDSv2.
- Add a `NetworkPolicy` or host firewall rule denying egress to `169.254.169.254/32` from runner namespaces.

Do both. The hop limit is the real control; the NetworkPolicy is the one you can prove in a test.

**4. Egress allowlist.** The untrusted namespace gets a `NetworkPolicy` permitting egress to GitHub's API and ECR, and nothing else. No reaching RDS, no reaching the Kubernetes API, no reaching your internal services.

**5. No privileged containers.** `containerMode: dind` runs a privileged Docker-in-Docker sidecar. Privileged plus untrusted code is a container escape waiting to happen. The untrusted set uses `containerMode: kubernetes`, or builds with a rootless builder.

**6. Ephemeral runners.** Already the default in scale-set mode, and it's load-bearing. Verify it stays on.

Full write-up with the attack walkthrough: [`docs/isolation.md`](docs/isolation.md).

---

## Scale to zero, and what it costs you

`minRunners: 0` means no runner pods when no jobs are queued. The scale-set listener stays running — one small pod per scale set — and long-polls GitHub.

The trade is cold start. A job arriving at an idle scale set waits for:

1. the listener to pick the job up from the long poll
2. the controller to create a runner pod
3. a node to exist for it — if Karpenter has to provision one, that dominates
4. the runner image to pull
5. the runner to register with GitHub and accept the job

> **Measurements:** `docs/cold-start.md` — *to be filled in after measurement. Record p50/p95 for (a) warm node available and (b) Karpenter provisioning a new node, and state how you timed it.* Do not guess these numbers; measure them in your own cluster, because image size and instance type move them a lot.

If cold start matters more than idle cost, options in increasing order of expense: pin the runner image onto nodes with a pre-pull DaemonSet; shrink the runner image; keep a small `minRunners` warm pool; keep a warm node pool with a low-priority placeholder Deployment that Karpenter can evict.

---

## Giving jobs AWS access

There are two ways and the obvious one is usually wrong.

**Runner-level (Pod Identity / IRSA).** The runner pod carries an AWS identity, so every job on that runner inherits it. Simple, and correct for the runner's *own* needs — pulling from ECR, for instance. But it is shared by every job that lands on that scale set, which makes least privilege impossible to express.

**Job-level (GitHub OIDC).** `aws-actions/configure-aws-credentials` exchanges GitHub's OIDC token for a role, with a trust policy that can be scoped to a specific repository, branch, or environment. The runner needs no AWS identity at all.

**Prefer OIDC for anything a job does.** Use Pod Identity only for infrastructure the runner itself needs. This repo wires both so the difference is visible, and the trusted scale set's Pod Identity role holds exactly one thing: read/write on the build cache bucket.

The trap on the OIDC side is the trust policy. Omit the `sub` condition, or wildcard it, and **any repository on GitHub** can assume your role — the provider only proves "a GitHub Actions job asked", `sub` proves *which* job. `terraform/variables.tf` rejects an empty subject list and a bare `*`, but nothing can catch `repo:your-org/*`, which is valid and grants the role to every repository in the org including ones that do not exist yet. Enumerate repositories; prefer `environment:` subjects so GitHub can require approval before a token is minted.

---

## Karpenter notes

**Consolidation will kill a running job.** Karpenter sees a node it can consolidate and drains it; your 40-minute integration test dies at minute 38. Set `karpenter.sh/do-not-disrupt: "true"` on runner pods. The scale-set chart lets you add pod annotations via `template.metadata.annotations`.

**Spot is a real trade.** Roughly 60–70% cheaper, with a 2-minute interruption notice that is not enough for a long job. Reasonable split: spot for the untrusted set (fork PRs are usually fast and re-runnable), on-demand for trusted jobs that gate merges.

**Separate NodePools with taints** keep trusted and untrusted runners physically apart, and give you different instance types and capacity types per tier.

---

## What this is deliberately bad at

- **Fast cold starts.** Scale-to-zero is the point; sub-10-second job pickup is not achievable this way. If you need that, keep a warm pool and pay for it.
- **Reusing build cache between jobs.** Ephemeral runners mean a cold Docker layer cache every time. Use a remote cache (ECR, S3, BuildKit) rather than trying to make runners persistent — persistence is what you gave up to get isolation.
- **GPU and specialised hardware.** Not covered. It works, but it's a different NodePool and a different cost conversation.
- **Being cheaper than hosted runners at low volume.** A controller, two listeners, Karpenter and a NAT gateway have a floor. The economics turn in your favour at sustained concurrency, or when you need VPC access that hosted runners cannot give you at any price.

---

## Not included, on purpose

Enterprise-level scale sets, multi-cluster federation, autoscaling on queue depth across clusters, and the legacy `RunnerDeployment` / `HorizontalRunnerAutoscaler` API. The legacy mode still works but new deployments should use scale sets.

---

## Running ARC under GitOps

If you drive ARC with Argo CD, there is one failure mode you will hit and it is not obvious: **Argo CD and the ARC controller end up fighting over the ephemeral runner pods.** ARC propagates labels from the scale set onto pods it creates, Argo CD's ownership model is label-based, so Argo CD concludes it owns objects that are created and destroyed once per CI job — and with pruning on, eventually deletes one mid-job.

The fix is `excludeLabelPropagationPrefixes` on the controller, plus blanking the instance label on the scale set, plus `Prune=false`. Full explanation, with the other four things that cost real time, in **[`docs/gotchas.md`](docs/gotchas.md)** — start there if you're debugging rather than building.

---

## References

- [Actions Runner Controller — quickstart](https://docs.github.com/en/actions/hosting-your-own-runners/managing-self-hosted-runners-with-actions-runner-controller/quickstart-for-actions-runner-controller)
- [Security hardening for GitHub Actions](https://docs.github.com/en/actions/security-for-github-actions/security-guides/security-hardening-for-github-actions) — read the self-hosted runner section twice
- [Keeping your GitHub Actions and workflows secure: Preventing pwn requests](https://securitylab.github.com/resources/github-actions-preventing-pwn-requests/)
- [Karpenter disruption controls](https://karpenter.sh/docs/concepts/disruption/)

---

## License

MIT
