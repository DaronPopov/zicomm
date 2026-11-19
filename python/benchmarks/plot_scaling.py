"""Render mixed throughput and p99 latency from the saved PASS 21 results."""

import argparse
import json
from pathlib import Path

import matplotlib.pyplot as plt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    runs = json.loads(args.results.read_text())["runs"]
    fig, (throughput, latency) = plt.subplots(1, 2, figsize=(11, 4.2), layout="constrained")
    for run, label in (
        ("mixed-ft-threads", "Free-threaded threads"),
        ("mixed-gil-threads", "Conventional threads"),
        ("mixed-ft-asyncio", "Free-threaded asyncio"),
        ("mixed-gil-asyncio", "Conventional asyncio"),
    ):
        rows = runs[run]
        connections = [row["sessions"] for row in rows]
        rates = [row["frames_per_second"] for row in rows]
        throughput.plot(connections, [row["median"] / 1000 for row in rates], "o-", label=label)
        throughput.fill_between(connections, [row["min"] / 1000 for row in rates],
                                [row["max"] / 1000 for row in rates], alpha=0.12)
        latency.plot(connections, [row["pooled_p99_us"] for row in rows], "o-", label=label)
    for ax, label in ((throughput, "Frames/s (thousands)"), (latency, "p99 round trip (µs)")):
        ax.set_xscale("log", base=2)
        ax.set_xticks([1, 2, 4, 8, 16, 32, 64], ["1", "2", "4", "8", "16", "32", "64"])
        ax.set_xlabel("Loopback connections")
        ax.set_ylabel(label)
        ax.grid(axis="y", alpha=0.2)
    throughput.legend(fontsize="small")
    fig.suptitle("Zicomm mixed workload, 1 KiB frames and 256 Python integer steps")
    fig.savefig(args.output, dpi=160)
    plt.close(fig)


if __name__ == "__main__":
    main()
