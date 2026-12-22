import unittest

from simulation.restaurant import SCENARIOS, compare


class RestaurantTest(unittest.TestCase):
    def test_paired_runs_are_reproducible(self):
        first = compare("peak-burgers", [12, 13, 14])
        self.assertEqual(first, compare("peak-burgers", [12, 13, 14]))
        self.assertEqual(first["source"], "synthetic")
        for trial in first["trials"]:
            self.assertEqual(trial["baseline"]["arrivals"], trial["capacity-aware"]["arrivals"])

    def test_inventory_is_conserved_in_all_scenarios(self):
        for name, scenario in SCENARIOS.items():
            for trial in compare(name, [10, 20])["trials"]:
                for policy in ("baseline", "capacity-aware"):
                    run = trial[policy]
                    self.assertEqual(scenario.starting_buns + run["buns_received"], run["closing_buns"] + run["buns_used"])
                    counts = ("served", "stockouts", "left_waiting", "still_waiting", "unfinished_tickets")
                    self.assertEqual(run["arrivals"], sum(run[key] for key in counts))
