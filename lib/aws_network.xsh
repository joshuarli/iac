##! The network that instances start in: one in each region, made when it is first needed and then found again by its tag. It has IPv6, a way out, and no
##! rule that lets anything in. It costs nothing, so it stays.

use aws_api
use aws_keys
use aws_xml

## The tag that is on everything of this fleet. The permissions allow changes only where it is.
export const TAG = "iac-compute"
const NETWORK = "network"
const RANGE = "10.77.0.0/16"
const ANY = "::/0"
const ANY_IPV4 = "0.0.0.0/0"
const LETTERS = "abcdefghijklmnop"
const HEX = "0123456789abcdef"
const BLOCK = rx"^([0-9a-f]{1,4}:){2,3}[0-9a-f]{1,4}::/56$"
const LOOKS = 40

## Where an instance starts, and which rules it has.
export type Network = {subnet: Str, group: Str}

# Something that the network needs: how it is found, what its ID is called, how it is made, and where the answer to that has the ID.
type Part = {kind: Str, find: Str, set: Str, id: Str, field: Str, make: Str, made: Str}

const VPC = Part(kind: "vpc", find: "DescribeVpcs", set: "vpcSet", id: "vpcId", field: "VpcId", make: "CreateVpc", made: "vpc/vpcId")
const GATEWAY = Part(
  kind: "internet-gateway", find: "DescribeInternetGateways", set: "internetGatewaySet", id: "internetGatewayId", field: "InternetGatewayId", make: "CreateInternetGateway",
  made: "internetGateway/internetGatewayId",
)
const ROUTES = Part(
  kind: "route-table", find: "DescribeRouteTables", set: "routeTableSet", id: "routeTableId", field: "RouteTableId", make: "CreateRouteTable", made: "routeTable/routeTableId",
)
const GROUP = Part(
  kind: "security-group", find: "DescribeSecurityGroups", set: "securityGroupInfo", id: "groupId", field: "GroupId", make: "CreateSecurityGroup", made: "groupId",
)
const SUBNET = Part(kind: "subnet", find: "DescribeSubnets", set: "subnetSet", id: "subnetId", field: "SubnetId", make: "CreateSubnet", made: "subnet/subnetId")

## Tags for a new resource of one kind. `purpose` is what it is for.
export pure tagged(kind: Str, purpose: Str, more: Map[Str] = {}) -> Map[Any] {
  {ResourceType: kind, Tag: [{Key: key, Value: value} for {key, value} in more.set(TAG, purpose)]}
}

# The ID of the one that is there, or an empty text. Of several, which two computers can make at the same time, everyone takes the same.
proc there(place: aws_api.Place, part: Part, where: Map[Str]) -> Result[Str, Error] {
  let filters = [{Name: name, Value: [value]} for {key: name, value} in where.set(f"tag:{TAG}", NETWORK)]
  let found = [aws_xml.text_at(item, part.id) for item in aws_api.pages(place, part.find, {Filter: filters}, part.set)?] |> sort
  Ok(if found.is_empty() { "" } else { found[0] })
}

# Find a part, or make it. Making is not repeated, because that could make two: if no answer comes, it is looked for.
proc had(place: aws_api.Place, part: Part, where: Map[Str], fields: Map[Any]) -> Result[Str, Error] {
  let found = there(place, part, where)?
  return Ok(found) when found != ""
  match aws_api.ec2(place, part.make, fields.set("TagSpecification", [tagged(part.kind, NETWORK)]), again: false) {
    Ok(answer) => Ok(aws_xml.text_at(answer, part.made))
    Err(aws_api.AwsError.Unsure {message}) => {
      for ms in [1000, 2000, 4000, 8000] {
        place.world.pause(ms)
        let late = there(place, part, where)?
        return Ok(late) when late != ""
      }
      Err(aws_api.AwsError.Unsure(message))
    }
    Err(failure) => Err(failure)
  }
}

# A part as it is now.
proc shown(place: aws_api.Place, part: Part, id: Str) -> Result[Any, Error] {
  let found = aws_xml.list_at(aws_api.soon(place, part.find, {[part.field]: [id]})?, part.set)
  if found.is_empty() { Err(aws_api.AwsError.Unsure(f"{part.kind} {id} in {place.region} is not there")) } else { Ok(found[0]) }
}

# Change something that may be so already.
proc changed(place: aws_api.Place, action: Str, fields: Map[Any], already: Str) -> Result[Unit, Error] {
  match aws_api.soon(place, action, fields) {
    Ok(_) => Ok()
    Err(failure) => if aws_api.code_of(failure) == already { Ok() } else { Err(failure) }
  }
}

