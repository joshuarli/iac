##! The network of leased machines, one for each region, made when it is first needed. It costs nothing and stays.
##!
##! A machine must have a private IPv4 address, also if it only uses IPv6: https://learn.microsoft.com/en-us/azure/virtual-network/ip-services/ipv6-overview#limitations
##! It leads nowhere, because the subnet is private. The way out is a public IPv6 address of the machine's own.

use aws_xml
use azure_api
use azure_deploy

const NAME = "iac"
const SUBNET = "lease"
const WALL = "Microsoft.Network/networkSecurityGroups"
const NETWORK = "Microsoft.Network/virtualNetworks"
const IPV4 = "10.77.0.0/20"
const IPV6 = "fd69:6163:6c65::/64"

# No other rule comes before this one: 100 is the first number, and Azure takes each only once.
# https://learn.microsoft.com/en-us/azure/virtual-network/network-security-groups-overview#security-rules
pure deny() -> Map[Any] {
  {
    priority: 100, direction: "Inbound", access: "Deny", protocol: "*", sourceAddressPrefix: "*", sourcePortRange: "*", destinationAddressPrefix: "*", destinationPortRange: "*",
  }
}

pure group_of(region: Str) -> Str {
  f"iac-network-{region}"
}

# Whether nothing gets in.
pure closed(wall: Any) -> Bool {
  true in [
    false not in [aws_xml.at(rule, f"properties/{key}") == value for {key, value} in deny()]
    for rule in aws_xml.list_at(wall, "properties/securityRules")
  ]
}

pure subnet_of(network: Any) -> Any {
  for subnet in aws_xml.list_at(network, "properties/subnets") { return subnet when aws_xml.text_at(subnet, "name") == SUBNET }
  null
}

proc make(place: azure_api.Place, region: Str) {
  let group = group_of(region)
  let wall = azure_deploy.id(place.access, group, WALL, NAME)
  azure_api.put_group(place, group, region, {[azure_api.TAG]: "network"})
  let subnet: Map[Any] = {name: SUBNET, properties: {addressPrefixes: [IPV4, IPV6], defaultOutboundAccess: false, networkSecurityGroup: {id: wall}}}
  let resources = [
    azure_deploy.resource(WALL, NAME, region, "network", [], {properties: {securityRules: [{name: "nothing-gets-in", properties: deny()}]}}),
    azure_deploy.resource(NETWORK, NAME, region, "network", [wall], {properties: {addressSpace: {addressPrefixes: [IPV4, IPV6]}, subnets: [subnet]}}),
  ]
  azure_deploy.ask(place, group, "network", resources, {})
  azure_deploy.ready(place, group, "network")
}

## The ID of the subnet for machines in a region. It is made if it is missing, and refused if something could get in.
export proc ready(place: azure_api.Place, region: Str) -> Result[Str, Error] {
  let group = group_of(region)
  let id = azure_deploy.id(place.access, group, NETWORK, NAME)
  let what = f"looking for the network in {region}"
  let there = subnet_of(azure_api.look(place, what, id)?)
  if there == null { make(place, region) } else {
    let wall = azure_deploy.id(place.access, group, WALL, NAME)
    let guarded = aws_xml.text_at(there, "properties/networkSecurityGroup/id").lower() == wall.lower()
    return Err(azure_api.AzureError.Invalid(f"something could get into the network in {region}: the security group {group}/{NAME} is not as it was made")) unless guarded and closed(azure_api.look(place, what, wall)?)
  }
  Ok(f"{id}/subnets/{SUBNET}")
}
