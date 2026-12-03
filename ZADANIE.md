# Task

## Objective

Write an automated, idempotent provisioning script (Bash or Python) that sets up a single-node
K3s cluster with Istio and Kubernetes Gateway API, and deploys a web application accessible at
[http://test-app.local](http://test-app.local) via an HTTPRoute that displays live metrics from
the host VM:

- VM OS Version (e.g., Ubuntu 24.04.1 LTS)
- CPU Usage (percentage or load/utilization)
- RAM Usage (used / total MB or percentage)
- Disk Usage (used / total GB and percentage for `/`)

## Technical Constraints

**K3s & Istio:** Disable K3s's built-in Traefik ingress controller so it does not conflict with
Istio on port 80. Install Kubernetes Gateway API CRDs and Istio (minimal profile).

**Host Metrics Exposure:** Since pods are isolated from the VM by default, your deployment must
safely gather metrics from the underlying VM (not the container's own virtual filesystem/OS)
using read-only host mounts or a host-level collector.

**Gateway API Routing:** Expose the app via an Istio Gateway and an HTTPRoute
(`gateway.networking.k8s.io/v1`) matching hostname `test-app.local`.

**Verification & Idempotency:** Configure local resolution for `test-app.local`, wait dynamically
for readiness (no sleep hacks), verify via `curl http://test-app.local`, and ensure re-running
the script succeeds cleanly.
