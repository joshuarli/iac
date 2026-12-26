##! What Azure charges, from its public list of prices, which needs no sign-in: https://learn.microsoft.com/en-us/rest/api/cost-management/retail-prices/azure-retail-prices
##! Amounts are billionths of a dollar, rounded up. If the list names several prices for the same thing, the highest counts.

use aws_prices
use aws_xml
use azure_api
use google_login

const LIST = "https://prices.azure.com/api/retail/prices"
const PAGES = 50
const NAMES_AT_ONCE = 15

# Disks are sold in sizes: https://learn.microsoft.com/en-us/azure/virtual-machines/disks-types#premium-ssd-size
type Size = {gib: Int, number: Int}
const SIZES = [
  Size(gib: 4, number: 1), Size(gib: 8, number: 2), Size(gib: 16, number: 3), Size(gib: 32, number: 4), Size(gib: 64, number: 6), Size(gib: 128, number: 10), Size(gib: 256, number: 15), Size(gib: 512, number: 20), Size(gib: 1024, number: 30), Size(gib: 2048, number: 40), Size(gib: 4096, number: 50),
  Size(gib: 8192, number: 60), Size(gib: 16384, number: 70), Size(gib: 32767, number: 80),
]
const SMALLEST_HDD = 32

## The kinds of disks that are used: what machines run on, and what an image is uploaded to.
export enum Disk: Str { Premium = "Premium_LRS", Standard = "Standard_LRS" }

proc listed(world: azure_api.World, region: Str, service: Str, more: Str) -> Result[List[Any], Error] {
  let filter = f"priceType eq 'Consumption' and armRegionName eq '{region}' and serviceName eq '{service}' and {more}"
  var url = f"{LIST}?{google_login.encoded({"$filter": filter})}"
  let what = f"reading Azure's prices in {region}"
  var found = []
  for _ in range(PAGES) {
    let reply = azure_api.call(world, azure_api.Ask(method: "GET", url:, headers: {}, body: b"", what:, again: true, secrets: []))?
    let page = azure_api.decoded(what, reply.body)?
    found += [item for item in aws_xml.list_at(page, "Items") if aws_xml.text_at(item, "currencyCode") == "USD" and aws_xml.text_at(item, "type") == "Consumption"]
    let next = aws_xml.text_at(page, "NextPageLink")
    return Ok(found) when next == ""
    break when next == url
    url = next
  }
  Err(azure_api.AzureError.Unsure(f"{what}: the list does not end"))
}

pure amount(item: Any) -> Int {
  aws_prices.nanos(json.encode(aws_xml.at(item, "retailPrice")) ?? "") ?? 0
}

pure highest(items: List[Any], meter: Str, unit: Str) -> Int? {
  var most = null
  for item in items {
    if aws_xml.text_at(item, "meterName") == meter and aws_xml.text_at(item, "unitOfMeasure") == unit and amount(item) > (most ?? 0) { most = amount(item) }
  }
  most
}

# Whether a price is one for Linux on a machine that is sold in this way.
pure is_for(item: Any, spot: Bool) -> Bool {
  let product = aws_xml.text_at(item, "productName")
  let meter = aws_xml.text_at(item, "meterName")
  let other = "Windows" in product or "Cloud Services" in product or "CloudServices" in product or meter.ends_with(" Low Priority")
  !other and aws_xml.text_at(item, "unitOfMeasure") == "1 Hour" and meter.ends_with(" Spot") == spot
}

## What these machines cost in an hour now, by their type. What the list does not name is missing.
export proc machines(world: azure_api.World, region: Str, names: List[Str], spot: Bool) -> Result[Map[Int], Error] {
  var found: Map[Int] = {}
  for some in (names |> batch(count: NAMES_AT_ONCE)) {
    for item in listed(world, region, "Virtual Machines", f"({[f"armSkuName eq '{name}'" for name in some].join(" or ")})")? {
      let name = aws_xml.text_at(item, "armSkuName")
      if is_for(item, spot) and amount(item) > (found.get(name) ?? 0) { found[name] = amount(item) }
    }
  }
  Ok(found)
}

## What a disk costs in an hour, or null if the list does not say. It is sold by the next larger size.
export proc disk(world: azure_api.World, region: Str, kind: Disk, gib: Int) -> Result[Int?, Error] {
  let least = if kind == .Standard and gib < SMALLEST_HDD { SMALLEST_HDD } else { gib }
  let fits = [size for size in SIZES if size.gib >= least]
  return Ok(null) when fits.is_empty()
  let {letter, product} = if kind == .Premium { {letter: "P", product: "Premium SSD Managed Disks"} } else { {letter: "S", product: "Standard HDD Managed Disks"} }
  let sku = f"{letter}{fits[0].number} LRS"
  let monthly = highest(listed(world, region, "Storage", f"productName eq '{product}' and skuName eq '{sku}'")?, f"{sku} Disk", "1/Month")
  Ok(if monthly == null { null } else { aws_prices.hourly(1, monthly) })
}

## What a GiB of a snapshot costs in a month, or null. A version of an image costs the same: https://learn.microsoft.com/en-us/azure/virtual-machines/azure-compute-gallery#billing
export proc snapshot(world: azure_api.World, region: Str) -> Result[Int?, Error] {
  Ok(highest(listed(world, region, "Storage", "productName eq 'Standard HDD Managed Disks' and contains(meterName, 'Snapshots')")?, "LRS Snapshots", "1 GB/Month"))
}

## What a public IPv4 address costs in an hour, or null. One of IPv6 costs nothing: https://azure.microsoft.com/en-us/pricing/details/ip-addresses/
export proc address(world: azure_api.World, region: Str) -> Result[Int?, Error] {
  Ok(highest(listed(world, region, "Virtual Network", "productName eq 'IP Addresses' and skuName eq 'Standard'")?, "Standard IPv4 Static Public IP", "1 Hour"))
}
