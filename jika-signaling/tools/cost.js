import { pathToFileURL } from "node:url";

// USD, December 2026. See COST.md for assumptions, plan limits and rounding.
export function estimate({ hosts, listens = 4, calls = 5, cpuMs = 1, activeMs = 5, days = 30, updates = 0 }) {
  if (!Number.isSafeInteger(hosts) || hosts < 1 || !Number.isSafeInteger(days) || days < 1 ||
      ![listens, calls, cpuMs, activeMs, updates].every(n => Number.isFinite(n) && n >= 0)) {
    throw new Error("Expected positive host/day counts and nonnegative usage");
  }
  const upgrades = hosts * days * (listens + calls);
  // Average extra inbound frames per call across both peers (including ICE completion).
  const inbound = hosts * days * (listens + calls * (3 + updates));
  const alarms = upgrades; // upper estimate when there is no coalescing and no retry
  const writes = alarms;
  const doRequests = upgrades + alarms + inbound / 20;
  const durationGBs = (upgrades + inbound + alarms + upgrades) * activeMs / 1000 * 0.128;
  const cpu = upgrades * cpuMs;
  const extraMillions = (value, included) => Math.max(0, value - included) / 1_000_000;
  const workers = extraMillions(upgrades, 10_000_000) * 0.30 + extraMillions(cpu, 30_000_000) * 0.02;
  const requests = Math.ceil(extraMillions(doRequests, 1_000_000)) * 0.15;
  const duration = Math.ceil(extraMillions(durationGBs, 400_000)) * 12.50;
  const storageWrites = Math.ceil(extraMillions(writes, 50_000_000));
  const overage = workers + requests + duration + storageWrites;
  const round = n => Math.round(n * 100) / 100;
  return {
    hosts, days, listens, calls, cpuMs, activeMs, updates, upgrades, inbound, alarms, writes, doRequests,
    durationGBs: round(durationGBs), workerCpuMs: cpu,
    daily: { upgrades: upgrades / days, doRequests: doRequests / days, rawDoEventsExcludingClose: (upgrades + alarms + inbound) / days,
      writes: writes / days, durationGBs: round(durationGBs / days) },
    usd: { workers: round(workers), doRequests: round(requests), duration: round(duration),
      writes: round(storageWrites), overage: round(overage), withPaidPlan: round(5 + overage) }
  };
}

if (process.argv[1] && pathToFileURL(process.argv[1]).href === import.meta.url) {
  const [hosts = 10000, listens = 4, calls = 5, cpuMs = 1, activeMs = 5, days = 30, updates = 0] = process.argv.slice(2).map(Number);
  console.log(JSON.stringify(estimate({ hosts, listens, calls, cpuMs, activeMs, days, updates }), null, 2));
}
