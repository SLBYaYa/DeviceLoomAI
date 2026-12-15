"""Remember successful HTTPS inspection and hosts that need passthrough."""
from functools import lru_cache
from ipaddress import ip_address
import json
import re

from capture_rules import write_json

DNS_LABEL = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?")
HOST_LIMIT = 128
DEVICE_LIMIT = 64


@lru_cache(maxsize=512)
def valid_https_host(host):
    if ":" in host:
        try:
            return ip_address(host).version == 6 and "%" not in host
        except ValueError:
            return False
    return 0 < len(host) <= 253 and all(DNS_LABEL.fullmatch(label) for label in host.split("."))


class DebugHTTPSDiscovery:
    def __init__(self, path, enabled, android_disabled=None):
        self.path = path
        self.enabled = enabled
        self.android_disabled = dict(android_disabled or {})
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
        return {device: {host: None for host in hosts[-HOST_LIMIT:] if isinstance(host, str) and valid_https_host(host)}
                for device, hosts in list(devices.items())[-DEVICE_LIMIT:] if isinstance(hosts, list)}

    def eligible(self, device, host):
        return self.enabled and valid_https_host(host) and host not in self.passthrough.get(device, ())

    def status(self):
        return {"enabled": self.enabled, "androidDisabled": dict(self.android_disabled)}

    def retry(self, device, host):
        hosts = self.passthrough.get(device)
        if hosts is not None and host in hosts:
            del hosts[host]
            if not hosts:
                del self.passthrough[device]
            self.dirty = True

    def retry_device(self, device):
        if self.passthrough.pop(device, None):
            self.dirty = True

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
