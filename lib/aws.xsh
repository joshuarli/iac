##! AWS as a provider of machines. See docs/aws.md.

use aws_api
use aws_keys
use aws_leftovers
use aws_machines
use aws_offers
use compute

## Every machine of this fleet, in the regions that are used.
export proc machines(world: aws_api.World, access: aws_api.Access) -> Result[List[compute.Machine], Error] {
  Ok(collect {
    for region in access.regions { yield @aws_machines.machines(aws_api.Place(world:, access:, region:))? }
  })
}

## Everything else of this fleet, in the regions that are used.
export proc leftovers(world: aws_api.World, access: aws_api.Access) -> Result[List[compute.Leftover], Error] {
  Ok(collect {
    for region in access.regions {
      let place = aws_api.Place(world:, access:, region:)
      yield @aws_leftovers.leftovers(place, aws_machines.machines(place)?)?
    }
  })
}

proc offers(want: compute.Want) [env, fs, net, time, error] -> Result[List[compute.Offer], Error] {
  let world = aws_api.real()
  aws_offers.offers(world, aws_keys.access(world)?, want)
}

proc credits() [env, fs, net, time, error] -> Result[compute.Credit, Error] {
  let world = aws_api.real()
  let access = aws_keys.access(world)?
  aws_offers.credit(aws_api.Place(world:, access:, region: access.regions[0]))
}

proc launch(order: compute.Order) [env, fs, net, time, error] -> Result[compute.Machine, Error] {
  let world = aws_api.real()
  aws_machines.launch(world, aws_keys.access(world)?, order)
}

proc fleet() [env, fs, net, time, error] -> Result[List[compute.Machine], Error] {
  let world = aws_api.real()
  machines(world, aws_keys.access(world)?)
}

proc prolong(machine: compute.Machine, ends: Int) [env, fs, net, time, error] {
  let world = aws_api.real()
  aws_machines.prolong(world, aws_keys.access(world)?, machine, ends)
}

proc end(machine: compute.Machine) [env, fs, net, time, error] {
  let world = aws_api.real()
  aws_machines.end(world, aws_keys.access(world)?, machine)
}

proc rest() [env, fs, net, time, error] -> Result[List[compute.Leftover], Error] {
  let world = aws_api.real()
  leftovers(world, aws_keys.access(world)?)
}

proc remove(leftover: compute.Leftover) [env, fs, net, time, error] {
  let world = aws_api.real()
  aws_leftovers.remove(aws_api.Place(world:, access: aws_keys.access(world)?, region: leftover.region), leftover)
}

## The provider, with the key that lib/aws_keys.xsh finds.
export pure provider() -> compute.Provider {
  compute.Provider(name: aws_offers.NAME, offers:, credits:, launch:, machines: fleet, prolong:, end:, leftovers: rest, remove:)
}
