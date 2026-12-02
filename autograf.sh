#!/usr/bin/env bash
#
#     _         _         ____             __
#    / \  _   _| |_ ___  / ___|_ __ __ _ / _|
#   / _ \| | | | __/ _ \| |  _| '__/ _` | |_
#  / ___ \ |_| | || (_) | |_| | | | (_| |  _|
# /_/   \_\__,_|\__\___/ \____|_|  \__,_|_|
#
# AutoGraf: one-command Grafana + Prometheus monitoring for any Linux box.
#
#  * Installs Grafana and Prometheus (x86_64, arm64, armv7, armv6 / Raspberry Pi)
#  * Detects what runs on the machine (MySQL/MariaDB, PostgreSQL, Redis, MongoDB,
#    Nginx, Apache, Docker, RabbitMQ, Raspberry Pi hardware, ...) and installs
#    a matching Prometheus exporter for each one
#  * Provisions dashboards: an Overview (home), one detail dashboard per service,
#    a "Picker" where you choose the stats you want to see, and a raw Metric Explorer
#
# Usage:   sudo ./autograf.sh [options]       (./autograf.sh --help for all options)
# License: MIT
#
set -Eeuo pipefail
shopt -s nullglob

readonly AG_VERSION="1.0.0"
readonly AG_ETC=/etc/autograf
readonly AG_LIB=/var/lib/autograf
readonly AG_OPT=/opt/autograf
readonly AG_BIN=$AG_OPT/bin
readonly AG_TEXTFILE=$AG_LIB/textfile
readonly AG_TARGETS=$AG_ETC/targets
readonly AG_STATE=$AG_ETC/state.env
readonly AG_MANIFEST=$AG_ETC/manifest   # everything AutoGraf created, used by the uninstaller
readonly AG_USER=autograf
readonly DS_UID=autograf-prometheus

# --------------------------------------------------------------------------- #
#  Defaults (all can be overridden with flags or environment variables)
# --------------------------------------------------------------------------- #
GRAFANA_PORT=${GRAFANA_PORT:-3000}
GRAFANA_PORT_SET=0
PROM_PORT=${PROM_PORT:-9090}
PROM_RETENTION=${PROM_RETENTION:-15d}
PROM_RETENTION_SIZE=${PROM_RETENTION_SIZE:-}
SCRAPE_INTERVAL=${SCRAPE_INTERVAL:-}
ADMIN_PASSWORD=${ADMIN_PASSWORD:-}
APACHE_STATUS_URL=${APACHE_STATUS_URL:-http://127.0.0.1/server-status?auto}
MODE=server            # server | agent | list | dashboards | add-target | remove-target | uninstall
ASSUME_YES=0
UPGRADE=0
COMMUNITY=0
KEEP_DATA=0
WITH=""
WITHOUT=""
OUT_DIR=""
TARGET_HOST=""
TARGET_NAME=""
LISTEN=127.0.0.1

ALL_SERVICES=(node rpi mysql postgres redis mongodb nginx apache docker rabbitmq)
SCRAPE_JOBS=(node mysql postgres redis mongodb nginx apache docker rabbitmq)
declare -A SVC_GROUP=([node]="System" [rpi]="Raspberry Pi" [mysql]="MySQL" [postgres]="PostgreSQL"
  [redis]="Redis" [mongodb]="MongoDB" [nginx]="Nginx" [apache]="Apache" [docker]="Docker" [rabbitmq]="RabbitMQ")
declare -A SVC_PORT=([node]=9100 [mysql]=9104 [postgres]=9187 [redis]=9121 [mongodb]=9216
  [nginx]=9113 [apache]=9117 [docker]=9280 [rabbitmq]=15692)
declare -A SVC_UNIT=([node]=autograf-node-exporter [mysql]=autograf-mysqld-exporter
  [postgres]=autograf-postgres-exporter [redis]=autograf-redis-exporter [mongodb]=autograf-mongodb-exporter
  [nginx]=autograf-nginx-exporter [apache]=autograf-apache-exporter [docker]=autograf-cadvisor)
# metric prefix used to recognise an exporter when probing a port
declare -A SVC_SIGNATURE=([node]="node_uname_info" [mysql]="mysql_up" [postgres]="pg_up" [redis]="redis_up"
  [mongodb]="mongodb_" [nginx]="nginx_up" [apache]="apache_up" [docker]="container_last_seen" [rabbitmq]="rabbitmq_")

declare -A PORT=()      # effective port per service
declare -A REUSED=()    # service -> 1 when an existing (non-AutoGraf) exporter is reused
declare -A DETECT_WHY=()
DETECTED=()
ENABLED=()
NOTES=()

# --------------------------------------------------------------------------- #
#  Output helpers
# --------------------------------------------------------------------------- #
if [[ -t 1 ]]; then
  C_B=$'\e[1m'; C_D=$'\e[2m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_C=$'\e[36m'; C_0=$'\e[0m'
else
  C_B=; C_D=; C_G=; C_Y=; C_R=; C_C=; C_0=
fi
info() { printf '%s==>%s %s\n' "$C_C" "$C_0" "$*"; }
ok()   { printf ' %s✔%s  %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf ' %s!%s  %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s✘ %s%s\n' "$C_R" "$*" "$C_0" >&2; exit 1; }
trap 'printf "%s✘ Unexpected error on line %s (command: %s)%s\n" "$C_R" "$LINENO" "$BASH_COMMAND" "$C_0" >&2' ERR

usage() {
  cat <<EOF
${C_B}AutoGraf ${AG_VERSION}${C_0}: automatic Grafana + Prometheus monitoring

${C_B}Usage:${C_0} sudo $0 [options]

${C_B}Modes${C_0}
  (default)                Install / update the full stack on this machine
  --list                   Only show what would be detected and monitored
  --agent                  Install only the exporters (listening on all interfaces) so a
                           central AutoGraf server can scrape this machine
  --add-target HOST        On the server: probe HOST for exporters and start monitoring it
     --name NAME           Display name for the remote host (default: HOST)
  --remove-target NAME     Stop monitoring a remote host added with --add-target
  --uninstall              Remove exactly what AutoGraf installed. Anything that was
                           already on the system before (Grafana, packages, ...) is kept
     --keep-data           ...but keep the collected metrics and Grafana data
  --dashboards-only DIR    Generate config + dashboards into DIR without installing (testing)

${C_B}Options${C_0}
  -y, --yes                Don't ask for confirmation
  --with LIST              Force-enable services, e.g. --with mysql,redis
  --without LIST           Never set up these services, e.g. --without docker
  --admin-password PW      Grafana admin password (default: random, generated on fresh install)
  --port N                 Grafana port (default 3000)
  --retention 15d          Prometheus retention time (default 15d)
  --retention-size 4GB     Prometheus max disk usage (default: auto, based on free space)
  --scrape-interval 15s    Scrape interval (default 15s, 30s on Raspberry Pi / low memory)
  --community              Also import popular community dashboards from grafana.com
  --upgrade                Re-download the latest exporter / Prometheus binaries
  -h, --help               Show this help

Services: ${ALL_SERVICES[*]}
EOF
}

# --------------------------------------------------------------------------- #
#  Argument parsing
# --------------------------------------------------------------------------- #
parse_args() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      -y|--yes) ASSUME_YES=1 ;;
      --list) MODE=list ;;
      --agent) MODE=agent; LISTEN=0.0.0.0 ;;
      --add-target) MODE=add-target; TARGET_HOST=${2:?--add-target needs a host}; shift ;;
      --name) TARGET_NAME=${2:?--name needs a value}; shift ;;
      --remove-target) MODE=remove-target; TARGET_NAME=${2:?--remove-target needs a name}; shift ;;
      --uninstall) MODE=uninstall ;;
      --keep-data) KEEP_DATA=1 ;;
      --purge) ;;   # deprecated: uninstall now removes all data it created unless --keep-data
      --dashboards-only) MODE=dashboards; OUT_DIR=${2:?--dashboards-only needs a directory}; shift ;;
      --with) WITH=${2:?}; shift ;;
      --without) WITHOUT=${2:?}; shift ;;
      --admin-password) ADMIN_PASSWORD=${2:?}; shift ;;
      --port) GRAFANA_PORT=${2:?}; GRAFANA_PORT_SET=1; shift ;;
      --retention) PROM_RETENTION=${2:?}; shift ;;
      --retention-size) PROM_RETENTION_SIZE=${2:?}; shift ;;
      --scrape-interval) SCRAPE_INTERVAL=${2:?}; shift ;;
      --community) COMMUNITY=1 ;;
      --upgrade) UPGRADE=1 ;;
      -h|--help) usage; exit 0 ;;
      -v|--version) echo "$AG_VERSION"; exit 0 ;;
      *) usage; die "Unknown option: $1" ;;
    esac
    shift
  done
}

in_list() { [[ ",$2," == *",$1,"* ]]; }
has() { command -v "$1" >/dev/null 2>&1; }

confirm() {
  [[ $ASSUME_YES == 1 ]] && return 0
  local ans=""
  if [[ -t 0 ]]; then read -r -p "$1 [Y/n] " ans
  elif [[ -r /dev/tty ]]; then read -r -p "$1 [Y/n] " ans </dev/tty
  else return 0; fi
  [[ -z $ans || $ans =~ ^[Yy] ]]
}

manifest_add() {  # type value: remember something AutoGraf created
  mkdir -p "$AG_ETC"
  local line="$1 $2"
  grep -qxF -- "$line" "$AG_MANIFEST" 2>/dev/null || echo "$line" >>"$AG_MANIFEST"
}
manifest_has() { grep -q "^$1 " "$AG_MANIFEST" 2>/dev/null; }

randpw() { head -c 64 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | cut -c1-24; }

# --------------------------------------------------------------------------- #
#  System detection
# --------------------------------------------------------------------------- #
preflight() {
  [[ $EUID -eq 0 ]] || die "Please run as root (sudo $0 ...)"
  [[ -d /run/systemd/system ]] || die "systemd is required (this system doesn't seem to use it)."
  case $(uname -m) in
    x86_64|amd64) ARCH=amd64 ;;
    aarch64|arm64) ARCH=arm64 ;;
    armv7*|armv8l) ARCH=armv7 ;;
    armv6*) ARCH=armv6 ;;
    i?86) ARCH=386 ;;
    *) die "Unsupported CPU architecture: $(uname -m)" ;;
  esac
  if has apt-get; then PKG=apt
  elif has dnf; then PKG=dnf
  elif has yum; then PKG=yum
  elif has zypper; then PKG=zypper
  elif has pacman; then PKG=pacman
  else PKG=none; fi

  IS_PI=0
  if [[ -r /proc/device-tree/model ]] && grep -a "Raspberry Pi" /proc/device-tree/model >/dev/null 2>&1; then IS_PI=1; fi
  MEM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
  if [[ -z $SCRAPE_INTERVAL ]]; then
    if [[ $IS_PI == 1 || $MEM_MB -lt 1500 ]]; then SCRAPE_INTERVAL=30s; else SCRAPE_INTERVAL=15s; fi
  fi
  local sensors=(/sys/class/thermal/thermal_zone*/temp /sys/class/hwmon/hwmon*/temp*_input)
  HAS_TEMP=0; (( ${#sensors[@]} > 0 )) && HAS_TEMP=1
  HOST_LABEL=$(hostname -s 2>/dev/null || hostname)
  HOST_LABEL=${HOST_LABEL//[^A-Za-z0-9._-]/}
  [[ -n $HOST_LABEL ]] || HOST_LABEL=localhost
}

running_units() {
  systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}'
}

port_listening() {   # port -> true if something listens on TCP port (no ss/netstat needed)
  local hex
  hex=$(printf '%04X' "$1")
  awk -v p="$hex" 'FNR>1 && $4=="0A" { n=split($2,a,":"); if (a[n]==p) f=1 } END { exit !f }' \
    /proc/net/tcp /proc/net/tcp6 2>/dev/null
}

serves_metrics() {   # host port signature -> true if http://host:port/metrics contains signature
  local body
  body=$(curl -fsS --max-time 4 "http://$1:$2/metrics" 2>/dev/null) || return 1
  grep -F "$3" <<<"$body" >/dev/null
}

detect_services() {
  local units; units=$(running_units)
  unit_running() { grep -Ex "($1)\.service" <<<"$units" >/dev/null; }
  local s
  for s in "${ALL_SERVICES[@]}"; do
    local why=""
    case $s in
      node) why="always" ;;
      rpi) [[ $IS_PI == 1 ]] && has vcgencmd && why="$(tr -d '\0' </proc/device-tree/model)" ;;
      mysql)
        if unit_running 'mysql|mysqld|mariadb'; then why="service running"
        elif port_listening 3306; then why="port 3306 open"; fi ;;
      postgres)
        if unit_running 'postgresql(@.*)?'; then why="service running"
        elif port_listening 5432; then why="port 5432 open"; fi ;;
      redis)
        if unit_running 'redis|redis-server|redis@.*|valkey|valkey-server'; then why="service running"
        elif port_listening 6379; then why="port 6379 open"; fi ;;
      mongodb)
        if unit_running 'mongod|mongodb'; then why="service running"
        elif port_listening 27017; then why="port 27017 open"; fi ;;
      nginx) unit_running 'nginx' && why="service running" ;;
      apache) unit_running 'apache2|httpd' && why="service running" ;;
      docker) unit_running 'docker' && [[ -S /var/run/docker.sock ]] && why="service running" ;;
      rabbitmq) unit_running 'rabbitmq-server' && why="service running" ;;
    esac
    if in_list "$s" "$WITH" && [[ -z $why ]]; then why="forced with --with"; fi
    if in_list "$s" "$WITHOUT"; then [[ -n $why ]] && NOTES+=("$s skipped (--without)"); why=""; fi
    if [[ -n $why ]]; then DETECTED+=("$s"); DETECT_WHY[$s]=$why; fi
  done
  return 0
}

