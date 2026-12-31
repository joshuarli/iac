##! Google Cloud as a provider of machines. See docs/google.md.

use cloud
use cloud_google
use compute
use google_machines

# The project, zone and subnetwork that inventory/cloud/boxes.toml declares for the control host. No rule lets anything into its network.
const PROJECT = "default-512823"
const ZONE = "us-west1-b"
const SUBNET = "boxes-subnet"

proc call(method: Str, url: Str, body: Map[Any]?) [env, fs, net, time, error] -> Result[cloud.Response, Error] {
  env ({[cloud_google.TOKEN]: cloud_google.access_token(PROJECT)?}) { cloud_google.call(method, url, body)? }
}

proc pause(ms: Int) [env, fs, time, error] {
  time.sleep(time.millis(ms))
}

pure here() -> google_machines.Place {
  google_machines.Place(project: PROJECT, zone: ZONE, subnet: SUBNET, call:, pause:)
}

proc offers(want: compute.Want) -> Result[List[compute.Offer], Error] {
  google_machines.offers(here(), want)
}

proc credits() -> Result[compute.Credit, Error] {
  Err(cloud.CloudError.Invalid("Google does not tell how much credit is left. Look at it in the console and record it: boxes credits record"))
}

proc launch(order: compute.Order) -> Result[compute.Machine, Error] {
  google_machines.launch(here(), order, time.now() / 1000)
}

proc machines() -> Result[List[compute.Machine], Error] {
  google_machines.machines(here())
}

proc end(machine: compute.Machine) {
  google_machines.end(here(), machine)
}

proc leftovers() -> Result[List[compute.Leftover], Error] {
  google_machines.leftovers(here())
}

proc remove(leftover: compute.Leftover) {
  google_machines.remove(here(), leftover)
}

## The provider, with the sign-in that lib/google_login.xsh finds. Google takes a new end only for an instance that is stopped, so none is prolonged:
## https://docs.cloud.google.com/compute/docs/instances/limit-vm-runtime
export pure provider() -> compute.Provider {
  compute.Provider(name: google_machines.NAME, offers:, credits:, launch:, machines:, prolong: null, end:, leftovers:, remove:)
}
