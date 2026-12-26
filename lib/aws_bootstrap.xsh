##! Make what docs/aws.md needs at AWS: a user whose key may only take on a role, that role, and the role that ends machines. All three are in
##! inventory/cloud/aws-access.json. This is not part of the provider: the owner starts it, with a key that is given for that one run.

use aws_api
use aws_keys
use aws_sign
use aws_xml

## A role: who may take it on, and what it may do.
export type Role = {name: Str, trust: Map[Any], policy: Map[Any]}
## A user, and what it may do.
export type KeyUser = {name: Str, policy: Map[Any]}
## Everyone that is needed.
export type Wanted = {user: KeyUser, roles: List[Role]}

## One request that changes something, and what it is for.
export type Step = {what: Str, action: Str, fields: Map[Any]}

# The two of IAM that are made here, as its requests call them.
enum Kind: Str { ForUser = "User", ForRole = "Role" }

## What is missing. `key` is whether the user needs a key for this computer, `settings` whether the regions or Spot change in its file,
## and `others` the IDs of the keys that the user has and this computer does not.
export type Plan = {steps: List[Step], key: Bool, settings: Bool, others: List[Str]}

## The owner's access, their account, and what is asked for.
export type Setup = {world: aws_api.World, owner: aws_sign.Keys, account: Str, wanted: Wanted, regions: List[Str], spot: Bool}

const GLOBAL = "us-east-1"
# One policy each, by this name.
const POLICY = "iac-compute"
const NOTHING = "NoSuchEntity"
const SPOT_ROLE = "AWSServiceRoleForEC2Spot"
# IAM needs some seconds until all of AWS knows what is new: https://docs.aws.amazon.com/IAM/latest/UserGuide/troubleshoot.html#troubleshoot_general_eventual-consistency
const SETTLES = [2000, 4000, 8000, 16000]
const NOT_YET = [NOTHING, "MalformedPolicyDocument"]
const NOT_YET_IN = ["AccessDenied", "InvalidClientTokenId"]

proc iam(setup: Setup, action: Str, fields: Map[Any], again = true) -> Result[Any, Error] {
  aws_api.query(setup.world, setup.owner, .Iam, GLOBAL, action, fields, again:)
}

# What there is, or null.
proc found(setup: Setup, action: Str, fields: Map[Any]) -> Result[Any, Error] {
  match iam(setup, action, fields) {
    Ok(answer) => Ok(aws_xml.at(answer, f"{action}Result"))
    Err(failure) => if aws_api.code_of(failure) == NOTHING { Ok(null) } else { Err(failure) }
  }
}

# Whether a policy that IAM returned, which it escapes, is the same as another, in whatever order its fields are.
pure same(answer: Any, path: Str, policy: Map[Any]) -> Result[Bool, Error] {
  let there = json.decode(aws_xml.text_at(answer, path).percent_decode() ?? "") ?? null
  Ok(json.encode(there)? == json.encode(policy)?)
}

# What gives it more than its one policy.
proc more(setup: Setup, kind: Kind, who: Map[Any]) -> Result[List[Str], Error] {
  let inline = found(setup, f"List{kind}Policies", who)?
  let attached = found(setup, f"ListAttached{kind}Policies", who)?
  let groups = if kind == .ForUser { found(setup, "ListGroupsForUser", who)? } else { null }
  let names = [name.require(Str)? for name in aws_xml.list_at(inline, "PolicyNames")]
  Ok([
    @[name for name in names if name != POLICY], @[aws_xml.text_at(one, "PolicyName") for one in aws_xml.list_at(attached, "AttachedPolicies")],
    @[aws_xml.text_at(one, "GroupName") for one in aws_xml.list_at(groups, "Groups")],
  ])
}

# What a user or role still needs. `trust` is null for a user.
proc steps(setup: Setup, kind: Kind, name: Str, trust: Map[Any]?, policy: Map[Any]) -> Result[List[Step], Error] {
  let who: Map[Any] = {[f"{kind}Name"]: name}
  let trusted: Map[Any] = if trust == null { {} } else { {AssumeRolePolicyDocument: json.encode(trust)?} }
  let whom = f"the {f"{kind}".lower()} {name}"
  let permit = Step(what: f"set what {whom} may do", action: f"Put{kind}Policy", fields: {...who, PolicyName: POLICY, PolicyDocument: json.encode(policy)?})
  let there = found(setup, f"Get{kind}", who)?
  return Ok([Step(what: f"make {whom}", action: f"Create{kind}", fields: {...who, ...trusted}), permit]) when there == null
  let extra = more(setup, kind, who)?
  return Err(aws_api.AwsError.Invalid(f"{whom} has more than it needs: {extra.join(", ")}; take that away first")) unless extra.is_empty()
  let now = found(setup, f"Get{kind}Policy", {...who, PolicyName: POLICY})?
  Ok(collect {
    if trust != null and !same(there, "Role/AssumeRolePolicyDocument", trust) {
      yield Step(what: f"set who may take on {whom}", action: "UpdateAssumeRolePolicy", fields: {...who, PolicyDocument: json.encode(trust)?})
    }
    yield permit unless same(now, "PolicyDocument", policy)
  })
}