print_detection() {
  printf '\n%sDetected on %s%s (%s, %s, %s MB RAM)\n' "$C_B" "$HOST_LABEL" "$C_0" "$ARCH" "$PKG" "$MEM_MB"
  local s
  for s in "${ALL_SERVICES[@]}"; do
    if [[ -n ${DETECT_WHY[$s]:-} ]]; then
      printf '   %s●%s %-14s %s%s%s\n' "$C_G" "$C_0" "${SVC_GROUP[$s]}" "$C_D" "${DETECT_WHY[$s]}" "$C_0"
    else
      printf '   %s○ %-14s not found%s\n' "$C_D" "${SVC_GROUP[$s]}" "$C_0"
    fi
  done
  for s in "${NOTES[@]}"; do printf '   %s%s%s\n' "$C_D" "$s" "$C_0"; done
  echo
}

# --------------------------------------------------------------------------- #
#  State
# --------------------------------------------------------------------------- #
load_state() {
  if [[ -r $AG_STATE ]]; then
    # shellcheck disable=SC1090
    source "$AG_STATE"
    local s v
    for s in "${SCRAPE_JOBS[@]}"; do
      v="AG_PORT_$s"; [[ -n ${!v:-} ]] && PORT[$s]=${!v}
    done
  fi
  return 0
}

save_state() {
  mkdir -p "$AG_ETC"
  {
    echo "# AutoGraf state: written by autograf.sh, do not edit"
    echo "AG_MODE=$MODE"
    echo "AG_SERVICES=\"${ENABLED[*]}\""
    echo "AG_GRAFANA_SERVICE=${GRAFANA_SVC:-}"
    echo "AG_GRAFANA_PROV=${GRAFANA_PROV:-}"
    echo "AG_GRAFANA_PORT=$GRAFANA_PORT"
    echo "AG_PROM_PORT=$PROM_PORT"
    local s
    for s in "${!PORT[@]}"; do echo "AG_PORT_$s=${PORT[$s]}"; done
  } >"$AG_STATE"
  chmod 600 "$AG_STATE"
}

# --------------------------------------------------------------------------- #
#  Packages & downloads
# --------------------------------------------------------------------------- #
pkg_install() {
  case $PKG in
    apt) DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@" >/dev/null ;;
    dnf) dnf install -y -q "$@" >/dev/null ;;
    yum) yum install -y -q "$@" >/dev/null ;;
    zypper) zypper --non-interactive --quiet install "$@" >/dev/null ;;
    pacman) pacman -S --noconfirm --needed "$@" >/dev/null ;;
    *) return 1 ;;
  esac
}

install_prereqs() {
  local need=() c
  for c in curl tar gzip; do has "$c" || need+=("$c"); done
  if [[ $PKG == apt ]]; then
    has gpg || need+=(gnupg)
    [[ -e /etc/ssl/certs/ca-certificates.crt ]] || need+=(ca-certificates)
    [[ ${#need[@]} -gt 0 ]] && apt-get update -qq
  fi
  if [[ ${#need[@]} -gt 0 ]]; then
    info "Installing prerequisites: ${need[*]}"
    pkg_install "${need[@]}" || die "Could not install: ${need[*]}"
    for c in "${need[@]}"; do manifest_add pkg "$c"; done
  fi
  return 0
}

# Ordered list of regexes matching release asset names for this CPU
arch_patterns() {
  local end='(\.tar\.gz)?$'
  case $ARCH in
    amd64) echo "[-_.]linux[-_]amd64$end" ;;
    arm64) echo "[-_.]linux[-_]arm64$end" ;;
    armv7) echo "[-_.]linux[-_]armv7$end"; echo "[-_.]linux[-_]arm(hf)?$end" ;;
    armv6) echo "[-_.]linux[-_]armv6$end"; echo "[-_.]linux[-_]armv5$end"; echo "[-_.]linux[-_]arm$end" ;;
    386)   echo "[-_.]linux[-_]386$end" ;;
  esac
}

github_latest_tag() {  # repo -> tag (via redirect, no API quota used)
  local url
  url=$(curl -fsSL -o /dev/null -w '%{url_effective}' "https://github.com/$1/releases/latest" 2>/dev/null) || return 1
  [[ $url == */tag/* ]] || return 1
  echo "${url##*/tag/}"
}

# repo template -> download URL of the right asset. Template is used only when the
# GitHub API is unavailable: {V}=version without "v", {A}=arch token.
release_asset_url() {
  local repo=$1 tmpl=$2 json urls pat url
  json=$(curl -fsSL -H 'Accept: application/vnd.github+json' \
    "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null) || json=""
  if [[ -n $json ]]; then
    urls=$(grep -oE '"browser_download_url": *"[^"]+"' <<<"$json" | sed -E 's/.*"(https:[^"]+)"$/\1/') || urls=""
    while read -r pat; do
      url=$(grep -E -- "$pat" <<<"$urls" | grep -m1 -vE '\.(sha256|asc|sig|sbom|deb|rpm|apk|pem|json)$') || url=""
      if [[ -n $url ]]; then echo "$url"; return 0; fi
    done < <(arch_patterns)
  fi
  # Fallback: find the latest tag via redirect and build the name from the template
  local tag ver a
  tag=$(github_latest_tag "$repo") || return 1
  ver=${tag#v}
  case $ARCH in
    armv7) a=armv7 ;; armv6) a=armv6 ;; *) a=$ARCH ;;
  esac
  [[ $repo == google/cadvisor && $ARCH == armv* ]] && a=arm
  tmpl=${tmpl//\{V\}/$ver}; tmpl=${tmpl//\{A\}/$a}
  echo "https://github.com/$repo/releases/download/$tag/$tmpl"
}

# repo binary template -> installs $AG_BIN/<binary>
install_release_binary() {
  local repo=$1 bin=$2 tmpl=$3
  if [[ -x $AG_BIN/$bin && $UPGRADE == 0 ]]; then return 0; fi
  local url tmp f
  url=$(release_asset_url "$repo" "$tmpl") || { warn "Could not find a $bin release for $ARCH"; return 1; }
  tmp=$(mktemp -d)
  printf '     %sdownloading %s%s\n' "$C_D" "${url##*/}" "$C_0"
  if ! curl -fsSL --retry 3 -o "$tmp/pkg" "$url"; then warn "Download failed: $url"; rm -rf "$tmp"; return 1; fi
  if [[ $url == *.tar.gz || $url == *.tgz ]]; then
    tar -xzf "$tmp/pkg" -C "$tmp" || { rm -rf "$tmp"; return 1; }
    f=$(find "$tmp" -type f -name "$bin" | sed -n 1p)
  else
    f=$tmp/pkg
  fi
  [[ -n $f && -f $f ]] || { warn "$bin not found in archive"; rm -rf "$tmp"; return 1; }
  mkdir -p "$AG_BIN"
  install -m 0755 "$f" "$AG_BIN/$bin.new" && mv -f "$AG_BIN/$bin.new" "$AG_BIN/$bin"
  [[ $bin == prometheus ]] && { f=$(find "$tmp" -type f -name promtool | sed -n 1p); [[ -n $f ]] && install -m 0755 "$f" "$AG_BIN/promtool"; }
  rm -rf "$tmp"
  return 0
}

ensure_user() {  # name home
  id "$1" >/dev/null 2>&1 && return 0
  local nologin; nologin=$(command -v nologin || echo /bin/false)
  useradd --system --no-create-home --home-dir "${2:-/nonexistent}" --shell "$nologin" "$1"
  manifest_add user "$1"
}

write_unit() {  # name description user execstart [extra [Service] lines]
  local name=$1 desc=$2 user=$3 exec=$4 extra=${5:-}
  manifest_add unit "$name.service"
  cat >"/etc/systemd/system/$name.service" <<EOF
# Generated by AutoGraf $AG_VERSION
[Unit]
Description=AutoGraf: $desc
Wants=network-online.target
After=network-online.target

[Service]
User=$user
Group=$user
EnvironmentFile=-$AG_ETC/$name.env
ExecStart=$exec
ExecReload=/bin/kill -HUP \$MAINPID
Restart=on-failure
RestartSec=5
NoNewPrivileges=true
ProtectSystem=full
ProtectHome=read-only
PrivateTmp=true
$extra

[Install]
WantedBy=multi-user.target
EOF
}

start_unit() {
  systemctl daemon-reload
  systemctl enable "$1" >/dev/null 2>&1 || true
  systemctl restart "$1"
}

pick_port() {  # service -> sets PORT[service]
  local s=$1
  local p=${PORT[$s]:-${SVC_PORT[$s]}}
  # our own exporter already on it -> keep
  if systemctl is-active --quiet "${SVC_UNIT[$s]:-none}" 2>/dev/null; then PORT[$s]=$p; return 0; fi
  if port_listening "$p"; then
    if serves_metrics 127.0.0.1 "$p" "${SVC_SIGNATURE[$s]}"; then
      REUSED[$s]=1; PORT[$s]=$p; return 0
    fi
    local try=$((p + 1000))
    while port_listening "$try"; do try=$((try + 1)); done
    PORT[$s]=$try
  else
    PORT[$s]=$p
  fi
}

# --------------------------------------------------------------------------- #
#  Exporters
# --------------------------------------------------------------------------- #
setup_node() {
  install_release_binary prometheus/node_exporter node_exporter "node_exporter-{V}.linux-{A}.tar.gz" || return 1
  mkdir -p "$AG_TEXTFILE"; chmod 0755 "$AG_TEXTFILE"
  write_unit autograf-node-exporter "Prometheus node exporter" "$AG_USER" \
    "$AG_BIN/node_exporter --web.listen-address=$LISTEN:${PORT[node]} --collector.systemd --collector.systemd.unit-include=.+[.]service --collector.processes --collector.textfile.directory=$AG_TEXTFILE"
  start_unit autograf-node-exporter
}

setup_rpi() {
  mkdir -p "$AG_OPT/libexec" "$AG_TEXTFILE"
  cat >"$AG_OPT/libexec/rpi-metrics.sh" <<'EOF'
#!/usr/bin/env bash
# Writes Raspberry Pi firmware metrics (throttling, clocks, voltage) for node_exporter
set -u
out=/var/lib/autograf/textfile/rpi.prom
v=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2) || exit 0
t=$(( ${v:-0} ))
temp=$(vcgencmd measure_temp 2>/dev/null | sed 's/[^0-9.]//g')
clk=$(vcgencmd measure_clock arm 2>/dev/null | cut -d= -f2)
volt=$(vcgencmd measure_volts core 2>/dev/null | sed 's/[^0-9.]//g')
{
  echo "# HELP rpi_throttled_raw Raw value of vcgencmd get_throttled"
  echo "# TYPE rpi_throttled_raw gauge"
  echo "rpi_throttled_raw $t"
  bit() { echo "# TYPE rpi_$1 gauge"; echo "rpi_$1 $(( (t >> $2) & 1 ))"; }
  bit under_voltage_now 0;     bit freq_capped_now 1;      bit throttled_now 2;      bit soft_temp_limit_now 3
  bit under_voltage_occurred 16; bit freq_capped_occurred 17; bit throttled_occurred 18; bit soft_temp_limit_occurred 19
  [[ -n $temp ]] && { echo "# TYPE rpi_soc_temp_celsius gauge"; echo "rpi_soc_temp_celsius $temp"; }
  [[ -n $clk ]]  && { echo "# TYPE rpi_arm_clock_hz gauge";     echo "rpi_arm_clock_hz $clk"; }
  [[ -n $volt ]] && { echo "# TYPE rpi_core_volts gauge";       echo "rpi_core_volts $volt"; }
} >"$out.tmp" && mv -f "$out.tmp" "$out"
EOF
  chmod 0755 "$AG_OPT/libexec/rpi-metrics.sh"
  cat >/etc/systemd/system/autograf-rpi-metrics.service <<EOF
[Unit]
Description=AutoGraf: Raspberry Pi firmware metrics
[Service]
Type=oneshot
ExecStart=$AG_OPT/libexec/rpi-metrics.sh
EOF
  cat >/etc/systemd/system/autograf-rpi-metrics.timer <<'EOF'
[Unit]
Description=AutoGraf: collect Raspberry Pi metrics every 15s
[Timer]
OnBootSec=10s
OnUnitActiveSec=15s
AccuracySec=1s
[Install]
WantedBy=timers.target
EOF
  manifest_add unit autograf-rpi-metrics.timer
  manifest_add unit autograf-rpi-metrics.service
  systemctl daemon-reload
  systemctl enable --now autograf-rpi-metrics.timer >/dev/null 2>&1 || return 1
  systemctl start autograf-rpi-metrics.service || true
}

mysql_root() {  # sql: run as the MySQL root user (socket auth, or MYSQL_ROOT_PASSWORD)
  local client
  client=$(command -v mariadb || command -v mysql) || return 1
  "$client" -uroot -N -e "$1" 2>/dev/null && return 0
  [[ -n ${MYSQL_ROOT_PASSWORD:-} ]] && MYSQL_PWD=$MYSQL_ROOT_PASSWORD "$client" -uroot -h127.0.0.1 -N -e "$1" 2>/dev/null
}

setup_mysql() {
  has mariadb || has mysql || { warn "MySQL client not found, can't create the monitoring user"; return 1; }
  local pw sql existed
  existed=$(mysql_root "SELECT COUNT(*) FROM mysql.user WHERE user='autograf_exporter'") || {
    warn "Could not log in to MySQL as root. Re-run with MYSQL_ROOT_PASSWORD=... to enable MySQL monitoring."
    return 1
  }
  pw=$(randpw)
  sql="CREATE USER IF NOT EXISTS 'autograf_exporter'@'localhost' IDENTIFIED BY '$pw';
CREATE USER IF NOT EXISTS 'autograf_exporter'@'127.0.0.1' IDENTIFIED BY '$pw';
ALTER USER 'autograf_exporter'@'localhost' IDENTIFIED BY '$pw';
ALTER USER 'autograf_exporter'@'127.0.0.1' IDENTIFIED BY '$pw';
GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'autograf_exporter'@'localhost';
GRANT PROCESS, REPLICATION CLIENT, SELECT ON *.* TO 'autograf_exporter'@'127.0.0.1';
FLUSH PRIVILEGES;"
  mysql_root "$sql" >/dev/null || { warn "Could not create the MySQL monitoring user"; return 1; }
  [[ $existed == 0 ]] && manifest_add mysql_user autograf_exporter
  install_release_binary prometheus/mysqld_exporter mysqld_exporter "mysqld_exporter-{V}.linux-{A}.tar.gz" || return 1
  mkdir -p "$AG_ETC"
  printf '[client]\nuser=autograf_exporter\npassword=%s\nhost=127.0.0.1\nport=3306\n' "$pw" >"$AG_ETC/mysqld_exporter.cnf"
  chown "$AG_USER" "$AG_ETC/mysqld_exporter.cnf"; chmod 0600 "$AG_ETC/mysqld_exporter.cnf"
  write_unit autograf-mysqld-exporter "MySQL / MariaDB exporter" "$AG_USER" \
    "$AG_BIN/mysqld_exporter --config.my-cnf=$AG_ETC/mysqld_exporter.cnf --web.listen-address=$LISTEN:${PORT[mysql]}"
  start_unit autograf-mysqld-exporter
}

setup_postgres() {
  # Peer authentication over the unix socket: DB role "autograf" == OS user "autograf", no password needed.
  local sockdir=""
  for d in /var/run/postgresql /run/postgresql /tmp; do [[ -S $d/.s.PGSQL.5432 ]] && { sockdir=$d; break; }; done
  [[ -n $sockdir ]] || { warn "PostgreSQL socket not found (non-default port?)"; return 1; }
  has psql || { warn "psql not found"; return 1; }
  local runas=(runuser -u postgres --)
  has runuser || runas=(su postgres -s /bin/sh -c)
  local existed
  existed=$(cd /tmp && "${runas[@]}" psql -qAt -d postgres -h "$sockdir" -c "SELECT count(*) FROM pg_roles WHERE rolname = '$AG_USER'" 2>/dev/null) || existed=1
  if ! (cd /tmp && "${runas[@]}" psql -v ON_ERROR_STOP=1 -q -d postgres -h "$sockdir" >/dev/null 2>&1 <<SQL
DO \$ag\$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '$AG_USER') THEN
    CREATE ROLE $AG_USER LOGIN;
  END IF;
END
\$ag\$;
GRANT pg_monitor TO $AG_USER;
SQL
  ); then
    warn "Could not create the PostgreSQL monitoring role (needs PostgreSQL >= 10)"
    return 1
  fi
  [[ $existed == 0 ]] && manifest_add pg_role "$AG_USER"
  install_release_binary prometheus-community/postgres_exporter postgres_exporter "postgres_exporter-{V}.linux-{A}.tar.gz" || return 1
  echo "DATA_SOURCE_NAME=postgresql://$AG_USER@:5432/postgres?host=$sockdir&sslmode=disable" >"$AG_ETC/autograf-postgres-exporter.env"
  chmod 0600 "$AG_ETC/autograf-postgres-exporter.env"
  write_unit autograf-postgres-exporter "PostgreSQL exporter" "$AG_USER" \
    "$AG_BIN/postgres_exporter --web.listen-address=$LISTEN:${PORT[postgres]}"
  start_unit autograf-postgres-exporter
}

