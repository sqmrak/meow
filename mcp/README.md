# meow brighton mcp

the server attaches to the brighton guest started by meow-gui on linux. it reads the live session and ios screenshot from the gui's private unix socket. the gui owns the guest, disk, and start and stop controls. the server uses the ssh port from that session and verifies the guest key against the gui's `known_hosts`.

## start

from the meow checkout, with python 3.11 or newer:

```bash
python3 -m venv ~/.local/share/meow/mcp-venv
~/.local/share/meow/mcp-venv/bin/pip install -r mcp/requirements.txt
codex mcp add meow-brighton -- "$HOME/.local/share/meow/mcp-venv/bin/python" "$PWD/mcp/server.py"
```

build the gui from this checkout, open brighton, and start the guest in the gui. open its ssh terminal once to establish the host key. if both processes use the same `XDG_DATA_HOME`, the server finds the gui data in `$XDG_DATA_HOME/meow/brighton`. otherwise pass `--data /absolute/path/to/meow/brighton` to the server.

## ssh

the default probes read the system version, process list, and disk usage. for key login, add the key to the guest and load it into the host ssh agent. for password login, install `sshpass`, set a password variable in the environment that launches the mcp client, and pass `--config /absolute/path/to/brighton.toml` after `server.py`. put the variable name in the config, and keep the password in the environment.

```toml
password_env = "MEOW_BRIGHTON_SSH_PASSWORD"

[probes]
app_log = ["tail", "-n", "150", "/var/mobile/my-app.log"]
```

use a log path that exists on the guest. probes are locally configured argument lists. the client supplies the probe name. `ssh_probe` returns the exit code and up to 32 kib each of stdout and stderr. connections time out after 5 seconds and probes after 15 seconds.

`brighton_status` shows the current loopback port. `brighton_screenshot` returns the latest ios frame. `brighton_log` reads the tail of the host log even after a failed boot. the port can appear before dropbear is ready.

the agent skills are under `.agents/skills`. use that directory in the meow checkout or copy the named skill folders into the skills directory used by your agent.
