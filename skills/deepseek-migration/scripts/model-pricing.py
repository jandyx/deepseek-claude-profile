#!/usr/bin/env python3
"""Keep Claude Code's managed modelPricing in sync with DeepSeek's time-of-day rates.

Claude Code prices an unknown model ID at its default model's list price unless a
managed modelPricing.overrides row names that exact ID (costBasis "managed"). The
managed file is static, so this rewrites the DeepSeek rows when the UTC peak window
changes. Run it on launch and every minute from a LaunchAgent.

  model-pricing.py               sync if the target is writable (silent)
  model-pricing.py --verbose     sync and print what happened, or the install hint
  model-pricing.py --print       print today's managed-settings JSON
  model-pricing.py --target      print the managed-settings path for this OS
  model-pricing.py --self-test   run assertions
"""
import datetime as dt
import json
import os
import sys
import tempfile

MODELS = ("deepseek-v4.1-flash", "deepseek-flash", "deepseek-flash[1m]")
# USD per 1M tokens: DeepSeek / OpenCode Go standard rates (checked 2026-12-16).
STANDARD = {"input": 0.15, "output": 0.6, "cacheRead": 0.003, "cacheWrite": 0.15}
# Weekdays 01:00-04:00 and 06:00-10:00 UTC cost double; weekends are off-peak.
PEAK_HOURS_UTC = ((1, 4), (6, 10))
PEAK_FACTOR = 2


def target_path():
    override = os.environ.get("DSD_MANAGED_SETTINGS")
    if override:
        return override
    if sys.platform == "darwin":
        return "/Library/Application Support/ClaudeCode/managed-settings.json"
    return "/etc/claude-code/managed-settings.json"


def is_peak(now):
    utc = now.astimezone(dt.timezone.utc)
    return utc.weekday() < 5 and any(start <= utc.hour < end for start, end in PEAK_HOURS_UTC)


def rates(peak):
    factor = PEAK_FACTOR if peak else 1
    row = {key: round(value * factor, 6) for key, value in STANDARD.items()}
    row["cacheWrite5m"] = row["cacheWrite1h"] = row["cacheWrite"]
    return row


def merged(existing, peak):
    data = dict(existing) if isinstance(existing, dict) else {}
    pricing_raw = data.get("modelPricing")
    pricing = dict(pricing_raw) if isinstance(pricing_raw, dict) else {}
    overrides_raw = pricing.get("overrides")
    overrides = dict(overrides_raw) if isinstance(overrides_raw, dict) else {}
    overrides.update({model: rates(peak) for model in MODELS})
    pricing["overrides"] = overrides
    data["modelPricing"] = pricing
    return data


def sync(path, now, quiet=True):
    try:
        with open(path, encoding="utf-8") as f:
            existing = json.load(f)
    except FileNotFoundError:
        existing = {}
    except (OSError, ValueError) as error:
        if not quiet:
            print(f"model-pricing: cannot read {path}: {error}", file=sys.stderr)
        return False
    if not isinstance(existing, dict):
        if not quiet:
            print(f"model-pricing: {path} is not a JSON object; left untouched", file=sys.stderr)
        return False
    text = json.dumps(merged(existing, is_peak(now)), indent=2, ensure_ascii=False) + "\n"
    try:
        with open(path, encoding="utf-8") as f:
            if f.read() == text:
                return True
    except OSError:
        pass
    if os.access(path, os.W_OK):
        try:
            # Overwrite in place so the file keeps its admin ownership and mode.
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)
            return True
        except OSError as error:
            if not quiet:
                print(f"model-pricing: cannot write {path}: {error}", file=sys.stderr)
            return False
    tmp = None
    try:
        fd, tmp = tempfile.mkstemp(prefix=".managed-settings.", suffix=".tmp", dir=os.path.dirname(path) or ".")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
        return True
    except OSError as error:
        if tmp:
            try:
                os.unlink(tmp)
            except OSError:
                pass
        if not quiet:
            print(f"model-pricing: cannot write {path}: {error}", file=sys.stderr)
        return False


def install_hint():
    source = os.path.join(os.path.dirname(os.path.abspath(__file__)), "managed-settings.json")
    target = target_path()
    folder = os.path.dirname(target)
    print(
        f"  install once with admin rights:\n"
        f"    sudo install -d -o root -g admin -m 755 '{folder}'\n"
        f"    sudo install -o root -g admin -m 664 '{source}' '{target}'",
        file=sys.stderr,
    )


def self_test():
    def at(hour, minute=0, day=14):
        return dt.datetime(2026, 12, day, hour, minute, tzinfo=dt.timezone.utc)

    assert dt.date(2026, 12, 14).weekday() == 0
    assert not is_peak(at(0, 59))
    assert is_peak(at(1))
    assert is_peak(at(3, 59))
    assert not is_peak(at(4))
    assert not is_peak(at(5, 59))
    assert is_peak(at(6))
    assert is_peak(at(9, 59))
    assert not is_peak(at(10))
    assert not is_peak(at(2, day=19))  # Saturday
    assert not is_peak(at(7, day=20))  # Sunday

    off, peak = rates(False), rates(True)
    assert (off["input"], off["cacheRead"], off["output"]) == (0.15, 0.003, 0.6)
    assert (peak["input"], peak["cacheRead"], peak["output"]) == (0.3, 0.006, 1.2)
    assert peak["cacheWrite5m"] == peak["cacheWrite1h"] == 0.3

    existing = {"other": 1, "modelPricing": {"multiplier": 0.9, "overrides": {"x": {"input": 1}}}}
    data = merged(existing, True)
    assert data["other"] == 1 and data["modelPricing"]["multiplier"] == 0.9
    assert data["modelPricing"]["overrides"]["x"] == {"input": 1}
    assert set(data["modelPricing"]["overrides"]) == set(MODELS) | {"x"}

    with tempfile.TemporaryDirectory() as folder:
        path = os.path.join(folder, "managed-settings.json")
        assert sync(path, at(1), quiet=False)
        first = open(path, encoding="utf-8").read()
        assert sync(path, at(1, 30), quiet=False) and open(path, encoding="utf-8").read() == first
        assert sync(path, at(4), quiet=False) and open(path, encoding="utf-8").read() != first
        assert json.loads(open(path, encoding="utf-8").read())["modelPricing"]["overrides"]
    print("model-pricing self-test: ok")


def main(argv):
    flags = set(argv)
    if "--self-test" in flags:
        self_test()
        return 0
    if "--target" in flags:
        print(target_path())
        return 0
    now = dt.datetime.now(dt.timezone.utc)
    if "--print" in flags:
        print(json.dumps(merged({}, is_peak(now)), indent=2, ensure_ascii=False))
        return 0
    verbose = "--verbose" in flags
    ok = sync(target_path(), now, quiet=not verbose)
    if verbose:
        tier = "peak" if is_peak(now) else "off-peak"
        print(f"model-pricing: {tier} -> {target_path()}: {'synced' if ok else 'FAILED'}")
        if not ok:
            install_hint()
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
