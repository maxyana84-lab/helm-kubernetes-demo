# DevOps & Cloud Engineering Portfolio: Kubernetes and Helm

[![helm-ci](https://github.com/maxyana84-lab/helm-kubernetes-demo/actions/workflows/ci.yml/badge.svg)](https://github.com/maxyana84-lab/helm-kubernetes-demo/actions/workflows/ci.yml)
[![live-proof](https://github.com/maxyana84-lab/helm-kubernetes-demo/actions/workflows/live-proof.yml/badge.svg)](https://github.com/maxyana84-lab/helm-kubernetes-demo/actions/workflows/live-proof.yml)

**Interactive portfolio site: [maxyana84-lab.github.io/helm-kubernetes-demo](https://maxyana84-lab.github.io/helm-kubernetes-demo/)**, with a live cluster simulator (blue-green release, failed release, rollback, Cluster Autoscaler) and the results of the latest live proof. The `live-proof` workflow republishes it from [`docs/`](docs/index.html) on every push to `main`.

Hands-on DevOps / cloud engineering projects: applications packaged as **Helm charts**, deployed to **Kubernetes**, validated by a **GitHub Actions** pipeline, plus an **AWS EKS** autoscaling exercise. Every project says plainly what was tested on a real cluster and what was only rendered and validated.

## Live proof: zero-downtime releases, measured on every pull request

The [`live-proof`](.github/workflows/live-proof.yml) workflow runs the blue-green chart on a real `kind` cluster with ingress-nginx while a client sends a request through the Ingress every ~50 ms and records which slot answered. Any failed request fails the build.

Latest run ([Kubernetes v1.35, Helm 4](https://github.com/maxyana84-lab/helm-kubernetes-demo/actions/runs/47908112630)):

| Phase | Requests | Failed | Served by blue / green |
|---|---:|---:|---:|
| Failed release (smoke test expects 418): Helm fails, traffic stays on blue | 481 | **0** | 481 / 0 |
| Release: hooks scale green, smoke test, cutover | 628 | **0** | 357 / 271 |
| Second release while green is live | 746 | **0** | 0 / 746 |
| Rollback to blue | 481 | **0** | 277 / 204 |

| Canary weight | 0% | 10% | 50% | 100% |
|---|---:|---:|---:|---:|
| Share of 1000 real requests that reached green | 0.0% | 10.7% | 51.1% | 100.0% |

29 checks pass in this run. Getting there took four runs, and the earlier ones found real bugs in the chart:

| Run | What the live proof found | Fix |
|---|---|---|
| 2 | Release: **3 failed requests** in a 4.2 s window. The cutover hook scaled blue to 0 right after switching the Service, before ingress-nginx had moved traffic | hooks wait `hooks.drainSeconds` (15 s) before scaling the old slot down |
| 2 | Rollback: **Helm 4 refused to upgrade** (server-side apply conflict on `.spec.selector` and `.spec.replicas`, fields the hooks change). Helm 3 silently reverted them instead, which caused a short outage | the chart renders the live state with `lookup` |
| 3 | Second release: **2 failed requests** during the rolling update of the live slot: old pods stopped before the ingress dropped them | `preStop` sleep (`preStopSleepSeconds`, 5 s) |

The alert rule `CanaryErrorRateHigh` is covered by [promtool unit tests](exercise-3/alert-tests/canary-error-rate.test.yaml): it fires at 10% green 5xx after its 2-minute window, and stays silent at 2%, on blue errors and in other namespaces.

## Projects at a glance

| # | Project | Skills shown | Where |
|---|---|---|---|
| 1 | **Hardened web app chart**: Deployment, Service, ConfigMap, Ingress, HPA, per-environment values | Helm templating, probes, resource limits, pod security (non-root, read-only FS, seccomp), install / upgrade / rollback on `kind` in CI | [`charts/webapp`](charts/webapp) |
| 2 | **Multi-environment three-tier app**: frontend, API, PostgreSQL for dev / staging / prod | Environment-driven values, StatefulSet vs external RDS, PDB, HPA with `required` checks, SealedSecrets, External Secrets (AWS), cert-manager TLS, ServiceMonitor / PrometheusRule | [`charts/myapp`](charts/myapp) |
| 3 | **Library + umbrella charts**: four microservices built from one shared library | Reusable named templates, chart dependencies and conditions, NetworkPolicies, anti-affinity, topology spread | [`exercise-2/`](exercise-2) |
| 4 | **Blue-green deployment with canary traffic splitting** | Helm hooks with weights, NGINX canary Ingress, automated smoke test and cutover, rollback path, least-privilege RBAC, Prometheus alert rule with promtool tests; **zero-downtime releases measured on `kind` in CI** | [`exercise-3/bluegreen`](exercise-3/bluegreen) |
| 5 | **Cluster Autoscaler on AWS EKS** | eksctl ClusterConfig, least-privilege IAM policy, IRSA / OIDC, Helm install, scale-up / scale-down testing | [`exercise-4-cluster-autoscaler/`](exercise-4-cluster-autoscaler) |

## Tech stack

Kubernetes · Helm 3 and 4 · GitHub Actions · kind · AWS (EKS, IAM, IRSA, RDS, Secrets Manager) · eksctl · NGINX Ingress · cert-manager · Sealed Secrets · External Secrets Operator · Prometheus Operator · promtool

## How the pipeline checks the work

Each project has its own CI job (see [CI](#ci-githubworkflowsciyml) below): linting and rendering every chart for every environment, asserting resource counts, making sure invalid values really fail, a full install / upgrade / rollback of the web app on a throwaway `kind` cluster, and the live proof above.

---

# Project details

## Project 1: hardened web app chart (`charts/webapp`)

A small web application packaged as a Helm chart, with a CI pipeline that lints the chart and installs it on a throwaway `kind` cluster.

### What is in the chart


| Resource | Purpose |
|---|---|
| Deployment | nginx (unprivileged) serving a page from a ConfigMap, with liveness/readiness probes, resource requests/limits and a hardened security context (non-root, read-only root filesystem, dropped capabilities, seccomp `RuntimeDefault`) |
| Service | ClusterIP exposing the app on port 80 |
| ConfigMap | the HTML page, rendered from values; a checksum annotation rolls the pods when it changes |
| ServiceAccount | dedicated account with token automount disabled |
| Ingress | optional (`ingress.enabled`) |
| HorizontalPodAutoscaler | optional (`autoscaling.enabled`), CPU based |

Environment-specific settings live in values files: `values.yaml` (defaults), `values-dev.yaml`, `values-prod.yaml` (3+ replicas, ingress and HPA on, bigger limits).

### Usage

```bash
# render manifests without a cluster
helm template demo charts/webapp -f charts/webapp/values-dev.yaml

# lint
helm lint charts/webapp -f charts/webapp/values-prod.yaml

# install on a local cluster (kind / minikube / Docker Desktop)
helm install demo charts/webapp -f charts/webapp/values-dev.yaml --wait
kubectl port-forward svc/demo-webapp 8080:80   # open http://localhost:8080

# upgrade, inspect history, roll back
helm upgrade demo charts/webapp --set config.message="v2" --wait
helm history demo
helm rollback demo 1 --wait

helm uninstall demo
```

### Notes

This is a hands-on practice project, not a production deployment. The image is a public nginx image used only to have something to run; the point of the project is the chart structure, values per environment, health probes, security context, and the install/upgrade/rollback workflow.

## Project 2: multi-environment chart (`charts/myapp`)

A three-tier app (Node.js frontend, FastAPI backend, PostgreSQL) in a single chart. Everything environment-specific lives in `values-dev.yaml`, `values-staging.yaml` and `values-prod.yaml` (no `--set`); `values.yaml` holds dev-friendly defaults.

| | dev | staging | prod |
|---|---|---|---|
| Replicas (frontend / backend) | 1 / 1 | 2 / 2 | 3 + PDB / HPA (min 4) |
| Database | StatefulSet | StatefulSet + backup CronJob | external RDS, ConfigMap only |
| Exposure | NodePort | NGINX Ingress, self-signed TLS | NGINX Ingress, cert-manager TLS |
| Secrets | ConfigMap | SealedSecret | ExternalSecret (AWS) |
| Monitoring | - | ServiceMonitor | ServiceMonitor + PrometheusRule |

```bash
helm template myapp charts/myapp -f charts/myapp/values-prod.yaml
helm lint charts/myapp -f charts/myapp/values-staging.yaml
```

The HPA template requires `autoscaling.minReplicas`, `maxReplicas` and `targetCPU`; if any is missing while `autoscaling.enabled: true`, rendering fails with a `required` error.

### Images
The frontend and backend use public stand-in images so the pods really start: `nginxinc/nginx-unprivileged:1.27-alpine` and `mccutchen/go-httpbin:v2.15.0` (health endpoint `/status/200`). Swap in your own Node.js and FastAPI images via `frontend.image`, `backend.image`, `*.port` and `*.healthPath` in the values files. The database uses `postgres:16-alpine`.

### Staging SealedSecret
`values-staging.yaml` contains `REPLACE_WITH_KUBESEAL_OUTPUT` placeholders: real ciphertext can only be produced with the public certificate of your own cluster's sealed-secrets controller.

```bash
kubectl create secret generic myapp-secrets --dry-run=client \
  --from-literal=POSTGRES_USER=app --from-literal=POSTGRES_PASSWORD='<strong-password>' -o json \
| kubeseal --controller-namespace kube-system --scope cluster-wide -o json \
| jq '.spec.encryptedData'
```
Paste the two values into `secrets.sealed.encryptedData` in `values-staging.yaml`. The `--scope cluster-wide` flag is needed because the chart names the secret `<release>-myapp-secrets`.

## Project 3: library chart + umbrella chart (`exercise-2/`)

- `trtech-lib/`: library chart (`type: library`) with named templates: `trtech-lib.labels`, `.deployment` (probes with configurable paths, resources, anti-affinity, `topologySpreadConstraints`), `.service`, `.networkpolicy` (ingress only from namespaces labelled `role: frontend`), `.podantiaffinity`, `.pdb`.
- `services/{auth,user,payment,notification}-service`: sub-charts whose templates are one-liners like `{{ include "trtech-lib.deployment" . }}`. `payment-service` also renders a PodDisruptionBudget (`minAvailable: 2`).
- `platform/`: umbrella chart that configures all four services; `notification-service` can be switched off with `notification-service.enabled=false` (dependency `condition`).

```bash
cd exercise-2
./build.sh                      # package lib, helm dependency update/build, tgz files land in platform/charts/
helm lint ./platform
helm template platform ./platform                                        # 4 Deployments, 4 Services, 4 NetworkPolicies, 1 PDB
helm template platform ./platform --set notification-service.enabled=false   # 3 of each, 1 PDB
```
Generated `*.tgz` files are git-ignored; CI runs `build.sh` first.

## Project 4: blue-green deployment with traffic splitting (`exercise-3/bluegreen/`)

Two Deployments (`<release>-blue` stable, `<release>-green` candidate) are rendered on every install. Only native Kubernetes resources are used: Service selectors and NGINX Ingress canary annotations, no service mesh.

| Piece | How it works |
|---|---|
| Primary Service | selector `slot`, decides which Deployment gets traffic: `activeSlot` at install, afterwards the live value (the hooks own it) |
| Green Service | always selects `slot: green`; target of the canary Ingress and of the smoke test |
| Ingresses | primary Ingress -> primary Service; canary Ingress (`canary: "true"`, `canary-weight`) -> green Service. Allowed weights: 0, 10, 50, 100 |
| pre-upgrade hook (weight -5) | scales green to blue's replica count and waits until all pods are Ready |
| post-upgrade hook (weight 0) | smoke test against the green Service: expected status code and response time below `canary.tests.maxResponseTimeMs`; the verdict is stored in the annotation `bluegreen-smoke-result` on the green Deployment |
| post-upgrade hook (weight 5) | verdict `pass`: primary Service -> green, wait `hooks.drainSeconds`, blue scaled to 0. Otherwise green is scaled to 0 and the Job fails |
| rollback (`rollback.enabled=true`) | renders only a post-upgrade rollback Job: blue is scaled back up if needed, Service -> blue, wait `hooks.drainSeconds`, green -> 0. Pre-upgrade, smoke test and cutover hooks are skipped |
| RBAC | one ServiceAccount, Role and RoleBinding for the hooks: only `get` and `patch` on Deployments and Services of the release namespace |
| Monitoring | `prometheus.io/*` annotations on both Deployments and a PrometheusRule `CanaryErrorRateHigh` (green 5xx ratio above 5% over 2 minutes). The stand-in image `go-httpbin` does not expose `/metrics`: the rule assumes an application that exports `http_requests_total{code=...}` (configurable in `monitoring.prometheusRule`) |

```bash
cd exercise-3/bluegreen
helm lint .
helm template bg .                                  # 2 Deployments, 2 Services, 2 Ingresses, SA, Role, RoleBinding, 3 hook Jobs
helm template bg . --set canary.weight=10 | grep canary-weight
helm template bg . --set rollback.enabled=true      # rollback Job only
```

Notes:
- The hooks wait for readiness by polling `kubectl get` and scale with `kubectl patch`, so the Role needs no `watch`/`list` and no `deployments/scale` access.
- The smoke test Job never fails by itself: it records `pass`/`fail` on the green Deployment and the cutover hook decides. A failing hook would make Helm abort before the cutover hook could scale green down.
- After install the hooks own `.spec.replicas` and the Service selector. Helm 3 reverts live changes to fields in the manifest and Helm 4 (server-side apply) refuses to overwrite them, so the chart reads the live state with `lookup` and renders it unchanged. On a normal upgrade green renders the replica count the pre-upgrade hook scales it to. Without a cluster (`helm template`, first install) the values are used, so the rendered output in CI is unchanged.
- Pods keep serving for `preStopSleepSeconds` after they are told to stop (Kubernetes 1.30+ `preStop` sleep action), so rolling updates of the live slot lose no requests.
- `bitnami/kubectl` no longer publishes pinned tags, so the default is `bitnamilegacy/kubectl:1.31` (`hooks.kubectlImage`).
- **What runs on a real cluster:** everything in the [live proof](#live-proof-zero-downtime-releases-measured-on-every-pull-request) above, on every pull request (Helm 4, Kubernetes 1.35): install, failed release, release with cutover, a second release while green is live, rollback, and the canary split with real traffic. An earlier manual run on kind with Helm 3 covered install, cutover, rollback and the failed release.
- **What is not run:** the PrometheusRule inside a real Prometheus (kind has no Prometheus Operator); its expression is covered by the promtool tests.

## Project 5: Cluster Autoscaler on EKS (`exercise-4-cluster-autoscaler/`)

Written deliverables for deploying and testing Cluster Autoscaler on an EKS cluster: eksctl `ClusterConfig` (managed node group 2-6 x `t3.medium`, OIDC), the least-privilege IAM policy, the IRSA and Helm commands, the `batch-processor` stress Deployment, the clean-up commands and the answers to the scale-up, scale-down and conceptual questions. See the README in that folder. CI validates the policy and the YAML files; nothing in this repository creates AWS resources.

## CI (`.github/workflows/ci.yml`)

| Job | What it checks |
|---|---|
| `lint-and-template` | `helm lint` of `charts/webapp` with the default, dev and prod values, then `helm template` |
| `install-on-kind` | creates a `kind` cluster, `helm install --wait` with dev values, smoke-tests the page through a port-forward, then `helm upgrade` and `helm rollback` (`charts/webapp`) |
| `myapp-multi-env` | lint and render of `charts/myapp` for dev, staging and prod: resource sets per environment, `required` failure without `targetCPU` |
| `exercise-2-library-umbrella` | builds the library and the sub-charts, lints `platform`, checks 4/4/4/1 resources and 3/3/3/1 with `notification-service` disabled |
| `exercise-3-bluegreen` | lint and render of the blue-green chart: resource counts, hook weights, canary annotation, weight validation, rollback render, replicas that follow the hooks, optional `env`; promtool unit tests of the alert rule |
| `live-proof` / `bluegreen-on-kind` ([separate workflow](.github/workflows/live-proof.yml)) | the blue-green chart on kind + ingress-nginx under continuous traffic: failed release, release, second release, rollback, canary split; fails on any lost request. On `main` it also publishes `docs/` and the results to GitHub Pages |
| `exercise-4-cluster-autoscaler` | validates the IAM policy, the eksctl ClusterConfig, the stress Deployment and the Helm values |

`install-on-kind` and `live-proof` run on real clusters; the other jobs render and validate files. Nothing in CI touches AWS.
