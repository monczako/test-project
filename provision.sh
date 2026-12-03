#!/usr/bin/bash
set -euo pipefail

# --- config ---
APP_PORT="${APP_PORT:-80}"
APP_HOST="${APP_HOST:-test-app.local}"
K3S_VERSION="${K3S_VERSION:-v1.37.2+k3s1}"
ISTIO_VERSION="${ISTIO_VERSION:-1.32.0}"
GATEWAY_API_VERSION="${GATEWAY_API_VERSION:-v1.6.1}"

NS=test-app
GW=test-app-gateway
URL="http://${APP_HOST}"; [[ "$APP_PORT" == 80 ]] || URL+=":${APP_PORT}"
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml

log() { printf '\n==> %s\n' "$*"; }
trap 'echo "BŁĄD w linii $LINENO: $BASH_COMMAND" >&2' ERR

[[ $EUID -eq 0 ]] || exec sudo bash "$0" "$@"

# --- 1. K3s bez Traefika (zajmowałby port HTTP potrzebny bramie Istio) ---
log "K3s ${K3S_VERSION}"
mkdir -p /etc/rancher/k3s
cfg="$(printf 'disable: [traefik]\nwrite-kubeconfig-mode: "0644"')"
if [[ "$(cat /etc/rancher/k3s/config.yaml 2>/dev/null)" != "$cfg" ]]; then
  echo "$cfg" > /etc/rancher/k3s/config.yaml
  # Działający K3s wczyta nową konfigurację (np. usunie Traefika) dopiero po restarcie.
  if command -v k3s >/dev/null; then systemctl restart k3s; fi
fi
command -v k3s >/dev/null || curl -sfL https://get.k3s.io | INSTALL_K3S_VERSION="$K3S_VERSION" sh -
timeout 300 bash -c 'until kubectl get nodes >/dev/null 2>&1; do sleep 2; done'
kubectl wait --for=condition=Ready node --all --timeout=300s

# --- 2. Gateway API CRD (przed Istio: istiod włącza obsługę Gateway API, gdy CRD istnieją) ---
log "Gateway API ${GATEWAY_API_VERSION}"
current="$(kubectl get crd gateways.gateway.networking.k8s.io \
  -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}' 2>/dev/null || true)"
# Instalujemy tylko, gdy CRD nie ma albo są starsze - downgrade blokuje polityka "safe-upgrades".
if [[ "$(printf '%s\n' "$GATEWAY_API_VERSION" "$current" | sort -V | tail -n1)" != "$current" ]]; then
  # curl zamiast "kubectl apply -f <URL>" (kubectl potrafi nie obsłużyć przekierowania GitHuba);
  # --force-conflicts: CRD mogą należeć do "helm" (pozostałość po Traefiku z K3s).
  curl -fsSL --retry 5 \
    "https://github.com/kubernetes-sigs/gateway-api/releases/download/${GATEWAY_API_VERSION}/standard-install.yaml" \
    | kubectl apply --server-side --force-conflicts -f -
else
  echo "CRD już w wersji ${current} - pomijam."
fi
kubectl wait --for=condition=Established --timeout=120s \
  crd/gateways.gateway.networking.k8s.io crd/httproutes.gateway.networking.k8s.io

# --- 3. Istio, profil minimal (sam istiod; bramę utworzy zasób Gateway) ---
log "Istio ${ISTIO_VERSION}"
if ! istioctl version --remote=false 2>/dev/null | grep -qF "$ISTIO_VERSION"; then
  arch="$(uname -m)"; arch="${arch/x86_64/amd64}"; arch="${arch/aarch64/arm64}"
  curl -fsSL --retry 5 \
    "https://github.com/istio/istio/releases/download/${ISTIO_VERSION}/istioctl-${ISTIO_VERSION}-linux-${arch}.tar.gz" \
    | tar -xz -C /usr/local/bin istioctl
fi
istioctl install --set profile=minimal -y
kubectl -n istio-system rollout status deploy/istiod --timeout=300s

# --- 4. Aplikacja ---
# Metryki pochodzą z hosta: /proc i / hosta są zamontowane tylko do odczytu w /host.
read -r -d '' APP <<'PY' || true
import shutil, time
from http.server import BaseHTTPRequestHandler, HTTPServer

def cpu_percent():
    def sample():
        v = [int(x) for x in open("/host/proc/stat").readline().split()[1:]]
        return v[3] + v[4], sum(v)          # (idle + iowait, total)
    i1, t1 = sample(); time.sleep(0.5); i2, t2 = sample()
    return 100 * (1 - (i2 - i1) / (t2 - t1))

