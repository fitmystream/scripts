"""Generate encrypted WireGuard host variables only on the controller."""
import os
from pathlib import Path
import re
import subprocess
from tempfile import NamedTemporaryFile
from textwrap import indent

from ansible.errors import AnsibleActionFail
from ansible.plugins.action import ActionBase


class ActionModule(ActionBase):
    _requires_connection = False
    _supports_check_mode = True

    def run(self, tmp=None, task_vars=None):
        result = super().run(tmp, task_vars)
        host = task_vars["inventory_hostname"]
        if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", host):
            raise AnsibleActionFail("Use a simple inventory alias, e.g. vpn_de.")
        directory = Path(task_vars["playbook_dir"]) / "host_vars"
        target = directory / (host + ".yml")
        if directory.is_symlink() or target.is_symlink():
            raise AnsibleActionFail("Refusing a symbolic link in the server key path.")
        if target.is_file():
            result.update(changed=False)
            return result
        if any((directory / (host + ext)).exists() for ext in ("", ".yaml", ".json")):
            raise AnsibleActionFail("Conflicting host_vars entry. Expected %s." % target)
        if self._task.check_mode:
            raise AnsibleActionFail("Generate missing server keys without --check first.")

        # Use the same Vault credentials that ansible-playbook already prompted for.
        vault = self._loader._vault
        if not vault.secrets or len(vault.secrets) != 1:
            raise AnsibleActionFail("Supply one Vault password with --ask-vault-pass or --vault-password-file.")
        vault_id, secret = vault.secrets[0]
        try:
            private = subprocess.check_output(["wg", "genkey"], timeout=10).strip()
            public = subprocess.check_output(["wg", "pubkey"], input=private + b"\n", timeout=10).strip()
        except (OSError, subprocess.SubprocessError) as exc:
            raise AnsibleActionFail("Check wireguard-tools on the controller.") from exc
        encrypted = vault.encrypt(private, secret=secret, vault_id=vault_id).decode("ascii")
        content = ("---\nserver_privkey: !vault |\n" + indent(encrypted.rstrip(), "  ")
                   + "\nserver_pubkey: " + public.decode("ascii") + "\n")

        # Link a completed, encrypted 0600 file without replacing a concurrent writer.
        directory.mkdir(mode=0o700, exist_ok=True)
        with NamedTemporaryFile(dir=directory, mode="w", prefix=".wg-", encoding="ascii") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
            try:
                os.link(f.name, target)
            except FileExistsError as exc:
                raise AnsibleActionFail("Concurrent key creation detected. Run again.") from exc
        result.update(changed=True)
        return result
