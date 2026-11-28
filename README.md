# Network Configuration Management and Recovery with Oxidized and VyOS

A Windows-based network management lab with two VyOS routers. Oxidized fetches their configurations over SSH and stores revisions in Git. A local dashboard monitors fetches and configuration drift, guides recovery experiments, and records measurements from live ICMP and HTTP checks.

## What the project demonstrates

- Configuration backup for two routers, with periodic and on-demand fetches.
- Git history and diffs, approved baselines, and Ed25519 approval signatures.
- Detection of failed fetches and configuration drift. VyOS `Last commits` comments are excluded from the drift comparison.
- Per-router interface state and link outage history from a local Ruby extension of the VyOS model.
- Restoration of an isolated route from Git, with a downloadable report and end-to-end ping measurements.
- Guarded VyOS changes with `commit-confirm`, a configuration audit, and a timeline of fetch, Git, Syslog, and connectivity events.
- A measured comparison of periodic fetches and Syslog-triggered fetches.
- Git-based service recovery on a standby router and automatic VRRP takeover, both measured from the same HTTP endpoint.
- An English and Arabic dashboard. The language switch preserves the selected router and section.

## Architecture

```mermaid
flowchart LR
    Browser["Browser · 127.0.0.1:8187"] --> Dashboard["Ruby dashboard"]
    Dashboard -->|"Local Oxidized API"| Oxidized["Oxidized 0.38.0"]
    Oxidized -->|"SSH · VMware Host-only"| Primary["vyos-lab"]
    Oxidized -->|"SSH · VMware Host-only"| Standby["vyos-lab-2"]
    Oxidized --> Backups["Docker volume · Git, fetches, interface snapshots"]
    Backups --> Dashboard
    Dashboard --> Records["Docker volume · approvals and experiment results"]
```

The reference setup uses Windows 11, Docker Desktop with WSL 2, VMware Workstation, and VyOS Stream 2026.03. The dashboard is bound to the Windows loopback address. Its Oxidized API connection uses port 8888 on loopback inside the shared container network namespace.

## Run locally

### 1. Prepare the lab routers

Connect two VyOS virtual machines to the same Host-only network in VMware. Assign different management IPv4 addresses. This project was tested with `vyos-lab` at `192.168.153.128` and `vyos-lab-2` at `192.168.153.129`. For DHCP on a Host-only network that has a DHCP server, use the following from each VyOS console. Adjust the interface and description for your setup.

```text
configure
set interfaces ethernet eth0 address dhcp
set interfaces ethernet eth0 description 'LAB-BASELINE'
set service ssh port 22
commit
save
exit
show interfaces
```

