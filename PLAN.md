# Plan skryptu `provision.sh`

Plan opisuje kroki skryptu, uzasadnienie każdego z nich i powód jego miejsca w kolejności.
Wymagania pochodzą z `ZADANIE.md`.

## Kolejność w skrócie

```
0. Ustawienia bazowe (strict mode, pułapki, wait_until)
1. Preflight (root, narzędzia, architektura, port 80)
2. K3s bez Traefika  ──► czekaj: API /readyz, węzeł Ready, Traefik usunięty
3. Gateway API CRD   ──► czekaj: CRD Established
4. Istio (minimal)   ──► czekaj: istiod gotowy, GatewayClass "istio" istnieje
5. Aplikacja + Service + Gateway + HTTPRoute
6. Czekanie na gotowość (Deployment, Gateway Programmed, HTTPRoute Accepted)
7. Lokalne DNS (/etc/hosts)
8. Weryfikacja curl
```

Każdy krok zależy od poprzedniego: klaster → API typów (CRD) → kontroler tych typów (Istio)
→ zasoby tych typów (Gateway/HTTPRoute) → adres IP bramy → DNS → test.

---

## 0. Ustawienia bazowe

**Co:** `set -Eeuo pipefail`, `trap ... ERR` z numerem linii, `trap ... EXIT` sprzątający katalog
tymczasowy, funkcja `wait_until opis timeout polecenie`.

**Dlaczego:**
- Skrypt ma się zatrzymać przy pierwszym błędzie, zamiast brnąć dalej na zepsutym stanie.
- `wait_until` odpytuje warunek w pętli z limitem czasu. Spełnia wymóg „no sleep hacks”:
  skrypt czeka dokładnie tyle, ile trzeba, a gdy coś się nie uda, kończy się czytelnym błędem.

**Dlaczego najpierw:** wszystkie kolejne kroki z tego korzystają.

## 1. Preflight

**Co:**
- Uprawnienia roota; jeśli ich brak, skrypt uruchamia się ponownie przez `sudo`.
- Obecność `curl`, `tar`, `sha256sum`, `grep`, `sed`.
- Architektura `amd64` lub `arm64`, potrzebna do pobrania właściwej binarki `istioctl`.
- Wolny port 80. Sprawdzane tylko przed pierwszą instalacją, bo przy ponownym uruchomieniu
  port trzyma już `servicelb` z K3s.

**Dlaczego:** skrypt ma się wyłożyć, zanim cokolwiek zmieni w systemie. Błąd w połowie
instalacji zostawia maszynę w stanie trudnym do diagnozy.

**Dlaczego tutaj:** to jedyny krok bez efektów ubocznych, więc idzie przed wszystkimi, które je mają.

## 2. K3s z wyłączonym Traefikiem

**Co:**
1. Zapisać drop-in `/etc/rancher/k3s/config.yaml.d/10-provision.yaml` z `disable+: [traefik]` i `write-kubeconfig-mode: "0644"`
   (bez nadpisywania `config.yaml`, więc inne ustawienia K3s zostają; `+` dopisuje do listy `disable`).
2. Jeśli K3s nie jest zainstalowany, zainstalować go oficjalnym instalatorem
   (wersja z `K3S_VERSION`).
   Jeśli jest zainstalowany, a konfiguracja się zmieniła, zrestartować usługę `k3s`.
3. Poczekać na `/readyz` API, pojawienie się węzła, stan `Ready` węzła i usunięcie Traefika.

**Dlaczego:**
- Traefik zajmuje port 80 przez `servicelb`, a ten port jest potrzebny bramie Istio (wymóg zadania).
- Plik konfiguracyjny zapisany **przed** instalacją sprawia, że Traefik w ogóle się nie pojawi.
  Wyłączanie go po fakcie trwa dłużej i jest bardziej zawodne.
- `servicelb` zostaje, bo to on wystawia Service typu LoadBalancer (bramę) na porcie 80 węzła.
- Porównanie pliku (`cmp`) przed zapisem daje idempotentność: przy ponownym uruchomieniu
  nie ma zbędnego restartu.
- Czekanie na usunięcie Traefika obsługuje przypadek maszyny, na której był już wcześniej zainstalowany.

