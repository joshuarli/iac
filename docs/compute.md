# Leasing machines

`boxes` can lease a machine from a cloud for some hours, let it join the tailnet, and end it. It does that on Threadripper, from a checkout of this repository. Somebody has to say how long the machine is needed and what it may cost at most, and both are kept without anybody watching.

## Lease one

Look first at what would be tried, and at why the rest would not. This costs nothing:

```sh
boxes offers --spot --arch amd64 --cpus 16-32 --ttl 4h --max-cost 5USD
```

A Spot worker with 16 to 32 vCPUs:

```sh
boxes acquire --spot --arch amd64 --cpus 16-32 --ram 32GiB --ttl 4h --max-cost 5USD --campaign manganese
```

One with 64 or more:

```sh
boxes acquire --spot --arch amd64 --cpus 64-192 --ram 128GiB --disk 200GiB --ttl 4h --max-cost 20USD --campaign manganese
```

An ARM64 worker:

```sh
boxes acquire --spot --arch arm64 --cpus 16-32 --ram 32GiB --ttl 4h --max-cost 5USD --campaign manganese
```

One that the provider does not take back, with a ceiling of five dollars for an hour. An account that may not use Spot instances yet needs this:

```sh
boxes acquire --on-demand --arch amd64 --cpus 16 --ram 32GiB --ttl 60m --max-cost 5USD --campaign first-test
```

`acquire` prints the machine's name, such as `w-7f3k2m`, once it can be used. Then:

```sh
ssh w-7f3k2m
boxes hosts
boxes renew w-7f3k2m --ttl 4h --max-cost 10USD
boxes release w-7f3k2m --drain 30m
boxes costs
```

`boxes COMMAND -h` explains every option. The exit status is 0 for success, 1 for failure, 2 for wrong words, and 75 if the budget has no room or nothing that is offered will do; the same command can work later then. An answer that was lost is a failure: `boxes gc` finds out whether there is a machine.

- **Spot and on-demand are never exchanged.** One of them has to be named. Neither is a shared machine taken without `--shared`.
- **The order** is: dedicated before shared, then the price of a physical core, then the name. vCPUs are not compared, because on some machines two of them are one core. If one is full or too dear, the next is asked for.
- **`--cpus 32`** allows 32 up to 63, so that nobody gets 192 by accident. A range such as `16-32` says it exactly.
- **`--max-cost`** is for the whole lease at the highest price that the request allows, with the disk and a quarter of an hour in which the machine is still ending. `--ttl` is at most seven days.
- **`--ipv4 REASON`** gives the machine an IPv4 address of its own, which costs money. Without it, IPv4 goes through Threadripper.

## Set up

1. The provider: [AWS](aws.md) needs a key on Threadripper and an image, and [Azure](azure.md) also needs its credit recorded. The image's name goes into `inventory/cloud/compute.toml`.
2. The tailnet: an OAuth client with only the scope `auth_keys` and only `tag:cloud-worker`. Make it in Tailscale's admin console, under Settings, Trust credentials. Its secret goes into the vault: `vault set TS_WORKER_CLIENT_SECRET`. Threadripper has to be a [signer of the tailnet](https://tailscale.com/docs/features/tailnet-lock). Without the client, `acquire` stops before it reserves anything.
3. ssh: `~/.ssh/config` needs this line before any `Host`: `Include ~/.local/state/iac/compute/ssh_config`
4. cron: `*/5 * * * * $HOME/repos/iac/bin/boxes gc >/dev/null`. What went wrong goes to the error output. Do not skip this: the provider ends a machine on time by itself, but only `gc` removes what is left of it and gives its money back to the budget.

## The budget

