"""Validate the set before including any port values in shell or nft syntax."""
import re

from ansible.errors import AnsibleFilterError


def torrent_ports(values):
    if not isinstance(values, list) or not values:
        raise AnsibleFilterError("wg_torrent_ports must be a non-empty list")
    intervals = []
    for value in values:
        match = re.fullmatch(r"([1-9][0-9]{0,4})(?:-([1-9][0-9]{0,4}))?", str(value))
        if not match:
            raise AnsibleFilterError("Expected a port or range, e.g. 51413 or 6881-6889")
        start, end = int(match[1]), int(match[2] or match[1])
        if not start <= end <= 65535:
            raise AnsibleFilterError("Invalid port interval: %s" % value)
        intervals.append((start, end))

    ports = []
    previous = 0
    for start, end in sorted(intervals):
        if start <= previous:
            raise AnsibleFilterError("Duplicate or overlapping wg_torrent_ports")
        ports.append(str(start) if start == end else "%d-%d" % (start, end))
        previous = end
    return ", ".join(ports)


class FilterModule:
    def filters(self):
        return {"wg_torrent_port_set": torrent_ports}
