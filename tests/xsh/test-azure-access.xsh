use azure
use azure_api
use azure_image
use azure_leftovers
use azure_login
use azure_machines
use azure_offers
use compute
use tests.support.fake_azure

const WANT = compute.Want(arch: "x86_64", vcpus: 16, memory_mib: 16384, disk_gib: 40, spot: true, shared: false, regions: [], machines: ["Standard_D16ads_v7"], most_hourly: 0, ipv4: false)
const KEPT = azure_login.Kept(tenant: fake_azure.TENANT, subscription: fake_azure.SUBSCRIPTION, client: fake_azure.CLIENT, secret: fake_azure.SECRET, until: 0, regions: ["eastus2"])

type Role = {name: Str, description: Str, actions: List[Str]}

proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_azure.begin(dir)
  Ok(dir)
}

proc role() -> Result[List[Str], Error] {
  Ok(json.decode(p"inventory/cloud/azure-role.json".read_text()?)?.require(Role)?.actions)
}

# Everything that the provider can do, once.
proc story(dir: Path) {
  let place = fake_azure.place()
  (dir / "disk").write("a disk")
  let image = azure_image.upload(place, dir / "disk", "x86_64")?
  let offer = azure_offers.offers(place, WANT)?[0]
  # The second finds the network that the first has made.
  for lease in ["w-1", "w-2"] {
    let ends = place.world.now()? / 1000 + 7200
    let machine = azure_machines.launch(place, compute.Order(lease:, offer:, image:, disk_gib: 40, ipv4: true, until: ends, campaign: "c", boot: b"{}"))?
    azure_machines.prolong(place, machine, ends + 600)
    assert azure_machines.machines(place)?.len() == 1
    azure_machines.end(place, machine)
    place.world.pause(60000)
  }
  assert azure_leftovers.leftovers(place)?.len() == 1
  for kind in ["disk", "snapshot"] {
    azure_leftovers.remove(place, compute.Leftover(provider: "azure", region: "eastus2", kind:, id: "x-1", lease: "", hourly: 0, since: 0))
  }
  azure_leftovers.remove(place, compute.Leftover(provider: "azure", region: "eastus2", kind: "image", id: image, lease: "", hourly: 0, since: 0))
}

test the_role_may_do_what_the_provider_asks_for_and_nothing_else { |ctx|
  let dir = begun(ctx)?
  let allowed = role()?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    story(dir)
    let known = fake_azure.memory()?
    assert known.wrong == []
    assert [action for action in allowed if action not in known.used] == []
    assert [action for action in known.used if action not in allowed] == []
  }
  for action in allowed {
    assert "*" not in action
    # It can give nobody any right, and read no secret of a machine.
    for never in ["Microsoft.Authorization/", "Microsoft.ManagedIdentity/", "runCommand", "retrieveBootDiagnosticsData", "extensions"] { assert never not in action }
  }
}

test what_the_role_does_not_allow_is_refused_and_named { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let known = fake_azure.memory()?
    fake_azure.know({...known, role: [action for action in known.role if action != "Microsoft.Compute/skus/read"]})
    if let Err(failure) = azure_offers.offers(fake_azure.place(), WANT) { assert "Microsoft.Compute/skus/read" in failure.message } else { fail "it was allowed" }
  }
}

test a_token_is_used_again_until_shortly_before_it_ends { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir, AZURE_CLIENT_SECRET: ""}) {
    let world = fake_azure.world()
    azure_login.keep(KEPT)
    let first = azure_login.access(world)?
    assert first.token == fake_azure.TOKEN and first.subscription == fake_azure.SUBSCRIPTION and first.regions == ["eastus2"]
    let _ = azure_login.access(world)?
    fake_azure.pause(2390000)
    let _ = azure_login.access(world)?
    assert fake_azure.memory()?.asked == ["sign in"]
    fake_azure.pause(20000)
    let _ = azure_login.access(world)?
    assert fake_azure.memory()?.asked == ["sign in", "sign in"] and fake_azure.memory()?.wrong == []
    for name in ["compute.json", "token.json"] { assert fs.stat(dir / ".local/state/iac/azure" / name)?.mode % 512 == 0o600 }
  }
}

test the_environment_comes_before_the_file { |ctx|
  let dir = begun(ctx)?
  env ({
    IAC_FAKE_AZURE: dir, HOME: dir, AZURE_TENANT_ID: KEPT.tenant, AZURE_SUBSCRIPTION_ID: KEPT.subscription, AZURE_CLIENT_ID: KEPT.client, AZURE_CLIENT_SECRET: KEPT.secret,
    AZURE_REGION: "westus2",
  }) {
    azure_login.keep({...KEPT, client: "dddddddd-2222-4333-8444-555555555555"})
    assert azure_login.access(fake_azure.world())?.regions == ["westus2"]
  }
}

proc complaint(result: Result[azure_api.Access, Error]) -> Result[Str, Error] {
  if let Err(failure) = result { Ok(failure.message) } else { fail "it was accepted" }
}

test no_error_of_a_sign_in_has_the_secret { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir, AZURE_CLIENT_SECRET: ""}) {
    let world = fake_azure.world()
    assert "docs/azure.md" in complaint(azure_login.access(world))?
    let file = azure_login.source()?
    let wrong = {...KEPT, secret: "another-secret"}
    azure_login.keep(wrong)
    let refused = complaint(azure_login.access(world))?
    assert "Invalid client secret" in refused and "another-secret" not in refused
    for how in ["dead", "invalid_client 401", "another-secret 500", "TooManyRequests 429"] {
      fake_azure.know({...fake_azure.memory()?, faults: [fake_azure.Fault(request: "sign in", after: 0, how:)]})
      assert "another-secret" not in complaint(azure_login.access(world))? or how.starts_with("another-secret")
    }
    # What cannot be read is not quoted.
    file.write("{\"secret\": \"another-secret\"", mode: 0o600)
    assert "another-secret" not in complaint(azure_login.access(world))?
    file.write("{\"secret\": \"another-secret\"}", mode: 0o600)
    assert "another-secret" not in complaint(azure_login.access(world))?
    for bad in [{...KEPT, tenant: "../x"}, {...KEPT, subscription: ""}, {...KEPT, regions: []}, {...KEPT, regions: ["east us"]}, {...KEPT, secret: ""}] {
      azure_login.keep(bad)
      assert fake_azure.SECRET not in complaint(azure_login.access(world))?
    }
    azure_login.keep(KEPT)
    run chmod 640 $file
    assert "only you can read" in complaint(azure_login.access(world))?
  }
}

test credit_is_an_error_that_says_what_to_do { |_|
  let {credits, name, ..} = azure.provider()
  assert name == "azure"
  if let Err(failure) = credits() { assert "boxes credits record" in failure.message } else { fail "it guessed" }
}