Use fixed or reserved addresses for repeatable lab runs. The route and standby demonstrations expect lab routers on which the configured SSH account can run the required VyOS commands and the scoped privileged network operations. The tested setup uses the local VyOS lab account. [VyOS installation](https://docs.vyos.io/en/rolling/installation/install.html) · [VyOS SSH service](https://docs.vyos.io/en/rolling/configuration/service/ssh.html)

### 2. Create local connection files

From PowerShell in the project root:

```powershell
Copy-Item router.db.example router.db
notepad router.db
```

Replace every IP and password placeholder with the values for your lab. The fields are `name|ip|model|username|password|ssh_port`. Use a password without a pipe character, since the pipe separates fields. Remove the second sample row when running with a single device. Both named VyOS routers are required for the standby demonstrations.

Read the public SSH host key from each trusted VyOS console:

```bash
sudo cat /etc/ssh/ssh_host_ed25519_key.pub
```

Create a local file named `known_hosts` in the project root. Add one line per router with its IPv4 address followed by the public key type and key data copied from the console. Use this format, replacing each placeholder:

```text
ROUTER1_IPV4 ssh-ed25519 ROUTER1_PUBLIC_KEY_DATA
ROUTER2_IPV4 ssh-ed25519 ROUTER2_PUBLIC_KEY_DATA
```

`router.db` and `known_hosts` are ignored by the source repository. Docker Compose mounts them read-only. Keep the actual router credentials, signing keys, VM images, and raw backup volumes outside the source repository.

### 3. Start the containers

Run the following from the project root with Docker Desktop running:

```powershell
docker compose up -d
docker compose ps
```

Open the [local dashboard](http://127.0.0.1:8187/). English is the default. Use the language switch or the [Arabic dashboard](http://127.0.0.1:8187/?lang=ar).

Select a router and click **Fetch now**. **Overview** shows the latest successful fetch and newest Git revision. In **Git backups**, select a known-good revision as the second revision and click **Approve and sign revision** to create a local comparison baseline.

After changing the router inventory or the trusted host keys, reload the services with `docker compose restart oxidized dashboard`. Use `docker compose down` to stop the project while retaining its named volumes. The `-v` option removes those volumes and their Git history and experiment records.

## Dashboard guide

| Section | What it shows and how to use it |
| --- | --- |
| **Overview** | Last fetch, last successful fetch time, newest Git revision, and baseline comparison. A successful fetch and configuration drift can appear together. |
| **Git backups** | Select two revisions to compare configuration additions and removals. Sign an approval for the selected second revision. Open a recovery result from the saved demo revisions. |
| **Change control** | Inspect the signed approval, audit rules, and event timeline. Prepare a route in **Recovery demo** before running either guarded-change scenario. |
| **Recovery demo** | Prepare the route, run ping, simulate an outage, save the outage revision, and restore the route from Git. Download the result and clean up the lab. |
| **Standby router** | Run Git-based recovery or automatic VRRP takeover. The last successful result and its JSON evidence are available for each method. |
| **Syslog benchmark** | Run two or five rounds per method, with a 40-second observation window per round. Choose the latest dashboard run or the documented five-round reference when available. |
| **Interfaces** | View each interface's administrative and link states, its last observation, and its outage and recovery times. |
| **Activity** | Check whether a requested dashboard action was queued, ran, succeeded, or failed. Open its details to see the observed result. |

### Configuration changes and ports

Change an interface description directly in VyOS to demonstrate configuration drift. The periodic interval is 30 seconds in the reference configuration, or use **Fetch now** to request a fresh check. In **Git backups**, compare the revisions before and after changing the description. The same screen lets you approve a baseline and verify its signature in **Change control**.

The **Interfaces** section is populated by `show interfaces` during a fetch. In the reference lab, `eth0` is the management interface and the first router's extra VMware adapter appears as `eth1`. Disconnect that extra adapter, fetch, reconnect it, and fetch again to demonstrate link detection. The recorded duration is the interval between the first observed link loss and recovery.

### Route recovery and guarded changes

The route recovery demo creates two isolated Linux network namespaces and a test static route for `198.18.78.2/32`. It requires a router with an unused routing branch and test subnets that do not overlap configured routes.

1. Choose a router and click **Prepare test route**, then **Run ping**.
2. Click **Simulate outage**. Save the outage revision if the periodic fetch has not already done so.
3. Review the Git diff and click **Restore route**. The lab uses the scoped route command from the recovery revision and checks connectivity.
4. Download the recovery result if needed. Click **Clean up demo** once you are finished.

To demonstrate guarded changes, prepare the route and open **Change control**. **Test a healthy change** confirms the temporary change after a successful ping. **Test automatic rollback** briefly removes the test route and allows the one-minute VyOS confirmation timer to expire, then checks for the first successful ping. The experiment uses reload behavior and restores its temporary configuration. The audit evaluates SSH presence and the expected test route against the latest Git backup. Filter the timeline to **Guarded changes** to show the observed sequence. [VyOS command-line reference](https://docs.vyos.io/en/rolling/cli.html)

The approval proof contains the router name, Git commit ID, approval time, public key, and Ed25519 signature over the compact UTF-8 JSON array `["oxidized-git-approval-v1", node, commit, issued_at]`. Compare the public key fingerprint with a trusted value when verifying the proof independently. The local signing key stays in the dashboard's Docker volume.

### Standby service and VRRP

Finish any route recovery demo on both routers before starting. The test service uses `192.168.153.20:18087` on the lab subnet. In the reference setup this address is outside the VMware DHCP pool. The demo probes for an existing address owner before use. It creates isolated HTTP endpoints behind the routers and uses scoped destination NAT to forward the requests. The HTTP client runs in the dashboard container, outside the routers. [VyOS destination NAT](https://docs.vyos.io/en/rolling/configuration/nat/nat44.html)

- **Test Git recovery on standby** saves the primary's service configuration in Git, stops the primary test service, verifies the saved revision, and restores the scoped configuration on the standby.
- **Test automatic VRRP failover** configures a dedicated test group. The primary starts as `MASTER` and the second router as `BACKUP`. The app disables the primary test group, waits for the standby to become `MASTER`, and verifies HTTP from the original address. [VyOS VRRP](https://docs.vyos.io/en/rolling/configuration/highavailability/)
- The handover measurement starts when the fault is initiated and ends at the first observed HTTP response from the standby. The observed outage starts at the first failed request, when one is observed. Each run ends by comparing both routers with their starting Git configurations. Use the cleanup button if a stopped dashboard leaves experiment resources behind.

### Syslog benchmark

The benchmark applies the same temporary interface description in each round. A scoped VyOS post-commit hook sends a Syslog notification over a loopback SSH tunnel. The Syslog mode requests an immediate Oxidized fetch, while the periodic mode waits for the scheduler. Oxidized reads configurations through SSH in both modes. The original description is restored after the last round. [VyOS Syslog](https://docs.vyos.io/en/rolling/configuration/system/syslog.html)

## Verified results

These measurements match the lab report and come from recorded trials on 27–28 November 2026. Timing includes the observed test path and can vary with the host and router load.

| Experiment | Result |
| --- | --- |
| Backup and drift | Changing an interface description produced a new Git revision and the expected diff. A temporary SSH interruption produced a fetch failure after retries, and the next successful fetch cleared the failure status. |
| Route recovery on `vyos-lab` | The dashboard run recorded `2/2` ping replies before the outage, `0/2` during it, and `3/3` after recovery. The first reply returned after **3.044 s**. See [route recovery evidence](evidence/route-demo.json). |
| Route recovery on `vyos-lab-2` | Ping changed from `2/2` to `0/2` to `3/3`. The first reply returned after **5.441 s**. The outage revision was `927bb93f` and the recovered revision was `8eb7fe61`. |
| Guarded rollback | With a one-minute VyOS confirmation timer, the successful healthy trials confirmed the changes after `2/2` ping replies. During the fault, both routers returned `0/2` replies and raised a route-policy warning. The first reply returned after **71.888 s** on `vyos-lab` and **69.346 s** on `vyos-lab-2`, measured from the start of the guarded change. |
| Interface outage on `vyos-lab` | Administratively disabling and re-enabling `eth1` produced an observed interval of **5.817 s**. Management fetches via `eth0` continued and the Git revision stayed the same. |
| Git standby recovery, 28 November | First verified HTTP response from the standby in **7.649 s** from fault initiation. The first failed HTTP probe preceded recovery by **3.630 s**. Cleanup completed. |
| IPv4 VRRP takeover, 28 November | First verified HTTP response from the standby in **2.502 s** from fault initiation. No failed HTTP probe was sampled. Cleanup completed. |

The Syslog benchmark measured the time until the changed Git revision was first observed. Fetch counts are totals across the 40-second windows for each mode.

| Syslog benchmark | Rounds per mode | Mean periodic latency | Mean triggered latency | Periodic fetches | Triggered fetches |
| --- | ---: | ---: | ---: | ---: | ---: |
| `vyos-lab` five-round reference | 5 | 30.108 s | 4.864 s | 5 | 9 |
| `vyos-lab-2` dashboard run | 2 | 28.379 s | 6.716 s | 2 | 2 |

The [evaluation data](evidence/Evaluation_Data.json) includes experiments on both routers and the two standby trials. The [five-round evidence](evidence/syslog-five-rounds.json) includes per-round timings, fetch counts, and Git revision IDs. These IDs refer to snapshots in the lab's Oxidized backup history.

## Terminal access

Read the current state through the local API from PowerShell:

```powershell
$base = 'http://127.0.0.1:8187'
$state = Invoke-RestMethod "$base/api/status?node=vyos-lab-2"
$state.pull | Select-Object state, last_success
$state.git | Select-Object latest, approved, state
```

Inspect the local Git history inside the Oxidized container:

```powershell
docker compose exec -T oxidized git `
  --git-dir=/home/oxidized/.config/oxidized/configs.git `
  log -5 --oneline -- vyos-lab-2
```

## Run the automated tests

Run the following from PowerShell in the project root. The test container mounts the source and test directories read-only, with network access disabled.

```powershell
$mounts = foreach ($folder in 'dashboard','model','tests','syslog') {
    '--mount'
    "type=bind,source=$((Resolve-Path $folder).Path),target=/project/$folder,readonly"
}
docker run --rm --network none --user '30000:30000' @mounts `
  oxidized/oxidized:0.38.0 ruby -I/project/tests `
  -r dashboard_live_test -r vyos_interface_state_test -e ''
```

## Repository layout

| Path | Purpose |
| --- | --- |
| `compose.yaml`, `compose.override.yaml` | Pinned Oxidized image, dashboard service, and local volume mounts |
| `oxidized.config`, `router.db.example` | Oxidized configuration and sample inventory |
| `dashboard/` | Ruby API and experiment runners, JavaScript interface, and Arabic translation catalog |
| `model/` | VyOS extension for interface snapshots and outage history |
| `syslog/` | Benchmark, local receiver, and authenticated router connection helper |
| `tests/` | Dashboard and VyOS model tests |
| `evidence/` | Shareable recovery and benchmark records |
