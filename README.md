# docker-unifi-os-server

A Docker image of [UniFi OS Server](https://help.ui.com/hc/en-us/articles/34210126298775-Self-Hosting-UniFi), Ubiquiti's self-hosted platform for managing UniFi devices, for Docker, Docker Compose and Unraid.

UniFi OS Server runs the UniFi Network application together with the services it needs (PostgreSQL, RabbitMQ, nginx) as one system under systemd. This image is the root filesystem of Ubiquiti's own installer, with the applications in it updated to their newest release by UniFi OS's own tool, plus an entrypoint that keeps all state in one volume, checks the runtime before anything starts and gives every installation its own identity.

> [!IMPORTANT]
> This is an independent project. It is **not supported by Ubiquiti**, and Ubiquiti does not offer UniFi OS Server as a container. UniFi OS Server is proprietary Ubiquiti software: the licence of this repository covers the files in this repository only, not the software inside the image. Ubiquiti says the software relies on services of the host for discovery, adoption and automatic updates; what that means in a container is described under [Adopting devices](#adopting-devices) and [Updating](#updating).

## Contents

- [Requirements](#requirements)
- [Quick start](#quick-start)
- [Parameters](#parameters)
- [Adopting devices](#adopting-devices)
- [Data](#data)
- [External PostgreSQL](#external-postgresql)
- [Updating](#updating)
- [Unraid](#unraid)
- [Security notes](#security-notes)
- [Troubleshooting](#troubleshooting)
- [Building the image](#building-the-image)
- [Tags](#tags)
- [Licence](#licence)

## Requirements

- A 64-bit x86 Linux host (`linux/amd64`). There is no arm64 image.
- cgroup v2 on the host. Current Debian, Ubuntu, Fedora and Unraid 6.12 or later use it.
- Docker Engine with the default (rootful) setup. Rootless Docker, Podman, and Docker Desktop on Windows or macOS are not supported.
- At least 2 GB of memory and 10 GB of disk, which are Ubiquiti's minimums for UniFi OS Server. An idle installation with no devices uses about 1.2 GB of memory. The image is about 1.9 GB.

## Quick start

### Docker Compose

Save [`compose.yaml`](compose.yaml) and start it with the address your UniFi devices use to reach this host:

```bash
UOS_SYSTEM_IP=192.168.1.10 docker compose up -d
```

Then open `https://<host>:11443/` and follow the setup. The first start takes about a minute. The certificate is self-signed, so the browser warns once.

### docker run

```bash
docker run -d \
  --name unifi-os-server \
  --cgroupns=host \
  -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
  --cap-add NET_RAW \
  --cap-add NET_ADMIN \
  --tmpfs /run:exec \
  --tmpfs /run/lock \
  --tmpfs /tmp:exec \
  --tmpfs /var/opt/unifi/tmp:size=64m \
  --stop-timeout 120 \
  --ulimit nofile=65536:65536 \
  -e UOS_SYSTEM_IP=192.168.1.10 \
  -v /path/to/appdata:/config \
  -p 11443:443 \
  -p 8080:8080 \
  -p 3478:3478/udp \
  -p 10001:10001/udp \
  -p 10003:10003/udp \
  --restart unless-stopped \
  ghcr.io/kronflux/unifi-os-server:latest
```

## Parameters

### Run flags

systemd runs inside the container. It needs the flags below and does **not** need `--privileged`. When one is missing, the container stops at once with a line that names it.

| Flag | Why |
|---|---|
| `--cgroupns=host` and `-v /sys/fs/cgroup:/sys/fs/cgroup:rw` | systemd manages its services through the cgroup tree. |
| `--cap-add NET_RAW` and `--cap-add NET_ADMIN` | Device discovery and network tools inside UniFi OS. |
| `--tmpfs /run:exec`, `--tmpfs /run/lock`, `--tmpfs /tmp:exec` | systemd and the services expect these to be memory filesystems that allow execution. |
| `--tmpfs /var/opt/unifi/tmp:size=64m` | Scratch space of the Network application. |
| `--stop-timeout 120` | Gives the databases time to shut down cleanly. A normal stop takes about 10 seconds. |
| `--ulimit nofile=65536:65536` | nginx and the message bus ask for 65536 open files. Some hosts, Unraid among them, give containers fewer. Without the flag the container still starts, and the two log that the limit was refused. |

### Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `UOS_SYSTEM_IP` | unset | IP address or host name of this host, as UniFi devices reach it. Devices are told to report (inform) to it. Without it, devices on other hosts cannot be adopted. |
| `TZ` | unset | Time zone, such as `America/Toronto`. When unset, UniFi OS chooses a zone itself, from where it believes the server is, and chooses again in every new container. Set it to get a fixed zone. |
| `UOS_LOG_JOURNAL` | `true` | Copy the log of the services to `docker logs`. `false` leaves only the start-up lines. |
| `UOS_UUID` | generated | Instance UUID for the first start, for moving an existing installation. Its version digit must be 5. Ignored once the installation has one. |
| `POSTGRES_HOST` | unset | Host of an external PostgreSQL for the Network application's database. Unset means the bundled databases are used. See [External PostgreSQL](#external-postgresql). |
| `POSTGRES_PORT` | `5432` | Port of the external PostgreSQL. |
| `POSTGRES_USER` | unset | Role on the external PostgreSQL. Required with `POSTGRES_HOST`. |
| `POSTGRES_PASS` | unset | Password of that role, as it is. Required with `POSTGRES_HOST`, unless `FILE__POSTGRES_PASS` names a file that holds it. |
| `FILE__POSTGRES_PASS` | unset | Path of a file inside the container that holds the password, for Docker secrets. |
| `POSTGRES_DBNAME` | `unifi-network` | Name of the database. Letters, digits, `_` and `-`, at most 63 characters. |

Every value is checked before anything is written. An invalid one stops the container with a line that names the variable.

`PUID`, `PGID` and `UMASK` are not supported: the services inside run as their own fixed users.

### Ports

| Container port | Protocol | Purpose | Publish |
|---|---|---|---|
| 443 | TCP | Web interface and API. The examples map it to host port 11443. | yes |
| 8080 | TCP | Device communication (inform). The host port must also be 8080. | yes |
| 3478 | UDP | STUN, for adoption and remote access. | yes |
| 10001 | UDP | Device discovery. | yes |
| 10003 | UDP | Device discovery. | yes |
| 8443 | TCP | The Network application directly. | optional |
| 8444 | TCP | Hotspot portal (secure). | optional |
| 8843 | TCP | Guest portal, HTTPS redirect. | optional |
| 8880, 8881, 8882 | TCP | Guest portal redirect. | optional |
| 6789 | TCP | Mobile speed test. | optional |
| 5514 | UDP | Remote syslog capture. | optional |
| 5671 | TCP | Traffic flow logging for UXG gateways. | optional |
| 28082 | TCP | Packet capture and support file downloads. | optional |

Ubiquiti's [port reference](https://help.ui.com/hc/en-us/articles/218506997) also lists UDP 10101 (client fingerprinting), UDP 1900 (discovery on the local network) and UDP 20100 to 22100 (Site Magic); publish them when you use those features. Outbound, UniFi OS needs DNS (53), NTP (UDP 123), HTTPS (443) and TCP 8883.

Never publish the database ports (27017, 27117, 5432) or port 11084.

### Volume

| Path | Purpose |
|---|---|
| `/config` | Everything the installation stores. See [Data](#data). |

## Adopting devices

- Set `UOS_SYSTEM_IP` to the address of the Docker host on your LAN, not to an address inside Docker. Devices are told to report to `http://<UOS_SYSTEM_IP>:8080/inform`.
- Keep host port 8080 mapped to container port 8080. Devices cannot be told another port.
- The container runs on Docker's bridge network, so it is not on the same broadcast domain as your devices. Automatic discovery of factory-default devices may therefore not find them. Adoption by address always works: in the UniFi mobile app or over SSH on the device, run

  ```bash
  set-inform http://192.168.1.10:8080/inform
  ```

  with your own address, or set DHCP option 43 or the DNS name `unifi` to point at the host.
- Do not copy an installation to run it twice. Each one has its own identity, and two with the same identity confuse devices and Ubiquiti's cloud.

## Data

All state lives in `/config`. On first start each state directory of UniFi OS becomes a link into it:

| Folder in `/config` | Path in the container | Holds |
|---|---|---|
| `data` | `/data` | UniFi OS, PostgreSQL, the instance UUID, application logs. In an installation that began with release 6 or later also the Network application: its database, backups and `system.properties`, in `data/unifi/data` |
| `persistent` | `/persistent` | Version records and application packages |
| `srv` | `/srv` | Additional storage of UniFi OS |
| `unifi` | `/var/lib/unifi` | In an installation that began before release 6 the Network application: its database, backups and `system.properties`. Otherwise only its `env-overrides` file |
| `mongodb` | `/var/lib/mongodb` | A second MongoDB that releases before 6 ran without using it. Empty from release 6 on |
| `rabbitmq-ssl` | `/etc/rabbitmq/ssl` | Certificates for gateway traffic logging |
| `log` | `/var/log` | Log files of the services |
| `identity` | | Machine id and default TLS key of this installation |

Rules worth knowing:

- **One container per folder.** A second container on the same `/config` refuses to start. This relies on file locks; on a filesystem without them the start-up log says so and nothing stops a second container.
- **The folder must be reachable by the service users.** The entrypoint gives `/config` itself the search permission for others if it lacks it. What the services store below is theirs to protect, and some of it is readable by everyone who can reach the folder, so keep the folder's parent closed to people who should not read it.
- **A new image adds, never replaces.** Directories a newer release ships for a state path are added to an existing folder; nothing that exists is changed. The one exception is described under [Updating](#updating).
- **Back up by stopping the container and copying the folder.** UniFi's own backups are under `unifi/backup` in an installation that began before release 6, and under `data/unifi/data/backup` otherwise.
- **Sockets stay in the container.** `/data/unifi-core/config/http` and `/data/unifi/run` hold only run-time files, such as listening sockets. They are links to directories below `/run` inside the container, so in `/config` they show as links that lead nowhere on the host. This keeps the web interface working when `/config` is on a filesystem that loses sockets, such as an Unraid user share.
- **Per-path mounts still work.** A volume mounted on one of the container paths above is used as it is and gets no folder in `/config`. An empty one is first filled with what the image ships for it.

### Coming from another UniFi OS Server image

Images such as lemker/unifi-os-server use one mount per path. Either keep those mounts, on the same container paths, and add a `/config` volume for the identity folder; or, with the container stopped, move each directory into one folder under the names in the table above and mount that folder at `/config`. The instance UUID in `data/uos_uuid` comes along, so devices stay adopted.

## External PostgreSQL

UniFi OS Server bundles its databases and needs no database setting. From version 11 on, which current images hold, the Network application keeps its data in PostgreSQL, and that database can live on a PostgreSQL server of your own instead of the one inside the container.

> [!NOTE]
> Ubiquiti does not document the settings the Network application reads for this. They are tested with every build of this image; a later version of the application may change them. Back up the database, and read the start-up log after an update.

[`compose.external-postgresql.yaml`](compose.external-postgresql.yaml) is a complete example with a PostgreSQL 17 container, the password in a secret file and no published database port.

- Setting `POSTGRES_HOST` selects the external server. `POSTGRES_USER` and a password are then required.
- The role needs `LOGIN` and `CREATEDB`. The Network application creates the database named by `POSTGRES_DBNAME` and its schemas by itself. A role that owns an existing, empty database of that name needs `LOGIN` only. No superuser is needed.
- Only the database of the Network application is kept there. UniFi OS's own PostgreSQL and the other bundled services stay in the container.
- The connection is not encrypted: the application has no setting for TLS. Keep the server where only the container reaches it, such as the Compose network of the example.
- The image is tested with PostgreSQL 17.
- The settings are applied on every start. The password is never printed and is not stored in `/config`: the application gets it from a file in the container's memory that only root can read.
- Data is not copied between the bundled database and the external one. Removing `POSTGRES_HOST` makes the next start use the bundled database with what it held; nothing is deleted on either side.
- While the server does not accept connections, the health check fails with `the external PostgreSQL at <host>:<port> does not answer`. The container keeps running and the application connects again when the server is back.
- A Network application before version 11 keeps its data in the bundled MongoDB. It ignores these settings, and the start-up log says so.

### Moving an existing installation to an external server

Create an empty database on the external server, owned by the role. Then, with the container running and `psql` on the host, stop the Network application and copy its database:

```bash
docker exec unifi-os-server systemctl stop unifi
docker exec unifi-os-server su postgres -c "pg_dump -p 5434 --no-owner --no-acl unifi-network" | psql -h <host> -U <user> -d <database>
```

`psql` asks for the password. Afterwards recreate the container with the `POSTGRES_*` variables, with `POSTGRES_DBNAME` set to that database.

## Updating

Pull a newer tag and recreate the container on the same `/config`:

```bash
docker compose pull && docker compose up -d
```

- A new UniFi OS Server release is published as a new image, automatically, after it has passed the same tests as every other build of this image.
- Going back to an older image on newer data is not supported. Back up first.
- **From release 5 to release 6.** Release 6 reads the Network application's data from `/data/unifi/data` instead of `/var/lib/unifi`. On its first start on earlier data the image makes `/config/data/unifi/data` a link to `/var/lib/unifi` and says so in the start-up log. The data stays in `/config/unifi` and nothing is moved; on the host the link leads nowhere, like the links for sockets. When both places hold data already, nothing is linked, the new place is used and the log says so at every start. Release 6 cannot install the application packages for Debian 11 in `/config/persistent/dpkg/bullseye`. An application that had updated itself beyond what the new image ships returns to the shipped version until UniFi OS updates it again, and the image removes the folder at the second start of release 6. The first start logs once that Ubiquiti's upgrade helper was not found; that helper belongs to Ubiquiti's installer on the host.
- **Applications.** The image holds the newest release of the applications UniFi OS updates by itself, such as Network, as of the day it was built: the build installs them with UniFi OS's own tool, so a new installation starts with no update waiting. Once a day the published image is asked whether Ubiquiti has released an update for one of them, and a new build (`X.Y.Z-rN` with a higher `N`) is published when so. Between two builds UniFi OS may still offer such an update in the web interface. Ubiquiti's design keeps a package installed that way in `/persistent`, which this image stores in `/config/persistent`, and installs it again in a new container when it is newer than what that image holds. UniFi OS Server itself is updated only by a new image; its own updater belongs to Ubiquiti's installer on the host, which a container does not have.
- **Network application 11.** From version 11 on the Network application keeps its data in PostgreSQL, in `/config/data/postgresql/14/apps`. On its first start on the data of an earlier version it copies that data out of the bundled MongoDB by itself; the start-up takes longer once, and `logs/migration.log` of the Network application records each step. This cannot be undone by going back to an older image, so back up `/config` before the update that brings version 11. After that the bundled MongoDB does not run, and the health check does not expect it.
- When Ubiquiti has released a newer UniFi OS Server than the one running, UniFi OS downloads that release's installer, about 750 MB, into `/config/data/unifi-core/firmware`: in the background before it has been set up, and whenever an update of UniFi OS is tried from the web interface or by its update schedule. Such an update cannot finish in a container, and the file is of no use there. The image removes it at every start and says so in the start-up log.

## Unraid

[`unraid/unifi-os-server.xml`](unraid/unifi-os-server.xml) is a template for Unraid 6.12 or later.

1. Copy the file to `/boot/config/plugins/dockerMan/templates-user/my-unifi-os-server.xml` on the Unraid server.
2. On the Docker tab choose **Add Container** and select the template.
3. Set `UOS_SYSTEM_IP` to the address of the Unraid server and apply.
4. Open the WebUI from the container's menu (host port 11443).

The template holds the run flags in *Extra Parameters*; they need no editing. For the best database performance point *Appdata* at a pool path such as `/mnt/cache/appdata/unifi-os-server`.

## Security notes

- The container shares the host's cgroup namespace and has the host's cgroup tree mounted writable. That is what running systemd in a container without privileged mode requires. It gives the container more reach than an ordinary one; do not run software you do not trust inside it.
- The installer is downloaded from the address Ubiquiti's firmware API returns and checked against the SHA-256 the same API returns. Ubiquiti publishes no separate signature, so that check protects against a damaged or swapped download, not against a compromised API.
- The image is Ubiquiti's root filesystem, based on Debian. Its packages are Ubiquiti's to update.
- No installation shares an identity with another: the machine id, the default TLS key and the instance UUID are created on first start and are not in the image.
- The web interface uses a self-signed certificate until you install your own in UniFi OS.

## Troubleshooting

- `docker logs unifi-os-server` shows the start-up lines, each beginning with `[uos-init]`, followed by the log of the services.
- The container is *healthy* when every core service is active, an external PostgreSQL accepts connections and the UniFi OS API answers. `docker exec unifi-os-server uos-healthcheck` prints the first thing that is wrong.
- A container that exits right after starting has printed the reason: a missing run flag, an invalid variable, a `/config` that is not writable, or a `/config` already in use.
- `docker exec unifi-os-server systemctl --failed` lists services that did not start.
- UniFi OS reaches its own discovery helper under the name `host.docker.internal`. The container maps that name to `127.0.0.1` at start. Do not set it with `--add-host`: any other address fills the UniFi OS log with failed requests to port 11002.

## Building the image

```bash
docker build -t unifi-os-server .
```

With no build arguments the build asks Ubiquiti's firmware API for the latest release, downloads the installer and verifies it. Docker caches that step; add `--no-cache` to look for a newer release. Such an image has empty version labels, because a label cannot be set from inside the build; the file `/build_version` in it is always right. To build a specific release:

```bash
docker build --build-arg UOS_VERSION=<X.Y.Z> -t unifi-os-server .
```

The build also brings the applications in the image, such as Network, to their newest release, with UniFi OS's own tool. To keep them as the installer ships them:

```bash
docker build --build-arg UOS_APPS=shipped -t unifi-os-server .
```

The tests are in `tests/`: `bash tests/unit/run.sh` runs the unit tests, and `tests/boot-test.sh <image> boot` starts the image on a Linux host with Docker and checks it. See [CONTRIBUTING](.github/CONTRIBUTING.md).

## Tags

| Tag | Meaning |
|---|---|
| `latest` | The newest build of the newest UniFi OS Server release. |
| `X.Y` | The newest build of the newest release in that series. |
| `X.Y.Z` | The newest build of that release. |
| `X.Y.Z-rN` | One exact build; never moves. `N` rises when this image changes for the same release, or when Ubiquiti releases an update for an application in it. |

The label `io.github.kronflux.uos.version` and the file `/build_version` in the image hold the release it contains.

## Licence

The files in this repository are licensed under the [GNU General Public License v3.0](LICENSE). UniFi OS Server and everything else inside the image built from it is proprietary software of Ubiquiti Inc. and is not covered by that licence. UniFi and Ubiquiti are trademarks of Ubiquiti Inc.; this project is not affiliated with or endorsed by Ubiquiti.
