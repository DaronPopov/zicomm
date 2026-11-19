"""Build the local abi3t extension from an already installed Zicomm ABI."""

import argparse
import importlib.machinery
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import sysconfig


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("prefix", type=Path, help="Zicomm native-library install prefix")
    parser.add_argument("output", type=Path, help="temporary directory for the Python package")
    parser.add_argument("--test-hooks", action="store_true", help="enable private ABI qualification")
    args = parser.parse_args()
    if sys.implementation.name != "cpython" or sys.version_info[:2] != (3, 15):
        parser.error("use CPython 3.15")
    if sys.platform not in {"linux", "darwin"}:
        parser.error("only Linux and macOS are supported")
    suffix = next(s for s in importlib.machinery.EXTENSION_SUFFIXES if s.startswith(".abi3t"))
    here = Path(__file__).resolve().parent
    package = args.output.resolve() / "zicomm"
    package.mkdir(parents=True, exist_ok=True)
    prefix = args.prefix.resolve()
    compiler = shlex.split(os.environ.get("CC", "cc"))
    linker = (["-bundle", "-undefined", "dynamic_lookup", "-Wl,-exported_symbol,_PyModExport__native"]
              if sys.platform == "darwin"
              else ["-shared", "-Wl,--exclude-libs,ALL"])
    output = package / ("_native" + suffix)
    sources = [str(here / "native" / "module.c")]
    if args.test_hooks:
        sources += ["-DZICOMM_TEST_HOOKS", str(here / "native" / "probe.c")]
    subprocess.run([
        *compiler, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror",
        "-fPIC", "-fvisibility=hidden", "-pthread", "-DPy_TARGET_ABI3T=0x030f0000",
        "-I" + sysconfig.get_path("include"), "-I" + str(prefix / "include"),
        *linker, *sources, str(prefix / "lib" / "libzicomm.a"),
        "-o", str(output),
    ], check=True)
    shutil.copyfile(here / "src" / "zicomm" / "__init__.py", package / "__init__.py")
    print(output)


if __name__ == "__main__":
    main()
