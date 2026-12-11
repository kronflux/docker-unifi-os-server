# Contributing

Thank you for helping. This project wraps Ubiquiti's UniFi OS Server; it does not change the software inside. Problems with UniFi OS itself or with UniFi devices belong with Ubiquiti.

## Reporting a problem

Open an issue with the issue form. The most useful things are the image tag, how the container is started (Compose file, `docker run` command or Unraid template) and the first lines of `docker logs`, which begin with `[uos-init]`. Remove passwords and public addresses first.

## Changing the image

- `Dockerfile` and `build/` build the image from Ubiquiti's installer.
- `root/` is copied into the image: the entrypoint in `root/usr/local/bin`, the start-up scripts in `root/etc/uos-init.d` (run in name order) and their shared functions in `root/usr/local/lib/uos`.
- `tests/` holds the unit tests and the scripts that start the image.

Before opening a pull request:

```bash
bash tests/unit/run.sh
bash tests/check-docs.sh
shellcheck -x build/* tests/*.sh tests/unit/*.sh root/usr/local/bin/* root/etc/uos-init.d/* root/usr/local/lib/uos/*.sh
```

On a Linux host with Docker you can also build and start the image:

```bash
docker build -t uos:dev .
tests/boot-test.sh uos:dev boot
```

Conventions:

- Shell scripts are bash with `set -euo pipefail`, four spaces, LF line endings and the executable bit set in git.
- Values from the environment are validated in `10-preflight` before anything uses them, and are never passed to `eval` or built into a command line.
- Start-up scripts print one line per action through `log`, never a secret.
- A new variable, port or run flag is added to the README and, where it applies, to `compose.yaml` and `unraid/unifi-os-server.xml`; `tests/check-docs.sh` checks that they agree.
- Commit messages follow [Conventional Commits](https://www.conventionalcommits.org/).

## When a new UniFi OS Server release changes something

The build records facts about the vendor root filesystem in `tests/expected/rootfs-facts.txt`. When a new release changes one, the automatic build stops and an issue is opened. Read what changed, adjust the image if needed, update the file from the output of `tests/inspect-rootfs.sh` and close the issue.
