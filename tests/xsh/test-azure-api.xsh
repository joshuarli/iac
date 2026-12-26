use azure_api
use azure_login

const DIRECTORY = "IAC_FAKE_ANSWERS"
const TOKEN = "very.secret.token"
const SUBSCRIPTION = "11111111-2222-4333-8444-555555555555"
const PATH = "/subscriptions/11111111-2222-4333-8444-555555555555/resourceGroups/g/providers/Microsoft.Compute/disks/d"
const OPERATION: Map[Str] = {"azure-asyncoperation": "https://management.azure.com/subscriptions/x/operations/1?api-version=1", location: "https://management.azure.com/subscriptions/x/results/1"}
const RESULT: Map[Str] = {location: "https://management.azure.com/subscriptions/x/results/1"}

# One answer that a test wrote down. With the status zero there is none.
type Told = {status: Int, headers: Map[Str], body: Str}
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

proc send(method: Str, url: Str, headers: List[azure_api.Header], body: Bytes) [env, fs, net, time, error] -> Result[azure_api.Reply, Error] {
  let before = noted("sent")?.len()
  note("sent", json.encode({method: method, url: url, headers: {[header.name]: header.value for header in headers}, body: body as Str})?)
  let answers = json.decode((directory() / "answers").read_text()?)?.require(List[Told])?
  let given = answers[if before < answers.len() { before } else { answers.len() - 1 }]
  fail f"the peer closed the connection to {url}" when given.status == 0
  Ok(azure_api.Reply(given.status, given.headers, bytes.from_text(given.body)))
}

proc pause(ms: Int) [env, fs, net, time, error] {
  note("pauses", f"{ms}")
}

proc now() [env, fs, net, time, error] -> Result[Int, Error] {
  Ok(1798761600000)
}

pure place() -> azure_api.Place {
  azure_api.Place(world: azure_api.World(send:, pause:, now:), access: azure_api.Access(token: TOKEN, subscription: SUBSCRIPTION, regions: ["eastus2"]))
}

pure told(status: Int, body = "", headers: Map[Str] = {}) -> Told {
  Told(status:, headers:, body:)
}

pure refusal(status: Int, code: Str, message = "It is so.") -> Told {
  told(status, json.encode({error: {code: code, message: message}}) ?? "")
}

pure state(name: Str) -> Told {
  told(200, f"{{\"properties\": {{\"provisioningState\": \"{name}\"}}}}")
}

proc sent(dir: Path) -> Result[List[Sent], Error] {
  Ok([json.decode(line)?.require(Sent)? for line in (dir / "sent").read_lines()?])
}

pure ending(result: Result[Any, Error]) -> Str {
  match result {
    Ok(_) => "done"
    Err(azure_api.AzureError.Refused {codes, doubt}) => if doubt { f"{codes.join("/")}, in doubt" } else { codes.join("/") }
    Err(azure_api.AzureError.Unsure) => "unsure"
    Err(failure) => failure.message
  }
}

type Case = {answers: List[Told], again: Bool, tries: Int, ends: Str}

proc begun(dir: Path, answers: List[Told], again: Bool) -> Result[Any, Error] {
  (dir / "answers").write(json.encode(answers)?)
  env ({IAC_FAKE_ANSWERS: dir}) { Ok(azure_api.decoded("it", azure_api.begin(place(), "it", "PUT", PATH, body: {location: "eastus2"}, again:)?.body)?) }
}

test an_answer_says_whether_it_was_done { |ctx|
  let done = told(200, "{}")
  let lost = told(0)
  let slower = refusal(429, "TooManyRequests")
  let broken = refusal(500, "InternalServerError")
  let full = refusal(409, "SkuNotAvailable")
  for case in [
    Case([done], false, 1, "done"),
    Case([told(204)], false, 1, "done"),
    Case([slower, slower, done], false, 3, "done"),
    Case([slower], false, 6, "TooManyRequests"),
    Case([told(429, "", {"retry-after": "4000"}), done], true, 1, ""),
    Case([lost], false, 1, "unsure"),
    Case([lost], true, 6, "unsure"),
    Case([lost, done], true, 2, "done"),
    Case([broken], false, 1, "unsure"),
    Case([broken, done], true, 2, "done"),
    Case([told(408), done], true, 2, "done"),
    Case([told(502, "<html>Bad gateway</html>")], false, 1, "unsure"),
    Case([told(400, "what?")], false, 1, "unsure"),
    Case([full], true, 1, "SkuNotAvailable"),
    # An earlier try may have done it, whatever the last one says.
    Case([lost, full], true, 2, "SkuNotAvailable, in doubt"),
    Case([lost, slower], true, 6, "TooManyRequests, in doubt"),
    # It was done, but what it says is lost.
    Case([told(200, "{\"a\":")], true, 1, "unsure"),
  ] {
    let dir = test.temp_dir(ctx)?
    let found = ending(begun(dir, case.answers, case.again))
    assert [found, f"{sent(dir)?.len()}"] == [case.ends, f"{case.tries}"]
  }
}

test it_waits_as_long_as_azure_asks_and_longer_each_time { |ctx|
  let dir = test.temp_dir(ctx)?
  let _ = begun(dir, [told(429, "", {"retry-after": "17"}), refusal(429, "TooManyRequests"), told(200)], true)?
  assert (dir / "pauses").read_lines()? == ["17000", "1000"]
}

