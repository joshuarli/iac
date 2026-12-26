use aws_api
use aws_keys
use aws_sign
use aws_xml

const DIRECTORY = "IAC_FAKE_ANSWERS"
const KEYS = aws_sign.Keys(id: "AKIDEXAMPLE", secret: "very-secret-key", token: "very-secret-token")
const ACCESS = aws_api.Access(KEYS, "123456789012", ["us-east-2"], false)
const ASSUMED = """<AssumeRoleResponse><AssumeRoleResult><Credentials><AccessKeyId>ASIAEXAMPLE</AccessKeyId><SecretAccessKey>short/secret</SecretAccessKey><SessionToken>short/token==</SessionToken><Expiration>2027-01-01T00:00:00Z</Expiration></Credentials></AssumeRoleResult></AssumeRoleResponse>"""
const CALLER = "<GetCallerIdentityResponse><GetCallerIdentityResult><Account>123456789012</Account></GetCallerIdentityResult></GetCallerIdentityResponse>"
const DONE = "<StopResponse><requestId>r</requestId><good>true</good></StopResponse>"

# One answer that a test wrote down. With the status zero there is none.
type Told = {status: Int, kind: Str, body: Str}
type Sent = {method: Str, url: Str, headers: Map[Str], body: Str}

proc directory() -> Path {
  fp"{env.get(DIRECTORY) ?? ""}"
}

proc noted(name: Str) -> Result[List[Str], Error] {
  let source = directory() / name
  if source.exists() { Ok(source.read_lines()?) } else { Ok([]) }
}

proc note(name: Str, line: Str) {
  (directory() / name).write([@noted(name)?, line].join("\n"))
  Ok()
}

proc send(method: Str, url: Str, headers: List[aws_api.Header], body: Bytes) [env, fs, net, time, error] -> Result[aws_api.Reply, Error] {
  let before = noted("sent")?.len()
  note("sent", json.encode({method: method, url: url, headers: {[header.name]: header.value for header in headers}, body: body as Str})?)
  let answers = json.decode((directory() / "answers").read_text()?)?.require(List[Told])?
  let given = answers[if before < answers.len() { before } else { answers.len() - 1 }]
  fail "the peer closed the connection" when given.status == 0
  Ok(aws_api.Reply(given.status, given.kind, bytes.from_text(given.body)))
}

proc pause(ms: Int) [env, fs, net, time, error] {
  note("pauses", f"{ms}")
}

proc now() [env, fs, net, time, error] -> Result[Int, Error] {
  Ok(1440938160000)
}

pure world() -> aws_api.World {
  aws_api.World(send:, pause:, now:)
}

pure place() -> aws_api.Place {
  aws_api.Place(world: world(), access: ACCESS, region: "us-east-2")
}

proc sent(dir: Path) -> Result[List[Sent], Error] {
  Ok([json.decode(line)?.require(Sent)? for line in (dir / "sent").read_lines()?])
}

pure told(status: Int, body: Str, kind = "") -> Told {
  Told(status:, kind:, body:)
}

pure ec2_error(status: Int, code: Str, message: Str) -> Told {
  told(status, f"<Response><Errors><Error><Code>{code}</Code><Message>{message}</Message></Error></Errors><RequestID>r</RequestID></Response>")
}

proc asked(dir: Path, answers: List[Told], again: Bool) -> Result[Any, Error] {
  (dir / "answers").write(json.encode(answers)?)
  env ({IAC_FAKE_ANSWERS: dir}) { aws_api.ec2(place(), "Stop", {Id: ["i-1", "i-2"], Dry: false, Spec: {Count: 2}}, again:)? }
}

