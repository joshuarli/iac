##! What a provider of machines has to be able to do, so that one can be found, paid for, used and given back without knowing whose it is.
##!
##! lib/cloud.xsh changes declared resources of Google Cloud by reviewed plans. This is for machines that come and go: nobody declares them, a lease does.
##! Amounts are whole billionths of a dollar, sizes are MiB or GiB as named, and times are seconds since 1970.

## What a machine is wanted for. A list that is empty allows everything. `shared` also allows processors that others share.
## `most_hourly` is the most that all of it may cost in an hour, or zero for any price.
export type Want = {arch: Str, vcpus: Int, memory_mib: Int, disk_gib: Int, spot: Bool, shared: Bool, regions: List[Str], machines: List[Str], most_hourly: Int, ipv4: Bool}

## A machine that a provider sells. `cores` is null if the provider does not say how many physical cores the vCPUs are, and `processor` is empty if it
## does not say which processor. `machine_hourly` is its price now, and `most_hourly` the most that it can become; for a Spot instance that is what the
## request will allow. `other_hourly` is its disk and address. `read` is when the price was read.
## `rejected` says why it cannot be had, in words, and is empty if it can.
export type Offer = {
  provider: Str, region: Str, zone: Str, machine: Str, arch: Str, vcpus: Int, cores: Int?, processor: Str, shared: Bool, memory_mib: Int, local_disk_gib: Int,
  spot: Bool, machine_hourly: Int, most_hourly: Int, other_hourly: Int, read: Int, rejected: List[Str],
}

## How a machine is asked for. `lease` is its name everywhere, and asking twice with the same one makes one machine. The provider ends the
## machine at `until` by itself, whether or not this computer runs. `boot` is what the machine reads when it starts; it holds nothing that is
## still worth anything after that. `campaign` is who pays.
export type Order = {lease: Str, offer: Offer, image: Str, disk_gib: Int, ipv4: Bool, until: Int, campaign: Str, boot: Bytes}

## Where a machine is in its life.
export enum Stage: Str { Starting = "starting", Running = "running", Ending = "ending", Off = "off", Gone = "gone" }

## A machine that a provider has. `id` is what the provider calls it, and `until` when the provider will end it, or null if it will not.
export type Machine = {provider: Str, region: Str, id: Str, lease: Str, stage: Stage, why: Str, address: Str, until: Int?, offer: Str, spot: Bool, launched: Int}

## Something else that costs money, or keeps something from being removed. `lease` is empty if nothing says which one it was made for.
export type Leftover = {provider: Str, region: Str, kind: Str, id: Str, lease: Str, hourly: Int, since: Int}

## Credit, as the provider itself says it. `plan` is what kind of account it is.
export type Credit = {provider: Str, plan: Str, nanos: Int, expires: Int?, read: Int}

## Why a request got no machine. After `Full` or `Dear` another offer can be tried; after `Refused` the same thing would happen again. Any other error
## means that nobody knows whether there is a machine now, and only asking again with the same order, or `machines`, can tell.
export error LaunchError = Full(message: Str) | Dear(message: Str) | Refused(message: Str)

## Everything that could do for a wish, also what cannot be had, with the reason.
export type Offers = proc(want: Want) [env, fs, net, time, error] -> Result[List[Offer], Error]
## Ask how much credit is left.
export type Credits = proc() [env, fs, net, time, error] -> Result[Credit, Error]
## Get a machine, or an error of `LaunchError`.
export type Launch = proc(order: Order) [env, fs, net, time, error] -> Result[Machine, Error]
## Every machine of this fleet.
export type Machines = proc() [env, fs, net, time, error] -> Result[List[Machine], Error]
## Let the provider end a machine at another time.
export type Prolong = proc(machine: Machine, ends: Int) [env, fs, net, time, error] -> Result[Unit, Error]
## End a machine now.
export type End = proc(machine: Machine) [env, fs, net, time, error] -> Result[Unit, Error]
## Everything else of this fleet that costs money.
export type Leftovers = proc() [env, fs, net, time, error] -> Result[List[Leftover], Error]
## Remove one of those.
export type Remove = proc(leftover: Leftover) [env, fs, net, time, error] -> Result[Unit, Error]

## A provider. `machines` and `leftovers` list only what carries this fleet's tag, in every region that is used. `end` and `remove` may be repeated,
## and return once the provider has accepted them, not when the thing is gone. `prolong` is null if the provider cannot move the end of a machine that runs.
export type Provider = {name: Str, offers: Offers, credits: Credits, launch: Launch, machines: Machines, prolong: Prolong?, end: End, leftovers: Leftovers, remove: Remove}
