"""Isolated restaurant experiments. Uses synthetic inputs and needs no credentials."""

import argparse
import json
from dataclasses import asdict, dataclass, replace
from statistics import mean

from mesa import Agent, Model


@dataclass(frozen=True)
class Scenario:
    minutes: int = 210
    arrival_chance: float = 0.57
    starting_buns: int = 32
    incoming_buns: int = 55
    delivery_time: int = 74
    outage_start: int = 54
    outage_end: int = 75
    cooks: int = 2
    cleaning_minutes: int = 5


SCENARIOS = {
    "peak-burgers": Scenario(),
    "absent-cook": replace(Scenario(), cooks=1),
    "late-delivery": replace(Scenario(), delivery_time=125),
    "station-outage": replace(Scenario(), outage_start=35, outage_end=105),
    "cleaning-backlog": replace(Scenario(), cleaning_minutes=12),
    "demand-surge": replace(Scenario(), arrival_chance=0.82),
}


class Party(Agent):
    def __init__(self, model, arrived, size, prep, dining):
        super().__init__(model)
        self.arrived = arrived
        self.size = size
        self.prep = prep
        self.dining = dining
        self.table = None
        self.seated_at = None


class DiningTable(Agent):
    def __init__(self, model, seats):
        super().__init__(model)
        self.seats = seats
        self.party = None
        self.departure = None
        self.needs_clean = False


class Cook(Agent):
    def __init__(self, model, station):
        super().__init__(model)
        self.station = station
        self.ticket = None
        self.remaining = 0
        self.busy_minutes = 0


class Cleaner(Agent):
    def __init__(self, model):
        super().__init__(model)
        self.table = None
        self.until = 0


class BunStock(Agent):
    def __init__(self, model, starting):
        super().__init__(model)
        self.on_hand = starting
        self.received = 0
        self.used = 0

    def take(self, quantity):
        if self.on_hand < quantity:
            return False
        self.on_hand -= quantity
        self.used += quantity
        return True


class Restaurant(Model):
    def __init__(self, scenario, policy, seed):
        super().__init__(rng=seed)
        self.inputs = scenario
        self.policy = policy
        self.clock = 0
        self.waitlist = []
        self.queue = []
        self.cleaning = []
        self.tables = [DiningTable(self, seats) for seats in (4, 2, 4, 2, 6, 4, 2)]
        self.cooks = [Cook(self, station=index) for index in range(scenario.cooks)]
        self.cleaner = Cleaner(self)
        self.stock = BunStock(self, scenario.starting_buns)
        self.completed = 0
        self.short = 0
        self.left = 0
        self.arrivals = 0
        self.seating_times = []
        self.service_times = []
        # Generate the entire arrival stream up front. Both policies see identical parties.
        self.schedule = {}
        for minute in range(scenario.minutes):
            if self.random.random() < scenario.arrival_chance:
                size = self.random.choices([1, 2, 3, 4, 5, 6], weights=[2, 8, 2, 4, 1, 1])[0]
                self.schedule[minute] = (size, self.random.randint(4, 8) + size, self.random.randint(19, 34))

    def floor_step(self):
        cleaner = self.cleaner
        if cleaner.table and self.clock >= cleaner.until:
            cleaner.table.needs_clean = False
            cleaner.table = None
        for table in self.tables:
            if table.party and table.departure is not None and self.clock >= table.departure:
                table.party.remove()
                table.party = None
                table.departure = None
                table.needs_clean = True
                self.cleaning.append(table)
        if self.cleaning and cleaner.table is None:
            cleaner.table = self.cleaning.pop(0)
            cleaner.until = self.clock + self.inputs.cleaning_minutes
        for party in list(self.waitlist):
            if self.clock - party.arrived >= 25:
                self.waitlist.remove(party)
                self.left += 1
                party.remove()
                continue
            suitable = [table for table in self.tables if not table.party and not table.needs_clean and table.seats >= party.size]
            if not suitable:
                continue
            table = min(suitable, key=lambda entry: entry.seats) if self.policy == "capacity-aware" else suitable[0]
            self.waitlist.remove(party)
            table.party = party
            party.table = table
            party.seated_at = self.clock
            self.seating_times.append(self.clock - party.arrived)
            if self.stock.take(party.size):
                self.queue.append(party)
            else:
                self.short += 1
                table.departure = self.clock + 2

    def kitchen_step(self):
        for cook in self.cooks:
            if cook.station == 0 and self.inputs.outage_start <= self.clock < self.inputs.outage_end:
                continue
            if cook.ticket is None and self.queue:
                if self.policy == "capacity-aware":
                    eligible = [ticket for ticket in self.queue if self.clock - ticket.seated_at >= 10]
                    ticket = eligible[0] if eligible else min(self.queue, key=lambda item: item.prep)
                    self.queue.remove(ticket)
                else:
                    ticket = self.queue.pop(0)
                cook.ticket = ticket
                cook.remaining = ticket.prep
            if cook.ticket is not None:
                cook.remaining -= 1
                cook.busy_minutes += 1
                if cook.remaining == 0:
                    party = cook.ticket
                    party.table.departure = self.clock + party.dining
                    self.completed += 1
                    self.service_times.append(self.clock - party.seated_at + 1)
                    cook.ticket = None

    def step(self):
        if self.clock == self.inputs.delivery_time:
            self.stock.received += self.inputs.incoming_buns
            self.stock.on_hand += self.inputs.incoming_buns
        scheduled = self.schedule.get(self.clock)
        if scheduled:
            self.waitlist.append(Party(self, self.clock, *scheduled))
            self.arrivals += 1
        self.floor_step()
        self.kitchen_step()
        assert self.stock.on_hand == self.inputs.starting_buns + self.stock.received - self.stock.used >= 0
        assert all(table.party is None or (table.seats >= table.party.size and not table.needs_clean) for table in self.tables)
        self.clock += 1

    def result(self):
        return {"arrivals": self.arrivals, "served": self.completed, "stockouts": self.short,
                "left_waiting": self.left, "still_waiting": len(self.waitlist),
                "unfinished_tickets": len(self.queue) + sum(cook.ticket is not None for cook in self.cooks),
                "seating_wait_minutes": round(mean(self.seating_times), 2) if self.seating_times else None,
                "service_wait_minutes": round(mean(self.service_times), 2) if self.service_times else None,
                "closing_buns": self.stock.on_hand, "buns_used": self.stock.used, "buns_received": self.stock.received,
                "cook_workload_gap": max(cook.busy_minutes for cook in self.cooks) - min(cook.busy_minutes for cook in self.cooks)}