`inventory/cloud/budget.toml` says how much a month may cost and how much of that may be planned: for each provider, and for all together. The ledger is the one of the [cloud engine](cloud-engine.md#the-budget), `~/.local/state/iac/cloud/budget/ledger.json`, and works the same way: a lease is written down before the request is sent, and counts at its highest price until the provider says that the machine is gone. `acquire` and `renew` refuse if one of these is not so:

- The month stays within what may be planned, at the provider and at all together.
- The credit, less `reserve` percent, covers everything that is leased until it ends. `out_of_pocket` can be added to it, and is 0.
- The provider has said within a day what plan the account has, and it is `free` or `paid`. On the free plan nothing is ever paid on top, and only credit that the provider itself confirms counts, because AWS closes the account when it is used up.
- The price was read within a day.

`acquire` and `renew` ask for the credit and the plan each time, and `gc` keeps them fresh. Where `budget.toml` says `by_hand`, as for Azure, no API tells the credit, and a person records what the provider's console says is left:

```sh
boxes credits record --provider azure --amount 200USD --expires 2027-01-25 --who NAME --source "where it was seen"
```

Without such a record nothing can be leased, nor can anything last beyond the day on which the credit expires. The amount is one total until then: what was used in December is missing in January. It counts from the moment of the record, so a later record has to say what is left by then, not the first amount. `boxes credits` and `boxes offers` say who recorded it and when.

`boxes costs` shows what the month costs before credits, for an hour now, and by its end, for each machine and campaign, with the credit and what the provider has reported. These numbers come from the ledger. They leave out traffic and taxes. No report is read from AWS, so `reported` says nothing there.

### Ledger first use and recovery

The ledger is shared by Boxes and the Google cloud engine. A missing or unreadable ledger blocks spending and credit updates; a fresh credit does not establish what is already committed. On first use only, after checking every provider account and the Google engine state for existing or in-flight chargeable resources and current-period charges, create an empty ledger:

```sh
bootstrap/pinned xsh tools/cloud.xsh -- budget initialize --confirmed-no-prior-commitments
```

Keep encrypted copies of the ledger separately from the cloud engine's state copies. Generate a key with `tools/cloud_backup.xsh key KEY_FILE` as described in [cloud engine backups](cloud-engine.md#keeping-a-copy-of-the-state), and keep the private key elsewhere. Save a new snapshot after ledger changes, before it can be lost:

```sh
bootstrap/pinned xsh tools/cloud.xsh -- budget backup /path/to/ledger.age PUBLIC_KEY
```

The snapshot command refuses an existing destination; copies are not automatic. If the ledger is lost or corrupt, do not initialize an empty one. Stop spending commands, preserve the damaged file outside the ledger directory, and open a trusted copy to a new private file:

```sh
bootstrap/pinned xsh tools/cloud.xsh -- budget open /path/to/ledger.age KEY_FILE /path/to/reconciled-ledger.json
```

Compare it against every provider's machines, disks, other chargeable resources, pending requests and billing for each affected month, and the Google engine's state. Include every commitment since the copy, including requests whose outcome is unknown, before restoring it. If a complete account cannot be established, keep spending blocked. Once reconciled, with no `ledger.json` in the directory, restore the reviewed JSON with:

```sh
bootstrap/pinned xsh tools/cloud.xsh -- budget restore /path/to/reconciled-ledger.json --confirmed-reconciled
```

The confirmation is the operator's assertion; the command validates the file but cannot verify provider history or detect a plausible, incomplete copy. Restore refuses to overwrite an existing file. Then use `boxes gc` and `cloud.xsh costs reconcile` to check provider state, and refresh credit before spending. If a ledger is unavailable, `boxes release LEASE` without `--drain` still requests the end of matching tagged machines and removes matching leftovers once no machine is listed. It first lists every provider and refuses to act if a list fails or the name matches multiple providers or machines. Repeat it and inspect provider records: it cannot prove absence while an unknown request may still arrive, and it does not reopen spending. The cloud engine's `remove` still removes its archive.

## How a lease goes on

| State | What it means |
| --- | --- |
| `reserved` | The money is held. Nothing has been asked for. |
| `asked` | A request may be on its way, or a machine may exist that nobody has told of. |
| `running` | The provider has a machine. It has not joined the tailnet yet, and ends if it has not after 15 minutes. |
| `joined` | It can be used. |
| `draining` | It gets no new work, and ends when it has none, or when its time for that is over. |
| `ending` | It is to end. It counts until the provider says that it is gone. |

Each state is written down before the request that follows from it. So a command can be killed at any point, and `gc` goes on from there. What a provider does not show counts as gone only if nothing was asked for in the last 20 minutes, or if the provider says itself that it is gone. A machine whose name has no open lease is ended. If an answer was lost and the next one is "full", nothing else is asked for, because the first request can still arrive. `tests/models/test-compute-lease-model.xsh` goes through every order of these events: one command that is killed anywhere, with its machine released and a sweep at any time; two sweeps at once; and two commands at once in a budget that has room for one machine. It assumes that a request arrives, and a new machine is shown, within 20 minutes, and that the same order twice makes one machine.

A machine without work is only reported. It ends by itself if the lease was made with `--idle 30m`.

## How a machine gets into the tailnet

Each machine is given one key. It works once, for ten minutes, makes an ephemeral node with `tag:cloud-worker`, and is signed for Tailnet Lock on Threadripper. The client that makes these keys never leaves Threadripper. Tailscale removes the node by itself 30 to 60 minutes after the machine is gone. The client could do it sooner only with a scope that also lets it remove every other device, so it does not have that.

The first ssh connection goes through Threadripper's tailscaled to the one node that has the machine's random name and the tag, and that is not older than the lease. The host key that is shown there is kept, and no other one is accepted afterwards.

## What other programs read

`gc` and every command that changes a lease write these files in `~/.local/state/iac/compute/`. Each is replaced as a whole.

- `hosts.json`: the machines that take new work, which are those in the state `joined`. `boxes hosts --json` prints the same form with the machines in every state.
- `ssh_config` and `known_hosts`: what makes `ssh w-7f3k2m` work, for every machine that has joined and is not known to be gone.

```json
{
  "schema": 1,
  "hosts": [
    {
      "name": "w-7f3k2m", "state": "joined", "provider": "aws", "region": "us-east-2", "zone": "us-east-2a",
      "machine": "c8a.4xlarge", "arch": "x86_64", "vcpus": 16, "cores": 16, "memory_mib": 32768, "local_disk_gib": 0,
      "spot": true, "shared": false, "campaign": "manganese", "address": "100.64.0.9", "user": "josh",
      "hourly": 420000000, "since": 1767211200, "ends": 1767225600, "why": ""
    }
  ]
}
```

`arch` is `x86_64` or `aarch64`. `cores` is null if the provider does not say how many there are. `hourly` is in billionths of a dollar, and times are in seconds since 1970. `ends` can move later with `renew`; a machine can also go before it. `why` says why a machine is ending.

A machine is told when it starts, in JSON: `{"schema": 1, "lease": "w-7f3k2m", "ends": 1767225600, "campaign": "manganese", "tailnet_key": "...", "exit_node": "threadripper", "ssh_keys": ["ssh-ed25519 ..."]}`. `exit_node` is null if it has an IPv4 address. Later it is asked over ssh, with `worker idle` and `worker renew SECONDS`.

## Code

- `lib/compute.xsh`: what a provider has to be able to do. `lib/compute_offers.xsh`: the order of offers. `lib/compute_lease.xsh`: every decision about a lease, without effects. `lib/compute_life.xsh`: carries them out. `lib/compute_costs.xsh`, `lib/compute_hosts.xsh` and `lib/tailnet_key.xsh`: what their names say.
- `lib/compute_command.xsh`: the commands. `boxes/lib/options.xsh` declares them, and `tools/compute.xsh` runs them with the real providers.
- `tests/support/fake_provider.xsh`: a pretended provider that loses answers, is slow, full or out of reach, and takes machines back.