test a_request_carries_its_fields_and_a_signature { |ctx|
  let dir = test.temp_dir(ctx)?
  assert aws_xml.flag_at(asked(dir, [told(200, DONE)], true)?, "good")
  let found = sent(dir)?[0]
  assert found.method == "POST" and found.url == "https://ec2.us-east-2.amazonaws.com/"
  assert found.body == "Action=Stop&Dry=false&Id.1=i-1&Id.2=i-2&Spec.Count=2&Version=2016-11-15"
  assert "20150830/us-east-2/ec2/aws4_request" in found.headers.get("authorization")?
  assert found.headers.get("x-amz-security-token")? == KEYS.token
  assert "host" not in found.headers and KEYS.secret not in json.encode(found)?
}

type Case = {answers: List[Told], again: Bool, tries: Int, ends: Str}

pure ending(result: Result[Any, Error]) -> Str {
  match result {
    Ok(_) => "done"
    Err(aws_api.AwsError.Refused {code, doubt}) => if doubt { f"{code}, in doubt" } else { code }
    Err(aws_api.AwsError.Unsure) => "unsure"
    Err(failure) => failure.message
  }
}

test an_answer_says_whether_it_was_done { |ctx|
  let done = told(200, DONE)
  let lost = told(0, "")
  let slower = ec2_error(503, "RequestLimitExceeded", "Request limit exceeded.")
  let broken = ec2_error(500, "InternalError", "An internal error has occurred")
  let full = ec2_error(500, "InsufficientInstanceCapacity", "We currently do not have sufficient capacity")
  let twice = ec2_error(400, "Conflict", "it exists")
  for case in [
    Case([done], false, 1, "done"),
    Case([slower, slower, done], false, 3, "done"),
    Case([slower], false, 6, "RequestLimitExceeded"),
    Case([told(429, ""), done], false, 2, "done"),
    Case([lost], false, 1, "unsure"),
    Case([lost], true, 6, "unsure"),
    Case([lost, done], true, 2, "done"),
    Case([broken], false, 1, "unsure"),
    Case([broken, done], true, 2, "done"),
    Case([told(502, "<html><body>Bad gateway</body></html>")], false, 1, "unsure"),
    Case([told(400, "what?")], false, 1, "unsure"),
    Case([full], true, 1, "InsufficientInstanceCapacity"),
    # An earlier try may have done it, whatever the last one says.
    Case([lost, full], true, 2, "InsufficientInstanceCapacity, in doubt"),
    Case([lost, twice], true, 2, "Conflict, in doubt"),
    Case([lost, slower], true, 6, "RequestLimitExceeded, in doubt"),
    # It was done, but what it says is lost.
    Case([told(200, "<StopResponse>")], true, 1, "unsure"),
    Case([told(200, "<OtherResponse/>")], true, 1, "unsure"),
  ] {
    let dir = test.temp_dir(ctx)?
    let found = ending(asked(dir, case.answers, case.again))
    assert [found, f"{sent(dir)?.len()}"] == [case.ends, f"{case.tries}"]
  }
}

test it_waits_longer_each_time { |ctx|
  let dir = test.temp_dir(ctx)?
  assert ending(asked(dir, [ec2_error(503, "Throttling", "Rate exceeded")], true)) == "Throttling"
  assert (dir / "pauses").read_lines()? == ["500", "1000", "2000", "4000", "8000"]
}

test no_message_has_a_secret_and_a_forbidding_policy_is_named { |ctx|
  let echoed = ec2_error(403, "SignatureDoesNotMatch", f"The signature we calculated does not match. {KEYS.token}\nThe Canonical String\nx-amz-security-token:{KEYS.token}")
  let forbidden = ec2_error(403, "UnauthorizedOperation", "You are not authorized to perform this operation. User: arn:aws:sts::123456789012:assumed-role/iac-compute/iac is not authorized to perform: ec2:RunInstances with an explicit deny in a service control policy: arn:aws:organizations::aws:policy/p-1. Encoded authorization failure message: abcdef")
  for case in [{told: echoed, says: "does not match"}, {told: forbidden, says: "a service control policy of the account forbids it"}] {
    let dir = test.temp_dir(ctx)?
    if let Err(failure) = asked(dir, [case.told], true) {
      assert case.says in failure.message
      for secret in [KEYS.token, KEYS.secret, "Canonical", "abcdef", "123456789012"] { assert secret not in failure.message }
      assert sent(dir)?.len() == 1
    } else {
      fail "it was accepted"
    }
  }
}

