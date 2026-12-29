"""AgNesse 门禁夹具：运行页面里写明的命令，返回真实退出码。

通过的结果按「命令 + 工具链 + 输入文件内容」存回执，内容未变时直接复用。失败从不缓存。
"""
import hashlib
import os
import shlex
import shutil
import subprocess
from pathlib import Path

TIMEOUT_SECONDS = 600
REPO = Path(os.environ["SE_AGNESSE_REPO"])


class Gate:
    def __init__(self, page: str):
        self.page = page
        self.paths = []

    def inputs(self, paths: str):
        self.paths = shlex.split(paths)
        missing = []
        for path in self.paths:
            target = path[len(":(exclude)"):] if path.startswith(":(exclude)") else path
            if not (REPO / target).exists():
                missing.append(path)
        if missing:
            raise RuntimeError("inputs 路径不存在 " + " ".join(missing))

    def exit_code_of(self, command: str) -> int:
        if not self.paths:
            raise RuntimeError("页面缺少 inputs")
        argv = shlex.split(command)
        executable = shutil.which(argv[0])
        if executable is None:
            raise RuntimeError("PATH 上找不到 " + argv[0])
        log = Path(os.environ["SE_AGNESSE_RUN"]) / (self.page + ".log")
        receipts = Path(os.environ["SE_AGNESSE_RECEIPTS"])
        before = self._fingerprint(command)
        receipt = receipts / before
        if os.environ.get("SE_AGNESSE_FRESH") != "1" and receipt.exists():
            log.write_text("[cached] " + command + "\n", encoding="utf-8")
            return 0
        # Slim 协议占用标准输入输出，子进程不得继承。
        with log.open("wb") as output:
            output.write(("$ " + command + "\n").encode("utf-8"))
            output.flush()
            code = subprocess.run(
                [executable, *argv[1:]],
                cwd=REPO,
                stdin=subprocess.DEVNULL,
                stdout=output,
                stderr=subprocess.STDOUT,
                timeout=TIMEOUT_SECONDS,
            ).returncode
        # 运行期间输入被改动时，这次通过不对应任何一份确定内容。
        if code == 0 and self._fingerprint(command) == before:
            receipts.mkdir(parents=True, exist_ok=True)
            receipt.write_text(self.page + "\n", encoding="utf-8")
        return code

    def _fingerprint(self, command: str) -> str:
        digest = hashlib.sha256()

        def add(*parts):
            for part in parts:
                data = part if isinstance(part, bytes) else str(part).encode("utf-8")
                digest.update(len(data).to_bytes(8, "big") + data)

        add(command, Path(__file__).read_bytes())
        add(os.environ["SE_AGNESSE_TOOLS"])
        listed = subprocess.run(
            ["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--", *self.paths],
            cwd=REPO, stdin=subprocess.DEVNULL, capture_output=True, check=True,
        ).stdout
        for name in sorted(set(listed.split(b"\0")) - {b""}):
            path = REPO / os.fsdecode(name)
            add(name, path.read_bytes() if path.is_file() else "missing")
        return digest.hexdigest()
