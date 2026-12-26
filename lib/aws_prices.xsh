##! What AWS charges, from its price list and from the history of Spot prices. Amounts are billionths of a dollar, rounded up.

use aws_api
use aws_xml

const AMOUNT = rx"^[0-9]{1,6}([.][0-9]{1,20})?$"
const BEYOND = rx"[1-9]"
# AWS charges for disks by the part of a month of 730 hours: https://aws.amazon.com/ebs/pricing/
const MONTH = 730
const PAGES = 50
const TYPES_AT_ONCE = 100

# A price with what it is for.
type Price = {attributes: Any, nanos: Int}

## An amount such as `0.8621600000`, or null if it is none.
export pure nanos(text: Str) -> Int? {
  guard AMOUNT.matches(text) else { return null }
  let parts = [@text.split("."), ""]
  let fraction = parts[1] + "000000000"
  let more = if BEYOND.matches(fraction.byte_slice(9)) { 1 } else { 0 }
  (parts[0].parse_int() ?? 0) * 1000000000 + (fraction.byte_slice(0, length: 9).parse_int() ?? 0) + more
}

## What so many GiB cost in an hour at a price for a month.
export pure hourly(gib: Int, monthly: Int) -> Int {
  (gib * monthly + MONTH - 1) / MONTH
}

# One product of the price list, which holds each as a text of JSON. If it has several prices, for more or less of it, the highest counts.
pure price_in(product: Any) -> Price? {
  let listed: Any = if let text is Str = product { json.decode(text) ?? null } else { null }
  var most = null
  if let terms is Map[Any] = aws_xml.at(listed, "terms/OnDemand") {
    for term in terms.values() {
      if let dimensions is Map[Any] = aws_xml.at(term, "priceDimensions") {
        for dimension in dimensions.values() {
          let amount = nanos(aws_xml.text_at(dimension, "pricePerUnit/USD"))
          if amount != null and amount > (most ?? 0) { most = amount }
        }
      }
    }
  }
  if most == null { null } else { Price(attributes: aws_xml.at(listed, "product/attributes"), nanos: most) }
}

# https://docs.aws.amazon.com/aws-cost-management/latest/APIReference/API_pricing_GetProducts.html
proc products(place: aws_api.Place, service: Str, fields: Map[Str]) -> Result[List[Price], Error] {
  let filters = [{Type: "TERM_MATCH", Field: field, Value: value} for {key: field, value} in fields.set("regionCode", place.region)]
  var asked: Map[Any] = {ServiceCode: service, FormatVersion: "aws_v1", MaxResults: 100, Filters: filters}
  var found: List[Price] = []
  for _ in range(PAGES) {
    let page = aws_api.read(place, .Pricing, "GetProducts", asked)?
    for product in aws_xml.list_at(page, "PriceList") {
      let price = price_in(product)
      if price != null { found += [price] }
    }
    let next = aws_xml.text_at(page, "NextToken")
    return Ok(found) when next == ""
    asked = asked.set("NextToken", next)
  }
  Err(aws_api.AwsError.Unsure("pricing GetProducts: the list does not end"))
}

# The highest price of those whose attribute ends in one of these ways, or null. AWS lists variants side by side, such as disks in one zone and in several.
pure highest(prices: List[Price], attribute: Str, endings: List[Str]) -> Int? {
  var most = null
  for price in prices {
    let value = aws_xml.text_at(price.attributes, attribute)
    if true in [value.ends_with(ending) for ending in endings] and price.nanos > (most ?? 0) { most = price.nanos }
  }
  most
}

## What instances with so many vCPUs cost in an hour on demand, by their type.
export proc on_demand(place: aws_api.Place, vcpus: Int) -> Result[Map[Int], Error] {
  let fields: Map[Str] = {
    vcpu: f"{vcpus}", operatingSystem: "Linux", tenancy: "Shared", capacitystatus: "Used", preInstalledSw: "NA", operation: "RunInstances", marketoption: "OnDemand",
  }
  var found: Map[Int] = {}
  for price in products(place, "AmazonEC2", fields)? {
    let name = aws_xml.text_at(price.attributes, "instanceType")
    if price.nanos > (found.get(name) ?? 0) { found[name] = price.nanos }
  }
  Ok(found)
}

## What a GiB of a gp3 disk costs in a month, or null if the price list does not say.
export proc disk(place: aws_api.Place) -> Result[Int?, Error] {
  let found = products(place, "AmazonEC2", {productFamily: "Storage", volumeApiName: "gp3"})?
  Ok(highest([price for price in found if aws_xml.text_at(price.attributes, "ebsAzConfiguration") in ["", "single-az"]], "volumeApiName", ["gp3"]))
}

## What a GiB of a snapshot costs in a month, or null.
export proc snapshot(place: aws_api.Place) -> Result[Int?, Error] {
  Ok(highest(products(place, "AmazonEC2", {productFamily: "Storage Snapshot"})?, "usagetype", ["EBS:SnapshotUsage"]))
}

## What a public IPv4 address costs in an hour, whether or not it is used, or null.
export proc address(place: aws_api.Place) -> Result[Int?, Error] {
  Ok(highest(products(place, "AmazonVPC", {group: "VPCPublicIPv4Address"})?, "usagetype", ["PublicIPv4:InUseAddress", "PublicIPv4:IdleAddress"]))
}

## What Spot instances of these types cost now, by type and zone with a blank between them.
export proc spot(place: aws_api.Place, types: List[Str]) -> Result[Map[Int], Error] {
  let now = time.format_ms(place.world.now()?, "%Y-%m-%dT%H:%M:%SZ", utc: true)?
  var found: Map[Int] = {}
  var newest: Map[Str] = {}
  for some in (types |> batch(count: TYPES_AT_ONCE)) {
    # From now on: that gives the price that holds, and those that are already announced.
    let asked: Map[Any] = {InstanceType: some, ProductDescription: ["Linux/UNIX"], StartTime: now, MaxResults: 1000}
    for item in aws_api.pages(place, "DescribeSpotPriceHistory", asked, "spotPriceHistorySet")? {
      let key = f"{aws_xml.text_at(item, "instanceType")} {aws_xml.text_at(item, "availabilityZone")}"
      let since = aws_xml.text_at(item, "timestamp")
      let price = nanos(aws_xml.text_at(item, "spotPrice"))
      if price != null and since >= (newest.get(key) ?? "") {
        found[key] = price
        newest[key] = since
      }
    }
  }
  Ok(found)
}