test every_page_is_read_and_a_list_without_end_is_not { |ctx|
  let dir = test.temp_dir(ctx)?
  let first = "<ListResponse><set><item><id>1</id></item></set><nextToken>t+1</nextToken></ListResponse>"
  let last = "<ListResponse><set><item><id>2</id></item></set></ListResponse>"
  env ({IAC_FAKE_ANSWERS: dir}) {
    (dir / "answers").write(json.encode([told(200, first), told(200, last)])?)
    assert aws_api.pages(place(), "List", {Max: 1}, "set")?.len() == 2
    assert "NextToken=t%2B1" in sent(dir)?[1].body and "Max=1" in sent(dir)?[1].body
    (dir / "answers").write(json.encode([told(200, first)])?)
    if let Ok(_) = aws_api.pages(place(), "List", {}, "set") { fail "it ended" }
  }
}

test services_that_speak_json_are_asked_where_they_are { |ctx|
  let dir = test.temp_dir(ctx)?
  env ({IAC_FAKE_ANSWERS: dir}) {
    (dir / "answers").write(json.encode([told(200, """{"a": 1}""")])?)
    let _ = aws_api.read(place(), .Pricing, "GetProducts", {A: 1})?
    let _ = aws_api.read(place(), .FreeTier, "GetAccountPlanState", {})?
    let _ = aws_api.read(place(), .Quotas, "GetServiceQuota", {})?
    let found = aws_api.rest(place(), .Scheduler, "GetSchedule", "GET", "/schedules/iac-w-1", {groupName: "default"}, null)?
    assert found.get("a")? == 1
  }
  let requests = sent(dir)?
  assert [request.url for request in requests] == [
    "https://api.pricing.us-east-1.amazonaws.com/", "https://freetier.us-east-1.api.aws/", "https://servicequotas.us-east-2.amazonaws.com/",
    "https://scheduler.us-east-2.amazonaws.com/schedules/iac-w-1?groupName=default",
  ]
  assert [request.headers.get("x-amz-target") ?? "" for request in requests] == [
    "AWSPriceListService.GetProducts", "AWSFreeTierService.GetAccountPlanState", "ServiceQuotasV20190624.GetServiceQuota", "",
  ]
  assert "/us-east-1/pricing/" in requests[0].headers.get("authorization")? and "/us-east-1/freetier/" in requests[1].headers.get("authorization")?
}

test an_error_in_json_has_its_code { |ctx|
  for answer in [
    told(404, """{"Message": "Schedule iac-w-1 does not exist."}""", kind: "ResourceNotFoundException"),
    told(404, """{"message": "Schedule iac-w-1 does not exist."}""", kind: "ResourceNotFoundException:http://internal.amazon.com/"),
    told(400, """{"__type": "com.amazonaws#ResourceNotFoundException", "message": "Schedule iac-w-1 does not exist."}"""),
  ] {
    let dir = test.temp_dir(ctx)?
    (dir / "answers").write(json.encode([answer])?)
    env ({IAC_FAKE_ANSWERS: dir}) {
      if let Err(failure) = aws_api.rest(place(), .Scheduler, "GetSchedule", "GET", "/schedules/iac-w-1", {}, null) {
        assert aws_api.code_of(failure) == "ResourceNotFoundException" and "does not exist" in failure.message
      } else {
        fail "it was found"
      }
    }
  }
}

test a_block_that_did_not_arrive_whole_is_sent_again { |ctx|
  let dir = test.temp_dir(ctx)?
  let broken = told(400, """{"Message": "Failed to read block data"}""", kind: "ValidationException")
  (dir / "answers").write(json.encode([broken, told(200, "{}")])?)
  env ({IAC_FAKE_ANSWERS: dir}) { let _ = aws_api.rest(place(), .Ebs, "PutSnapshotBlock", "PUT", "/snapshots/snap-1/blocks/0", {}, null)? }
  assert sent(dir)?.len() == 2
}

