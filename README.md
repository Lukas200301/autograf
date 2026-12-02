# AutoGraf

**One command to turn any Linux machine (including a Raspberry Pi) into a fully monitored box with Grafana.**

AutoGraf installs Grafana and Prometheus, **detects what's running on your system** (databases, web servers, Docker, Raspberry Pi hardware and more), installs the right exporters and builds dashboards for exactly what you have.

```bash
curl -fsSL https://raw.githubusercontent.com/Lukas200301/autograf/main/autograf.sh -o autograf.sh
sudo bash autograf.sh
```

Then open `http://<your-ip>:3000`. The login details are printed at the end of the install.

![Overview dashboard](docs/overview.png)

---

## What you get

| Dashboard | What it shows |
|---|---|
| **Overview** (home) | Status of every service plus the most important stats. It is built automatically from what was detected. |
| **One per service** | Every collected stat for System, MySQL, PostgreSQL, Redis and the rest. |
| **Picker** 🎛️ | Choose a **Category** and then any **Stats** from the dropdowns. Each stat you pick gets its own panel, so you can build your own view. |
| **Metric Explorer** 🔎 | Browse *any* raw Prometheus metric. Pick a job, search, choose metrics and choose how to show them (value, rate, average and so on). |

All dashboards have a **Host** dropdown, so they work across several machines (see [Monitoring multiple machines](#monitoring-multiple-machines)).

<details><summary>Screenshots: Picker and Metric Explorer</summary>

![Picker](docs/picker.png)
![Metric Explorer](docs/explorer.png)

</details>

## What gets detected

| Service | How it's detected | What AutoGraf sets up |
|---|---|---|
| System (CPU, RAM, disks, network, temperature, systemd) | always | `node_exporter` |
| Raspberry Pi | `/proc/device-tree/model` + `vcgencmd` | under-voltage/throttling flags, SoC temperature, ARM clock, core voltage |
| MySQL / MariaDB | running service or port 3306 | `mysqld_exporter` + read-only `autograf_exporter` DB user |
| PostgreSQL | running service or port 5432 | `postgres_exporter` + `autograf` role (`pg_monitor`, peer auth, no password) |
| Redis / Valkey | running service or port 6379 | `redis_exporter` (reads `requirepass` automatically) |
| MongoDB | running service or port 27017 | Percona `mongodb_exporter` (amd64/arm64) |
| Nginx | running service | local-only `stub_status` on 127.0.0.1:8089 + `nginx-prometheus-exporter` |
| Apache | running service | `mod_status` (local only) + `apache_exporter` |
| Docker | running service | cAdvisor (per-container CPU, memory, network) |
| RabbitMQ | running service | enables the built-in `rabbitmq_prometheus` plugin |

Installed something new later? **Just run the script again.** It picks up new services and regenerates the dashboards. Removed a service? A re-run stops its exporter and drops it from the dashboards. **Only services that are actually on the machine ever appear.** The Service status panel shows UP only when both the exporter *and* the service itself respond, so DOWN means something you have really is broken.

## Supported systems

- **Distros:** Debian, Ubuntu, Raspberry Pi OS, Fedora, RHEL/Rocky/Alma, CentOS Stream, openSUSE, Arch. Other distros fall back to the Grafana tarball. **systemd is required.**
- **CPUs:** x86_64, arm64, armv7 (Pi 2/3/4 with 32-bit OS) and armv6 (Pi Zero/1, best effort).

On Raspberry Pis and machines with less than 1.5 GB RAM, AutoGraf uses a 30-second scrape interval. Prometheus disk usage is capped automatically (25% of free space, at most 20 GB) to protect SD cards.

## Options

```text
sudo ./autograf.sh [options]

  --list                   Only show what would be detected
  -y, --yes                Don't ask for confirmation
  --with mysql,redis       Force-enable services
  --without docker         Never set up these services
  --admin-password PW      Grafana admin password (default: random on fresh installs)
  --port 3000              Grafana port
  --retention 15d          How long to keep data
  --retention-size 4GB     Max Prometheus disk usage (default: auto)
  --scrape-interval 15s    Scrape interval
  --community              Also import popular community dashboards from grafana.com
  --upgrade                Re-download the latest exporter / Prometheus binaries
  --agent                  Exporters only, for machines watched by a central server
  --add-target HOST --name NAME / --remove-target NAME
  --uninstall [--keep-data]
```

If MySQL's root user needs a password, run `sudo MYSQL_ROOT_PASSWORD=secret ./autograf.sh`.

## Monitoring multiple machines

Run the full install on one machine (the **server**). On every other machine run:

```bash
sudo ./autograf.sh --agent
```

Then add each one to the server:

```bash
sudo ./autograf.sh --add-target 192.168.1.42 --name kitchen-pi
```

The server probes the host, finds its exporters and starts scraping it. The new host shows up in every dashboard's **Host** dropdown. Agent exporters listen on the network, so firewall ports 9100–9280 so only your server can reach them.

## How it works

```
 exporters ──scrape──▶ Prometheus ──recording rules──▶ autograf:pick{group, pick, unit}
 (node, mysql, ...)    127.0.0.1:9090                         │
                                                              ▼
                                                    Grafana dashboards
```

Every stat on the dashboards is defined once in the script's **metric catalog** (`build_catalog`). Each one becomes a Prometheus recording rule that writes to the metric `autograf:pick`, with `group`, `pick` and `unit` labels. That is what makes the Picker work: its dropdowns simply list the label values that have data. **To add your own stat, add one `pick` line to the catalog and re-run the script.**

Everything AutoGraf installs is namespaced, so it won't clash with existing installs:

| Path | Contents |
|---|---|
| `/opt/autograf/bin` | Prometheus and exporter binaries |
| `/etc/autograf` | Prometheus config, rules, remote targets, exporter credentials (0600) |
| `/var/lib/autograf` | Prometheus data, generated dashboards, textfile metrics |
| `autograf-*.service` | systemd units (`systemctl list-units 'autograf-*'`) |

All exporters and Prometheus listen on **127.0.0.1 only** (except in `--agent` mode). Only Grafana is reachable from the network.

## Uninstall

```bash
sudo autograf-uninstall               # installed with AutoGraf
sudo ./uninstall.sh                   # or from this repo
sudo autograf-uninstall --keep-data   # keep collected metrics and Grafana data
```

The uninstaller removes **only what AutoGraf itself installed**. While installing, AutoGraf writes a manifest (`/etc/autograf/manifest`) listing everything it created, and the uninstaller undoes exactly that list:

| Already on your system before AutoGraf | AutoGraf installed it |
|---|---|
| **Kept**: Grafana, curl, gnupg, your own datasources and dashboards, Apache `mod_status` if it was already on, an existing node_exporter it reused | **Removed**: exporters, Prometheus, Grafana (only if AutoGraf installed it), packages it pulled in, its system users, the `autograf_exporter` / `autograf` DB users, the nginx/Apache status pages, the RabbitMQ plugin it enabled |

If Grafana was already installed, only AutoGraf's datasource, dashboards and settings are removed from it. Packages are only removed when nothing else depends on them. Before anything is touched, the uninstaller shows what will be removed and what will be kept.

## Troubleshooting

- **A service shows DOWN:** run `journalctl -u autograf-<name>-exporter -n 50`.
- **Grafana:** run `journalctl -u grafana-server -n 50`. The first start on a Pi Zero can take a few minutes.
- **A download fails:** AutoGraf already falls back to a second download method automatically. If it still fails, check your internet connection and run the script again later.
- **Test dashboard generation without installing:** `./autograf.sh --dashboards-only ./out --with node,mysql,redis`.

## License

MIT