# The IPv6 addresses of a network, which come a little after it.
proc block(place: aws_api.Place, vpc: Str) -> Result[Str, Error] {
  for _ in range(LOOKS) {
    let now = shown(place, VPC, vpc)?
    if aws_xml.text_at(now, "state") == "available" {
      for part in aws_xml.list_at(now, "ipv6CidrBlockAssociationSet") {
        return Ok(aws_xml.text_at(part, "ipv6CidrBlock")) when aws_xml.text_at(part, "ipv6CidrBlockState/state") == "associated"
      }
    }
    place.world.pause(1000)
  }
  Err(aws_api.AwsError.Unsure(f"the network {vpc} in {place.region} has got no IPv6 addresses yet"))
}

## The addresses of the subnet in a zone such as `us-east-2b`: a /64 and a /20 from the network's, chosen by the zone's letter.
export pure parts(zone: Str, block: Str) -> Result[List[Str], aws_api.AwsError] {
  let index = LETTERS.split(zone.byte_slice(zone.byte_len() - 1))[0].byte_len()
  fail .Invalid(f"no addresses for the zone {zone} in {block}") unless BLOCK.matches(block) and index < LETTERS.byte_len()
  let groups = [@block.split("::")[0].split(":"), "0"][0..4]
  # The last byte of the four groups is zero in a /56.
  let last = groups[3].byte_slice(0, length: groups[3].byte_len() - 1) + HEX.byte_slice(index, length: 1)
  Ok([f"{groups[0]}:{groups[1]}:{groups[2]}:{last}::/64", f"10.77.{index * 16}.0/20"])
}

proc routed(place: aws_api.Place, vpc: Str) -> Result[Str, Error] {
  let gateway = had(place, GATEWAY, {}, {})?
  if vpc not in [aws_xml.text_at(item, "vpcId") for item in aws_xml.list_at(shown(place, GATEWAY, gateway)?, "attachmentSet")] {
    changed(place, "AttachInternetGateway", {InternetGatewayId: gateway, VpcId: vpc}, "Resource.AlreadyAssociated")
  }
  let routes = had(place, ROUTES, {"vpc-id": vpc}, {VpcId: vpc})?
  let known = aws_xml.list_at(shown(place, ROUTES, routes)?, "routeSet")
  if ANY not in [aws_xml.text_at(route, "destinationIpv6CidrBlock") for route in known] {
    changed(place, "CreateRoute", {RouteTableId: routes, DestinationIpv6CidrBlock: ANY, GatewayId: gateway}, "RouteAlreadyExists")
  }
  if ANY_IPV4 not in [aws_xml.text_at(route, "destinationCidrBlock") for route in known] {
    changed(place, "CreateRoute", {RouteTableId: routes, DestinationCidrBlock: ANY_IPV4, GatewayId: gateway}, "RouteAlreadyExists")
  }
  Ok(routes)
}

# The rules: everything may go out, and nothing may come in. Whoever has let something in has to take that back before anything starts here.
proc ruled(place: aws_api.Place, vpc: Str) -> Result[Str, Error] {
  let group = had(place, GROUP, {"vpc-id": vpc}, {GroupName: TAG, GroupDescription: "Nothing comes in", VpcId: vpc})?
  let now = shown(place, GROUP, group)?
  return Err(aws_api.AwsError.Invalid(f"the security group {group} in {place.region} lets something in")) unless aws_xml.list_at(now, "ipPermissions").is_empty()
  let out = [aws_xml.text_at(area, "cidrIpv6") for rule in aws_xml.list_at(now, "ipPermissionsEgress") for area in aws_xml.list_at(rule, "ipv6Ranges")]
  if ANY not in out {
    changed(place, "AuthorizeSecurityGroupEgress", {GroupId: group, IpPermissions: [{IpProtocol: "-1", Ipv6Ranges: [{CidrIpv6: ANY}]}]}, "InvalidPermission.Duplicate")
  }
  Ok(group)
}

proc made(place: aws_api.Place, zone: Str) -> Result[Network, Error] {
  let vpc = had(place, VPC, {}, {CidrBlock: RANGE, AmazonProvidedIpv6CidrBlock: true})?
  let addresses = block(place, vpc)? |> parts(zone, _)?
  let routes = routed(place, vpc)?
  let group = ruled(place, vpc)?
  let where: Map[Str] = {"vpc-id": vpc, "availability-zone": zone}
  let subnet = had(place, SUBNET, where, {VpcId: vpc, AvailabilityZone: zone, Ipv6CidrBlock: addresses[0], CidrBlock: addresses[1]})?
  if subnet not in [aws_xml.text_at(item, "subnetId") for item in aws_xml.list_at(shown(place, ROUTES, routes)?, "associationSet")] {
    changed(place, "AssociateRouteTable", {RouteTableId: routes, SubnetId: subnet}, "Resource.AlreadyAssociated")
  }
  Ok(Network(subnet:, group:))
}

## The network for instances in a zone, as it has to be. What is missing is made, and only one process of this computer does that at a time.
export proc ready(place: aws_api.Place, zone: Str) -> Result[Network, Error] {
  let directory = aws_keys.place()?
  directory.mkdir()
  let held = fs.lock(directory / f"network-{place.region}.lock")?
  let found = made(place, zone)
  fs.unlock(held)
  found
}
