##! Azure as a provider of machines. See docs/azure.md.

use azure_api
use azure_leftovers
use azure_login
use azure_machines
use azure_offers
use compute

proc here() -> Result[azure_api.Place, Error] {
  let world = azure_api.real()
  Ok(azure_api.Place(world:, access: azure_login.access(world)?))
}

proc offers(want: compute.Want) -> Result[List[compute.Offer], Error] {
  azure_offers.offers(here()?, want)
}

# What Azure can tell is only for accounts with a Microsoft Customer Agreement, late, and not a right that a role in the subscription can give:
# https://learn.microsoft.com/en-us/rest/api/consumption/credits/get
proc credits() -> Result[compute.Credit, Error] {
  Err(azure_api.AzureError.Invalid("Azure does not tell how much credit this kind of account has left. Look at it in the portal and record it: boxes credits record"))
}

proc launch(order: compute.Order) -> Result[compute.Machine, Error] {
  azure_machines.launch(here()?, order)
}

proc machines() -> Result[List[compute.Machine], Error] {
  azure_machines.machines(here()?)
}

proc prolong(machine: compute.Machine, ends: Int) {
  azure_machines.prolong(here()?, machine, ends)
}

proc end(machine: compute.Machine) {
  azure_machines.end(here()?, machine)
}

proc leftovers() -> Result[List[compute.Leftover], Error] {
  azure_leftovers.leftovers(here()?)
}

proc remove(leftover: compute.Leftover) {
  azure_leftovers.remove(here()?, leftover)
}

## The provider, with the sign-in that lib/azure_login.xsh finds.
export pure provider() -> compute.Provider {
  compute.Provider(name: azure_offers.NAME, offers:, credits:, launch:, machines:, prolong:, end:, leftovers:, remove:)
}
