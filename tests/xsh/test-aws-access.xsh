use aws
use aws_api
use aws_bootstrap
use aws_image
use aws_leftovers
use aws_machines
use aws_offers
use aws_xml
use compute
use tests.support.fake_aws

const WANT = compute.Want(arch: "x86_64", vcpus: 16, memory_mib: 16384, disk_gib: 100, spot: true, shared: false, regions: [], machines: [], most_hourly: 0, ipv4: false)
# These go with other requests: tagging with whatever makes something, and passing the role with CreateSchedule.
const IMPLIED = ["ec2:CreateTags", "iam:PassRole"]

type Rules = {source: Str, requests: Map[Any]}

proc wanted() -> Result[aws_bootstrap.Wanted, Error] {
  json.decode(p"inventory/cloud/aws-access.json".read_text()?)?.require()
}

pure statements(policy: Map[Any]) -> List[Any] {
  aws_xml.list_at(policy, "Statement")
}

pure texts(value: Any, path: Str) -> List[Str] {
  [item.require(Str) ?? "" for item in aws_xml.list_at(value, path)]
}

pure actions(policy: Map[Any]) -> List[Str] {
  [action for statement in statements(policy) for action in texts(statement, "Action")] |> unique-by { |action| action } |> sort
}

# Everything that the provider can do, once.
proc story(dir: Path) {
  let world = fake_aws.world()
  let access = fake_aws.ACCESS
  let place = aws_api.Place(world:, access:, region: fake_aws.REGION)
  (dir / "disk").write("a disk")
  let image = aws_image.upload(place, dir / "disk", "x86_64")?
  let _ = aws_offers.credit(place)?
  for spot in [true, false] {
    let offer = [offer for offer in aws_offers.offers(world, access, {...WANT, spot: spot})? if offer.machine == "c8a.4xlarge"][0]
    let ends = world.now()? / 1000 + 7200
    let machine = aws_machines.launch(world, access, compute.Order(lease: if spot { "w-1" } else { "w-2" }, offer:, image: image.name, disk_gib: 20, ipv4: false, until: ends, campaign: "c", boot: b"{}"))?
    aws_machines.prolong(world, access, machine, ends + 600)
    assert aws.machines(world, access)?.len() == (if spot { 1 } else { 2 })
    aws_machines.end(world, access, machine)
  }
  let _ = aws.leftovers(world, access)?
  for kind in ["volume", "address", "network interface", "image", "snapshot", "spot request", "schedule"] {
    aws_leftovers.remove(place, compute.Leftover(provider: "aws", region: fake_aws.REGION, kind:, id: "x-1", lease: "", hourly: 0, since: 0))
  }
  Ok()
}

test the_role_may_do_what_the_provider_asks_for_and_nothing_else { |ctx|
  let dir = test.temp_dir(ctx)?
  fake_aws.begin(dir)
  let role = actions(wanted()?.roles[0].policy)
  env ({IAC_FAKE_AWS: dir, HOME: dir}) {
    story(dir)
    let known = fake_aws.memory()?
    let asked = [@known.asked, @IMPLIED] |> unique-by { |action| action } |> sort
    assert [action for action in role if action not in asked] == []
    assert [action for action in asked if action not in role] == []
    assert known.wrong == []
  }
  # What the pretended AWS understands is no more than that, the owner's requests, and those that need no permission or are the user's.
  let rules = json.decode(p"tests/fixtures/aws/requests.json".read_text()?)?.require(Rules)?
  assert [name for name in rules.requests.keys() if !name.starts_with("iam:") and !name.starts_with("sts:")] == [name for name in role if name not in IMPLIED]
}

test changes_are_limited_to_what_has_the_tag { |_|
  let all = wanted()?
  let role = all.roles[0]
  let unlimited = [statement for statement in statements(role.policy) if aws_xml.at(statement, "Condition") == null]
  assert [aws_xml.text_at(statement, "Sid") for statement in unlimited] == ["Read", "LaunchFrom", "Schedule"]
  for action in texts(unlimited[0], "Action") { assert true in [action.split(":")[1].starts_with(verb) for verb in ["Describe", "Get", "List"]] }
  assert texts(unlimited[1], "Resource") == ["arn:aws:ec2:*::image/*"] and texts(unlimited[2], "Resource") == ["arn:aws:scheduler:*:ACCOUNT:schedule/default/iac-*"]
  for statement in statements(role.policy) {
    assert aws_xml.text_at(statement, "Effect") == "Allow" and ("*" not in texts(statement, "Resource") or aws_xml.text_at(statement, "Sid") == "Read")
    for action in texts(statement, "Action") { assert "*" not in action }
  }
  assert actions(all.user.policy) == ["sts:AssumeRole"] and texts(statements(all.user.policy)[0], "Resource") == ["arn:aws:iam::ACCOUNT:role/iac-compute"]
  assert all.roles[1].name == "iac-compute-end" and actions(all.roles[1].policy) == ["ec2:TerminateInstances"] and statements(all.roles[1].policy).len() == 1
  assert aws_xml.at(statements(all.roles[1].policy)[0], "Condition") != null
  # AWS allows so much for one policy in a role and in a user.
  for one in all.roles { assert json.encode(one.policy)?.byte_len() < 10240 }
  assert json.encode(all.user.policy)?.byte_len() < 2048
}
