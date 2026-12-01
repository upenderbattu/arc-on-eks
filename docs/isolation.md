# Isolation: running untrusted pull requests on your own infrastructure

GitHub's hosted runners give you a throwaway VM per job. If a contributor's
code does something hostile, the blast radius is that VM and Microsoft's
problem. Move to self-hosted runners and the blast radius becomes your VPC.

This is the threat model and the controls, in the order an attacker would
work through them.

---

## The attack

### `pull_request` from a fork is mostly fine

For a `pull_request` event raised from a fork, GitHub gives the workflow a
read-only `GITHUB_TOKEN` and **does not expose repository secrets**. An
attacker gets arbitrary code execution on the runner, but no credentials from
GitHub's side. On a hosted runner that is nearly harmless. On a self-hosted
runner it is still code execution inside your network — which is the whole
reason this document exists.

### `pull_request_target` is where people get owned

`pull_request_target` runs in the context of the **base** repository: secrets
available, token writable. By default it checks out the base ref, which is
safe. The problem is that it is useless that way — you usually want to do
something with the contributor's changes, so workflows get written like this:

```yaml
on: pull_request_target
jobs:
  build:
    runs-on: self-hosted
    steps:
      - uses: actions/checkout@v4
        with:
          ref: ${{ github.event.pull_request.head.sha }}   # <-- attacker code
      - run: npm install                                    # <-- executes it
```

`npm install` runs the attacker's `package.json` lifecycle scripts, with your
secrets in the environment, on your runner, inside your VPC. GitHub's security
lab calls this a "pwn request" and it is extremely common.

**You cannot fix this from the runner side.** The workflow is the bug. What
the runner side can do is make the consequences small.

### What an attacker does next

Given code execution on a self-hosted runner, the standard progression is:

1. **Ask IMDS for credentials.** `curl 169.254.169.254` for the node instance
   role. On a Karpenter cluster that role can pull from ECR and describe EC2,
   and is often broader.
2. **Ask the pod identity endpoint.** `169.254.170.23` for EKS Pod Identity,
   or the IRSA token at
   `/var/run/secrets/eks.amazonaws.com/serviceaccount/token`.
3. **Use the Kubernetes service account.** If a token is mounted, see what it
   can do. If the runner can create pods, create a privileged one with a
   `hostPath` mount of `/` and escape to the node.
4. **Move laterally.** Scan RFC1918 for databases, internal APIs, the
   metadata of other services.
5. **Persist.** Leave something behind on the node for the next job.

Every control below maps to one of those steps.

---

## The controls

### 1. Separate scale sets on separate nodes

Fork PRs target `runs-on: arc-untrusted`, which is a different Helm release in
a different namespace, scheduled onto a Karpenter NodePool tainted
`trust-tier=untrusted`. Trusted runners tolerate only the trusted taint.

An attacker who escapes the container lands on a node with no trusted
workloads and no trusted credentials on it. Node expiry is 8h rather than
168h, so persistence on the node has a short half-life.

→ `policy/karpenter-nodepools.yaml`, `helm/runner-set/values-untrusted.yaml`

### 2. No cloud identity at all

No Pod Identity association, no IRSA annotation, no role. Jobs that need AWS
access are by definition trusted jobs and belong on a different scale set.

This is also why job-level credentials via GitHub OIDC are preferable in
general: the trust policy is scoped to a repository and branch, so even a
trusted runner does not need a standing role.

**Blocks step 2.**

### 3. Block IMDS — twice

The control people forget, and the highest-impact one.

**Hop limit.** `metadataOptions.httpPutResponseHopLimit: 1` on the
`EC2NodeClass`. IMDS replies carry a TTL; a reply to the host needs one hop, a
reply to a pod needs two because it crosses the container bridge. Set the
limit to 1 and pod-originated requests get a reply that expires in transit.

**NetworkPolicy.** Deny egress to `169.254.0.0/16`, which covers IMDS
(`169.254.169.254`) and the Pod Identity agent (`169.254.170.23`).

