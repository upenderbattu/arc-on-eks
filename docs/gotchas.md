# Gotchas

Nine things that cost real time. None of them are in the ARC quickstart.

---

## 1. Argo CD and ARC fight over ephemeral runner pods

**Symptom.** The runner-set Application flaps between `Synced` and `OutOfSync` forever. Occasionally a job dies mid-run for no reason you can find in the job log.

**Cause.** Two controllers believe they own the same objects.

ARC copies labels from the `AutoscalingRunnerSet` down onto the runner pods it creates. Argo CD stamps `argocd.argoproj.io/instance` onto everything it manages. So the instance label gets propagated to pods that Argo CD never deployed — and Argo CD's ownership model is label-based, so it concludes those pods are part of the Application. They aren't: ARC creates and destroys one per CI job. Argo CD sees constant drift and, with pruning on, eventually deletes a pod that is running a job.

**Fix — three layers, use all of them:**

```yaml
# helm/controller/values.yaml — stop the propagation at the source
gha-runner-scale-set-controller:
  flags:
    excludeLabelPropagationPrefixes:
      - "argocd.argoproj.io/"
      - "app.kubernetes.io/"
```

```yaml
# helm/runner-set/values.yaml — blank the label on the scale set itself
gha-runner-scale-set:
  labels:
    argocd.argoproj.io/instance: ""
  annotations:
    argocd.argoproj.io/compare-options: IgnoreExtraneous
    argocd.argoproj.io/sync-options: Prune=false
```

```yaml
# argocd/runner-sets-appset.yaml — do not prune
syncOptions:
  - Prune=false
```

The first is the actual fix. The second and third stop Argo CD acting on whatever still leaks through. `excludeLabelPropagationPrefixes` also covers `app.kubernetes.io/` because Helm sets those and they confuse selector-based tooling in the same way.

This is the single highest-value thing in this repository if you run ARC under GitOps.

---

## 2. `containerMode: kubernetes` breaks with "permission denied" on `_work`

**Symptom.** Jobs fail immediately after the runner registers, with a permission error writing to `/home/runner/_work`. Works fine in `dind` mode.

**Cause.** In kubernetes mode the runner needs a shared work volume, so the chart provisions a PVC. Most CSI drivers hand that volume over owned by `root:root`. The runner image runs as uid `1001`, so it cannot write to its own working directory.

`fsGroup` alone is not reliably enough — whether the kubelet relabels the volume depends on the driver and its `fsGroupPolicy`.

**Fix.** Set `fsGroup` to the runner's group *and* chown the mount in an init container:

```yaml
spec:
  securityContext:
    fsGroup: 123
  initContainers:
    - name: work-permissions
      image: ghcr.io/actions/actions-runner:2.327.1
      command: ["/bin/sh", "-c"]
      args: ["sudo chown -R 1001:123 /home/runner/_work"]
      volumeMounts:
        - name: work
          mountPath: /home/runner/_work
  containers:
    - name: runner
      securityContext:
        runAsUser: 1001
        runAsGroup: 123
```

Use the runner image for the init container so you aren't pulling a second image onto every node for one `chown`.

---

## 3. Helm replaces lists, so size overlays must repeat the whole container

**Symptom.** You write a size overlay that only sets `resources`, and the runner pod comes up with no image, no env and no volume mounts.

**Cause.** Helm deep-merges maps but **replaces lists wholesale**. `template.spec.containers` is a list. An overlay containing one list entry with only `resources` replaces the base entry entirely rather than merging into it.

**Fix.** There isn't an elegant one. Repeat the full container spec in every overlay, which is why `values-small.yaml` through `values-xlarge.yaml` each carry ~30 identical lines. The alternative is writing your own wrapper templates instead of passing `template.spec` through to the subchart, which buys DRY values at the cost of owning template code that has to track upstream.

Accept the duplication and leave a comment saying why, or you will "clean it up" in six months and break every runner.

---

## 4. Karpenter consolidation kills long jobs

**Symptom.** Long jobs fail near the end, intermittently, with the runner disappearing rather than the job failing. Short jobs are fine.

**Cause.** Karpenter sees a node it can consolidate onto cheaper or fewer instances, drains it, and your 40-minute job dies at minute 38. The runner pod is just a pod; nothing tells Karpenter it is irreplaceable.

**Fix.**

```yaml
template:
  metadata:
    annotations:
      karpenter.sh/do-not-disrupt: "true"
```

Set on the runner **pod** template, not the NodePool. The node then stays until the pod completes.

Related: if you put runners on spot, the 2-minute interruption notice is not enough for a long job and no annotation will save you. Spot is reasonable for short, re-runnable jobs; use on-demand for anything gating a merge.

---

## 5. The release name is a user-facing API

`runs-on:` in every workflow across the org matches the **runner scale set name**, which the chart derives from the Helm release name. Rename a release and you break every workflow that referenced it, in repositories you do not own.

Decide the naming scheme before the first install, keep it boring and sized (`arc-small`, `arc-large`), and treat a rename as a migration: stand up the new name, ask teams to move, then remove the old one.

