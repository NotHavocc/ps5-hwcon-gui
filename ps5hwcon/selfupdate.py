"""In-app update: install a newer release into the same place install.sh uses.

The app already runs as root, so this does the copy and pip steps of install.sh itself
(install.sh refuses to run as root). The launcher, menu entry, sudoers rule and settings
stay as they are.
"""
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.request

from . import __version__
from .backend import logger
from .updates import REPO

PREFIX = "/opt/ps5-hwcon-gui"
VENV_PYTHON = os.path.join(PREFIX, ".venv", "bin", "python")
SRC = os.path.join(PREFIX, "src")
SRC_PARTS = ("pyproject.toml", "README.md", "LICENSE", "ps5hwcon", "packaging")
DOWNLOAD_TIMEOUT_SECONDS = 60
PIP_TIMEOUT_SECONDS = 600


def can_self_update():
    """True when this copy was put in place by install.sh and can rewrite itself."""
    return (
        os.geteuid() == 0
        and os.path.isfile(VENV_PYTHON)
        and os.path.isdir(SRC)
        and os.path.realpath(sys.prefix) == os.path.realpath(os.path.join(PREFIX, ".venv"))
    )


def _download(tag, dest):
    url = f"https://github.com/{REPO}/archive/refs/tags/{tag}.tar.gz"
    request = urllib.request.Request(url, headers={"User-Agent": f"ps5-hwcon-gui/{__version__}"})
    with urllib.request.urlopen(request, timeout=DOWNLOAD_TIMEOUT_SECONDS) as response, open(dest, "wb") as out:
        shutil.copyfileobj(response, out)


def _extract(archive, dest):
    with tarfile.open(archive) as tar:
        if hasattr(tarfile, "data_filter"):
            tar.extractall(dest, filter="data")
        else:
            tar.extractall(dest)
    tops = [name for name in os.listdir(dest) if os.path.isdir(os.path.join(dest, name))]
    if len(tops) != 1 or not os.path.isfile(os.path.join(dest, tops[0], "pyproject.toml")):
        raise RuntimeError("The download doesn't look like a ps5-hwcon-gui release")
    return os.path.join(dest, tops[0])


def _copy_parts(src_dir, dest):
    os.makedirs(dest)
    ignore = shutil.ignore_patterns("__pycache__", "*.egg-info")
    for part in SRC_PARTS:
        path = os.path.join(src_dir, part)
        if os.path.isdir(path):
            shutil.copytree(path, os.path.join(dest, part), ignore=ignore)
        elif os.path.isfile(path):
            shutil.copy2(path, os.path.join(dest, part))


def _run(args, **kwargs):
    result = subprocess.run(args, capture_output=True, text=True, timeout=PIP_TIMEOUT_SECONDS, **kwargs)
    if result.returncode != 0:
        tail = (result.stderr or result.stdout).strip().splitlines()[-5:]
        raise RuntimeError("\n".join(tail) or f"{args[0]} failed ({result.returncode})")


def _pip_install():
    _run([VENV_PYTHON, "-m", "pip", "install", "--quiet", "--disable-pip-version-check", "--upgrade", SRC])


def _qt_check():
    env = dict(os.environ, QT_QPA_PLATFORM="offscreen")
    _run([VENV_PYTHON, "-c", "from PyQt6.QtWidgets import QApplication; QApplication([])"], env=env)


def install_release(tag, progress=lambda text: None):
    """Download `tag`, swap it in and reinstall. Puts the old copy back if anything fails."""
    new, old = SRC + ".new", SRC + ".old"
    with tempfile.TemporaryDirectory(prefix="ps5hw-update-") as tmp:
        progress(f"Downloading {tag}…")
        archive = os.path.join(tmp, "release.tar.gz")
        _download(tag, archive)
        src_dir = _extract(archive, os.path.join(tmp, "x"))
        progress("Copying files…")
        shutil.rmtree(new, ignore_errors=True)
        _copy_parts(src_dir, new)
    shutil.rmtree(old, ignore_errors=True)
    os.rename(SRC, old)
    os.rename(new, SRC)
    try:
        progress("Installing (this can take a minute)…")
        _pip_install()
        _qt_check()
    except Exception:
        logger.exception(f"Update to {tag} failed, putting the old version back")
        shutil.rmtree(SRC, ignore_errors=True)
        os.rename(old, SRC)
        try:
            _pip_install()
        except Exception:
            logger.exception("Reinstalling the old version failed too")
        raise
    shutil.rmtree(old, ignore_errors=True)
    logger.info(f"Updated to {tag}")


def restart():
    """Start the updated app in place of this one (the instance lock closes with the old process)."""
    os.execv(sys.argv[0], sys.argv)
