use azure_api
use azure_bootstrap
use azure_login
use tests.support.fake_azure

proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_azure.begin(dir)
  env ({IAC_FAKE_AZURE: dir}) { fake_azure.know({...fake_azure.memory()?, role: []}) }
  Ok(dir)
}

proc setup(regions: List[Str] = ["eastus2"]) -> Result[azure_bootstrap.Setup, Error] {
  let access = azure_api.Access(token: fake_azure.OWNER, subscription: fake_azure.SUBSCRIPTION, regions:)
  let role = json.decode(p"inventory/cloud/azure-role.json".read_text()?)?.require(azure_bootstrap.Role)?
  Ok(azure_bootstrap.Setup(place: azure_api.Place(world: fake_azure.world(), access:), graph: fake_azure.OWNER_GRAPH, tenant: fake_azure.TENANT, role:))
}

proc plan(all: azure_bootstrap.Setup) -> Result[List[Str], Error] {
  azure_bootstrap.lines(all, azure_bootstrap.seen(all)?)
}

proc apply(all: azure_bootstrap.Setup) {
  azure_bootstrap.apply(all, azure_bootstrap.seen(all)?)
}

test everything_is_made_once { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let all = setup()?
    let first = plan(all)?
    assert first.len() == 9 and fake_azure.memory()?.graph.is_empty() and fake_azure.memory()?.providers.is_empty()
    apply(all)
    let known = fake_azure.memory()?
    assert known.wrong == [] and known.role == all.role.actions and known.providers.len() == 4
    let kept = azure_login.kept()?
    assert kept != null and kept.client == fake_azure.CLIENT and kept.secret == fake_azure.SECRET and kept.until > fake_azure.START / 1000 + 170 * 86400
    assert plan(all)? == []
    let before = known.asked.len()
    apply(all)
    let again = fake_azure.memory()?.asked[before..fake_azure.memory()?.asked.len()]
    assert [name for name in again if name.starts_with("put ") or name == "register" or "PATCH" in name or "POST" in name] == []
    for line in first { assert fake_azure.SECRET not in line and fake_azure.OWNER not in line }
  }
}

test what_was_interrupted_can_be_repeated { |ctx|
  for how in ["dead", "lost", "unsent", "AuthorizationFailed 403"] {
    var after = 0
    var going = true
    while going {
      let dir = begun(ctx)?
      env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
        let all = setup()?
        fake_azure.know({...fake_azure.memory()?, faults: [fake_azure.Fault(request: "*", after:, how:)]})
        let first = apply(all)
        if let Err(failure) = first { for secret in [fake_azure.SECRET, fake_azure.OWNER, fake_azure.OWNER_GRAPH, fake_azure.TOKEN] { assert secret not in failure.message } }
        going = if how == "dead" { first is Err(_) } else { fake_azure.memory()?.faults.is_empty() }
        fake_azure.know({...fake_azure.memory()?, faults: []})
        # A secret whose answer was lost is of no use to anybody. Here the next one could not sign in, so it is taken away, as the owner is told to.
        let others = azure_bootstrap.seen(all)?.others
        if !others.is_empty() { fake_azure.know({...fake_azure.memory()?, graph: {[key]: value for {key, value} in fake_azure.memory()?.graph if !key.starts_with("applications(")}}) }
        apply(all)
        assert f"{how} {after}: {plan(all)?.join("; ")}" == f"{how} {after}: "
        after += 1
      }
    }
    assert after > 15
  }
}

test a_changed_role_new_regions_and_an_old_secret_are_seen { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let all = setup()?
    apply(all)
    let less = {...all, role.actions: all.role.actions[1..all.role.actions.len()]}
    assert plan(less)?.len() == 1 and "actions" in plan(less)?[0]
    apply(less)
    assert plan(less)? == [] and fake_azure.memory()?.role == less.role.actions
    let more = setup(regions: ["eastus2", "westus2"])?
    assert true in ["write the regions" in line for line in plan(more)?]
    apply(more)
    let kept = azure_login.kept()?
    assert kept != null and kept.regions == ["eastus2", "westus2"]
    fake_azure.pause(160 * 86400000)
    assert true in ["make a secret" in line for line in plan(more)?]
  }
}

test rights_that_it_does_not_need_stop_it { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let all = setup()?
    apply(all)
    let known = fake_azure.memory()?
    let owner: Map[Any] = {properties: {roleDefinitionId: "/providers/Microsoft.Authorization/roleDefinitions/8e3af657-a8ff-443c-a75c-2fe8c4bcb635", principalId: "principal-1", scope: "/subscriptions/x"}}
    fake_azure.know({...known, graph: known.graph.set("/x/providers/Microsoft.Authorization/roleAssignments/1", owner)})
    if let Err(failure) = azure_bootstrap.seen(all) { assert "more than it needs" in failure.message } else { fail "it did not see that" }
  }
}

test a_secret_that_cannot_be_kept_is_taken_back { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AZURE: dir, HOME: dir}) {
    let all = setup()?
    (dir / ".local").write("not a directory")
    assert azure_bootstrap.apply(all, azure_bootstrap.Seen(unregistered: [], application: "", principal: "", defined: false, assigned: false, secret: null, others: [])) is Err(_)
    assert "graph POST applications/removePassword" in fake_azure.memory()?.asked
  }
}
