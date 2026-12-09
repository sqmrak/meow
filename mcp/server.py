#!/usr/bin/env python3
import argparse
import asyncio
import os
import shlex
import signal
import struct
import zlib
import tomllib
from pathlib import Path

from mcp.server.fastmcp import FastMCP, Image
from mcp.types import ToolAnnotations

WIDTH = 640
HEIGHT = 960
SSH_LIMIT = 32768


async def monitor(data, request, size):
    path = data / "mcp/control.sock"
    try:
        async with asyncio.timeout(3):
            reader, writer = await asyncio.open_unix_connection(path)
            try:
                writer.write(request)
                await writer.drain()
                return await reader.readexactly(size)
            finally:
                writer.close()
                await writer.wait_closed()
    except (FileNotFoundError, ConnectionRefusedError) as error:
        raise RuntimeError(f"no meow-gui brighton session at {path}") from error
    except asyncio.IncompleteReadError as error:
        if request == b"f" and not error.partial:
            raise RuntimeError("brighton has not sent a frame yet") from error
        raise RuntimeError("brighton closed the monitor before sending a full reply") from error
    except TimeoutError:
        raise RuntimeError("brighton monitor timed out") from None


def png_frame(frame):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    stride = WIDTH * 4
    rows = b"".join(b"\0" + frame[offset:offset + stride] for offset in range(0, len(frame), stride))
    header = struct.pack(">IIBBBBB", WIDTH, HEIGHT, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


async def read_output(stream):
    output = bytearray()
    truncated = False
    while chunk := await stream.read(4096):
        remaining = SSH_LIMIT - len(output)
        output.extend(chunk[:remaining])
        truncated |= len(chunk) > remaining
    return output.decode("utf-8", errors="replace"), truncated


async def run_probe(data, port, password_env, argv):
    prefix = []
    environment = None
    authentication = ["-o", "BatchMode=yes"]
    if password_env:
        password = os.environ.get(password_env)
        if not password:
            raise RuntimeError(f"set {password_env} before starting the mcp server")
        environment = dict(os.environ, SSHPASS=password)
        prefix = ["sshpass", "-e"]
        authentication = [
            "-o", "BatchMode=no",
            "-o", "PreferredAuthentications=password",
        ]
    process = await asyncio.create_subprocess_exec(
        *prefix, "ssh", "-F", "/dev/null", "-nT",
        *authentication,
        "-o", "NumberOfPasswordPrompts=1",
        "-o", "StrictHostKeyChecking=yes",
        "-o", "HostKeyAlias=meow-brighton-ios6",
        "-o", "HostKeyAlgorithms=+ssh-rsa",
        "-o", "PubkeyAcceptedAlgorithms=+ssh-rsa",
        "-o", "GlobalKnownHostsFile=/dev/null",
        "-o", "UserKnownHostsFile=known_hosts",
        "-o", "ConnectTimeout=5",
        "-o", "ClearAllForwardings=yes",
        "-o", "ForwardAgent=no",
        "-o", "ForwardX11=no",
        "-o", "ControlPath=none",
        "-p", str(port), "--", "root@127.0.0.1", shlex.join(argv),
        cwd=data,
        env=environment,
        start_new_session=True,
        stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
    )
    try:
        async with asyncio.timeout(15):
            stdout, stderr = await asyncio.gather(
                read_output(process.stdout), read_output(process.stderr)
            )
            exit_code = await process.wait()
    except TimeoutError:
        raise RuntimeError("ssh probe timed out after 15 seconds") from None
    finally:
        if process.returncode is None:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            await process.communicate()
    return {
        "exit_code": exit_code,
        "stdout": stdout[0],
        "stderr": stderr[0],
        "truncated": stdout[1] or stderr[1],
    }


def create_server(data, config_path):
    config = {}
    if config_path:
        with config_path.open("rb") as file:
            config = tomllib.load(file)
    unknown = config.keys() - {"password_env", "probes"}
    if unknown:
        raise ValueError(f"unknown config keys: {', '.join(sorted(unknown))}")
    password_env = config.get("password_env")
    if password_env is not None and (
        not isinstance(password_env, str) or not password_env.isidentifier()
    ):
        raise ValueError("password_env must name an environment variable")
    probes = {"system": ["uname", "-a"], "processes": ["ps", "ax"], "disk": ["df", "-k"]}
    extra_probes = config.get("probes", {})
    if not isinstance(extra_probes, dict):
        raise ValueError("probes must be a table")
    probes.update(extra_probes)
    for name, argv in probes.items():
        if not isinstance(argv, list) or not argv or not all(
            isinstance(arg, str) and "\0" not in arg for arg in argv
        ) or not argv[0]:
            raise ValueError(f"probe {name!r} requires a command argument list")

    server = FastMCP("meow-brighton")

    async def ssh_port():
        port = int.from_bytes(await monitor(data, b"s", 2), "little")
        if not port:
            raise RuntimeError("brighton did not publish an ssh port")
        return port

    @server.tool(annotations=ToolAnnotations(readOnlyHint=True))
    async def brighton_status() -> dict:
        """Read the active meow-gui brighton session and its loopback ssh port."""
        return {"guest": "armv7 ios 6.1.6", "ssh_port": await ssh_port()}

    @server.tool(annotations=ToolAnnotations(readOnlyHint=True))
    async def brighton_screenshot() -> Image:
        """Read the latest ios frame from meow-gui brighton."""
        frame = await monitor(data, b"f", WIDTH * HEIGHT * 4)
        return Image(data=png_frame(frame), format="png")

    @server.tool(annotations=ToolAnnotations(readOnlyHint=True))
    def brighton_log() -> str:
        """Read the last 32 kib of the brighton host log."""
        with (data / "brighton.log").open("rb") as log:
            end = log.seek(0, os.SEEK_END)
            log.seek(max(0, end - SSH_LIMIT))
            return log.read(SSH_LIMIT).decode("utf-8", errors="replace")

    @server.tool(annotations=ToolAnnotations(readOnlyHint=True))
    def ssh_probes() -> list[str]:
        """List the diagnostic probes configured for the brighton guest."""
        return sorted(probes)

    @server.tool()
    async def ssh_probe(name: str) -> dict:
        """Run one configured brighton diagnostic and return its output and exit code."""
        if name not in probes:
            raise ValueError(f"unknown ssh probe {name!r}; use ssh_probes")
        return await run_probe(data, await ssh_port(), password_env, probes[name])

    return server


if __name__ == "__main__":
    default_data = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share"))
    parser = argparse.ArgumentParser(description="meow-gui brighton diagnostics over mcp stdio")
    parser.add_argument("--data", type=Path, default=default_data / "meow/brighton")
    parser.add_argument("--config", type=Path)
    args = parser.parse_args()
    if not args.data.is_absolute():
        parser.error("--data must be an absolute path")
    create_server(args.data, args.config).run()
