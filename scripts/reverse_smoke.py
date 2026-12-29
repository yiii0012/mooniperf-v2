"""Exercise reverse TCP and UDP, including the result exchange and shutdown."""

import argparse
from pathlib import Path

from omit_smoke import loopback


def check_report(report, *, moon_client, parallel, udp):
    totals = report["end"]
    # iperf3 3.1.x uses a single UDP aggregate named "sum".
    sent = totals.get("sum_sent", totals.get("sum"))
    received = totals.get("sum_received", totals.get("sum"))
    assert sent and received, totals
    assert sent["bytes"] > 0 and received["bytes"] > 0, totals
    assert 0 < received["seconds"] < 3, received
    if udp:
        assert received["bits_per_second"] >= 1_000_000, received
    if moon_client:
        assert sent["sender"] is True and received["sender"] is False, totals
        intervals = [row for row in report["intervals"] if not row["omitted"]]
        assert len({row["socket"] for row in intervals}) == parallel, intervals
        assert all(row["sender"] is False for row in intervals), intervals
        assert sum(row["bytes"] for row in intervals) == received["bytes"], totals


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "mooniperf", type=lambda value: str(Path(value).resolve(strict=True))
    )
    parser.add_argument(
        "--reference", type=lambda value: str(Path(value).resolve(strict=True))
    )
    parser.add_argument("--repeat", type=int, default=1)
    args = parser.parse_args()
    if args.repeat < 1:
        parser.error("--repeat must be at least 1")

    moon = args.mooniperf
    pairings = [(moon, moon, "MoonIperf loopback")]
    if args.reference:
        pairings.extend([
            (moon, args.reference, "MoonIperf client / iperf3 server"),
            (args.reference, moon, "iperf3 client / MoonIperf server"),
        ])
    for _ in range(args.repeat):
        for client, server, pairing in pairings:
            for name, options, parallel, udp in (
                ("TCP", [], 1, False),
                ("TCP parallel", ["-P", "3"], 3, False),
                ("UDP", ["-u", "-b", "2M", "-l", "1000"], 1, True),
                (
                    "UDP 64-bit with warm-up",
                    ["-u", "-b", "2M", "-l", "1000", "--udp-counters-64bit", "-O", "1"],
                    1,
                    True,
                ),
            ):
                label = f"{pairing} reverse {name}"
                try:
                    report = loopback(
                        client, server, ["-R", "-t", "1", *options], one_off=server == moon
                    )
                    check_report(
                        report, moon_client=client == moon, parallel=parallel, udp=udp
                    )
                except Exception as error:
                    raise RuntimeError(label) from error
                print(f"ok {label}", flush=True)
        for name, options in (
            ("TCP", []),
            ("UDP", ["-u", "-b", "2M"]),
        ):
            report = loopback(
                moon, moon, ["-R", "-k", "5", "-l", "1000", *options], one_off=True
            )
            assert report["end"]["sum_received"]["bytes"] >= 5000, report
            print(f"ok MoonIperf loopback reverse {name} with a block limit", flush=True)


if __name__ == "__main__":
    main()
