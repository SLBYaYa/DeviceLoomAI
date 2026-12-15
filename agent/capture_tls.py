"""Discover sibling test hosts from explicitly configured HTTPS domains."""
from functools import lru_cache
import json
import re

from publicsuffix2 import PublicSuffixList

from capture_rules import write_json

ENVIRONMENTS = frozenset({"dev", "pre", "preprod", "qa", "sandbox", "staging", "test", "uat"})
DNS_LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
PUBLIC_SUFFIXES = PublicSuffixList()
HOST_LIMIT = 128
DEVICE_LIMIT = 64


@lru_cache(maxsize=512)
def debug_scope(host):
    labels = host.lower().rstrip(".").split(".")
    if len(labels) < 3 or len(host) > 254 or not all(DNS_LABEL.fullmatch(label) for label in labels):
        return None
    parent = ".".join(labels[1:])
    suffix = PUBLIC_SUFFIXES.get_tld(parent, strict=True)
    if labels[-1] != "test" and (not suffix or parent == suffix):
        return None
    if labels[1] in ENVIRONMENTS:
        return parent, ""
    _, separator, environment = labels[0].rpartition("-")
    if separator and environment in ENVIRONMENTS:
        return parent, environment
    if labels[-1] == "test":
        return parent, ""
    return None


class DebugHTTPSDiscovery:
    def __init__(self, path, enabled, android_devices=None):
        self.path = path
        self.enabled = enabled
        self.android_devices = dict(android_devices or {})
        self.dirty = False
        try:
            raw = json.loads(path.read_text())
        except (OSError, ValueError):
            raw = {}
        self.remembered = self.read_hosts(raw, "remembered")
        self.passthrough = self.read_hosts(raw, "passthrough")

    @staticmethod
    def read_hosts(raw, key):
        devices = raw.get(key) if isinstance(raw, dict) else None
        if not isinstance(devices, dict):
            return {}
        return {device: {host: None for host in hosts[-HOST_LIMIT:] if isinstance(host, str) and debug_scope(host)}
                for device, hosts in list(devices.items())[-DEVICE_LIMIT:] if isinstance(hosts, list)}

    def eligible(self, device, host, global_domains, device_domains):
        if not self.enabled or host in self.passthrough.get(device, ()):
            return False
        scope = debug_scope(host)
        return scope is not None and any(debug_scope(domain) == scope for domain in (*global_domains, *device_domains))

    def update(self, device, host, *, passthrough=False):
        if not passthrough and host in self.passthrough.get(device, ()):
            return
        if passthrough and host in self.remembered.get(device, ()):
            del self.remembered[device][host]
            if not self.remembered[device]:
                del self.remembered[device]
            self.dirty = True
        devices = self.passthrough if passthrough else self.remembered
        hosts = devices.setdefault(device, {})
        if host in hosts:
            return
        hosts[host] = None
        if len(hosts) > HOST_LIMIT:
            del hosts[next(iter(hosts))]
        if len(devices) > DEVICE_LIMIT:
            del devices[next(iter(devices))]
        self.dirty = True

    def snapshot(self):
        return {"remembered": {device: list(hosts) for device, hosts in self.remembered.items()},
                "passthrough": {device: list(hosts) for device, hosts in self.passthrough.items()}}

    def flush(self):
        write_json(self.path, self.snapshot())
        self.dirty = False
