##! The leased machines that can be used now, for people, for usr and for ssh. docs/compute.md describes the files.

use cloud_budget
use compute_lease
use compute_offers

## A leased machine as other programs see it. `address` is empty until it can be reached, and `cores` null if the provider does not say how many there are.
export type Host = {
  name: Str, state: cloud_budget.Life, provider: Str, region: Str, zone: Str, machine: Str, arch: Str, vcpus: Int, cores: Int?, memory_mib: Int, local_disk_gib: Int,
  spot: Bool, shared: Bool, campaign: Str, address: Str, user: Str, hourly: Int, since: Int, ends: Int, why: Str,
}
## What the file for other programs holds.
export type Hosts = {schema: Int, hosts: List[Host]}

const SCHEMA = 1
## The user that a leased machine is used as.
export const USER = "josh"

## Every machine that is not known to be gone.
export pure hosts_of(ledger: cloud_budget.Ledger) -> List[Host] {
  let hosts: List[Host] = collect {
    for {lease, worker} in compute_lease.open(ledger) {
      let {offer, door, ..} = worker
      yield Host(
        name: lease.name,
        state: worker.life,
        provider: lease.provider,
        region: offer.region,
        zone: offer.zone,
        machine: offer.machine,
        arch: offer.arch,
        vcpus: offer.vcpus,
        cores: offer.cores,
        memory_mib: offer.memory_mib,
        local_disk_gib: offer.local_disk_gib,
        spot: offer.spot,
        shared: offer.shared,
        campaign: lease.campaign,
        address: door?.address ?? "",
        user: USER,
        hourly: lease.list,
        since: lease.since,
        ends: worker.ends,
        why: worker.why,
      )
    }
  }
  hosts
}

## The machines that take new work.
export pure usable(ledger: cloud_budget.Ledger) -> Hosts {
  Hosts(SCHEMA, [host for host in hosts_of(ledger) if host.state == .Joined])
}

pure described(host: Host, now: Int) -> Str {
  let left = (host.ends - now) / 60
  f"{host.name}  {host.state}  {host.provider} {host.zone} {host.machine}, {host.arch}, {host.vcpus} vCPUs, {if host.spot { "Spot" } else { "on demand" }}, {compute_offers.fine(host.hourly)} an hour; for {host.campaign}; {if left < 0 { "its time is over" } else { f"ends in {left} minutes" }}{if host.why == "" { "" } else { f", because {host.why}" }}"
}

## Machines as text, one on each line.
export pure render(hosts: List[Host], now: Int) -> Str {
  if hosts.is_empty() { "no machine is leased" } else { [described(host, now) for host in hosts].join("\n") }
}

pure doors(ledger: cloud_budget.Ledger) -> Map[cloud_budget.Door] {
  var found: Map[cloud_budget.Door] = {}
  for {lease, worker} in compute_lease.open(ledger) {
    let door = worker.door
    if door != null { found[lease.name] = door }
  }
  found
}

## The keys by which ssh knows the machines.
export pure known_hosts(ledger: cloud_budget.Ledger) -> Str {
  [f"{name} {door.host_key}\n" for {key: name, value: door} in doors(ledger)].join("")
}

## What makes "ssh NAME" work, once ~/.ssh/config includes it. `place` holds the keys of the machines, and `identity` is this machine's own.
export pure ssh_config(ledger: cloud_budget.Ledger, place: Path, identity: Path) -> Str {
  [f"Host {name}\n  HostName {door.address}\n  User {USER}\n  IdentityFile {identity}\n  IdentitiesOnly yes\n  HostKeyAlias {name}\n  HostKeyAlgorithms ssh-ed25519\n  UserKnownHostsFile {place}/known_hosts\n  StrictHostKeyChecking yes\n" for {key: name, value: door} in doors(ledger)].join("")
}
