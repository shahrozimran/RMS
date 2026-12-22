"""Export the reproducible sample comparisons used by the RMS web workspace."""
import json
from pathlib import Path

from simulation.restaurant import SCENARIOS, compare


if __name__ == "__main__":
    examples = {name: compare(name, list(range(80, 90))) for name in SCENARIOS}
    path = Path(__file__).with_name("examples.json")
    path.write_text(json.dumps(examples, separators=(",", ":")) + "\n", encoding="utf-8")