test a_request_carries_its_version_and_its_token_and_no_message_has_that { |ctx|
  let dir = test.temp_dir(ctx)?
  if let Err(failure) = begun(dir, [refusal(403, "AuthorizationFailed", message: f"The token {TOKEN} may not.\nMore of it: {TOKEN}")], true) {
    assert "may not" in failure.message and TOKEN not in failure.message
  } else { fail "it was not refused" }
  let one = sent(dir)?[0]
  assert one.method == "PUT" and one.url == f"https://management.azure.com{PATH}?api-version=2025-01-02" and one.headers.get("authorization")? == f"Bearer {TOKEN}"
  assert one.headers.get("content-type")? == "application/json" and one.body == "{\"location\":\"eastus2\"}"
  for how in [told(0), told(500, TOKEN), told(200, TOKEN)] {
    let other = test.temp_dir(ctx)?
    if let Err(failure) = begun(other, [how], true) { assert TOKEN not in failure.message and "management" not in failure.message } else { fail "it was understood" }
  }
}

type Change = {answers: List[Told], ends: Str}

test a_change_that_goes_on_comes_to_one_of_its_ends { |ctx|
  let accepted = told(202, "", OPERATION)
  let later = told(202, "", RESULT)
  let going = told(200, "{\"status\": \"InProgress\"}", {"retry-after": "3"})
  for case in [
    Change([accepted, going, going, told(200, "{\"status\": \"Succeeded\"}")], "done"),
    Change([accepted, told(200, "{\"status\": \"Failed\", \"error\": {\"code\": \"DiskFailed\", \"message\": \"no\"}}")], "Failed/DiskFailed"),
    Change([accepted, told(200, "{\"status\": \"Canceled\"}")], "Canceled"),
    Change([accepted, refusal(404, "NotFound")], "unsure"),
    Change([accepted, told(0)], "unsure"),
    Change([accepted, told(0), told(200, "{\"status\": \"Succeeded\"}")], "done"),
    Change([accepted, going], "unsure"),
    Change([later, later, told(200, "{\"it\": 1}")], "done"),
    Change([later, refusal(409, "Conflict")], "unsure"),
    Change([told(200)], "done"),
    Change([state("Succeeded")], "done"),
    Change([state("Creating"), state("Creating"), state("Succeeded")], "done"),
    Change([state("Creating"), told(200, "{\"properties\": {\"provisioningState\": \"Failed\", \"error\": {\"code\": \"A\", \"details\": [{\"code\": \"B\"}]}}}")], "Failed/A/B"),
    Change([state("Creating"), state("Canceled")], "Canceled"),
    Change([state("Creating")], "unsure"),
    Change([refusal(409, "Conflict")], "Conflict"),
  ] {
    let dir = test.temp_dir(ctx)?
    (dir / "answers").write(json.encode(case.answers)?)
    env ({IAC_FAKE_ANSWERS: dir}) { assert ending(azure_api.change(place(), "it", "PUT", PATH, body: {location: "eastus2"})) == case.ends }
  }
}

test every_page_is_read_and_a_list_without_an_end_is_no_answer { |ctx|
  let dir = test.temp_dir(ctx)?
  let next = "https://management.azure.com/next?page=2"
  (dir / "answers").write(json.encode([told(200, f"{{\"value\": [1, 2], \"nextLink\": \"{next}\"}}"), told(200, "{\"value\": [3]}")])?)
  env ({IAC_FAKE_ANSWERS: dir}) { assert azure_api.pages(place(), "it", PATH)?.len() == 3 }
  assert sent(dir)?[1].url == next
  let endless = test.temp_dir(ctx)?
  (endless / "answers").write(json.encode([told(200, f"{{\"value\": [1], \"nextLink\": \"{next}\"}}")])?)
  env ({IAC_FAKE_ANSWERS: endless}) { if let Err(failure) = azure_api.pages(place(), "it", PATH) { assert "does not end" in failure.message } else { fail "it was read" } }
}

test a_token_goes_only_to_azure { |_|
  let {send: really, ..} = azure_api.real()
  let secret = [azure_api.Header(name: "authorization", value: f"Bearer {TOKEN}")]
  for url in [
    "https://management.azure.com.example.org/", "http://management.azure.com/", "https://example.org/", "https://prices.azure.com/api", "https://x.blob.core.windows.net/y",
    "https://management.azure.com@example.org/",
  ] {
    if let Err(failure) = really("GET", url, secret, b"") { assert failure is azure_api.AzureError.Invalid } else { fail f"it went to {url}" }
  }
}

test the_reason_is_found_inside_other_errors { |_|
  let inner = json.encode({error: {code: "AllocationFailed", message: "No room."}})?
  let found = azure_api.problem({code: "DeploymentFailed", message: "See details.", details: [{code: "Conflict", message: inner}]})
  assert found.codes == ["DeploymentFailed", "Conflict", "AllocationFailed"] and found.message == "No room."
}

test an_id_is_always_the_same_and_has_azures_form { |_|
  assert azure_login.is_id(azure_api.id_of("x")) and azure_api.id_of("x") == azure_api.id_of("x") and azure_api.id_of("x") != azure_api.id_of("y")
}

test a_subscription_that_is_missing_does_not_say_that_things_are { |_|
  let gone = azure_api.AzureError.Refused("m", codes: ["SubscriptionNotFound"], status: 404, doubt: false)
  let missing = azure_api.AzureError.Refused("m", codes: ["ResourceNotFound"], status: 404, doubt: false)
  assert !azure_api.is_missing(gone) and azure_api.is_missing(missing)
}
