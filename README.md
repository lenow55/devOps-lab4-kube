# Набор скриптов для поэтапной установки Kubernetes (5 ВМ VirtualBox, с оффлайн-кэшем `assets/`)

Все скрипты поддерживают три режима работы с кэшем (`00-cluster.env` → `CACHE_MODE` или флаги CLI):
* **`auto`** *(по умолчанию)* — если рядом есть `assets/`, установка идёт локально без интернета; если кэша нет — используется онлайн-режим.
* **`--offline`** — строгий оффлайн: гарантирует 0 обращений в интернет (остановится с ошибкой, если в `assets/` чего-то не хватает).
* **`--online`** — игнорировать `assets/` и скачивать всё из интернета.
* **`--assets-dir /путь/к/assets`** — указать путь к кэшу (удобно для Общей папки VirtualBox, например `/media/sf_k8s-lab/assets`).

---

## Подготовка кэша `assets/` заранее (один раз на ВМ-доноре)

Запустите **на чистой копии той же версии Ubuntu Desktop**, которую будете раздавать студентам:

```bash
sudo ./00-build-assets.sh
# Или сразу добавить учебные образы для лабораторных работ:
sudo ./00-build-assets.sh --extra-images "nginx:alpine,redis:7-alpine"
```

После завершения рядом со скриптами появится папка `assets/` (~1.6–2.0 ГБ):
* `assets/apt-repo/` — все `.deb`-пакеты и индекс `Packages.gz`
* `assets/manifests/` — `kube-flannel.yml`, `metallb-native.yaml`
* `assets/helm/` — бинарник `helm` и чарт `traefik-*.tgz`
* `assets/images/k8s-all-images.tar` — все образы K8s, Flannel, MetalLB, Traefik, `whoami`, `busybox:1.36`
* `assets/MANIFEST.txt` — сводка версий и список образов

Передайте папку `k8s-lab-scripts` вместе с `assets/` в эталонную ВМ до клонирования или подключите как Общую папку VirtualBox (Read-Only).

---

## Порядок выполнения на лабораторной и контрольные точки

| № | Скрипт | Где запускать | Что делает | Контрольная точка |
| :-: | :--- | :--- | :--- | :--- |
| 0 | `00-cluster.env` | Все 5 ВМ | Карта IP, интерфейса (`enp0s3`), VIP и версий | Одинаковый файл на 5 ВМ |
| 1 | `01-base-network.sh` | Все 5 ВМ | `hostname`, проверка `--iface`/`--ip`, отключение IPv6 и UFW, `/etc/hosts`, базовые пакеты из кэша | `ip -br a` без `inet6`, `ping -4` между ВМ |
| 2 | `02-os-containerd.sh` | Все 5 ВМ | Swap off, модули, `sysctl`, `containerd` (`SystemdCgroup = true`) + импорт `assets/images/k8s-all-images.tar` | `Swap: 0B`, `ctr -n k8s.io images ls -q` не пуст |
| 3 | `03-k8s-packages.sh` | Все 5 ВМ | `kubelet`, `kubeadm`, `kubectl` из кэша, синхронизация `pause`-образа, явный `--node-ip` | Одинаковые версии на 5 ВМ |
| 4 | `04-ha-haproxy.sh` | 3 мастера | HAProxy из кэша (`<API_VIP>:8443` → 3 мастера `:6443`) | `ss -tlnp \| grep 8443` |
| 5 | `05-ha-keepalived.sh` | 3 мастера | Keepalived из кэша (VRRP `unicast` на `--iface`) | VIP на `master-1`, `ping -4 k8s-api.lab` |
| 6 | `06-init-master1.sh` | `master-1` | `kubeadm init` (с `--kubernetes-version`, без сети) + `kubeconfig` + Flannel из кэша с `--iface` | `master-1` в статусе `Ready` |
| — | *Вручную `kubeadm join`* | 2 мастера + 2 воркера | Присоединение по командам из `~/kubeadm-init.log` | `kubectl get nodes -o wide` — 5 `Ready` |
| 7 | `07-post-join-setup.sh` | `master-1` | Снятие taint и метки LB с мастеров, раздача `kubeconfig` | `kubectl get nodes` на всех 5 ВМ |
| 8 | `08-metallb-traefik.sh` | `master-1` | `strictARP`, MetalLB и Helm+Traefik из локального кэша | `svc/traefik` получил `EXTERNAL-IP` |
| 9 | `09-host-cluster-dns.sh` | `master-1` (`--coredns`), затем 5 ВМ (`--node`) | Split DNS `~cluster.local` + фикс `nsswitch.conf` | `getent hosts kubernetes.default.svc.cluster.local` |
| 10 | `test-whoami.yaml` | `master-1` | Проверка планирования на 5 нодах + Ingress + Split DNS (`kubectl apply -f test-whoami.yaml`) | `curl http://whoami.lab` и `curl http://whoami.default.svc.cluster.local` |
| 99 | `99-reset-node.sh` | Проблемная ВМ | Полный сброс узла для переустановки | Чистый узел |
