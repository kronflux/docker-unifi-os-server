"""Checks that the Dockerfile, the entrypoint, the Compose examples, the Unraid
template and the README describe the same image.

Usage: check-docs.py <repository-root>

Prints one line per problem and exits 1 when there is any.
"""
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

IMAGE = "ghcr.io/kronflux/unifi-os-server"
WEBUI = "https://[IP]:[PORT:443]/"
# Run flags as the README writes them, and the piece of each that must appear
# in the Unraid template's extra parameters or as one of its settings.
RUN_FLAGS = {
    "--cgroupns=host": "--cgroupns=host",
    "/sys/fs/cgroup:/sys/fs/cgroup:rw": None,
    "--cap-add NET_RAW": "NET_RAW",
    "--cap-add NET_ADMIN": "NET_ADMIN",
    "--tmpfs /run:exec": "--tmpfs /run:exec",
    "--tmpfs /run/lock": "--tmpfs /run/lock",
    "--tmpfs /tmp:exec": "--tmpfs /tmp:exec",
    "--tmpfs /var/opt/unifi/tmp:size=64m": "--tmpfs /var/opt/unifi/tmp:size=64m",
    "--stop-timeout 120": "--stop-timeout=120",
    "--ulimit nofile=65536:65536": "--ulimit nofile=65536:65536",
}
PUBLISHED_BY_DEFAULT = {("443", "tcp"), ("8080", "tcp"), ("3478", "udp"), ("10001", "udp"), ("10003", "udp")}

root = Path(sys.argv[1])
problems = []


def problem(text):
    problems.append(text)


def read(path):
    return (root / path).read_text(encoding="utf-8")


dockerfile = read("Dockerfile")
preflight = read("root/etc/uos-init.d/10-preflight")
readme = read("README.md")
state_paths = [line.split() for line in read("root/usr/local/lib/uos/state-paths").splitlines()
               if line.strip() and not line.lstrip().startswith("#")]

# --- what the image defines -------------------------------------------------

expose = re.search(r"^EXPOSE((?:.*\\\n)*.*)$", dockerfile, re.M)
exposed = set(re.findall(r"(\d+)/(tcp|udp)", expose.group(1))) if expose else set()
if not exposed:
    problem("Dockerfile: no EXPOSE line found")

variables = set(re.findall(r"\b(UOS_[A-Z_]+|POSTGRES_[A-Z]+|FILE__POSTGRES_PASS|TZ)\b", preflight))
variables -= {"UOS_INIT_NAME"}
if "UOS_SYSTEM_IP" not in variables:
    problem("10-preflight: the variable list could not be read")

if 'ENTRYPOINT ["/usr/local/bin/uos-entrypoint"]' not in dockerfile:
    problem("Dockerfile: the entrypoint is not /usr/local/bin/uos-entrypoint")
if "STOPSIGNAL SIGRTMIN+3" not in dockerfile:
    problem("Dockerfile: the stop signal is not SIGRTMIN+3")

# --- README -----------------------------------------------------------------

for port, protocol in sorted(exposed):
    if not re.search(r"\|[^|\n]*\b%s\b[^|\n]*\|\s*%s\s*\|" % (port, protocol.upper()), readme):
        problem("README: port %s/%s of the Dockerfile is not in the ports table" % (port, protocol))
for variable in sorted(variables):
    if "`%s`" % variable not in readme:
        problem("README: the variable %s is not documented" % variable)
for flag in RUN_FLAGS:
    if flag not in readme:
        problem("README: the run flag '%s' is not documented" % flag)
for store, path in state_paths:
    if "`%s`" % store not in readme or "`%s`" % path not in readme:
        problem("README: the state directory %s (%s) is not in the data table" % (path, store))
for phrase in ("not supported by Ubiquiti", "proprietary", "`/config`", IMAGE):
    if phrase not in readme:
        problem("README: the text '%s' is missing" % phrase)

# --- Unraid template --------------------------------------------------------

try:
    template = ET.fromstring(read("unraid/unifi-os-server.xml"))