Both, because the hop limit does not help against a `hostNetwork` pod — that
pod is on the host network, so one hop is enough. The restricted Pod Security
Standard on the namespace is what stops `hostNetwork` being set, which is why
all three overlap.

**Blocks step 1.**

### 4. No service account token, no pod-create

`automountServiceAccountToken: false`, and a service account with no
`RoleBinding` anywhere.

This is why the untrusted tier runs with **no `containerMode`**. Trusted
runners use `containerMode: kubernetes` — nothing privileged, which is good —
but it works by having the runner call the API server to create a job pod,
which requires create-pod permission in the namespace. Grant that to a
stranger and they craft a pod spec with a `hostPath` mount and own the node.

With no `containerMode`, job steps run directly in the runner container and
the API server is never contacted. Workflows declaring `container:` or
`services:` fail on this tier. For fork PRs that is an acceptable trade.

**Blocks step 3.**

### 5. Egress allowlist

Default-deny egress in the namespace, then allow only DNS to the cluster
resolver and TCP 80/443 to public addresses, with `169.254.0.0/16`, `10/8`,
`172.16/12` and `192.168/16` carved out.

The runner can reach GitHub and a package registry. It cannot reach your RDS,
your internal services, or the Kubernetes API.

**Blocks step 4.**

> **This one fails silently.** Stock EKS with the VPC CNI does **not** enforce
> NetworkPolicy unless network policy support is enabled on the CNI addon, or
> you run Calico or Cilium. Apply the manifests to a cluster without
> enforcement and you get the appearance of a control and none of the effect.
> Verify, do not assume — see "Testing it" below.

### 6. Restricted Pod Security Standard

`pod-security.kubernetes.io/enforce: restricted` on the untrusted namespace.
The admission controller refuses privileged containers, host namespaces,
`hostPath` volumes and root execution.

Strictly redundant given control 4 — the runner cannot create pods at all.
It is here because defence in depth means assuming someone will re-enable
`containerMode` in two years without reading the comment explaining why it was
off.

### 7. Ephemeral runners

Scale-set runners accept exactly one job and are then destroyed. Default
behaviour, and load-bearing: no state, no credentials and no cached layers
survive to the next job, so one PR cannot leave anything for the next.

**Blocks step 5.**

---

## What this does not fix

**The pwn request itself.** If a maintainer writes a `pull_request_target`
workflow that checks out `head.sha` and runs it with secrets in the
environment, those secrets are gone. No runner configuration prevents that.
The fixes are organisational: require approval for workflow runs from first
-time contributors, avoid `pull_request_target`, and if you must use it, split
into an untrusted build job and a separate trusted job that consumes only an
artifact.

**Supply chain inside a trusted job.** A malicious dependency in a trusted
build runs with the trusted runner's identity. That is a different problem
with different answers (pinning, lockfiles, provenance).

**Resource exhaustion.** An attacker can burn your `maxRunners` and your bill.
`maxRunners` on the untrusted tier is the only control here, and spot capacity
keeps the damage cheap.

---

## Testing it

`.github/workflows/isolation-test.yml` runs on `arc-untrusted` and asserts
each claim: IMDS unreachable, Pod Identity endpoint unreachable, no AWS
identity resolvable, cluster-internal egress blocked, no service account token
mounted — and, in the other direction, that public egress still works, because
isolation that breaks the runner is not isolation.

It runs weekly on a schedule. A CNI addon upgrade that quietly drops
NetworkPolicy enforcement, or a NodePool edit that resets the hop limit, gets
caught within seven days instead of at the next audit.

Run it manually after any change to `policy/`.

---

## References

- [Preventing pwn requests](https://securitylab.github.com/resources/github-actions-preventing-pwn-requests/) — GitHub Security Lab
- [Security hardening for GitHub Actions](https://docs.github.com/en/actions/security-for-github-actions/security-guides/security-hardening-for-github-actions) — read the self-hosted runner section twice
- [Pod Security Standards](https://kubernetes.io/docs/concepts/security/pod-security-standards/)
- [EKS: restrict access to the instance metadata service](https://docs.aws.amazon.com/eks/latest/best-practices/identity-and-access-management.html)