def metrics():
    osname = next(l.split("=", 1)[1].strip().strip('"')
                  for l in open("/host/root/etc/os-release") if l.startswith("PRETTY_NAME="))
    mem = {l.split(":")[0]: int(l.split()[1]) for l in open("/host/proc/meminfo")}
    mem_total, mem_used = mem["MemTotal"] / 1024, (mem["MemTotal"] - mem["MemAvailable"]) / 1024
    disk = shutil.disk_usage("/host/root")
    gb = 1024 ** 3
    return [("OS", osname),
            ("CPU", f"{cpu_percent():.1f} %"),
            ("RAM", f"{mem_used:.0f} / {mem_total:.0f} MB ({100 * mem_used / mem_total:.1f} %)"),
            ("Disk /", f"{disk.used / gb:.1f} / {disk.total / gb:.1f} GB ({100 * disk.used / disk.total:.1f} %)")]

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        rows = "".join(f"<tr><th>{k}</th><td>{v}</td></tr>" for k, v in metrics())
        body = (f'<!doctype html><meta http-equiv="refresh" content="5">'
                f"<title>Host metrics</title><h1>Host metrics</h1><table>{rows}</table>").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.end_headers()
        self.wfile.write(body)

HTTPServer(("", 8080), Handler).serve_forever()
PY

log "Aplikacja (namespace ${NS})"
kubectl create namespace "$NS" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "$NS" create configmap test-app-code --from-literal=app.py="$APP" \
  --dry-run=client -o yaml | kubectl apply -f -
kubectl apply -f - <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: test-app, namespace: ${NS}}
spec:
  selector: {matchLabels: {app: test-app}}
  template:
    metadata:
      labels: {app: test-app}
      annotations: {checksum/app: "$(sha256sum <<<"$APP" | cut -c1-16)"}  # zmiana kodu => restart poda
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, runAsUser: 65534, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: app
          image: python:3.12-alpine
          command: ["python", "-B", "/app/app.py"]
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /, port: 8080}}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: ["ALL"]}
          volumeMounts:
            - {name: code, mountPath: /app, readOnly: true}
            - {name: host-proc, mountPath: /host/proc, readOnly: true, recursiveReadOnly: Enabled}
            - {name: host-root, mountPath: /host/root, readOnly: true, recursiveReadOnly: Enabled}
      volumes:
        - {name: code, configMap: {name: test-app-code}}
        - {name: host-proc, hostPath: {path: /proc, type: Directory}}
        - {name: host-root, hostPath: {path: /, type: Directory}}
---
apiVersion: v1
kind: Service
metadata: {name: test-app, namespace: ${NS}}
spec:
  selector: {app: test-app}
  ports: [{port: 80, targetPort: 8080}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: Gateway
metadata: {name: ${GW}, namespace: ${NS}}
spec:
  gatewayClassName: istio
  listeners: [{name: http, port: ${APP_PORT}, protocol: HTTP, hostname: "${APP_HOST}"}]
---
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata: {name: test-app, namespace: ${NS}}
spec:
  parentRefs: [{name: ${GW}}]
  hostnames: ["${APP_HOST}"]
  rules: [{backendRefs: [{name: test-app, port: 80}]}]
EOF

# --- 5. Czekanie na gotowość (bez sleep) ---
log "Czekanie na gotowość"
kubectl -n "$NS" rollout status deploy/test-app --timeout=300s
kubectl -n "$NS" wait --for=condition=Programmed "gateway/${GW}" --timeout=300s

# --- 6. Lokalne DNS: <IP bramy> test-app.local ---
ip="$(kubectl -n "$NS" get gateway "$GW" -o jsonpath='{.status.addresses[0].value}')"
log "/etc/hosts: ${ip} ${APP_HOST}"
sed -i "/[[:space:]]${APP_HOST}\([[:space:]]\|\$\)/d" /etc/hosts   # usuń stary wpis
echo "${ip} ${APP_HOST}" >> /etc/hosts

# --- 7. Weryfikacja: strona musi pokazać OS hosta (a nie Alpine z kontenera) ---
log "Weryfikacja: curl ${URL}"
host_os="$(. /etc/os-release && echo "$PRETTY_NAME")"
page="$(curl -fsS --retry 30 --retry-delay 2 --retry-all-errors "$URL")"
grep -qF "$host_os" <<<"$page" || { echo "Strona nie pokazuje OS hosta (${host_os}):" >&2; echo "$page" >&2; exit 1; }
sed 's/<tr>/\n/g; s/<[^>]*>/ /g' <<<"$page" | tail -n +2   # metryki w czytelnej postaci
log "GOTOWE -> ${URL} (OS: ${host_os})"