test only_a_region_can_be_part_of_an_address { |_|
  for name in ["us-east-2", "ap-southeast-4", "us-gov-west-1", "ap-southeast-10"] { assert aws_api.is_region(name) }
  for name in ["", "us-east-2.evil.example", "us-east-2/", "US-EAST-2", "useast2"] { assert !aws_api.is_region(name) }
}

proc keep(dir: Path, body: Str, mode: Int) {
  let private = dir / ".local/state/iac/aws"
  private.mkdir()
  (private / "compute.json").write(body)
  (private / "compute.json").chmod(mode)
  Ok()
}

proc admitted(dir: Path, answer: Str, id = "", secret = "", token = "", region = "") -> Result[aws_api.Access, Error] {
  (dir / "answers").write(json.encode([told(200, answer)])?)
  env ({AWS_ACCESS_KEY_ID: id, AWS_SECRET_ACCESS_KEY: secret, AWS_SESSION_TOKEN: token, AWS_REGION: region, HOME: dir, IAC_FAKE_ANSWERS: dir}) { aws_keys.access(world())? }
}

test the_kept_key_is_only_used_to_take_on_the_role { |ctx|
  let dir = test.temp_dir(ctx)?
  keep(dir, """{"account": "123456789012", "access_key_id": "AKIALASTING", "secret_access_key": "lasting/secret", "regions": ["us-east-2"], "spot": false}""", 0o600)
  let found = admitted(dir, ASSUMED)?
  assert found == aws_api.Access(aws_sign.Keys(id: "ASIAEXAMPLE", secret: "short/secret", token: "short/token=="), "123456789012", ["us-east-2"], false)
  let request = sent(dir)?[0]
  assert "Action=AssumeRole&" in request.body and "RoleArn=arn%3Aaws%3Aiam%3A%3A123456789012%3Arole%2Fiac-compute" in request.body
  assert "Credential=AKIALASTING/" in request.headers.get("authorization")? and "lasting/secret" not in json.encode(request)?
}

test a_key_that_others_can_read_or_that_is_not_whole_is_refused { |ctx|
  const GOOD = """{"account": "123456789012", "access_key_id": "AKIALASTING", "secret_access_key": "lasting/secret", "regions": ["us-east-2"], "spot": false}"""
  for case in [
    {body: GOOD, mode: 0o640},
    {body: GOOD, mode: 0o604},
    {body: """{"account": "123456789012", "secret_access_key": "lasting/secret"}""", mode: 0o600},
    {body: "lasting/secret", mode: 0o600},
    {body: GOOD.replace("123456789012", with: "1"), mode: 0o600},
    {body: GOOD.replace("us-east-2", with: "evil.example/"), mode: 0o600},
  ] {
    let dir = test.temp_dir(ctx)?
    keep(dir, case.body, case.mode)
    if let Err(failure) = admitted(dir, ASSUMED) {
      assert "lasting/secret" not in failure.message and !(dir / "sent").exists()?
    } else {
      fail f"accepted: {case.body}"
    }
  }
  let nothing = test.temp_dir(ctx)?
  if let Err(failure) = admitted(nothing, ASSUMED) { assert "there is no key for AWS" in failure.message } else { fail "accepted without a key" }
}

test a_key_in_the_environment_is_used_as_it_is { |ctx|
  let dir = test.temp_dir(ctx)?
  let found = admitted(dir, CALLER, id: "ASIAGIVEN", secret: "given/secret", token: "given/token", region: "us-east-2")?
  assert found.account == "123456789012" and found.keys.token == "given/token" and found.regions == ["us-east-2"]
  for case in [{secret: "", region: "us-east-2"}, {secret: "given/secret", region: ""}, {secret: "given/secret", region: "evil.example/"}] {
    if let Err(failure) = admitted(dir, CALLER, id: "ASIAGIVEN", ...case) { assert "given/" not in failure.message } else { fail "it was accepted" }
  }
}
