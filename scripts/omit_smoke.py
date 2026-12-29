"""Check the omit boundary against a fixed-rate loopback transfer."""

import argparse
import json
import socket
import subprocess
import time
from pathlib import Path


def loopback(client, server, options, *, one_off=False):
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]

    flags = getattr(subprocess, "CREATE_NO_WINDOW", 0)
    server_args = [server, "-s", "-p", str(port)]
    if one_off:
        server_args.append("--one-off")
    with subprocess.Popen(
        server_args,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        creationflags=flags,
    ) as process:
        try:
            for _ in range(40):
                if process.poll() is not None:
                    raise RuntimeError(f"{server} exited before listening")
                try:
                    with socket.create_connection(("127.0.0.1", port), timeout=0.15):
                        break
                except OSError:
                    time.sleep(0.1)
            else:
                raise RuntimeError(f"{server} did not listen")

            result = subprocess.run(
                [client, "-c", "127.0.0.1", "-p", str(port), "-J", *options],
                capture_output=True,
                text=True,
                timeout=15,
                creationflags=flags,
            )
            if result.returncode != 0:
                raise RuntimeError(result.stderr or result.stdout)
            report = json.loads(result.stdout)
            if "error" in report:
                raise RuntimeError(report["error"])
            if one_off and process.wait(timeout=5) != 0:
                raise RuntimeError(f"one-off server exited {process.returncode}")
            return report
        finally:
            if process.poll() is None:
                process.terminate()


def check_rate(label, report, streams=1):
    # 8 Mbit/s per stream for one measured second. Each boundary can land a
    # few blocks apart on real sockets, so use a tolerance for both directions.
    summary = report["end"]
    for entry in (summary["sum_sent"], summary["sum_received"]):
        if not 0.9 <= entry["seconds"] <= 1.15:
            raise AssertionError((label, "measured seconds", entry))
        if not 900_000 * streams <= entry["bytes"] <= 1_100_000 * streams:
            raise AssertionError((label, "measured bytes", entry))
        if not 6_700_000 * streams <= entry["bits_per_second"] <= 9_300_000 * streams:
            raise AssertionError((label, "measured bitrate", entry))
    return summary["sum_sent"]["bytes"]


def check_intervals(report, measured_bytes, streams):
    intervals = report["intervals"]
    sockets = {row["socket"] for row in intervals}
    assert len(sockets) == streams, intervals
    assert sum(row["bytes"] for row in intervals if not row["omitted"]) == measured_bytes
    for socket_id in sockets:
        rows = [row for row in intervals if row["socket"] == socket_id]
        warmup = [row for row in rows if row["omitted"]]
        measured = [row for row in rows if not row["omitted"]]
        assert warmup[-1]["end"] == measured[0]["start"] == 1, rows
        assert measured[-1]["end"] == 2, rows
        assert all(left["end"] == right["start"] for left, right in zip(rows, rows[1:])), rows
        assert 900_000 <= sum(row["bytes"] for row in warmup) <= 1_100_000, rows


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("mooniperf", type=lambda value: str(Path(value).resolve(strict=True)))
    parser.add_argument("--reference", type=lambda value: str(Path(value).resolve(strict=True)))
    args = parser.parse_args()
    mooniperf = args.mooniperf
    base = ["-b", "8M", "-l", "1000"]
    timed = base + ["-t", "1", "-O", "1"]

    for name, options, streams in (
        ("TCP interval longer than warm-up", ["-i", "1.9"], 1),
        ("TCP two streams with fractional intervals", ["-i", "0.6", "-P", "2"], 2),
        ("UDP with fractional intervals", ["-i", "0.6", "-u"], 1),
    ):
        report = loopback(mooniperf, mooniperf, timed + options)
        check_intervals(report, check_rate(name, report, streams), streams)
        print(f"ok {name}")

    for name, limit in (("block", ["-k", "10"]), ("byte", ["-n", "10000"])):
        report = loopback(mooniperf, mooniperf, base + ["-O", "1"] + limit)
        assert report["end"]["sum_sent"]["bytes"] == 10_000, report
        assert 0 < report["end"]["sum_sent"]["seconds"] < 0.25, report
        assert sum(row["bytes"] for row in report["intervals"] if row["omitted"]) >= 900_000
        print(f"ok {name} limit starts after warm-up")

    if args.reference:
        reference = args.reference
        for name, client, server in (
            ("MoonIperf client / iperf3 server", mooniperf, reference),
            ("iperf3 client / MoonIperf server", reference, mooniperf),
        ):
            check_rate(name, loopback(client, server, timed))
            print(f"ok {name}")


if __name__ == "__main__":
    main()
