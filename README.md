# ansible-prometheus

[![CI](https://github.com/mrasdev/ansible-prometheus/actions/workflows/ci.yml/badge.svg)](https://github.com/mrasdev/ansible-prometheus/actions/workflows/ci.yml)

Ansible playbooks for a Proxmox homelab: Prometheus with node_exporter and
pve_exporter, monitoring targets generated from the inventory, alert rules
with mails via Alertmanager, Grafana dashboards deployed as code, plus a
weekly unattended update run for the LXC containers.

## Scope

This is a learning project. The goal is to understand the core concepts
by building something I actually run at home:

- inventory, groups and group variables
- playbooks with several plays
- idempotent tasks using the `apt`, `systemd_service` and `template` modules
- Jinja2 templates generated from inventory data
- handlers that restart a service only when its configuration changed
- unattended runs from a systemd timer, with the result reported to Home Assistant and by mail
- the control node itself configured by a playbook, its secrets kept in Ansible Vault
- testing and linting playbooks in GitHub Actions, including an idempotence check
- a REST API driven with the `uri` module: Grafana dashboards as code, idempotent
- PromQL: counters and `rate()`, aggregation, joins with `group_left`, forecasts with `deriv()`
- alert rules checked with `promtool`, mails through Alertmanager

Prometheus and node_exporter are installed from the Debian packages,
pve_exporter from PyPI into a virtualenv. Grafana itself is installed by
hand; Ansible only manages its datasource and dashboards. TLS is out of
scope for now.

## How this project was built

Concepts and design were worked out in a discussion with Claude
(Anthropic). The decisions are mine. Most of the code was written by
Claude Opus 5.5, and then reviewed, tested in CI and committed by me.
This is part of the exercise: learning a new tool by specifying,
understanding and reviewing AI-written code.

## Playbooks

| Playbook | Does | Used |
|---|---|---|
| [`site.yml`](site.yml) | installs node_exporter, Prometheus with alert rules, pve_exporter and Alertmanager, generates the scrape configuration | manually, after inventory or rule changes |
| [`update.yml`](update.yml) | upgrades Debian packages and, where enabled, Docker Compose stacks | weekly by systemd timer |
| [`controller.yml`](controller.yml) | sets up the weekly update run on the control node | manually, after changes to the run |
| [`grafana.yml`](grafana.yml) | deploys the Prometheus datasource and the dashboards to Grafana | manually, after dashboard changes |

## Monitoring: site.yml

```
Ansible control node (LXC)
 │  SSH
 ├─► every host in group "nodes"        → node_exporter (port 9100)
 ├─► the host in group "monitoring"     → Prometheus (port 9090)
 │                                         ├─ scrapes every node on :9100
 │                                         ├─ pve_exporter (localhost:9221)
 │                                         │    └─ Proxmox API of the host in group "hypervisor"
 │                                         └─ Alertmanager (localhost:9093) → mail
 └─► the host in group "grafana_server" → Grafana HTTP API (grafana.yml)
                                           └─ datasource: Prometheus
```

| Play | Hosts | Does |
|---|---|---|
| 1 | `nodes` | installs, starts and enables `prometheus-node-exporter` |
| 2 | `monitoring` | installs Prometheus with the alert rules; if there is a host in `hypervisor`, pve_exporter with a read-only API token; if `mail_to` is set, Alertmanager; deploys `prometheus.yml` from a template, starts and enables the services |

In the homelab, `nodes` contains the Proxmox host and, as a child group,
every container in `apt`. node_exporter therefore runs on all managed
hosts. The Prometheus server monitors itself as well.

### Scrape targets from the inventory

[`templates/prometheus.yml.j2`](templates/prometheus.yml.j2) loops over
`groups['nodes']` and writes one target per host, using `ansible_host` as
the address and the inventory name as a `host` label. Adding a host to the
inventory and running the playbook is all it takes to monitor it. There is
no second list to keep in sync.

Before the file is deployed, it is checked with `promtool check config`.
If the check fails, the old configuration stays in place. Prometheus is
restarted by a handler, and only when the generated file has changed, so
a second run reports `changed=0`.

The systemd collector of node_exporter (enabled in Debian) writes one
series per unit and state. Only `failed` is used, so the other four states
are dropped with `metric_relabel_configs` when they are scraped. That
removes about a fifth of all series and keeps the 15-day retention small.

### Proxmox guests: pve_exporter

node_exporter inside an LXC container is only partly useful. Memory, disk
and network are the container's own (via lxcfs and its network namespace),
but CPU, load and hardware sensors are those of the host:

| Metric in a container | Correct? | Measured |
|---|---|---|
| `node_memory_*` | yes | shows the container limit |
| root filesystem, network | yes | |
| `node_cpu_seconds_total` | no | a 1-core container idle in Proxmox showed 90 % busy |
| `node_load*` | no | the same value in every container |
| `node_hwmon_*` | no | every container lists the host's sensors |

[pve_exporter](https://github.com/prometheus-pve/prometheus-pve-exporter)
reads the guests from the Proxmox API instead, with the same numbers as the
Proxmox GUI. It also covers VMs and stopped guests, which have no
node_exporter.

- It runs on the Prometheus host and listens on `127.0.0.1` only; Prometheus
  passes the Proxmox host as `?target=` (multi-target exporter pattern).
- It is not packaged in Debian 12, so it is installed from PyPI into a
  virtualenv at a pinned version.
- It uses an API token of the user `prometheus@pve` with the built-in role
  `PVEAuditor` (read-only). `site.yml` creates the token with `pveum` on the
  Proxmox host (`delegate_to`) and writes it straight to
  `/etc/prometheus/pve.yml` (mode `0640`, `no_log`). The secret never
  reaches the repository or the control node's disk. Proxmox shows a token
  secret only once, so a token is created only when that file is missing;
  to rotate it, delete the file and run `site.yml` again.

### Alerts by mail

[`files/alert-rules.yml`](files/alert-rules.yml) holds the alert rules.
`site.yml` checks them with `promtool check rules` before deploying, so a
broken rule never reaches Prometheus.

| Alert | Fires when | for |
|---|---|---|
| `TargetDown` | a target cannot be scraped | 5 min |
| `FilesystemAlmostFull` | a filesystem is more than 80 % full | 15 min |
| `FilesystemFullSoon` | `predict_linear` over 24 h says it is full within 7 days | 1 h |
| `SystemdUnitFailed` | a systemd unit is `failed` | 15 min |
| `ProxmoxStorageAlmostFull` | a Proxmox storage is more than 90 % full | 15 min |

`for` keeps short spikes from sending mails: the condition must hold for
that long. Prometheus evaluates the rules and passes firing alerts to
Alertmanager on the same host, which groups them, sends one mail per alert
type, repeats it once a day while it is active, and sends a second mail
when it is resolved.

Alertmanager uses the SMTP settings of the control node (the same as the
result mail of the weekly run), so there is only one place for them. It is
set up only if `mail_to` is set. Because the SMTP password is vault
encrypted, `site.yml` then needs `--vault-password-file`. Alertmanager
listens on `127.0.0.1` only, with the cluster port disabled.

## Dashboards: grafana.yml

Two dashboards at the top level of Grafana, tagged `prometheus`, stored as JSON in
[`grafana/dashboards/`](grafana/dashboards):

| Dashboard | Shows |
|---|---|
| Proxmox Clients | targets down, running and stopped guests, guests without "start at boot" or backup job, failed systemd units; a table of all guests; filesystem usage with a "full in less than 30 days" forecast; Proxmox storage; top 5 guests by CPU, RAM and network |
| Proxmox Host | CPU by mode, load, memory, swap, disk throughput and utilisation, uplink traffic, CPU and NVMe temperatures, filesystems |

Every panel description explains its PromQL query (in German), so the
dashboards double as notes on the query language.

[`grafana.yml`](grafana.yml) talks to the Grafana HTTP API with
`ansible.builtin.uri`, no extra collection needed:

1. create or update the Prometheus datasource with a fixed uid, which the
   dashboards refer to
2. read every JSON file from the repository and the dashboard with the same
   uid from Grafana; send it only if it differs (`id` and `version` are
   ignored, Grafana adds them), so a second run reports `changed=0`

The playbook runs on the Grafana host against `localhost:3000`, so the API
does not need to be reachable from the network. It authenticates with the
token of a Grafana service account (role Admin), stored with
`ansible-vault encrypt_string` in
[`group_vars/grafana_server.yml`](group_vars/grafana_server.yml).

Unlike file provisioning, dashboards deployed through the API stay fully
editable in the Grafana GUI. The repository remains the source of truth:
a change made in the GUI is overwritten by the next run, unless it was
exported ("Export" > "Export as JSON", without "Export for sharing
externally") and committed. Remove `id` and `version` from the exported
file.

## Updates: update.yml

`update.yml` upgrades all packages on the hosts in group `apt`. For hosts
in group `docker`, the variable `compose_auto_update` decides:

- `true`: pull new images, recreate the containers, remove unused images
- `false`: no change, the run only prints a reminder for a manual update

The playbook never reboots a host, it only reports that a reboot is needed.
Unused Docker images are removed only after 7 days, so a rollback to the
previous image works without pulling it again.

## The weekly run: controller.yml

On the control node, a systemd timer starts the run every Sunday at 03:00.
[`files/ansible-update.sh`](files/ansible-update.sh), protected by `flock`
against overlapping runs, does:

1. `git pull --ff-only`, so the run always uses the committed state and
   never merges anything by itself
2. `ansible-playbook update.yml`
3. a summary to Home Assistant via webhook: `ok` or `failed`, hosts that
   need a reboot or a manual update, failed or unreachable hosts
4. optionally a mail with the same summary and the full playbook output,
   sent with `msmtp` over an SMTP relay. A push notification is quickly
   swiped away, the mail stays in the inbox as a record of every run.

[`controller.yml`](controller.yml) deploys the script, the
[service](files/ansible-update.service) and the [timer](files/ansible-update.timer)
and enables the timer. The control node is therefore reproducible from the
repository like every other host.

The webhook URL and the SMTP password are secrets. They are stored in
[`group_vars/controller.yml`](group_vars/controller.yml), encrypted with
`ansible-vault encrypt_string`. Only these values are encrypted, so
`update.yml` runs without the vault password. `controller.yml` writes the
URL to `/etc/ansible-update.env` and the SMTP settings to `/etc/msmtprc`
(both mode `0600`) with `diff: false`, so they do not show up in `--diff`
output either.

The mail is optional: it is sent only if `mail_to` is set. Addresses and
the SMTP host are set for the control node in the git-ignored inventory
(see [`inventory/hosts.example.yml`](inventory/hosts.example.yml)), so they
stay out of the public repository. Only `msmtp` is installed, not
`msmtp-mta`: the control node gets no system-wide `sendmail`, so packages
like `apt-listchanges` cannot start sending mails on their own.

## Backups: not done by Ansible

Backups are done by scheduled backup jobs in Proxmox itself, independent
of Ansible. The weekly job for the containers runs on Sunday at 01:30 in
snapshot mode, 90 minutes before the update, so every update has a fresh
restore point. Backup results are checked in Proxmox, not by this
repository.

## Design decisions

- **Backups belong to Proxmox, not to Ansible.** The first version had a
  `backup.yml` that ran a stop-mode `vzdump` for every guest before the
  update. In practice the wrapper script never called it, and nobody
  noticed, because the update itself succeeded. At the same time the
  Proxmox job had been reduced to a single VM, so the containers went
  six days without a backup. A manual run of `backup.yml` then hung on a
  container whose NFS mount had blocked a process. Lesson: one system
  is responsible for backups, and it is the one that is built for it.
  `backup.yml` was removed (it is still in the git history).
- **Docker updates are opt-in per host.** Stacks where a new release can
  break things (database migrations, breaking changes) are updated by hand
  after reading the release notes. `compose_auto_update` makes this an
  explicit decision in the inventory.
- **Report, don't act.** The run reports reboots and manual updates
  instead of doing them unattended at night.
- **No recommended packages on the Prometheus host.** With recommends,
  the `prometheus` package pulled in `ipmitool` and `nvme-cli`. Their
  services failed in the container and showed up as failed units on the
  dashboard. `install_recommends: false` keeps the container lean.
- **Plain modules and commands over extra collections.** `docker compose`
  is called directly instead of `community.docker`, and the Grafana API
  through `uri` instead of `community.grafana`, so the control node needs
  nothing but `ansible-core`.
- **Guest metrics from the hypervisor, not from inside the container.**
  See the table above: node_exporter in an LXC reports host values for CPU
  and load. pve_exporter takes them from Proxmox.
- **Dashboards through the API, not file provisioning.** Provisioned
  dashboards are read-only or silently overwritten in the GUI. Through the
  API they behave like any other dashboard, and trying something out in the
  GUI stays possible.
- **15 days of retention are enough.** The dashboards are for spotting
  problems (a container filling up its disk with logs shows within hours),
  not for capacity planning over months. Prometheus does not downsample,
  so a long retention would cost disk space (about 0.35 GB per day here)
  and make long ranges slow. Long-term storage would be a separate system
  such as VictoriaMetrics or Thanos.

## Usage

Requirements:

- a Linux control node with Ansible (`apt install ansible`)
- Debian-based targets reachable via SSH with key authentication
- root login or a user with sudo rights on the targets

Create your inventory from the example. `inventory/hosts.yml` is
git-ignored, so real addresses are never committed.
[`ansible.cfg`](ansible.cfg) points to it, so `-i` is not needed.

```
cp inventory/hosts.example.yml inventory/hosts.yml
```

```yaml
all:
  vars:
    ansible_user: root

controller:
  hosts:
    ansible01:
      ansible_connection: local

monitoring:
  hosts:
    prometheus01:

hypervisor:
  hosts:
    pve01:

grafana_server:
  hosts:
    app01:

nodes:
  hosts:
    pve01:
      ansible_host: 192.0.2.20
  children:
    apt:

apt:
  hosts:
    prometheus01:
      ansible_host: 192.0.2.10
    app01:
      ansible_host: 192.0.2.30

docker:
  hosts:
    app01:
      compose_file: /root/docker-compose.yml
      compose_auto_update: true
```

Check the inventory and the connection, do a dry run, then apply. With
`mail_to` set (alert mails), `site.yml` reads the vault-encrypted SMTP
password and needs the vault password file:

```
ansible-inventory --graph
ansible all -m ping
ansible-playbook site.yml --check --diff --vault-password-file ~/.ansible-vault-pass
ansible-playbook site.yml --vault-password-file ~/.ansible-vault-pass
```

To set up the weekly run on the control node, encrypt the webhook URL
and run `controller.yml`. `read -rs` keeps the URL out of the shell history;
`encrypt_string` writes no final newline, so the `echo` adds one for yamllint.

```
read -rs URL && printf '%s' "$URL" | ansible-vault encrypt_string --vault-password-file ~/.ansible-vault-pass --stdin-name ha_webhook_url >> group_vars/controller.yml; unset URL
echo >> group_vars/controller.yml
ansible-playbook controller.yml --vault-password-file ~/.ansible-vault-pass --check --diff
ansible-playbook controller.yml --vault-password-file ~/.ansible-vault-pass
systemctl list-timers ansible-update.timer
```

For the optional result mail, set `mail_to` and the `smtp_*` variables in
the inventory, encrypt the SMTP password the same way, deploy again and
send a test mail:

```
read -rs PW && printf '%s' "$PW" | ansible-vault encrypt_string --vault-password-file ~/.ansible-vault-pass --stdin-name smtp_password >> group_vars/controller.yml; unset PW
echo >> group_vars/controller.yml
ansible-playbook controller.yml --vault-password-file ~/.ansible-vault-pass
printf 'Subject: msmtp test\n\ntest\n' | msmtp you@example.org
```

Afterwards, `http://<prometheus-host>:9090/targets` lists every node and,
with a host in `hypervisor`, the `pve` job. All of them should be `UP`.

For the dashboards, create a service account with the role Admin in
Grafana (Administration > Users and access > Service accounts), add a
token, encrypt it and run `grafana.yml`:

```
read -rs T && printf '%s' "$T" | ansible-vault encrypt_string --vault-password-file ~/.ansible-vault-pass --stdin-name grafana_token >> group_vars/grafana_server.yml; unset T
echo >> group_vars/grafana_server.yml
ansible-playbook grafana.yml --vault-password-file ~/.ansible-vault-pass
```

The dashboards are made for this homelab and assume:

- the datasource uid `prometheus` (created by `grafana.yml`)
- the label `host` from the inventory name, and `proxmox` as the name of
  the Proxmox host (dashboard variable `host` in "Proxmox Host")
- a physical network interface named `en*` or `eth*` and disks named
  `nvme*`, `sd*` or `vd*`

Change these in the JSON files if your setup differs.

node_exporter has no authentication. Keep port 9100 reachable only from
the local network.

## Continuous integration

The [CI workflow](.github/workflows/ci.yml) has two jobs. `test` only runs
when `lint` passes.

**lint**

- `yamllint --strict` with the rules ansible-lint expects ([`.yamllint`](.yamllint))
- `ansible-lint` with the `production` profile ([`.ansible-lint`](.ansible-lint))
- `ansible-playbook --syntax-check` for every playbook

**test** runs `site.yml` on the GitHub runner itself.
[`inventory/local.yml`](inventory/local.yml) puts `localhost` into both
groups and uses a local connection without SSH.

1. first run: installs and configures everything
2. second run: must report `changed=0` (idempotence)
3. Prometheus (`/-/ready`) and node_exporter (`/metrics`) respond
4. the Prometheus API reports the node target as `health=up`, which proves
   that the generated configuration works

`update.yml`, `controller.yml` and `grafana.yml` need real containers,
the control node or a Grafana server, so CI only lints and syntax-checks
them. The pve_exporter and Alertmanager parts of `site.yml` are skipped in CI,
because the local inventory has no `hypervisor` and no `controller` group.
The alert rules are deployed and checked with `promtool` in CI as well.

The workflow token is read-only, `actions/checkout` is pinned to a
commit hash and credentials are not persisted in the checkout.

The runner is Ubuntu, while the targets at home are Debian. Both use the
same packages, but the CI is not a full substitute for a run against the
real hosts.

## Status and roadmap

- [x] Prometheus and node_exporter via apt, CI with idempotence check
- [x] Separate groups for monitored hosts and the Prometheus server
- [x] Scrape configuration generated from the inventory, validated with promtool
- [x] Handler: restart only on configuration changes
- [x] CI hardening: pinned actions, read-only token
- [x] Deployment to the homelab: node_exporter on the Proxmox host and all containers
- [x] Weekly unattended update run via systemd timer, result reported to Home Assistant
- [x] Linting in CI: yamllint, ansible-lint (production profile), syntax check
- [x] Timer, service unit and wrapper script in the repository, deployed by `controller.yml`; webhook URL in Ansible Vault
- [x] Optional result mail via msmtp, SMTP password in Ansible Vault
- [x] pve_exporter with a read-only API token created by the playbook
- [x] Grafana datasource and dashboards as code, deployed through the HTTP API
- [x] Alert rules checked with `promtool check rules`, mails via Alertmanager
- [ ] blackbox_exporter: HTTP checks for the web services

Out of scope for this project: TLS, long-term storage, and
creating containers with `community.general.proxmox`.
New containers are cloned from a template in Proxmox and then added to the
inventory.