def compare(name, seeds, overrides=None):
    if name not in SCENARIOS or not 1 <= len(seeds) <= 30:
        raise ValueError("Choose a known scenario and 1–30 seeds")
    scenario = replace(SCENARIOS[name], **(overrides or {}))
    if not 1 <= scenario.minutes <= 720 or not 0 <= scenario.arrival_chance <= 1:
        raise ValueError("Simulation duration must be 1–720 minutes and arrival probability must be 0–1")
    if not 1 <= scenario.cooks <= 20 or not 1 <= scenario.cleaning_minutes <= 120:
        raise ValueError("Choose 1–20 cooks and a cleaning time of 1–120 minutes")
    if not all(0 <= value <= 10000 for value in (scenario.starting_buns, scenario.incoming_buns)):
        raise ValueError("Choose a stock quantity of 0–10,000 buns")
    if not 0 <= scenario.delivery_time <= 720 or not 0 <= scenario.outage_start <= scenario.outage_end <= 720:
        raise ValueError("Choose valid delivery and outage times between minutes 0 and 720")
    trials = []
    for seed in seeds:
        pair = {"seed": seed}
        for policy in ("baseline", "capacity-aware"):
            model = Restaurant(scenario, policy, seed)
            for _ in range(scenario.minutes):
                model.step()
            pair[policy] = model.result()
        trials.append(pair)
    summary = {}
    for policy in ("baseline", "capacity-aware"):
        summary[policy] = {}
        for metric in ("served", "stockouts", "left_waiting", "seating_wait_minutes", "service_wait_minutes", "cook_workload_gap"):
            values = [pair[policy][metric] for pair in trials if pair[policy][metric] is not None]
            summary[policy][metric] = {"mean": round(mean(values), 2), "min": min(values), "max": max(values)} if values else None
    return {"model_version": "mesa.restaurant.v1", "source": "synthetic", "scenario": name, "inputs": asdict(scenario),
            "summary": summary, "trials": trials}


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--scenario", choices=SCENARIOS, default="peak-burgers")
    parser.add_argument("--trials", type=int, choices=range(1, 31), default=10)
    parser.add_argument("--seed", type=int, default=80)
    parser.add_argument("--minutes", type=int, help="Duration of the service")
    parser.add_argument("--arrival-chance", type=float, help="Probability of a party arriving each minute")
    parser.add_argument("--cooks", type=int, help="Number of cooks")
    parser.add_argument("--starting-buns", type=int, help="Initial buns on hand")
    parser.add_argument("--incoming-buns", type=int, help="Buns delivered during the run")
    parser.add_argument("--delivery-time", type=int, help="Minute when the supplier delivery arrives")
    parser.add_argument("--outage-start", type=int, help="Minute when the first station closes")
    parser.add_argument("--outage-end", type=int, help="Minute when the first station reopens")
    parser.add_argument("--cleaning-minutes", type=int, help="Minutes required to clean one table")
    args = parser.parse_args()
    overrides = {key: value for key, value in vars(args).items() if key in Scenario.__dataclass_fields__ and value is not None}
    try:
        result = compare(args.scenario, list(range(args.seed, args.seed + args.trials)), overrides)
    except ValueError as error:
        parser.error(str(error))
    print(json.dumps(result))
