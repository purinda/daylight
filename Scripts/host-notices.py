"""Collect the MIT notices from the locked Rust dependency graph."""
import json
import os
from pathlib import Path
import sys


def notices(metadata):
    for package in sorted(metadata["packages"], key=lambda item: item["name"]):
        if package["id"] == metadata["resolve"]["root"]:
            continue
        if package["license"] not in {"MIT", "MIT OR Apache-2.0", "MIT/Apache-2.0"}:
            raise ValueError(f"Review licence for {package['name']} before packaging")
        directory = Path(package["manifest_path"]).parent
        path = directory / ("LICENSE" if package["license"] == "MIT" else "LICENSE-MIT")
        yield f"{package['name']} {package['version']}\n\n{path.read_text(encoding='utf-8').strip()}\n"


if __name__ == "__main__":
    output = Path(sys.argv[1])
    text = "\n".join(notices(json.load(sys.stdin)))
    temporary = output.with_suffix(f".{os.getpid()}.tmp")
    temporary.write_text(text, encoding="utf-8")
    temporary.replace(output)