setup_redis() {
  install_release_binary oliver006/redis_exporter redis_exporter "redis_exporter-v{V}.linux-{A}.tar.gz" || return 1
  local conf pass=""
  for conf in /etc/redis/redis.conf /etc/redis.conf /etc/redis/default.conf /etc/valkey/valkey.conf; do
    if [[ -r $conf ]]; then pass=$(awk '$1=="requirepass" {gsub(/"/,"",$2); print $2; exit}' "$conf"); break; fi
  done
  : >"$AG_ETC/autograf-redis-exporter.env"
  [[ -n $pass ]] && echo "REDIS_PASSWORD=$pass" >"$AG_ETC/autograf-redis-exporter.env"
  chmod 0600 "$AG_ETC/autograf-redis-exporter.env"
  write_unit autograf-redis-exporter "Redis exporter" "$AG_USER" \
    "$AG_BIN/redis_exporter --redis.addr=redis://127.0.0.1:6379 --web.listen-address=$LISTEN:${PORT[redis]}"
  start_unit autograf-redis-exporter
}

setup_mongodb() {
  case $ARCH in amd64|arm64) ;; *) warn "MongoDB exporter has no build for $ARCH"; return 1 ;; esac
  install_release_binary percona/mongodb_exporter mongodb_exporter "mongodb_exporter-{V}.linux-{A}.tar.gz" || return 1
  [[ -f $AG_ETC/autograf-mongodb-exporter.env ]] || {
    echo "MONGODB_URI=mongodb://127.0.0.1:27017" >"$AG_ETC/autograf-mongodb-exporter.env"
    chmod 0600 "$AG_ETC/autograf-mongodb-exporter.env"
  }
  write_unit autograf-mongodb-exporter "MongoDB exporter" "$AG_USER" \
    "$AG_BIN/mongodb_exporter --collect-all --web.listen-address=$LISTEN:${PORT[mongodb]}"
  start_unit autograf-mongodb-exporter
  NOTES+=("MongoDB: if auth is enabled, put a user into MONGODB_URI in $AG_ETC/autograf-mongodb-exporter.env")
}

setup_nginx() {
  nginx -V 2>&1 | grep -F http_stub_status_module >/dev/null || { warn "nginx was built without stub_status"; return 1; }
  local main=/etc/nginx/nginx.conf
  # download first, so a failed download leaves the nginx config untouched
  install_release_binary nginx/nginx-prometheus-exporter nginx-prometheus-exporter "nginx-prometheus-exporter_{V}_linux_{A}.tar.gz" || return 1
  grep -E '^\s*include\s+/etc/nginx/conf\.d/\*\.conf' "$main" >/dev/null 2>&1 || { warn "nginx.conf doesn't include conf.d/*.conf; add a stub_status location manually"; return 1; }
  cat >/etc/nginx/conf.d/autograf-status.conf <<'EOF'
# AutoGraf: local-only status endpoint for the Prometheus nginx exporter
server {
    listen 127.0.0.1:8089;
    server_name _;
    access_log off;
    location = /stub_status { stub_status; allow 127.0.0.1; deny all; }
}
EOF
  if ! nginx -t >/dev/null 2>&1; then rm -f /etc/nginx/conf.d/autograf-status.conf; warn "nginx config test failed, reverted"; return 1; fi
  systemctl reload nginx
  manifest_add nginx_conf /etc/nginx/conf.d/autograf-status.conf
  write_unit autograf-nginx-exporter "Nginx exporter" "$AG_USER" \
    "$AG_BIN/nginx-prometheus-exporter --nginx.scrape-uri=http://127.0.0.1:8089/stub_status --web.listen-address=$LISTEN:${PORT[nginx]}"
  start_unit autograf-nginx-exporter
}

setup_apache() {
  install_release_binary Lusitaniae/apache_exporter apache_exporter "apache_exporter-{V}.linux-{A}.tar.gz" || return 1
  if has a2enmod; then
    if [[ ! -e /etc/apache2/mods-enabled/status.load ]]; then
      a2enmod -q status >/dev/null 2>&1 || true   # Debian's status.conf allows /server-status from localhost only
      manifest_add apache_mod status
      apache2ctl configtest >/dev/null 2>&1 && systemctl reload apache2
    fi
  elif [[ -d /etc/httpd/conf.d ]]; then
    cat >/etc/httpd/conf.d/autograf-status.conf <<'EOF'
# AutoGraf: local-only status page for the Prometheus apache exporter
ExtendedStatus On
<Location "/server-status">
    SetHandler server-status
    Require local
</Location>
EOF
    if ! apachectl configtest >/dev/null 2>&1; then rm -f /etc/httpd/conf.d/autograf-status.conf; warn "Apache config test failed, reverted"; return 1; fi
    systemctl reload httpd
    manifest_add httpd_conf /etc/httpd/conf.d/autograf-status.conf
  fi
  write_unit autograf-apache-exporter "Apache exporter" "$AG_USER" \
    "$AG_BIN/apache_exporter --scrape_uri=$APACHE_STATUS_URL --telemetry.address=$LISTEN:${PORT[apache]}"
  start_unit autograf-apache-exporter
}

setup_docker() {
  install_release_binary google/cadvisor cadvisor "cadvisor-v{V}-linux-{A}" || return 1
  # cAdvisor needs root to read cgroups and the Docker socket
  write_unit autograf-cadvisor "cAdvisor (Docker container metrics)" root \
    "$AG_BIN/cadvisor -port=${PORT[docker]} -listen_ip=$LISTEN -docker_only=true -housekeeping_interval=15s -store_container_labels=false -disable_metrics=percpu,sched,tcp,udp,advtcp,hugetlb,referenced_memory,cpu_topology,resctrl,memory_numa"
  start_unit autograf-cadvisor
}

setup_rabbitmq() {
  has rabbitmq-plugins || { warn "rabbitmq-plugins not found"; return 1; }
  local enabled; enabled=$(rabbitmq-plugins list -e -m 2>/dev/null) || enabled=""
  if ! grep -qx rabbitmq_prometheus <<<"$enabled"; then
    rabbitmq-plugins enable --quiet rabbitmq_prometheus >/dev/null 2>&1 || { warn "Could not enable rabbitmq_prometheus"; return 1; }
    manifest_add rabbitmq_plugin rabbitmq_prometheus
  fi
  PORT[rabbitmq]=15692
}

cleanup_stale_services() {  # stop exporters of services that are no longer on this machine
  local prev u
  for prev in ${AG_SERVICES:-}; do
    in_list "$prev" "$(IFS=,; echo "${DETECTED[*]}")" && continue
    if [[ $prev == rpi ]]; then
      systemctl disable --now autograf-rpi-metrics.timer >/dev/null 2>&1 || true
      rm -f "$AG_TEXTFILE/rpi.prom"
    fi
    u=${SVC_UNIT[$prev]:-}
    if [[ -n $u && -f /etc/systemd/system/$u.service ]]; then
      systemctl disable --now "$u" >/dev/null 2>&1 || true
      rm -f "/etc/systemd/system/$u.service"
    fi
    info "${SVC_GROUP[$prev]:-$prev} is no longer present: stopped its monitoring and removed it from the dashboards"
  done
  systemctl daemon-reload
}

setup_exporters() {
  manifest_add dir "$AG_OPT"
  manifest_add dir "$AG_ETC"
  manifest_add data_dir "$AG_LIB"
  ensure_user "$AG_USER"
  mkdir -p "$AG_ETC" "$AG_TARGETS"
  cleanup_stale_services
  local s
  for s in "${DETECTED[@]}"; do
    [[ $s != rpi && $s != rabbitmq ]] && pick_port "$s"
    if [[ -n ${REUSED[$s]:-} ]]; then
      ok "${SVC_GROUP[$s]}: reusing existing exporter on port ${PORT[$s]}"
      manifest_add kept "${SVC_GROUP[$s]} exporter on port ${PORT[$s]} (was already running)"
      ENABLED+=("$s"); continue
    fi
    info "Setting up ${SVC_GROUP[$s]} monitoring"
    if "setup_$s"; then
      ENABLED+=("$s"); ok "${SVC_GROUP[$s]} ready${PORT[$s]:+ (exporter on port ${PORT[$s]})}"
    else
      warn "${SVC_GROUP[$s]} monitoring skipped"
    fi
  done
  return 0
}

# --------------------------------------------------------------------------- #
#  Metric catalog: every stat shown on the dashboards is a Prometheus
#  recording rule "autograf:pick" with labels group / pick / unit.
#  This is what powers the Picker dashboard.
# --------------------------------------------------------------------------- #
CAT_G=(); CAT_T=(); CAT_U=(); CAT_E=()
declare -A CAT_UNIT=()
pick() { CAT_G+=("$1"); CAT_T+=("$2"); CAT_U+=("$3"); CAT_E+=("$4"); CAT_UNIT["$1|$2"]=$3; }

