use aws_api
use aws_bootstrap
use aws_keys
use tests.support.fake_aws

proc text() -> Result[Str, Error] {
  p"inventory/cloud/aws-access.json".read_text()
}

proc ready(spot = false) -> Result[aws_bootstrap.Setup, Error] {
  aws_bootstrap.prepared(fake_aws.world(), fake_aws.OWNER, text()?, [fake_aws.REGION], spot)
}

# An account in which nothing has been set up.
proc begun(ctx: TestContext) -> Result[Path, Error] {
  let dir = test.temp_dir(ctx)?
  fake_aws.begin(dir)
  env ({IAC_FAKE_AWS: dir, HOME: dir}) { fake_aws.know({...fake_aws.memory()?, roles: []}) }
  Ok(dir)
}

# Plan and apply, and return what the owner reads.
proc once(spot = false) -> Result[List[Str], Error] {
  let all = ready(spot:)?
  let plan = aws_bootstrap.missing(all)?
  aws_bootstrap.apply(all, plan)
  aws_bootstrap.lines(all, plan)
}

# Everything is as it should be: nothing is left to do, and the key works.
proc right(name: Str) {
  let left = aws_bootstrap.missing(ready()?)?
  assert f"{name}: {left.steps.len()} {left.key} {left.settings}" == f"{name}: 0 false false"
  let access = aws_keys.access(fake_aws.world())?
  assert access.account == fake_aws.ACCOUNT and access.regions == [fake_aws.REGION] and !access.spot
  assert fake_aws.memory()?.wrong == []
}

test an_account_is_set_up_once_and_nobody_reads_the_key { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir, AWS_ACCESS_KEY_ID: ""}) {
    let before = aws_bootstrap.missing(ready()?)?
    assert before.key and [step.action for step in before.steps] == ["CreateUser", "PutUserPolicy", "CreateRole", "PutRolePolicy", "CreateRole", "PutRolePolicy"]
    assert fake_aws.memory()?.identities.is_empty()
    let said = once()?.join("\n")
    assert "123456789012" in said and "make a key" in said and fake_aws.LASTING.secret not in said and fake_aws.LASTING.id not in said
    assert fs.stat(aws_keys.source()?)?.mode % 512 == 0o600
    right("once")
    let made = fake_aws.memory()?.identities
    assert made.get("user/iac-compute")?.keys.keys() == [fake_aws.LASTING.id] and "ACCOUNT" not in json.encode(made)?
    let _ = once()?
    assert fake_aws.memory()?.identities == made
    # Spot is switched on later: only the settings change, and EC2 gets its own role.
    let more = once(spot: true)?
    assert more.len() == 3 and "Spot" in more[1] and aws_keys.access(fake_aws.world())?.spot
    assert "role/AWSServiceRoleForEC2Spot" in fake_aws.memory()?.identities
  }
}

test what_differs_is_set_right { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir, AWS_ACCESS_KEY_ID: ""}) {
    let _ = once()?
    let now = fake_aws.memory()?
    let role = now.identities.get("role/iac-compute")?
    fake_aws.know({...now, identities: now.identities.set("role/iac-compute", {...role, trust: "{}", policies: {"iac-compute": "{}"}})})
    assert [step.action for step in aws_bootstrap.missing(ready()?)?.steps] == ["UpdateAssumeRolePolicy", "PutRolePolicy"]
    let _ = once()?
    right("set right")
  }
}

test more_power_than_needed_is_refused { |ctx|
  for case in [{who: "user/iac-compute", more: ["AdministratorAccess"]}, {who: "user/iac-compute", more: ["group admins"]}, {who: "role/iac-compute-end", more: ["PowerUserAccess"]}, {who: "role/iac-compute", more: []}] {
    let dir = begun(ctx)?
    env ({IAC_FAKE_AWS: dir, HOME: dir, AWS_ACCESS_KEY_ID: ""}) {
      let _ = once()?
      let now = fake_aws.memory()?
      let one = now.identities.get(case.who)?
      let policies = if case.more.is_empty() { one.policies.set("another", "{}") } else { one.policies }
      fake_aws.know({...now, identities: now.identities.set(case.who, {...one, more: case.more, policies: policies})})
      if let Err(failure) = aws_bootstrap.missing(ready()?) { assert "more than it needs" in failure.message } else { fail f"{case.who} was accepted" }
    }
  }
}

test a_key_that_is_not_the_user_s_is_noticed { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir, AWS_ACCESS_KEY_ID: ""}) {
    let _ = once()?
    let kept = aws_keys.source()?
    # Another computer.
    kept.remove()
    let plan = aws_bootstrap.missing(ready()?)?
    assert plan.key and plan.others == [fake_aws.LASTING.id]
    aws_keys.keep(aws_keys.Kept(account: fake_aws.ACCOUNT, access_key_id: "AKIAGONE", secret_access_key: "s", regions: [fake_aws.REGION], spot: false))
    if let Ok(_) = aws_bootstrap.missing(ready()?) { fail "a key that AWS does not know was accepted" }
  }
}

test a_key_that_cannot_be_kept_is_deleted { |ctx|
  let dir = begun(ctx)?
  env ({IAC_FAKE_AWS: dir, HOME: dir, AWS_ACCESS_KEY_ID: ""}) {
    let all = ready()?
    let plan = aws_bootstrap.missing(all)?
    (dir / ".local").write("no directory")
    if let Err(failure) = aws_bootstrap.apply(all, plan) { assert fake_aws.LASTING.secret not in failure.message } else { fail "it was kept" }
    assert fake_aws.memory()?.identities.get("user/iac-compute")?.keys.is_empty()
  }
}

test every_answer_of_a_set_up_can_be_lost { |ctx|
  let dir = begun(ctx)?
  let asked = env ({IAC_FAKE_AWS: dir, HOME: dir, AWS_ACCESS_KEY_ID: ""}) {
    let _ = once()?
    fake_aws.memory()?.asked
  }?
  assert asked.len() > 12
  for step in range(asked.len()) {
    for how in ["lost", "unsent"] {
      let again = begun(ctx)?
      env ({IAC_FAKE_AWS: again, HOME: again, AWS_ACCESS_KEY_ID: ""}) {
        fake_aws.know({...fake_aws.memory()?, faults: [fake_aws.Fault(action: "*", after: step, how:)]})
        let name = f"{asked[step]} {step} {how}"
        # A key is never asked for twice, so that one needs the owner again.
        if let Err(failure) = once() {
          fail f"{name}: {failure.message}" when asked[step] != "iam:CreateAccessKey"
          assert fake_aws.LASTING.secret not in failure.message
          if how == "lost" {
            # Nobody has the secret of that one.
            assert aws_bootstrap.missing(ready()?)?.others == [fake_aws.LASTING.id]
            let now = fake_aws.memory()?
            let user = now.identities.get("user/iac-compute")?
            fake_aws.know({...now, identities: now.identities.set("user/iac-compute", {...user, keys: {}})})
          }
          let _ = once()?
        }
        right(name)
      }
    }
  }
}