**Dlaczego tutaj:** bez działającego API Kubernetesa żaden kolejny krok nie ma sensu.

## 3. CRD Gateway API (kanał standard)

**Co:** `kubectl apply --server-side -f standard-install.yaml` (wersja z `GATEWAY_API_VERSION`),
potem czekanie na stan `Established` dla `gatewayclasses`, `gateways`, `httproutes`
i `referencegrants`.

**Dlaczego:**
- K3s ani Istio nie dostarczają tych CRD, a bez nich nie istnieją typy `Gateway` ani `HTTPRoute`.
- `--server-side` omija limit rozmiaru adnotacji `last-applied-configuration`, który duże CRD
  przekraczają, i jest idempotentne.
- `Established` gwarantuje, że API serwuje już nowe typy. Bez tego kolejne `apply` mogą dostać
  błąd „no matches for kind”.

**Dlaczego przed Istio:** istiod przy starcie sprawdza, czy CRD Gateway API istnieją, i dopiero
wtedy włącza swój kontroler Gateway API oraz tworzy GatewayClass `istio`. W odwrotnej kolejności
trzeba by restartować istiod.

## 4. Istio, profil minimal

**Co:**
1. Pobrać `istioctl` w przypiętej wersji (`ISTIO_VERSION`). Pominąć pobieranie, jeśli ta wersja
   już jest zainstalowana.
2. `istioctl install --set profile=minimal -y`.
3. Poczekać na rollout `deploy/istiod` i pojawienie się GatewayClass `istio`.

**Dlaczego:**
- Profil `minimal` instaluje sam control plane (istiod), bez klasycznego `istio-ingressgateway`.
  Bramę tworzy dopiero zasób `Gateway` (automatic deployment), więc nic nie dubluje portu 80.
- Przypięta wersja daje powtarzalność.
- `istioctl install` jest idempotentne: ponowne uruchomienie uzgadnia stan.
- GatewayClass `istio` to warunek konieczny, żeby `Gateway` z kroku 5 został zaakceptowany.

**Dlaczego tutaj:** potrzebuje CRD z kroku 3, a krok 5 potrzebuje jego kontrolera.

## 5. Wdrożenie aplikacji

**Co (wszystko przez deklaratywne `kubectl apply`):**
- Namespace `test-app`.
- ConfigMap z kodem aplikacji (Python, tylko biblioteka standardowa), uruchamianym
  na obrazie `python:3.12-alpine`.
- Deployment:
  - mounty hosta tylko do odczytu: `/proc` → `/host/proc`, `/etc/os-release` →
    `/host/etc/os-release`, `/` → `/host/rootfs`;
  - zabezpieczenia: `runAsNonRoot`, `readOnlyRootFilesystem`, `allowPrivilegeEscalation: false`,
    `drop: ALL`, `seccompProfile: RuntimeDefault`, `automountServiceAccountToken: false`;
  - sondy readiness i liveness na `/healthz`, limity zasobów;
  - adnotacja `checksum/app` z hashem kodu.
- Service (ClusterIP, port 80).
- `Gateway` (`gatewayClassName: istio`, listener HTTP:80, `hostname: test-app.local`).
- `HTTPRoute` (`gateway.networking.k8s.io/v1`, host `test-app.local`, `PathPrefix /` → Service).

**Dlaczego:**
- Pod ma własny `/proc` i system plików, więc bez mountów pokazywałby dane kontenera, a nie maszyny.
  Mounty tylko do odczytu plus nieuprzywilejowany użytkownik spełniają wymóg bezpiecznego
  odczytu metryk hosta. Nie jest potrzebny `privileged`, `hostPID` ani `hostNetwork`.
- `/etc/os-release` jest montowany bez `type: File`, bo na Ubuntu to symlink.
- Kod w ConfigMap zamiast własnego obrazu oznacza brak rejestru i budowania. Skrypt pozostaje
  jednym plikiem.
- Hash w adnotacji sprawia, że zmiana kodu restartuje pody, a brak zmiany ich nie rusza
  (idempotentność).
- `apply` zamiast `create` pozwala bezpiecznie uruchamiać skrypt wielokrotnie.