build_catalog() {
  local FS='fstype!~"tmpfs|ramfs|squashfs|overlay|rootfs|devtmpfs|nsfs|autofs|fuse.lxcfs|tracefs"'
  local NET='device!~"lo|veth.*|docker.*|br-.*|virbr.*|cni.*|flannel.*|cali.*"'
  local DISK='device!~"loop.*|ram.*|zram.*"'

  # UP only when the exporter answers AND the service itself reports up (mysql_up, pg_up, ...)
  pick "Monitoring" "Service status" updown 'label_replace(min by (instance, job) ({__name__=~"up|mysql_up|pg_up|redis_up|mongodb_up|nginx_up|apache_up"}), "series", "$1", "job", "(.*)")'

  pick "System" "CPU usage" percent '100 * (1 - avg by (instance) (rate(node_cpu_seconds_total{mode="idle"}[2m])))'
  pick "System" "CPU usage by mode" percent 'label_replace(100 * avg by (instance, mode) (rate(node_cpu_seconds_total{mode!="idle"}[2m])), "series", "$1", "mode", "(.*)")'
  pick "System" "CPU cores" short 'count by (instance) (node_cpu_seconds_total{mode="idle"})'
  pick "System" "Load average" short 'label_replace(max by (instance) (node_load1), "series", "1m", "", "") or label_replace(max by (instance) (node_load5), "series", "5m", "", "") or label_replace(max by (instance) (node_load15), "series", "15m", "", "")'
  pick "System" "Memory usage" percent '100 * (1 - max by (instance) (node_memory_MemAvailable_bytes) / max by (instance) (node_memory_MemTotal_bytes))'
  pick "System" "Memory used" bytes 'max by (instance) (node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes)'
  pick "System" "Memory total" bytes 'max by (instance) (node_memory_MemTotal_bytes)'
  pick "System" "Swap usage" percent '100 * (1 - max by (instance) (node_memory_SwapFree_bytes) / (max by (instance) (node_memory_SwapTotal_bytes) > 0))'
  pick "System" "Root disk usage" percent '100 * (1 - max by (instance) (node_filesystem_avail_bytes{mountpoint="/",fstype!="rootfs"}) / max by (instance) (node_filesystem_size_bytes{mountpoint="/",fstype!="rootfs"}))'
  pick "System" "Filesystem usage" percent "label_replace(100 * (1 - max by (instance, mountpoint) (node_filesystem_avail_bytes{$FS}) / max by (instance, mountpoint) (node_filesystem_size_bytes{$FS})), \"series\", \"\$1\", \"mountpoint\", \"(.*)\")"
  pick "System" "Filesystem free" bytes "label_replace(max by (instance, mountpoint) (node_filesystem_avail_bytes{$FS}), \"series\", \"\$1\", \"mountpoint\", \"(.*)\")"
  pick "System" "Disk read" Bps "label_replace(sum by (instance, device) (rate(node_disk_read_bytes_total{$DISK}[2m])), \"series\", \"\$1\", \"device\", \"(.*)\")"
  pick "System" "Disk write" Bps "label_replace(sum by (instance, device) (rate(node_disk_written_bytes_total{$DISK}[2m])), \"series\", \"\$1\", \"device\", \"(.*)\")"
  pick "System" "Disk busy" percent "label_replace(100 * max by (instance, device) (rate(node_disk_io_time_seconds_total{$DISK}[2m])), \"series\", \"\$1\", \"device\", \"(.*)\")"
  pick "System" "Network receive" bps "label_replace(8 * sum by (instance, device) (rate(node_network_receive_bytes_total{$NET}[2m])), \"series\", \"\$1\", \"device\", \"(.*)\")"
  pick "System" "Network transmit" bps "label_replace(8 * sum by (instance, device) (rate(node_network_transmit_bytes_total{$NET}[2m])), \"series\", \"\$1\", \"device\", \"(.*)\")"
  pick "System" "Network errors" ops "label_replace(sum by (instance, device) (rate(node_network_receive_errs_total{$NET}[2m]) + rate(node_network_transmit_errs_total{$NET}[2m])), \"series\", \"\$1\", \"device\", \"(.*)\")"
  pick "System" "Temperature" celsius 'max by (instance) (node_thermal_zone_temp or node_hwmon_temp_celsius)'
  pick "System" "Uptime" s 'max by (instance) (node_time_seconds - node_boot_time_seconds)'
  pick "System" "Running processes" short 'max by (instance) (node_procs_running)'
  pick "System" "Failed systemd units" short 'sum by (instance) (node_systemd_unit_state{state="failed"})'
  pick "System" "TCP connections" short 'max by (instance) (node_netstat_Tcp_CurrEstab)'

  pick "Raspberry Pi" "Under-voltage now" flag 'max by (instance) (rpi_under_voltage_now)'
  pick "Raspberry Pi" "Throttled now" flag 'max by (instance) (rpi_throttled_now)'
  pick "Raspberry Pi" "Frequency capped now" flag 'max by (instance) (rpi_freq_capped_now)'
  pick "Raspberry Pi" "Under-voltage since boot" flag 'max by (instance) (rpi_under_voltage_occurred)'
  pick "Raspberry Pi" "Throttled since boot" flag 'max by (instance) (rpi_throttled_occurred)'
  pick "Raspberry Pi" "SoC temperature" celsius 'max by (instance) (rpi_soc_temp_celsius)'
  pick "Raspberry Pi" "ARM clock" hertz 'max by (instance) (rpi_arm_clock_hz)'
  pick "Raspberry Pi" "Core voltage" volt 'max by (instance) (rpi_core_volts)'

  pick "MySQL" "MySQL up" updown 'max by (instance) (mysql_up)'
  pick "MySQL" "MySQL queries per second" ops 'sum by (instance) (rate(mysql_global_status_queries[2m]))'
  pick "MySQL" "MySQL connections" short 'max by (instance) (mysql_global_status_threads_connected)'
  pick "MySQL" "MySQL connection usage" percent '100 * max by (instance) (mysql_global_status_threads_connected) / max by (instance) (mysql_global_variables_max_connections)'
  pick "MySQL" "MySQL threads running" short 'max by (instance) (mysql_global_status_threads_running)'
  pick "MySQL" "MySQL slow queries" ops 'sum by (instance) (rate(mysql_global_status_slow_queries[2m]))'
  pick "MySQL" "MySQL top commands" ops 'label_replace(topk(8, sum by (instance, command) (rate(mysql_global_status_commands_total[2m]))), "series", "$1", "command", "(.*)")'
  pick "MySQL" "MySQL network traffic" Bps 'label_replace(sum by (instance) (rate(mysql_global_status_bytes_received[2m])), "series", "received", "", "") or label_replace(sum by (instance) (rate(mysql_global_status_bytes_sent[2m])), "series", "sent", "", "")'
  pick "MySQL" "MySQL buffer pool usage" percent '100 * max by (instance) (mysql_global_status_innodb_buffer_pool_bytes_data) / max by (instance) (mysql_global_variables_innodb_buffer_pool_size)'
  pick "MySQL" "MySQL aborted connections" ops 'sum by (instance) (rate(mysql_global_status_aborted_connects[2m]))'
  pick "MySQL" "MySQL uptime" s 'max by (instance) (mysql_global_status_uptime)'

  pick "PostgreSQL" "PostgreSQL up" updown 'max by (instance) (pg_up)'
  pick "PostgreSQL" "PostgreSQL connections" short 'sum by (instance) (pg_stat_activity_count)'
  pick "PostgreSQL" "PostgreSQL connection usage" percent '100 * sum by (instance) (pg_stat_activity_count) / max by (instance) (pg_settings_max_connections)'
  pick "PostgreSQL" "PostgreSQL transactions per second" ops 'sum by (instance) (rate(pg_stat_database_xact_commit[2m]) + rate(pg_stat_database_xact_rollback[2m]))'
  pick "PostgreSQL" "PostgreSQL cache hit ratio" percent '100 * sum by (instance) (rate(pg_stat_database_blks_hit[2m])) / (sum by (instance) (rate(pg_stat_database_blks_hit[2m])) + sum by (instance) (rate(pg_stat_database_blks_read[2m])) > 0)'
  pick "PostgreSQL" "PostgreSQL database size" bytes 'label_replace(max by (instance, datname) (pg_database_size_bytes), "series", "$1", "datname", "(.*)")'
  pick "PostgreSQL" "PostgreSQL rows per second" ops 'label_replace(sum by (instance) (rate(pg_stat_database_tup_fetched[2m])), "series", "fetched", "", "") or label_replace(sum by (instance) (rate(pg_stat_database_tup_inserted[2m])), "series", "inserted", "", "") or label_replace(sum by (instance) (rate(pg_stat_database_tup_updated[2m])), "series", "updated", "", "") or label_replace(sum by (instance) (rate(pg_stat_database_tup_deleted[2m])), "series", "deleted", "", "")'
  pick "PostgreSQL" "PostgreSQL deadlocks" ops 'sum by (instance) (rate(pg_stat_database_deadlocks[2m]))'

  pick "Redis" "Redis up" updown 'max by (instance) (redis_up)'
  pick "Redis" "Redis commands per second" ops 'sum by (instance) (rate(redis_commands_processed_total[2m]))'
  pick "Redis" "Redis connected clients" short 'max by (instance) (redis_connected_clients)'
  pick "Redis" "Redis memory used" bytes 'max by (instance) (redis_memory_used_bytes)'
  pick "Redis" "Redis memory usage" percent '100 * max by (instance) (redis_memory_used_bytes) / (max by (instance) (redis_memory_max_bytes) > 0)'
  pick "Redis" "Redis hit ratio" percent '100 * sum by (instance) (rate(redis_keyspace_hits_total[2m])) / (sum by (instance) (rate(redis_keyspace_hits_total[2m])) + sum by (instance) (rate(redis_keyspace_misses_total[2m])) > 0)'
  pick "Redis" "Redis keys" short 'sum by (instance) (redis_db_keys)'
  pick "Redis" "Redis evicted and expired keys" ops 'label_replace(sum by (instance) (rate(redis_evicted_keys_total[2m])), "series", "evicted", "", "") or label_replace(sum by (instance) (rate(redis_expired_keys_total[2m])), "series", "expired", "", "")'
  pick "Redis" "Redis network traffic" Bps 'label_replace(sum by (instance) (rate(redis_net_input_bytes_total[2m])), "series", "in", "", "") or label_replace(sum by (instance) (rate(redis_net_output_bytes_total[2m])), "series", "out", "", "")'
  pick "Redis" "Redis uptime" s 'max by (instance) (redis_uptime_in_seconds)'

  pick "MongoDB" "MongoDB up" updown 'max by (instance) (mongodb_up)'
  pick "MongoDB" "MongoDB connections" short 'max by (instance) (mongodb_ss_connections{conn_type="current"})'
  pick "MongoDB" "MongoDB operations per second" ops 'label_replace(sum by (instance, legacy_op_type) (rate(mongodb_ss_opcounters[2m])), "series", "$1", "legacy_op_type", "(.*)")'
  pick "MongoDB" "MongoDB resident memory" bytes '1048576 * max by (instance) (mongodb_ss_mem_resident)'
  pick "MongoDB" "MongoDB uptime" s 'max by (instance) (mongodb_ss_uptime)'

  pick "Nginx" "Nginx up" updown 'max by (instance) (nginx_up)'
  pick "Nginx" "Nginx requests per second" reqps 'sum by (instance) (rate(nginx_http_requests_total[2m]))'
  pick "Nginx" "Nginx active connections" short 'max by (instance) (nginx_connections_active)'
  pick "Nginx" "Nginx connections by state" short 'label_replace(max by (instance) (nginx_connections_reading), "series", "reading", "", "") or label_replace(max by (instance) (nginx_connections_writing), "series", "writing", "", "") or label_replace(max by (instance) (nginx_connections_waiting), "series", "waiting", "", "")'
  pick "Nginx" "Nginx dropped connections" ops 'sum by (instance) (rate(nginx_connections_accepted[2m])) - sum by (instance) (rate(nginx_connections_handled[2m]))'

  pick "Apache" "Apache up" updown 'max by (instance) (apache_up)'
  pick "Apache" "Apache requests per second" reqps 'sum by (instance) (rate(apache_accesses_total[2m]))'
  pick "Apache" "Apache traffic" Bps '1024 * sum by (instance) (rate(apache_sent_kilobytes_total[2m]))'
  pick "Apache" "Apache workers" short 'label_replace(max by (instance, state) (apache_workers), "series", "$1", "state", "(.*)")'
  pick "Apache" "Apache CPU load" percent 'max by (instance) (apache_cpuload)'
  pick "Apache" "Apache uptime" s 'max by (instance) (apache_uptime_seconds_total)'

  pick "Docker" "Running containers" short 'count by (instance) (container_last_seen{name!=""})'
  pick "Docker" "Container CPU" percent 'label_replace(100 * sum by (instance, name) (rate(container_cpu_usage_seconds_total{name!=""}[2m])), "series", "$1", "name", "(.*)")'
  pick "Docker" "Container memory" bytes 'label_replace(max by (instance, name) (container_memory_working_set_bytes{name!=""}), "series", "$1", "name", "(.*)")'
  pick "Docker" "Container network receive" Bps 'label_replace(sum by (instance, name) (rate(container_network_receive_bytes_total{name!=""}[2m])), "series", "$1", "name", "(.*)")'
  pick "Docker" "Container network transmit" Bps 'label_replace(sum by (instance, name) (rate(container_network_transmit_bytes_total{name!=""}[2m])), "series", "$1", "name", "(.*)")'

  pick "RabbitMQ" "RabbitMQ queues" short 'sum by (instance) (rabbitmq_queues)'
  pick "RabbitMQ" "RabbitMQ connections" short 'sum by (instance) (rabbitmq_connections)'
  pick "RabbitMQ" "RabbitMQ channels" short 'sum by (instance) (rabbitmq_channels)'
  pick "RabbitMQ" "RabbitMQ messages ready" short 'sum by (instance) (rabbitmq_queue_messages_ready)'
  pick "RabbitMQ" "RabbitMQ messages unacked" short 'sum by (instance) (rabbitmq_queue_messages_unacked)'
  pick "RabbitMQ" "RabbitMQ message rates" ops 'label_replace(sum by (instance) (rate(rabbitmq_global_messages_received_total[2m])), "series", "published", "", "") or label_replace(sum by (instance) (rate(rabbitmq_global_messages_delivered_total[2m])), "series", "delivered", "", "")'
}

cat_groups() {  # unique groups in catalog order
  local g seen=","
  for g in "${CAT_G[@]}"; do [[ $seen == *",$g,"* ]] || { echo "$g"; seen+="$g,"; }; done
}