## What is asked for. `text` is that of inventory/cloud/aws-access.json, where ACCOUNT stands for the number of the owner's account.
export proc prepared(world: aws_api.World, owner: aws_sign.Keys, text: Str, regions: List[Str], spot: Bool) -> Result[Setup, Error] {
  let account = aws_keys.account_of(world, owner, regions[0])?
  let mistake = aws_keys.mistaken(account, regions)
  return Err(aws_api.AwsError.Invalid(mistake)) when mistake != ""
  Ok(Setup(world:, owner:, account:, wanted: json.decode(text.replace("ACCOUNT", with: account))?.require()?, regions:, spot:))
}

## Find out what is missing. Changes nothing.
export proc missing(setup: Setup) -> Result[Plan, Error] {
  let user = setup.wanted.user
  var todo = steps(setup, .ForUser, user.name, null, user.policy)?
  for role in setup.wanted.roles { todo += steps(setup, .ForRole, role.name, role.trust, role.policy)? }
  # Spot instances cannot be started without it: https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/service-linked-roles-spot-instance-requests.html
  if setup.spot and found(setup, "GetRole", {RoleName: SPOT_ROLE})? == null {
    todo += [Step(what: "make EC2's own role for Spot instances", action: "CreateServiceLinkedRole", fields: {AWSServiceName: "spot.amazonaws.com"})]
  }
  let ids = [aws_xml.text_at(key, "AccessKeyId") for key in aws_xml.list_at(found(setup, "ListAccessKeys", {UserName: user.name})?, "AccessKeyMetadata")]
  let kept = aws_keys.kept()?
  return Ok(Plan(steps: todo, key: true, settings: false, others: ids)) when kept == null
  return Err(aws_api.AwsError.Invalid(f"{aws_keys.source()?} has a key of another account or one that is not valid any more; move it away first")) unless kept.account == setup.account and kept.access_key_id in ids
  Ok(Plan(steps: todo, key: false, settings: kept.regions != setup.regions or kept.spot != setup.spot, others: [id for id in ids if id != kept.access_key_id]))
}

## What a plan would do and what it has seen, a line for each.
export proc lines(setup: Setup, plan: Plan) -> Result[List[Str], Error] {
  let file = aws_keys.source()?
  Ok(collect {
    yield f"account {setup.account}"
    for step in plan.steps { yield step.what }
    yield f"make a key for the user and keep it in {file}" when plan.key
    yield f"write the regions and whether Spot is used to {file}" when plan.settings
    for id in plan.others { yield f"the user has another key, {id}; delete it if no other computer uses it" }
  })
}

# Do something that AWS may refuse as long as not all of it knows what was made just before.
proc settled(setup: Setup, act: Step) {
  for ms in [@SETTLES, 0] {
    if let Err(failure) = iam(setup, act.action, act.fields) {
      let code = aws_api.code_of(failure)
      # An earlier try, of which nobody heard, has made it.
      return when code == "EntityAlreadyExists"
      return Err(failure) when ms == 0 or code not in NOT_YET
      setup.world.pause(ms)
    } else { return }
  }
}

# Make a key and keep it. Nothing says what it is.
proc keyed(setup: Setup) {
  let user = setup.wanted.user.name
  let answer = iam(setup, "CreateAccessKey", {UserName: user}, again: false)?
  let key = aws_xml.at(answer, "CreateAccessKeyResult/AccessKey")
  let id = aws_xml.text_at(key, "AccessKeyId")
  let kept = aws_keys.Kept(account: setup.account, access_key_id: id, secret_access_key: aws_xml.text_at(key, "SecretAccessKey"), regions: setup.regions, spot: setup.spot)
  if let Err(failure) = aws_keys.keep(kept) {
    # Nobody could use it any more.
    let _ = iam(setup, "DeleteAccessKey", {UserName: user, AccessKeyId: id})
    return Err(failure)
  }
}

## Do what a plan says, and see that the key can take on the role. Can be repeated after an interruption.
export proc apply(setup: Setup, plan: Plan) -> Result[Unit, Error] {
  for step in plan.steps { settled(setup, step) }
  if plan.key { keyed(setup) }
  let kept = aws_keys.kept()?
  return Err(aws_api.AwsError.Invalid(f"{aws_keys.source()?} is gone")) when kept == null
  if plan.settings { aws_keys.keep({...kept, regions: setup.regions, spot: setup.spot}) }
  for ms in [@SETTLES, @SETTLES, 0] {
    if let Err(failure) = aws_keys.assumed(setup.world, {...kept, regions: setup.regions}) {
      return Err(failure) when ms == 0 or aws_api.code_of(failure) not in NOT_YET_IN
      setup.world.pause(ms)
    } else { return }
  }
}
