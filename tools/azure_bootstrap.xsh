##! Make the application, the role and the secret at Azure that docs/azure.md needs. The owner runs this once, and again when
##! inventory/cloud/azure-role.json changes or the secret comes to its end.

use lib.azure_api
use lib.azure_bootstrap
use lib.azure_login

const USAGE = """usage: azure_bootstrap.xsh plan|apply REGION[,REGION...]

  plan   show what is missing for the service principal iac-compute; changes nothing
  apply  do that, keep its secret in ~/.local/state/iac/azure/compute.json, and see that it can sign in

REGIONs are those in which machines may be started, such as eastus2; images are kept in all of them.
The owner's access comes from IAC_AZURE_TOKEN and IAC_GRAPH_TOKEN, which are tokens for the Resource Manager and for Microsoft Graph,
with AZURE_TENANT_ID and AZURE_SUBSCRIPTION_ID, and is not kept. No secret is printed.
Both can be repeated. Nothing is deleted. A new secret is made in the last 30 days of the old one.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/azure_bootstrap.xsh -- plan eastus2"""

proc given(name: Str) -> Result[Str, Error] {
  let value = env.get_or(name, "")?
  return Err(azure_api.AzureError.Invalid(f"{name} is not set")) when value == ""
  Ok(value)
}

proc prepared(regions: List[Str]) -> Result[azure_bootstrap.Setup, Error] {
  let tenant = given("AZURE_TENANT_ID")?
  let subscription = given("AZURE_SUBSCRIPTION_ID")?
  return Err(azure_api.AzureError.Invalid("AZURE_TENANT_ID or AZURE_SUBSCRIPTION_ID is not an ID")) unless azure_login.is_id(tenant) and azure_login.is_id(subscription)
  return Err(azure_api.AzureError.Invalid(f"not names of regions: {regions.join(", ")}")) when false in [azure_api.is_region(name) for name in regions]
  let access = azure_api.Access(token: given("IAC_AZURE_TOKEN")?, subscription:, regions:)
  let role = json.decode(p"inventory/cloud/azure-role.json".read_text()?)?.require(azure_bootstrap.Role)?
  Ok(azure_bootstrap.Setup(place: azure_api.Place(world: azure_api.real(), access:), graph: given("IAC_GRAPH_TOKEN")?, tenant:, role:))
}

proc perform(applying: Bool, regions: List[Str]) {
  let setup = prepared(regions)?
  let seen = azure_bootstrap.seen(setup)?
  for line in azure_bootstrap.lines(setup, seen)? { print $line }
  if applying {
    azure_bootstrap.apply(setup, seen)
    print "done: the service principal can sign in"
  }
}

if args.len() != 2 or args[0] not in ["plan", "apply"] {
  eprint $USAGE
  exit 2
}
if let Err(failure) = perform(args[0] == "apply", args[1].split(",")) {
  eprint f"azure-bootstrap: {failure.message}"
  exit 1
}