except ET.ParseError as error:
    template = None
    problem("unraid template: not well-formed XML: %s" % error)

if template is not None:
    def text(tag):
        node = template.find(tag)
        return (node.text or "").strip() if node is not None else ""

    if text("Repository") != IMAGE:
        problem("unraid template: Repository is '%s', expected '%s'" % (text("Repository"), IMAGE))
    if text("Privileged") != "false":
        problem("unraid template: Privileged must be false")
    if text("WebUI") != WEBUI:
        problem("unraid template: WebUI is '%s', expected '%s'" % (text("WebUI"), WEBUI))
    if text("Network") != "bridge":
        problem("unraid template: Network must be bridge")

    configs = template.findall("Config")
    template_ports = set()
    template_paths = {}
    for config in configs:
        kind = config.get("Type")
        target = config.get("Target", "")
        if kind == "Port":
            template_ports.add((target, config.get("Mode", "")))
            if (target, config.get("Mode", "")) not in exposed:
                problem("unraid template: port %s/%s is not in the Dockerfile EXPOSE line" % (target, config.get("Mode")))
        elif kind == "Variable":
            if target not in variables:
                problem("unraid template: the variable %s is not one the entrypoint validates" % target)
            if "`%s`" % target not in readme:
                problem("unraid template: the variable %s is not in the README" % target)
            if "PASS" in target and config.get("Mask") != "true":
                problem("unraid template: %s must be masked" % target)
        elif kind == "Path":
            template_paths[target] = config.get("Mode", "")
    for port in sorted(PUBLISHED_BY_DEFAULT - template_ports):
        problem("unraid template: the port %s/%s is published by default but missing" % port)
    if template_paths.get("/config") != "rw":
        problem("unraid template: no read-write path for /config")
    if template_paths.get("/sys/fs/cgroup") != "rw":
        problem("unraid template: no read-write path for /sys/fs/cgroup")
    extra = text("ExtraParams")
    if "--privileged" in extra:
        problem("unraid template: ExtraParams must not hold --privileged")
    for flag, needle in RUN_FLAGS.items():
        if needle and needle not in extra:
            problem("unraid template: ExtraParams lacks the run flag '%s'" % flag)

# --- Compose examples -------------------------------------------------------

for name in ("compose.yaml", "compose.external-postgresql.yaml"):
    compose = read(name)
    uos = compose.split("\n  postgresql:")[0]
    for needle in ("cgroup: host", "- NET_RAW", "- NET_ADMIN", "- /run:exec", "- /run/lock", "- /tmp:exec",
                   "- /var/opt/unifi/tmp:size=64m", "stop_grace_period: 120s", "soft: 65536", "hard: 65536",
                   "- /sys/fs/cgroup:/sys/fs/cgroup:rw", ":/config", "UOS_SYSTEM_IP"):
        if needle not in uos:
            problem("%s: '%s' is missing from the unifi-os-server service" % (name, needle))
    if re.search(r"^\s*privileged:\s*true", compose, re.M):
        problem("%s: must not use privileged mode" % name)
    published = set()
    for host, port, protocol in re.findall(r'^\s*(?:# )?- "(\d+):(\d+)(?:/(udp))?"', uos, re.M):
        pair = (port, protocol or "tcp")
        published.add(pair)
        if pair not in exposed:
            problem("%s: port %s/%s is not in the Dockerfile EXPOSE line" % (name, pair[0], pair[1]))
    active = set((port, protocol or "tcp") for host, port, protocol in re.findall(r'^\s*- "(\d+):(\d+)(?:/(udp))?"', uos, re.M))
    for pair in sorted(PUBLISHED_BY_DEFAULT - active):
        problem("%s: the port %s/%s is not published" % (name, pair[0], pair[1]))
    if re.search(r'"\d+:(27017|27117|5432)"', compose):
        problem("%s: a database port is published" % name)

for line in problems:
    print("check-docs: " + line)
if problems:
    sys.exit(1)
print("check-docs: ok")