---

## 6. Runner groups, or any repo in the org can use your runners

**Symptom.** None, until you look at who has been running jobs on your runners.

**Cause.** `runs-on:` matches on the scale set name. With an org-scoped `githubConfigUrl` and no runner group, **every repository in the organisation** can target your scale set. NetworkPolicy and node taints govern what a runner can reach once it is running; they say nothing about which repositories may send jobs to it.

**Fix.** Create a runner group on the GitHub side with an explicit allowed-repository list, and have the scale set join it:

```yaml
gha-runner-scale-set:
  runnerGroup: "platform-runners"
```

Two boundaries, and you need both: the runner group decides *who can send work*, the NetworkPolicy and taints decide *what that work can touch*. A multi-tenant setup typically derives the group name per tenant — `<team>-<env>` — so a team's runners are only reachable from that team's repositories.

Not needed for a repo-scoped `githubConfigUrl`, where the repository is already the boundary.

---

## 7. The listener pod is denied by Pod Security Standards

**Symptom.** Runners never appear. The scale set exists, the controller logs look unremarkable, `kubectl get pods` shows no listener.

**Cause.** Each scale set gets a listener pod that long-polls GitHub. The controller's default listener spec has no `securityContext` and no resource requests. Under `restricted` PSS, or any admission policy requiring requests and limits, it is rejected at admission.

This bites *after* you harden the namespace — so it looks like the hardening broke something unrelated.

**Fix.** Pin a compliant listener spec via `listenerTemplate` (see `helm/runner-set/values.yaml`). Note the asymmetry: the **controller** is a Go binary that does not write its root filesystem, so `readOnlyRootFilesystem: true` is fine there. The **runner** unpacks and self-updates under `/home/runner` and `/tmp`, so it needs a writable rootfs and therefore a policy exception scoped to runner namespaces.

---

## 8. Using the chart vs writing the CR yourself

Two traps that only exist if you bypass `gha-runner-scale-set` and write the `AutoscalingRunnerSet` CR directly — worth knowing because they explain what the chart is doing for you.

**`restartPolicy` must be `Never`.** An ephemeral runner's JIT registration is valid for exactly one session. Kubernetes defaults an unset `restartPolicy` to `Always`, so when the runner exits the kubelet restarts `run.sh` in place, it re-registers with an already-consumed registration, GitHub answers `Registration ... was not found`, and the pod crashloops on a 5-minute backoff while ARC hangs in its deletion finaliser. The chart handles this (`autoscalingrunnerset.yaml`: `{{- if not .Values.template.spec.restartPolicy }} restartPolicy: Never`), so chart users never see it.

**`app.kubernetes.io/version` must equal the controller's build version.** The controller reaps any `AutoscalingRunnerSet` whose version label differs from its own, so a hand-written CR without it is deleted on every reconcile and never registers. The chart stamps it from `.Chart.AppVersion`.

**So why would anyone write the CR directly?** Multi-tenancy. One shared controller with a cluster-wide watch, reconciling runner sets that land in per-team namespaces, is a much better fit for a self-service platform than one Helm release per tenant. The cost is re-implementing the above, plus granting the shared controller a manager `Role` in each runner namespace — pods, pods/status, secrets, serviceaccounts, roles, rolebindings — because the chart normally co-installs that next to its own controller.

That is a reasonable trade at platform scale. It is a bad trade for one team, which is why this repo uses the chart.

---

## 9. Don't ship runner logs to your log platform

Not a failure, a bill.

A runner streams the entire stdout of every job — every compile line, every test name, every `npm install` — to the container log. If you have a cluster-wide log shipper, all of it gets read, parsed, shipped and indexed.

And nobody reads it there. The same output is already in the GitHub Actions log, which is where anyone debugging a job actually looks.

Exclude runner namespaces at the shipper. Most have a native mechanism — a namespace label the agent checks, or a path exclusion. Labelling the namespace is better than configuring the logging side, because it keeps the decision next to the workload and any namespace can opt out the same way.

If your namespaces are created by Argo CD's `CreateNamespace=true` there is no `Namespace` object in Git to label, so use `syncPolicy.managedNamespaceMetadata.labels`.

---

## Worth knowing, not yet bitten by

- **IMDS.** A runner pod can reach `169.254.169.254` and request credentials for the *node* instance role. On a Karpenter cluster that role can pull from ECR and describe EC2. Set `httpPutResponseHopLimit: 1` on node metadata options and deny `169.254.169.254/32` egress from runner namespaces.
- **Scale-set auth.** The GitHub App needs `Actions: read` and `Administration: read & write` on the org. The private key belongs in a secret manager and should reach the cluster via External Secrets Operator, never a committed file. `refreshInterval: 0s` is appropriate here — the App key does not rotate on its own, and re-reading it constantly only adds API calls.
- **Sync waves.** The controller owns the CRDs the runner sets depend on. Controller at a lower sync wave than the runner sets, or the first apply fails on unknown kinds.
