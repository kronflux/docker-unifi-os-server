# Security policy

## Reporting a vulnerability

Please report a vulnerability in this repository's own files (the Dockerfile, the entrypoint and start-up scripts, the workflows) privately, through **Security > Report a vulnerability** on the repository page. You can expect an answer within a week.

Vulnerabilities in UniFi OS Server, the UniFi Network application or other software inside the image are Ubiquiti's to fix. Report those to Ubiquiti through its disclosure programme: https://hackerone.com/ubnt

## Supported versions

Only the newest image is supported. Fixes are published as a new build of the current UniFi OS Server release.

## What this image does and does not protect

- The installer is verified against the SHA-256 that Ubiquiti's firmware API returns. Ubiquiti publishes no independent signature.
- The image holds no machine id, private key or instance identifier; each installation creates its own.
- The container needs the host's cgroup namespace and a writable cgroup mount. It should be treated as more privileged than an ordinary container.
- The password of an external PostgreSQL is not stored in the configuration folder. Inside the container it is in a file in memory that only root can read, and in the environment of the Network application. The connection to that server is not encrypted.