gen_rules() {  # out_file
  local i g slug
  {
    echo "# Generated by AutoGraf $AG_VERSION: re-run autograf.sh to regenerate"
    echo "groups:"
    while read -r g; do
      slug=$(slugify "$g")
      echo "  - name: autograf_${slug//-/_}"
      echo "    rules:"
      for i in "${!CAT_G[@]}"; do
        [[ ${CAT_G[$i]} == "$g" ]] || continue
        echo "      - record: autograf:pick"
        echo "        expr: >-"
        echo "          ${CAT_E[$i]}"
        echo "        labels:"
        echo "          group: \"$g\""
        echo "          pick: \"${CAT_T[$i]}\""
        echo "          unit: \"${CAT_U[$i]}\""
      done
    done < <(cat_groups)
  } >"$1"
}

# --------------------------------------------------------------------------- #
#  Prometheus
# --------------------------------------------------------------------------- #
gen_prom_config() {  # out_file  (uses ENABLED, PORT)
  local job s
  {
    cat <<EOF
# Generated by AutoGraf $AG_VERSION: re-run autograf.sh to regenerate (manual edits are overwritten).
# Remote hosts live in $AG_TARGETS/<job>/*.yml (see: autograf.sh --add-target).
global:
  scrape_interval: $SCRAPE_INTERVAL
  scrape_timeout: 10s
  evaluation_interval: 30s

rule_files:
  - $AG_ETC/prometheus/rules/*.yml

scrape_configs:
  - job_name: prometheus
    static_configs:
      - targets: ['127.0.0.1:$PROM_PORT']
        labels: {instance: '$HOST_LABEL'}
  - job_name: grafana
    static_configs:
      - targets: ['127.0.0.1:$GRAFANA_PORT']
        labels: {instance: '$HOST_LABEL'}
EOF
    for job in "${SCRAPE_JOBS[@]}"; do
      echo "  - job_name: $job"
      [[ $job == docker ]] && echo "    scrape_timeout: 20s" && echo "    scrape_interval: 30s"
      echo "    file_sd_configs:"
      echo "      - files: ['$AG_TARGETS/$job/*.yml']"
      for s in "${ENABLED[@]}"; do
        if [[ $s == "$job" && -n ${PORT[$s]:-} ]]; then
          echo "    static_configs:"
          echo "      - targets: ['127.0.0.1:${PORT[$s]}']"
          echo "        labels: {instance: '$HOST_LABEL'}"
        fi
      done
    done
  } >"$1"
}

auto_retention_size() {
  [[ -n $PROM_RETENTION_SIZE ]] && return 0
  local free_gb
  mkdir -p "$AG_LIB"
  free_gb=$(df -Pk "$AG_LIB" | awk 'NR==2 {print int($4/1048576)}')
  local size=$(( free_gb / 4 ))
  (( size > 20 )) && size=20
  (( size < 1 )) && size=1
  PROM_RETENTION_SIZE="${size}GB"
}

setup_prometheus() {
  info "Setting up Prometheus"
  if port_listening "$PROM_PORT" && ! systemctl is-active --quiet autograf-prometheus; then
    local p=19090; while port_listening "$p"; do p=$((p + 1)); done
    warn "Port $PROM_PORT is taken by another program, AutoGraf's Prometheus will use $p"
    PROM_PORT=$p
  fi
  install_release_binary prometheus/prometheus prometheus "prometheus-{V}.linux-{A}.tar.gz" || die "Could not install Prometheus"
  ensure_user prometheus
  mkdir -p "$AG_ETC/prometheus/rules" "$AG_LIB/prometheus"
  local j; for j in "${SCRAPE_JOBS[@]}"; do mkdir -p "$AG_TARGETS/$j"; done
  chown -R prometheus:prometheus "$AG_LIB/prometheus"
  gen_rules "$AG_ETC/prometheus/rules/autograf.yml"
  gen_prom_config "$AG_ETC/prometheus/prometheus.yml"
  chmod -R a+rX "$AG_ETC/prometheus" "$AG_TARGETS"
  if [[ -x $AG_BIN/promtool ]]; then
    "$AG_BIN/promtool" check config "$AG_ETC/prometheus/prometheus.yml" >/dev/null || die "Generated Prometheus config is invalid (promtool check failed)"
  fi
  auto_retention_size
  write_unit autograf-prometheus "Prometheus" prometheus \
    "$AG_BIN/prometheus --config.file=$AG_ETC/prometheus/prometheus.yml --storage.tsdb.path=$AG_LIB/prometheus --storage.tsdb.retention.time=$PROM_RETENTION --storage.tsdb.retention.size=$PROM_RETENTION_SIZE --web.listen-address=127.0.0.1:$PROM_PORT --web.enable-lifecycle" \
    "LimitNOFILE=65536"
  start_unit autograf-prometheus
  local i; for i in $(seq 1 60); do
    curl -fs "http://127.0.0.1:$PROM_PORT/-/ready" >/dev/null 2>&1 && { ok "Prometheus running (127.0.0.1:$PROM_PORT, retention $PROM_RETENTION / $PROM_RETENTION_SIZE)"; return 0; }
    sleep 1
  done
  warn "Prometheus did not become ready; check: journalctl -u autograf-prometheus"
}

# --------------------------------------------------------------------------- #
#  Grafana
# --------------------------------------------------------------------------- #
grafana_detect() {
  GRAFANA_SVC=""
  local u
  for u in grafana-server grafana; do
    if systemctl cat "$u.service" >/dev/null 2>&1; then GRAFANA_SVC=$u; return 0; fi
  done
  return 1
}

grafana_install_tarball() {
  local tag ver a url tmp
  tag=$(github_latest_tag grafana/grafana) || die "Could not determine the latest Grafana version"
  ver=${tag#v}
  case $ARCH in amd64|arm64|armv7|armv6) a=$ARCH ;; *) die "No Grafana build for $ARCH" ;; esac
  url=${GRAFANA_TARBALL_URL:-https://dl.grafana.com/oss/release/grafana-${ver}.linux-${a}.tar.gz}
  info "Installing Grafana $ver from tarball ($a)"
  tmp=$(mktemp -d)
  curl -fsSL --retry 3 -o "$tmp/g.tgz" "$url" || die "Download failed: $url (set GRAFANA_TARBALL_URL to a working Grafana .tar.gz)"
  rm -rf /opt/grafana && mkdir -p /opt/grafana
  tar -xzf "$tmp/g.tgz" -C /opt/grafana --strip-components=1
  rm -rf "$tmp"
  manifest_add grafana_tarball /opt/grafana
  manifest_add unit grafana-server.service
  ensure_user grafana /var/lib/grafana
  local d; for d in /var/lib/grafana /var/log/grafana /etc/grafana; do [[ -e $d ]] || manifest_add data_dir "$d"; done
  mkdir -p /var/lib/grafana/plugins /var/log/grafana /etc/grafana/provisioning
  chown -R grafana:grafana /var/lib/grafana /var/log/grafana
  local exe="/opt/grafana/bin/grafana server"
  [[ -x /opt/grafana/bin/grafana ]] || exe=/opt/grafana/bin/grafana-server
  cat >/etc/systemd/system/grafana-server.service <<EOF
# Generated by AutoGraf $AG_VERSION (tarball install)
[Unit]
Description=Grafana
After=network-online.target
Wants=network-online.target
[Service]
User=grafana
Group=grafana
WorkingDirectory=/opt/grafana
Environment=GF_PATHS_DATA=/var/lib/grafana
Environment=GF_PATHS_LOGS=/var/log/grafana
Environment=GF_PATHS_PLUGINS=/var/lib/grafana/plugins
Environment=GF_PATHS_PROVISIONING=/etc/grafana/provisioning
ExecStart=$exe --homepath=/opt/grafana
Restart=on-failure
LimitNOFILE=10000
[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
}

grafana_install() {
  GRAFANA_FRESH=0
  GRAFANA_OURS=0
  if manifest_has grafana_pkg || manifest_has grafana_tarball; then GRAFANA_OURS=1; fi
  if grafana_detect; then
    if [[ $GRAFANA_OURS == 1 ]]; then ok "Grafana already installed by AutoGraf ($GRAFANA_SVC)"
    else
      ok "Grafana already installed ($GRAFANA_SVC): keeping it, only adding AutoGraf's datasource and dashboards"
      manifest_add kept "Grafana ($GRAFANA_SVC) was already installed: only AutoGraf's datasource and dashboards are removed"
    fi
    return 0
  fi
  GRAFANA_FRESH=1
  GRAFANA_OURS=1
  info "Installing Grafana"
  if [[ $ARCH == armv6 ]]; then
    warn "ARMv6 (Pi Zero / Pi 1) detected: the Grafana repository packages don't run here, using the armv6 tarball"
    grafana_install_tarball
  else
    local d; for d in /var/lib/grafana /var/log/grafana; do [[ -e $d ]] || manifest_add data_dir "$d"; done
    case $PKG in
      apt)
        [[ -e /etc/apt/sources.list.d/grafana.list ]] || manifest_add file /etc/apt/sources.list.d/grafana.list
        [[ -e /etc/apt/keyrings/grafana.gpg ]] || manifest_add file /etc/apt/keyrings/grafana.gpg
        mkdir -p /etc/apt/keyrings
        curl -fsSL https://apt.grafana.com/gpg.key | gpg --dearmor --yes -o /etc/apt/keyrings/grafana.gpg
        echo "deb [signed-by=/etc/apt/keyrings/grafana.gpg] https://apt.grafana.com stable main" >/etc/apt/sources.list.d/grafana.list
        apt-get update -qq
        pkg_install grafana || die "apt could not install grafana" ;;
      dnf|yum)
        [[ -e /etc/yum.repos.d/grafana.repo ]] || manifest_add file /etc/yum.repos.d/grafana.repo
        cat >/etc/yum.repos.d/grafana.repo <<'EOF'
[grafana]
name=grafana
baseurl=https://rpm.grafana.com
repo_gpgcheck=1
enabled=1
gpgcheck=1
gpgkey=https://rpm.grafana.com/gpg.key
sslverify=1
EOF
        pkg_install grafana || die "$PKG could not install grafana" ;;
      zypper)
        zypper --non-interactive --quiet addrepo -f https://rpm.grafana.com grafana >/dev/null 2>&1 && manifest_add zypper_repo grafana
        zypper --non-interactive --gpg-auto-import-keys --quiet refresh grafana >/dev/null
        pkg_install grafana || die "zypper could not install grafana" ;;
      pacman) pkg_install grafana || die "pacman could not install grafana" ;;
      *) grafana_install_tarball ;;
    esac
  fi
  grafana_detect || die "Grafana installed but no systemd service found"
  manifest_has grafana_tarball || manifest_add grafana_pkg grafana
  ok "Grafana installed"
}

grafana_provision() {
  local main_dir=$AG_LIB/dashboards/main comm_dir=$AG_LIB/dashboards/community
  # Use the provisioning dir the package already uses; otherwise /etc/grafana/provisioning
  GRAFANA_PROV=/etc/grafana/provisioning
  local set_prov=0 d
  [[ -d $GRAFANA_PROV ]] || set_prov=1
  for d in "$GRAFANA_PROV" "$GRAFANA_PROV/datasources" "$GRAFANA_PROV/dashboards"; do
    [[ -d $d ]] || manifest_add emptydir "$d"
  done
  mkdir -p "$GRAFANA_PROV/datasources" "$GRAFANA_PROV/dashboards" "$main_dir" "$comm_dir"
  manifest_add grafana_svc "$GRAFANA_SVC"
  manifest_add grafana_prov "$GRAFANA_PROV"
  manifest_add file "$GRAFANA_PROV/datasources/autograf.yaml"
  manifest_add file "$GRAFANA_PROV/dashboards/autograf.yaml"

  local default=false   # never steal the default datasource of a Grafana we didn't install
  [[ ${GRAFANA_OURS:-0} == 1 ]] && default=true
  cat >"$GRAFANA_PROV/datasources/autograf.yaml" <<EOF
# Generated by AutoGraf $AG_VERSION
apiVersion: 1
datasources:
  - name: AutoGraf Prometheus
    uid: $DS_UID
    type: prometheus
    access: proxy
    url: http://127.0.0.1:$PROM_PORT
    isDefault: $default
    editable: false
    jsonData:
      timeInterval: $SCRAPE_INTERVAL
EOF
  cat >"$GRAFANA_PROV/dashboards/autograf.yaml" <<EOF
# Generated by AutoGraf $AG_VERSION
apiVersion: 1
providers:
  - name: autograf
    folder: AutoGraf
    type: file
    allowUiUpdates: true
    updateIntervalSeconds: 60
    options:
      path: $main_dir
  - name: autograf-community
    folder: AutoGraf Community
    type: file
    allowUiUpdates: true
    updateIntervalSeconds: 60
    options:
      path: $comm_dir
EOF
  chmod 0644 "$GRAFANA_PROV/datasources/autograf.yaml" "$GRAFANA_PROV/dashboards/autograf.yaml"

  # Dashboards
  rm -f "$main_dir"/*.json
  gen_dashboards "$main_dir" "$(dashboard_groups)"
  [[ $COMMUNITY == 1 ]] && import_community "$comm_dir"
  chmod -R a+rX "$AG_LIB/dashboards"; chmod a+x "$AG_LIB"

  # systemd drop-in: home dashboard, port, provisioning path
  local dropin="/etc/systemd/system/$GRAFANA_SVC.service.d"
  [[ -d $dropin ]] || manifest_add emptydir "$dropin"
  mkdir -p "$dropin"
  manifest_add file "$dropin/autograf.conf"
  {
    echo "# Generated by AutoGraf $AG_VERSION"
    echo "[Service]"
    echo "Environment=GF_DASHBOARDS_DEFAULT_HOME_DASHBOARD_PATH=$main_dir/autograf-overview.json"
    [[ $GRAFANA_PORT_SET == 1 ]] && echo "Environment=GF_SERVER_HTTP_PORT=$GRAFANA_PORT"
    [[ $set_prov == 1 ]] && echo "Environment=GF_PATHS_PROVISIONING=$GRAFANA_PROV"
  } >"$dropin/autograf.conf"
  return 0
}

grafana_start() {
  start_unit "$GRAFANA_SVC"
  info "Waiting for Grafana to start (first start on a Raspberry Pi can take a few minutes)"
  local i
  for i in $(seq 1 240); do
    curl -fs "http://127.0.0.1:$GRAFANA_PORT/api/health" >/dev/null 2>&1 && { ok "Grafana is up"; return 0; }
    sleep 1
  done
  warn "Grafana did not answer yet; check: journalctl -u $GRAFANA_SVC"
  return 1
}

grafana_set_password() {
  GRAFANA_PW_MSG="(unchanged: your existing admin password)"
  local api="http://127.0.0.1:$GRAFANA_PORT/api/user/password" pw=$ADMIN_PASSWORD code
  [[ -z $pw && ${GRAFANA_FRESH:-0} == 1 ]] && pw=$(randpw)
  [[ -z $pw ]] && return 0
  code=$(curl -s -o /dev/null -w '%{http_code}' -u admin:admin -X PUT -H 'Content-Type: application/json' \
    -d "{\"oldPassword\":\"admin\",\"newPassword\":\"$pw\",\"confirmNew\":\"$pw\"}" "$api" || true)
  if [[ $code == 200 ]]; then
    :
  elif [[ -n $ADMIN_PASSWORD ]]; then
    local cli; cli=$(command -v grafana || command -v grafana-cli || echo /opt/grafana/bin/grafana)
    local home=/usr/share/grafana; [[ -d $home ]] || home=/opt/grafana
    if [[ $(basename "$cli") == grafana ]]; then
      runuser -u grafana -- "$cli" cli --homepath "$home" admin reset-admin-password "$pw" >/dev/null 2>&1 || { warn "Could not reset the Grafana admin password"; return 0; }
    else
      runuser -u grafana -- "$cli" --homepath "$home" admin reset-admin-password "$pw" >/dev/null 2>&1 || { warn "Could not reset the Grafana admin password"; return 0; }
    fi
  else
    return 0
  fi
  umask 077; echo "$pw" >"$AG_ETC/grafana-admin-password"; umask 022
  GRAFANA_PW_MSG="$pw   (saved in $AG_ETC/grafana-admin-password)"
}

import_community() {  # dir
  local dir=$1 entry id name svc
  # service:grafana.com-id:file
  local list=("node:1860:node-exporter-full" "mysql:14057:mysql" "postgres:9628:postgresql" "redis:763:redis"
    "nginx:12708:nginx" "apache:3894:apache" "docker:14282:cadvisor" "rabbitmq:10991:rabbitmq-overview")
  info "Importing community dashboards from grafana.com"
  for entry in "${list[@]}"; do
    IFS=: read -r svc id name <<<"$entry"
    in_list "$svc" "$(IFS=,; echo "${ENABLED[*]}")" || continue
    if curl -fsSL --max-time 30 "https://grafana.com/api/dashboards/$id/revisions/latest/download" -o "$dir/$name.json.tmp"; then
      sed -E "s/\\$\\{DS_[A-Za-z0-9_]*\\}/$DS_UID/g" "$dir/$name.json.tmp" >"$dir/$name.json" && rm -f "$dir/$name.json.tmp"
      ok "  imported #$id ($name)"
    else
      rm -f "$dir/$name.json.tmp"; warn "  could not download dashboard #$id"
    fi
  done
}

# --------------------------------------------------------------------------- #
#  Dashboard generation (pure bash -> JSON)
# --------------------------------------------------------------------------- #
DS="{\"type\":\"prometheus\",\"uid\":\"$DS_UID\"}"
PANELS=(); GX=0; GY=0; GH=0; PID=0; PX=0; PY=0

je() { local s=$1; s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; printf '%s' "$s"; }
slugify() { local s=${1,,}; s=${s// /-}; printf '%s' "${s//[^a-z0-9-]/}"; }

layout_reset() { PANELS=(); GX=0; GY=0; GH=0; PID=0; }
newline() { if (( GX > 0 )); then GY=$((GY + GH)); GX=0; GH=0; fi; }
place() {
  local w=$1 h=$2
  if (( GX + w > 24 )); then GY=$((GY + GH)); GX=0; GH=0; fi
  PX=$GX; PY=$GY; GX=$((GX + w))
  if (( h > GH )); then GH=$h; fi
  PID=$((PID + 1))
}

gunit() { case $1 in updown|flag) echo none ;; *) echo "$1" ;; esac; }

thresholds_for() {  # unit [title]
  case $1 in
    percent) echo '{"mode":"absolute","steps":[{"color":"green","value":null},{"color":"#EAB839","value":70},{"color":"red","value":90}]}' ;;
    celsius) echo '{"mode":"absolute","steps":[{"color":"green","value":null},{"color":"#EAB839","value":65},{"color":"red","value":80}]}' ;;
    updown)  echo '{"mode":"absolute","steps":[{"color":"red","value":null},{"color":"green","value":1}]}' ;;
    flag)    echo '{"mode":"absolute","steps":[{"color":"green","value":null},{"color":"red","value":1}]}' ;;
    *)       echo '{"mode":"absolute","steps":[{"color":"green","value":null}]}' ;;
  esac
}
mappings_for() {
  case $1 in
    updown) echo '[{"type":"value","options":{"0":{"text":"DOWN","color":"red","index":0},"1":{"text":"UP","color":"green","index":1}}}]' ;;
    flag)   echo '[{"type":"value","options":{"0":{"text":"OK","color":"green","index":0},"1":{"text":"YES","color":"red","index":1}}}]' ;;
    *)      echo '[]' ;;
  esac
}

pq() {  # group title [legend-suffix] [refId] -> target JSON for a catalog pick
  local expr="autograf:pick{group=\"$1\",pick=\"$2\",instance=~\"\$instance\"}"
  printf '{"datasource":%s,"refId":"%s","expr":"%s","legendFormat":"%s","range":true}' \
    "$DS" "${4:-A}" "$(je "$expr")" "$(je "{{instance}} {{series}}${3:-}")"
}

add_row() {  # title
  newline; PID=$((PID + 1))
  PANELS+=("{\"type\":\"row\",\"id\":$PID,\"title\":\"$(je "$1")\",\"collapsed\":false,\"gridPos\":{\"h\":1,\"w\":24,\"x\":0,\"y\":$GY},\"panels\":[]}")
  GY=$((GY + 1))
}

add_text() {  # w h markdown
  place "$1" "$2"
  PANELS+=("{\"type\":\"text\",\"id\":$PID,\"title\":\"\",\"gridPos\":{\"h\":$2,\"w\":$1,\"x\":$PX,\"y\":$PY},\"options\":{\"mode\":\"markdown\",\"content\":\"$(je "$3")\"}}")
}

add_ts() {  # title unit w h stacking targets [extra-panel-json]
  place "$3" "$4"
  local stack=$5 fill=12; [[ $stack == normal ]] && fill=35
  PANELS+=("$(printf '{"type":"timeseries","id":%d,"title":"%s","datasource":%s,"gridPos":{"h":%d,"w":%d,"x":%d,"y":%d},"fieldConfig":{"defaults":{"unit":"%s","min":%s,"color":{"mode":"palette-classic"},"custom":{"drawStyle":"line","lineWidth":2,"fillOpacity":%d,"gradientMode":"opacity","showPoints":"never","spanNulls":true,"stacking":{"mode":"%s","group":"A"}}},"overrides":[]},"options":{"legend":{"displayMode":"list","placement":"bottom","showLegend":true},"tooltip":{"mode":"multi","sort":"desc"}},"targets":[%s]%s}' \
    "$PID" "$(je "$1")" "$DS" "$4" "$3" "$PX" "$PY" "$(gunit "$2")" "$( [[ $2 == percent || $2 == bytes || $2 == Bps || $2 == bps ]] && echo 0 || echo null)" \
    "$fill" "$stack" "$6" "${7:-}")")
}

add_stat() {  # title unit w h viz(stat|gauge) targets
  place "$3" "$4"
  local u=$2 viz=$5 minmax="" opts
  [[ $u == percent ]] && minmax=',"min":0,"max":100'
  if [[ $viz == gauge ]]; then
    opts='{"reduceOptions":{"calcs":["lastNotNull"],"fields":"","values":false},"showThresholdMarkers":true,"showThresholdLabels":false}'
  else
    local graph=area; [[ $u == updown || $u == flag || $u == s ]] && graph=none
    opts="{\"reduceOptions\":{\"calcs\":[\"lastNotNull\"],\"fields\":\"\",\"values\":false},\"colorMode\":\"value\",\"graphMode\":\"$graph\",\"textMode\":\"auto\",\"justifyMode\":\"center\",\"orientation\":\"auto\",\"wideLayout\":true}"
  fi
  local decimals=""; [[ $u == s ]] && decimals=',"decimals":1'
  PANELS+=("$(printf '{"type":"%s","id":%d,"title":"%s","datasource":%s,"gridPos":{"h":%d,"w":%d,"x":%d,"y":%d},"fieldConfig":{"defaults":{"unit":"%s"%s%s,"noValue":"–","color":{"mode":"thresholds"},"thresholds":%s,"mappings":%s},"overrides":[]},"options":%s,"targets":[%s]}' \
    "$viz" "$PID" "$(je "$1")" "$DS" "$4" "$3" "$PX" "$PY" "$(gunit "$u")" "$minmax" "$decimals" \
    "$(thresholds_for "$u")" "$(mappings_for "$u")" "$opts" "$6")")
}

var_query() {  # name label query multi includeAll current-json [hide]
  local allv=""; [[ $5 == true ]] && allv='"allValue":".+",'
  printf '{"name":"%s","label":"%s","type":"query","datasource":%s,"query":"%s","definition":"%s","refresh":2,"regex":"","sort":1,"multi":%s,"includeAll":%s,%s"current":%s,"options":[],"hide":%s}' \
    "$1" "$2" "$DS" "$(je "$3")" "$(je "$3")" "$4" "$5" "$allv" "$6" "${7:-0}"
}
ALL_CURRENT='{"selected":true,"text":["All"],"value":["$__all"]}'
var_instance() { var_query instance Host "label_values(autograf:pick, instance)" true true "$ALL_CURRENT"; }

write_dashboard() {  # file uid title description vars-json
  local IFS=,
  printf '{"uid":"%s","title":"%s","description":"%s","tags":["autograf"],"timezone":"browser","editable":true,"graphTooltip":1,"schemaVersion":39,"version":1,"refresh":"30s","time":{"from":"now-6h","to":"now"},"templating":{"list":[%s]},"annotations":{"list":[]},"links":[{"type":"dashboards","tags":["autograf"],"asDropdown":true,"title":"AutoGraf dashboards","includeVars":true,"keepTime":true,"icon":"external link"}],"panels":[%s]}\n' \
    "$1" "$(je "$2")" "$(je "$3")" "$4" "${PANELS[*]}" >"$5"
}

# Overview layout per group: stats ("viz:pick;...") and graphs ("stacking:pick[+pick];...")
declare -A OV_STATS=(
  [System]="gauge:CPU usage;gauge:Memory usage;gauge:Root disk usage;stat:Temperature;stat:Load average;stat:Uptime"
  [Raspberry Pi]="stat:Under-voltage now;stat:Throttled now;stat:Under-voltage since boot;stat:SoC temperature;stat:ARM clock;stat:Core voltage"
  [MySQL]="stat:MySQL up;stat:MySQL queries per second;stat:MySQL connections;stat:MySQL uptime"
  [PostgreSQL]="stat:PostgreSQL up;stat:PostgreSQL transactions per second;stat:PostgreSQL connections;gauge:PostgreSQL cache hit ratio"
  [Redis]="stat:Redis up;stat:Redis commands per second;stat:Redis memory used;gauge:Redis hit ratio"
  [MongoDB]="stat:MongoDB up;stat:MongoDB connections;stat:MongoDB resident memory;stat:MongoDB uptime"
  [Nginx]="stat:Nginx up;stat:Nginx requests per second;stat:Nginx active connections;stat:Nginx dropped connections"
  [Apache]="stat:Apache up;stat:Apache requests per second;stat:Apache traffic;stat:Apache uptime"
  [Docker]="stat:Running containers"
  [RabbitMQ]="stat:RabbitMQ queues;stat:RabbitMQ connections;stat:RabbitMQ messages ready;stat:RabbitMQ messages unacked"
)
declare -A OV_GRAPHS=(
  [System]="normal:CPU usage by mode;none:Memory used;none:Network receive+Network transmit;none:Disk read+Disk write"
  [Raspberry Pi]="none:SoC temperature;none:ARM clock"
  [MySQL]="none:MySQL queries per second;normal:MySQL top commands"
  [PostgreSQL]="none:PostgreSQL rows per second;none:PostgreSQL database size"
  [Redis]="none:Redis commands per second;none:Redis connected clients"
  [MongoDB]="normal:MongoDB operations per second;none:MongoDB connections"
  [Nginx]="none:Nginx requests per second;normal:Nginx connections by state"
  [Apache]="none:Apache requests per second;normal:Apache workers"
  [Docker]="normal:Container CPU;normal:Container memory"
  [RabbitMQ]="none:RabbitMQ message rates;none:RabbitMQ messages ready"
)

add_group_overview() {  # group
  local g=$1 item viz t n w targets parts p i suffix spec=${OV_STATS[$1]:-}
  # no temperature sensor on this machine -> show something useful instead of "No data"
  [[ $g == System && ${HAS_TEMP:-1} == 0 ]] && spec=${spec/stat:Temperature/stat:Failed systemd units}
  IFS=';' read -r -a items <<<"$spec"
  n=${#items[@]}
  if (( n > 0 )); then
    w=$((24 / n)); (( w < 3 )) && w=3
    for item in "${items[@]}"; do
      viz=${item%%:*}; t=${item#*:}
      add_stat "$t" "${CAT_UNIT["$g|$t"]}" "$w" 5 "$viz" "$(pq "$g" "$t")"
    done
    newline
  fi
  IFS=';' read -r -a items <<<"${OV_GRAPHS[$g]:-}"
  for item in "${items[@]}"; do
    viz=${item%%:*}; t=${item#*:}
    IFS='+' read -r -a parts <<<"$t"
    targets=""; i=0
    for p in "${parts[@]}"; do
      suffix=""; (( ${#parts[@]} > 1 )) && suffix=" · ${p##* }"
      targets+="${targets:+,}$(pq "$g" "$p" "$suffix" "$(printf "\x$(printf %x $((65 + i)))")")"
      i=$((i + 1))
    done
    local title=${parts[0]}; (( ${#parts[@]} > 1 )) && title="${parts[0]% *} ${parts[0]##* } / ${parts[1]##* }"
    add_ts "$title" "${CAT_UNIT["$g|${parts[0]}"]}" 12 8 "$viz" "$targets"
  done
  newline
}

gen_overview() {  # dir groups(newline separated)
  layout_reset
  add_row "Health"
  add_stat "Service status" updown 24 4 stat "$(pq Monitoring "Service status")"
  local g
  while read -r g; do
    [[ -z $g || $g == Monitoring ]] && continue
    add_row "$g"
    add_group_overview "$g"
  done <<<"$2"
  write_dashboard autograf-overview "AutoGraf · Overview" \
    "Auto-generated overview of everything AutoGraf detected" "$(var_instance)" "$1/autograf-overview.json"
}

gen_detail() {  # dir group
  local g=$2 i t u slug
  layout_reset
  add_row "$g: status"
  for i in "${!CAT_G[@]}"; do
    [[ ${CAT_G[$i]} == "$g" ]] || continue
    u=${CAT_U[$i]}; t=${CAT_T[$i]}
    [[ $u == updown || $u == flag ]] && add_stat "$t" "$u" 4 4 stat "$(pq "$g" "$t")"
  done
  add_row "$g: metrics"
  for i in "${!CAT_G[@]}"; do
    [[ ${CAT_G[$i]} == "$g" ]] || continue
    u=${CAT_U[$i]}; t=${CAT_T[$i]}
    [[ $u == updown || $u == flag ]] && continue
    local st=none; [[ $t == *"by mode" || $t == "Container "* || $t == *"top commands" ]] && st=normal
    add_ts "$t" "$u" 12 8 "$st" "$(pq "$g" "$t")"
  done
  slug=$(slugify "$g")
  write_dashboard "autograf-$slug" "AutoGraf · $g" "All $g metrics collected by AutoGraf" "$(var_instance)" "$1/autograf-$slug.json"
}

gen_picker() {  # dir
  layout_reset
  add_text 24 3 "### 🎛️ Pick what you want to see
Choose a **Category** and then one or more **Stats** in the dropdowns above. Every stat you select gets its own panel. Only stats that have data on the selected hosts are offered."
  # one query per unit so each panel gets the right unit via overrides
  local units=(percent bytes Bps bps ops reqps s celsius short hertz volt updown flag)
  local targets="" overrides="" i=0 u ref
  for u in "${units[@]}"; do
    ref=$(printf "\x$(printf %x $((65 + i)))")
    local expr="autograf:pick{pick=~\"\$pick\",group=~\"\$group\",instance=~\"\$instance\",unit=\"$u\"}"
    targets+="${targets:+,}$(printf '{"datasource":%s,"refId":"%s","expr":"%s","legendFormat":"{{instance}} {{series}}","range":true}' "$DS" "$ref" "$(je "$expr")")"
    local props
    props="{\"id\":\"unit\",\"value\":\"$(gunit "$u")\"}"
    [[ $u == updown || $u == flag ]] && props+=",{\"id\":\"mappings\",\"value\":$(mappings_for "$u")},{\"id\":\"custom.drawStyle\",\"value\":\"line\"},{\"id\":\"custom.lineInterpolation\",\"value\":\"stepAfter\"}"
    [[ $u == percent ]] && props+=",{\"id\":\"min\",\"value\":0}"
    overrides+="${overrides:+,}{\"matcher\":{\"id\":\"byFrameRefID\",\"options\":\"$ref\"},\"properties\":[$props]}"
    i=$((i + 1))
  done
  place 8 8
  PANELS+=("$(printf '{"type":"timeseries","id":%d,"title":"$pick","repeat":"pick","repeatDirection":"h","maxPerRow":3,"datasource":%s,"gridPos":{"h":9,"w":8,"x":%d,"y":%d},"fieldConfig":{"defaults":{"color":{"mode":"palette-classic"},"custom":{"lineWidth":2,"fillOpacity":12,"gradientMode":"opacity","showPoints":"never","spanNulls":true}},"overrides":[%s]},"options":{"legend":{"displayMode":"list","placement":"bottom","showLegend":true},"tooltip":{"mode":"multi","sort":"desc"}},"targets":[%s]}' \
    "$PID" "$DS" "$PX" "$PY" "$overrides" "$targets")")
  local vars
  vars="$(var_instance),$(var_query group Category 'label_values(autograf:pick{instance=~"$instance"}, group)' true true "$ALL_CURRENT")"
  vars+=",$(var_query pick Stats 'label_values(autograf:pick{instance=~"$instance",group=~"$group"}, pick)' true false '{"selected":true,"text":["CPU usage","Memory usage","Network receive"],"value":["CPU usage","Memory usage","Network receive"]}')"
  write_dashboard autograf-picker "AutoGraf · Picker" "Choose the stats you want to see" "$vars" "$1/autograf-picker.json"
}

gen_explorer() {  # dir
  layout_reset
  add_text 24 3 "### 🔎 Metric Explorer: every raw metric Prometheus has
Pick a **Job**, optionally type a **Search** text, choose one or more **Metrics** and how to show them (**Show as**: use *Per-second rate* for counters ending in \`_total\`)."
  place 12 8
  local expr='${fn}({__name__=~"$metric",job=~"$job",instance=~"$instance"}[$__rate_interval])'
  PANELS+=("$(printf '{"type":"timeseries","id":%d,"title":"$metric","repeat":"metric","repeatDirection":"h","maxPerRow":2,"datasource":%s,"gridPos":{"h":9,"w":12,"x":%d,"y":%d},"fieldConfig":{"defaults":{"color":{"mode":"palette-classic"},"custom":{"lineWidth":2,"fillOpacity":10,"showPoints":"never","spanNulls":true}},"overrides":[]},"options":{"legend":{"displayMode":"list","placement":"bottom","showLegend":true},"tooltip":{"mode":"multi","sort":"desc"}},"targets":[{"datasource":%s,"refId":"A","expr":"%s","range":true}]}' \
    "$PID" "$DS" "$PX" "$PY" "$DS" "$(je "$expr")")")
  local vars fnq='Current value : last_over_time,Per-second rate : rate,Increase : increase,Average : avg_over_time,Maximum : max_over_time,Minimum : min_over_time'
  vars="$(var_query instance Host 'label_values(up, instance)' true true "$ALL_CURRENT")"
  vars+=",$(var_query job Job 'label_values(up{instance=~"$instance"}, job)' true true "$ALL_CURRENT")"
  vars+=",{\"name\":\"search\",\"label\":\"Search\",\"type\":\"textbox\",\"query\":\"\",\"current\":{\"text\":\"\",\"value\":\"\"},\"hide\":0}"
  vars+=",$(var_query metric Metrics 'label_values({job=~"$job",instance=~"$instance",__name__=~".*$search.*"}, __name__)' true false '{}')"
  vars+=",{\"name\":\"fn\",\"label\":\"Show as\",\"type\":\"custom\",\"query\":\"$fnq\",\"current\":{\"text\":\"Current value\",\"value\":\"last_over_time\"},\"options\":[],\"multi\":false,\"includeAll\":false,\"hide\":0}"
  write_dashboard autograf-explorer "AutoGraf · Metric Explorer" "Browse any raw Prometheus metric" "$vars" "$1/autograf-explorer.json"
}

gen_dashboards() {  # dir groups(newline separated)
  local dir=$1 groups=$2 g
  gen_overview "$dir" "$groups"
  while read -r g; do
    [[ -z $g || $g == Monitoring ]] && continue
    gen_detail "$dir" "$g"
  done <<<"$groups"
  gen_picker "$dir"
  gen_explorer "$dir"
}

dashboard_groups() {  # groups for enabled local services + remote targets, in catalog order
  local want="," s g
  for s in "${ENABLED[@]}"; do want+="${SVC_GROUP[$s]},"; done
  for s in "${SCRAPE_JOBS[@]}"; do
    local files=("$AG_TARGETS/$s"/*.yml)
    (( ${#files[@]} > 0 )) && want+="${SVC_GROUP[$s]},"
  done
  # remote nodes may be Raspberry Pis: include the Pi row if rpi metrics exist
  while read -r g; do
    if [[ $want == *",$g,"* ]]; then echo "$g"; fi
  done < <(cat_groups)
  return 0
}

# --------------------------------------------------------------------------- #
#  Modes
# --------------------------------------------------------------------------- #
mode_dashboards() {
  mkdir -p "$OUT_DIR/dashboards" "$OUT_DIR/rules"
  [[ -z ${HOST_LABEL:-} ]] && HOST_LABEL=$(hostname -s 2>/dev/null || echo localhost)
  [[ -z $SCRAPE_INTERVAL ]] && SCRAPE_INTERVAL=15s
  local svc_list=${WITH:-node} s
  IFS=, read -r -a ENABLED <<<"$svc_list"
  for s in "${ENABLED[@]}"; do [[ -n ${SVC_PORT[$s]:-} ]] && PORT[$s]=${SVC_PORT[$s]}; done
  build_catalog
  gen_rules "$OUT_DIR/rules/autograf.yml"
  gen_prom_config "$OUT_DIR/prometheus.yml"
  local groups="" g
  for s in "${ENABLED[@]}"; do groups+="${SVC_GROUP[$s]},"; done
  gen_dashboards "$OUT_DIR/dashboards" "$(while read -r g; do if [[ ,$groups == *",$g,"* ]]; then echo "$g"; fi; done < <(cat_groups))"
  ok "Generated config and dashboards for: ${ENABLED[*]} -> $OUT_DIR"
}

mode_add_target() {
  [[ -r $AG_STATE ]] || die "AutoGraf server is not installed on this machine yet."
  load_state; read -r -a ENABLED <<<"${AG_SERVICES:-}"
  local name=${TARGET_NAME:-$TARGET_HOST} s found=0
  name=${name//[^A-Za-z0-9._-]/}
  info "Probing $TARGET_HOST for exporters"
  for s in "${SCRAPE_JOBS[@]}"; do
    if serves_metrics "$TARGET_HOST" "${SVC_PORT[$s]}" "${SVC_SIGNATURE[$s]}"; then
      mkdir -p "$AG_TARGETS/$s"
      printf -- "- targets: ['%s:%s']\n  labels:\n    instance: '%s'\n" "$TARGET_HOST" "${SVC_PORT[$s]}" "$name" >"$AG_TARGETS/$s/$name.yml"
      chmod 0644 "$AG_TARGETS/$s/$name.yml"
      ok "${SVC_GROUP[$s]} exporter found on port ${SVC_PORT[$s]}"
      found=1
    fi
  done
  [[ $found == 1 ]] || die "No exporters reachable on $TARGET_HOST. Run 'sudo ./autograf.sh --agent' there and check the firewall."
  refresh_dashboards
  ok "Now monitoring '$name'. Select it in the Host dropdown in Grafana."
}

mode_remove_target() {
  load_state; read -r -a ENABLED <<<"${AG_SERVICES:-}"
  local s removed=0
  for s in "${SCRAPE_JOBS[@]}"; do
    [[ -f $AG_TARGETS/$s/$TARGET_NAME.yml ]] && { rm -f "$AG_TARGETS/$s/$TARGET_NAME.yml"; removed=1; }
  done
  [[ $removed == 1 ]] || die "No remote target named '$TARGET_NAME'"
  refresh_dashboards
  ok "Removed '$TARGET_NAME'"
}

refresh_dashboards() {
  build_catalog
  local dir=$AG_LIB/dashboards/main
  [[ -d $dir ]] || return 0
  rm -f "$dir"/*.json
  gen_dashboards "$dir" "$(dashboard_groups)"
  chmod -R a+rX "$dir"
}

# --------------------------------------------------------------------------- #
#  Uninstaller: removes ONLY what is listed in the manifest, i.e. what AutoGraf
#  itself created. Anything that already existed before is never touched.
# --------------------------------------------------------------------------- #
M_LINES=()
m_get() {  # type -> values from the manifest
  local l
  for l in "${M_LINES[@]}"; do
    if [[ ${l%% *} == "$1" ]]; then printf '%s\n' "${l#* }"; fi
  done
  return 0
}

pkg_remove_safe() {  # pkg -> removes it only if nothing else on the system depends on it
  case $PKG in
    apt)
      dpkg -s "$1" >/dev/null 2>&1 || return 0
      local n; n=$(apt-get -s purge "$1" 2>/dev/null | grep -c '^Purg') || n=0
      [[ $n == 1 ]] || return 1    # removing it would take other packages with it -> keep
      DEBIAN_FRONTEND=noninteractive apt-get purge -y -qq "$1" >/dev/null 2>&1 ;;
    dnf|yum|zypper)
      rpm -q "$1" >/dev/null 2>&1 || return 0
      rpm -e "$1" >/dev/null 2>&1 ;;   # rpm refuses if another package requires it
    pacman)
      pacman -Q "$1" >/dev/null 2>&1 || return 0
      pacman -R --noconfirm "$1" >/dev/null 2>&1 ;;   # pacman refuses if required
    *) return 1 ;;
  esac
}

grafana_wait() {  # port
  local i; for i in $(seq 1 120); do curl -fs "http://127.0.0.1:$1/api/health" >/dev/null 2>&1 && return 0; sleep 1; done
  return 1
}

mode_uninstall() {
  if [[ ! -f $AG_MANIFEST ]]; then
    [[ -d $AG_ETC || -d $AG_OPT ]] || die "AutoGraf doesn't seem to be installed on this machine."
    uninstall_legacy; return
  fi
  mapfile -t M_LINES <"$AG_MANIFEST"
  local v ours_grafana=0
  [[ -n $(m_get grafana_pkg)$(m_get grafana_tarball) ]] && ours_grafana=1

  printf '\n%sAutoGraf will remove only what it installed:%s\n' "$C_B" "$C_0"
  list() { local title=$1 items; items=$(m_get "$2"); [[ -n $items ]] && printf '  %s%s:%s %s\n' "$C_B" "$title" "$C_0" "$(tr '\n' ' ' <<<"$items")"; return 0; }
  list "Services" unit
  [[ $ours_grafana == 1 ]] && printf '  %sGrafana:%s installed by AutoGraf, will be removed\n' "$C_B" "$C_0"
  list "Packages" pkg
  list "Config files" file; list "Nginx config" nginx_conf; list "Apache config" httpd_conf
  list "Apache modules (disable)" apache_mod; list "RabbitMQ plugins (disable)" rabbitmq_plugin
  list "MySQL users" mysql_user; list "PostgreSQL roles" pg_role; list "System users" user
  if [[ $KEEP_DATA == 1 ]]; then list "Data (kept, --keep-data)" data_dir; else list "Data" data_dir; fi
  local kept; kept=$(m_get kept)
  if [[ -n $kept ]]; then
    printf '\n%sWill NOT be touched (was already on the system):%s\n' "$C_B" "$C_0"
    while read -r v; do printf '  %s•%s %s\n' "$C_G" "$C_0" "$v"; done <<<"$kept"
  fi
  echo
  confirm "Continue?" || exit 0

  # 1. our services
  while read -r v; do
    [[ -z $v ]] && continue
    systemctl disable --now "$v" >/dev/null 2>&1 || true
    rm -f "/etc/systemd/system/$v"
  done < <(m_get unit)
  systemctl daemon-reload
  ok "Stopped and removed AutoGraf services"

  # 2. web server status pages
  while read -r v; do
    [[ -z $v ]] && continue
    rm -f "$v"
    if nginx -t >/dev/null 2>&1; then systemctl reload nginx >/dev/null 2>&1 || true; fi
    ok "Removed nginx status page ($v)"
  done < <(m_get nginx_conf)
  while read -r v; do
    [[ -z $v ]] && continue
    rm -f "$v"
    if apachectl configtest >/dev/null 2>&1; then systemctl reload httpd >/dev/null 2>&1 || true; fi
    ok "Removed Apache status page ($v)"
  done < <(m_get httpd_conf)
  while read -r v; do
    [[ -z $v ]] && continue
    a2dismod -q -f "$v" >/dev/null 2>&1 || true
    if apache2ctl configtest >/dev/null 2>&1; then systemctl reload apache2 >/dev/null 2>&1 || true; fi
    ok "Disabled Apache module $v (AutoGraf had enabled it)"
  done < <(m_get apache_mod)

  # 3. database users and plugins
  while read -r v; do
    [[ -z $v ]] && continue
    if mysql_root "DROP USER IF EXISTS '$v'@'localhost'; DROP USER IF EXISTS '$v'@'127.0.0.1';" >/dev/null; then ok "Dropped MySQL user $v"
    else warn "Could not drop MySQL user '$v' (re-run with MYSQL_ROOT_PASSWORD=... or drop it manually)"; fi
  done < <(m_get mysql_user)
  while read -r v; do
    [[ -z $v ]] && continue
    if (cd /tmp && runuser -u postgres -- psql -q -d postgres -c "DROP ROLE IF EXISTS $v;" >/dev/null 2>&1); then ok "Dropped PostgreSQL role $v"
    else warn "Could not drop PostgreSQL role '$v'; drop it manually: DROP ROLE $v;"; fi
  done < <(m_get pg_role)
  while read -r v; do
    [[ -z $v ]] && continue
    rabbitmq-plugins disable --quiet "$v" >/dev/null 2>&1 && ok "Disabled RabbitMQ plugin $v" || warn "Could not disable RabbitMQ plugin $v"
  done < <(m_get rabbitmq_plugin)

  # 4. Grafana
  local gsvc gprov gport=${AG_GRAFANA_PORT:-3000}
  gsvc=$(m_get grafana_svc | sed -n 1p); gprov=$(m_get grafana_prov | sed -n 1p)
  if [[ $ours_grafana == 1 ]]; then
    systemctl disable --now "${gsvc:-grafana-server}" >/dev/null 2>&1 || true
    if [[ -n $(m_get grafana_tarball) ]]; then
      rm -rf /opt/grafana; ok "Removed Grafana (tarball install)"
    elif pkg_remove_safe grafana; then ok "Removed Grafana package"
    else warn "Grafana package was kept because other packages depend on it"; fi
  elif [[ -n $gsvc && -n $gprov ]] && systemctl cat "$gsvc.service" >/dev/null 2>&1; then
    # Grafana was already there: remove our datasource and dashboards from its database, keep the rest
    rm -f "/etc/systemd/system/$gsvc.service.d/autograf.conf"
    systemctl daemon-reload
    printf 'apiVersion: 1\ndeleteDatasources:\n  - name: AutoGraf Prometheus\n    orgId: 1\n' >"$gprov/datasources/autograf.yaml"
    rm -f "$AG_LIB"/dashboards/*/*.json     # provider deletes the dashboards whose files are gone
    if systemctl is-active --quiet "$gsvc"; then
      systemctl restart "$gsvc"; grafana_wait "$gport" || true; sleep 3
    fi
    rm -f "$gprov/datasources/autograf.yaml" "$gprov/dashboards/autograf.yaml"
    systemctl is-active --quiet "$gsvc" && systemctl restart "$gsvc"
    ok "Removed AutoGraf's datasource and dashboards from your existing Grafana (Grafana itself is kept)"
  fi

  # 5. files and repositories we created
  while read -r v; do [[ -n $v ]] && rm -f "$v"; done < <(m_get file)
  while read -r v; do [[ -n $v ]] && zypper --non-interactive removerepo "$v" >/dev/null 2>&1; done < <(m_get zypper_repo)
  systemctl daemon-reload

  # 6. packages AutoGraf installed as prerequisites
  local keptpkgs=()
  while read -r v; do
    [[ -z $v ]] && continue
    if pkg_remove_safe "$v"; then ok "Removed package $v"; else keptpkgs+=("$v"); fi
  done < <(m_get pkg)
  [[ ${#keptpkgs[@]} -gt 0 ]] && warn "Kept packages that other software now depends on: ${keptpkgs[*]}"

  # 7. system users
  while read -r v; do
    [[ -z $v ]] && continue
    userdel "$v" >/dev/null 2>&1 && ok "Removed system user $v" || true
  done < <(m_get user)

  # 8. data + our directories
  if [[ $KEEP_DATA == 0 ]]; then
    while read -r v; do [[ -n $v && $v == /* ]] && rm -rf "$v"; done < <(m_get data_dir)
  fi
  while read -r v; do [[ -n $v && -d $v ]] && rmdir "$v" 2>/dev/null; done < <(m_get emptydir | sort -r)
  while read -r v; do [[ -n $v && $v == /* ]] && rm -rf "$v"; done < <(m_get dir)
  rm -f /usr/local/sbin/autograf-uninstall

  printf '\n%sAutoGraf has been removed.%s' "$C_B$C_G" "$C_0"
  [[ $KEEP_DATA == 1 ]] && printf ' Data kept in: %s' "$(m_get data_dir | tr '\n' ' ')"
  printf '\n'
  if [[ $PKG == apt && -n $(m_get pkg) ]]; then printf '%s  Tip: "apt autoremove" cleans up leftover dependencies.%s\n' "$C_D" "$C_0"; fi
  return 0
}

uninstall_legacy() {  # installs made before the manifest existed: remove only unmistakably-AutoGraf things
  warn "No install manifest found (installed by an older AutoGraf). Removing only AutoGraf's own files;"
  warn "packages, Grafana, system users and DB users are left untouched."
  confirm "Continue?" || exit 0
  local u
  for u in /etc/systemd/system/autograf-*.service /etc/systemd/system/autograf-*.timer; do
    systemctl disable --now "$(basename "$u")" >/dev/null 2>&1 || true
    rm -f "$u"
  done
  if [[ -f /etc/nginx/conf.d/autograf-status.conf ]]; then
    rm -f /etc/nginx/conf.d/autograf-status.conf; nginx -t >/dev/null 2>&1 && systemctl reload nginx || true
  fi
  if [[ -f /etc/httpd/conf.d/autograf-status.conf ]]; then
    rm -f /etc/httpd/conf.d/autograf-status.conf; apachectl configtest >/dev/null 2>&1 && systemctl reload httpd || true
  fi
  local prov=${AG_GRAFANA_PROV:-/etc/grafana/provisioning} svc=${AG_GRAFANA_SERVICE:-grafana-server}
  rm -f "$prov/datasources/autograf.yaml" "$prov/dashboards/autograf.yaml" "/etc/systemd/system/$svc.service.d/autograf.conf"
  systemctl daemon-reload
  systemctl is-active --quiet "$svc" && systemctl restart "$svc"
  rm -rf "$AG_OPT" "$AG_ETC"
  [[ $KEEP_DATA == 1 ]] || rm -rf "$AG_LIB"
  rm -f /usr/local/sbin/autograf-uninstall
  ok "AutoGraf files removed."
}

install_self() {  # keep a copy so "sudo autograf-uninstall" works later
  local src=${BASH_SOURCE[0]:-}
  mkdir -p "$AG_OPT"
  if [[ -f $src && $(readlink -f "$src") != "$AG_OPT/autograf.sh" ]]; then
    cp "$src" "$AG_OPT/autograf.sh.new" && chmod 0755 "$AG_OPT/autograf.sh.new" && mv -f "$AG_OPT/autograf.sh.new" "$AG_OPT/autograf.sh"
  fi
  if [[ -x $AG_OPT/autograf.sh ]]; then
    printf '#!/bin/sh\n# AutoGraf uninstaller\nexec %s/autograf.sh --uninstall "$@"\n' "$AG_OPT" >/usr/local/sbin/autograf-uninstall
    chmod 0755 /usr/local/sbin/autograf-uninstall
  fi
}

primary_ip() {
  local ip
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<NF;i++) if ($i=="src") {print $(i+1); exit}}') || true
  [[ -z $ip ]] && ip=$(hostname -I 2>/dev/null | awk '{print $1}')
  echo "${ip:-localhost}"
}

mode_agent() {
  print_detection
  confirm "Install exporters for the services above (listening on all interfaces)?" || exit 0
  install_prereqs
  setup_exporters
  install_self
  save_state
  local ip; ip=$(primary_ip)
  printf '\n%sAgent ready.%s On your AutoGraf server run:\n\n    sudo ./autograf.sh --add-target %s --name %s\n\n' "$C_B$C_G" "$C_0" "$ip" "$HOST_LABEL"
  warn "Exporters are reachable from the network. Restrict ports ${SVC_PORT[node]}-$((SVC_PORT[docker])) to your server with a firewall."
}

mode_server() {
  print_detection
  confirm "Install Grafana + Prometheus and monitor the services above?" || exit 0
  install_prereqs
  setup_exporters
  build_catalog
  setup_prometheus
  grafana_install
  grafana_provision
  save_state
  grafana_start || true
  grafana_set_password
  install_self
  save_state

  local ip s; ip=$(primary_ip)
  printf '\n%s  AutoGraf is ready!  %s\n\n' "$C_B$C_G" "$C_0"
  printf '  Grafana:   %shttp://%s:%s%s\n' "$C_B" "$ip" "$GRAFANA_PORT" "$C_0"
  printf '  User:      admin\n'
  printf '  Password:  %s\n\n' "$GRAFANA_PW_MSG"
  printf '  Dashboards (folder "AutoGraf"):\n'
  printf '    • Overview         home dashboard, auto-built from what was detected\n'
  for s in "${ENABLED[@]}"; do printf '    • %-16s detail dashboard\n' "${SVC_GROUP[$s]}"; done
  printf '    • Picker           choose a category + the stats you want to see\n'
  printf '    • Metric Explorer  browse any raw metric\n\n'
  for s in "${NOTES[@]}"; do warn "$s"; done
  printf '  Re-run this script any time you install new services; it picks them up automatically.\n'
  [[ -x /usr/local/sbin/autograf-uninstall ]] && printf '  To remove AutoGraf later:  sudo autograf-uninstall\n'
  echo
}

main() {
  parse_args "$@"
  if [[ $MODE == dashboards ]]; then mode_dashboards; exit 0; fi
  preflight
  load_state
  case $MODE in
    list) detect_services; print_detection ;;
    uninstall) mode_uninstall ;;
    add-target) mode_add_target ;;
    remove-target) mode_remove_target ;;
    agent) detect_services; mode_agent ;;
    server) detect_services; mode_server ;;
  esac
}

main "$@"