**Dlaczego tutaj:** `Gateway` i `HTTPRoute` wymagają CRD (krok 3) i GatewayClass (krok 4).

## 6. Czekanie na gotowość

**Co:**
- `rollout status deploy/test-app`.
- `wait --for=condition=Programmed gateway/test-app-gateway`.
- `rollout status deploy/test-app-gateway-istio`, czyli bramy utworzonej przez Istio.
- `HTTPRoute` ze stanem `Accepted=True`.

**Dlaczego:**
- `apply` wraca od razu, ale to nie znaczy, że ruch już działa. Każdy warunek potwierdza
  kolejne ogniwo łańcucha: aplikacja gotowa, brama zaprogramowana, pody bramy działają,
  trasa przypięta do bramy.
- To dynamiczne czekanie, zgodne z wymogiem „no sleep hacks”.

**Dlaczego tutaj:** dopiero gotowy Service bramy ma adres IP potrzebny w kroku 7.

## 7. Lokalne rozwiązywanie nazwy

**Co:** ustalić IP bramy (`status.loadBalancer.ingress[0].ip` Service'u bramy, a gdy go brak,
InternalIP węzła) i wpisać do `/etc/hosts` linię `IP test-app.local # managed-by:k3s-test-app`.

**Dlaczego:**
- `test-app.local` nie jest w żadnym DNS, a `curl` musi wysłać właściwy nagłówek `Host`,
  żeby trafić w listener i HTTPRoute.
- Marker pozwala przy ponownym uruchomieniu podmienić stary wpis, zamiast dopisywać kolejny
  (idempotentność). Jeśli wpis jest już poprawny, plik nie jest ruszany.
- Zapis przez `cat >` zamiast `mv` zachowuje inode, co ma znaczenie, gdy `/etc/hosts`
  jest bind-mountem (kontenery, niektóre VM).

**Dlaczego tutaj:** IP bramy jest znane dopiero po kroku 6.

## 8. Weryfikacja

**Co:**
- `curl http://test-app.local/` z ponowieniami (`--retry`, `--retry-all-errors`). Treść musi
  zawierać „Host metrics”.
- `curl http://test-app.local/api/metrics`. Nazwa OS w JSON musi być równa `PRETTY_NAME`
  z `/etc/os-release` hosta.

**Dlaczego:**
- Wymóg zadania: weryfikacja przez `curl http://test-app.local`.
- Ponowienia `curl` pokrywają krótką chwilę, zanim Envoy bramy dostanie konfigurację.
  Nadal bez `sleep`.
- Porównanie OS dowodzi, że metryki pochodzą z hosta. Gdyby mounty nie działały, aplikacja
  pokazałaby Alpine z kontenera.

**Dlaczego na końcu:** testuje cały łańcuch: DNS → brama → HTTPRoute → Service → pod → mounty.

---

## Idempotentność: co dzieje się przy ponownym uruchomieniu

| Krok | Zachowanie przy ponownym uruchomieniu |
|---|---|
| Preflight | Pomija test portu 80, bo K3s już go trzyma |
| K3s | Pomija instalację; restart tylko przy zmianie `config.yaml` |
| Gateway API | `apply --server-side`: brak zmian albo aktualizacja wersji |
| Istio | Pomija pobieranie `istioctl`; `istioctl install` uzgadnia stan |
| Aplikacja | `apply`: pody restartują się tylko przy zmianie kodu (checksum) |
| `/etc/hosts` | Brak zmian, jeśli wpis jest poprawny; w przeciwnym razie podmiana po markerze |
| Weryfikacja | Wykonywana za każdym razem |

## Parametry

| Zmienna | Domyślnie | Po co |
|---|---|---|
| `K3S_VERSION` | najnowsza stable | przypięcie wersji K3s |
| `ISTIO_VERSION` | `1.26.2` | przypięcie wersji Istio/istioctl |
| `GATEWAY_API_VERSION` | `v1.3.0` | wersja CRD Gateway API |
| `APP_HOST` | `test-app.local` | nazwa hosta aplikacji |
| `HTTP_PORT` | `8080` | port listenera bramy (Gateway) i test w preflight; przy innym niż 80 URL to `http://APP_HOST:PORT` |
