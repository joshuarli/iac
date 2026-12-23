use limits
use options

pure refusal(words: List[Str]) -> Str {
  match options.parse_invocation(words, "").request {
    options.Misuse(message) => message
    else => "accepted"
  }
}

pure asks_for_help(words: List[Str]) -> Bool {
  match options.parse_request(words) {
    options.Help => true
    else => false
  }
}

test every_documented_example_parses {
  for command in options.COMMANDS {
    let words = command.example.split(" ")
    assert words[0] == "boxes"
    assert refusal(words[1..]) == "accepted"
  }
}

test the_reference_documents_every_command_and_flag {
  let text = options.reference()
  for command in options.COMMANDS {
    assert f"boxes {command.name}" in text
    for operand in command.operands { assert operand.help in text }
    for flag in command.flags { assert flag.help in text }
    for variable in command.environment { assert variable.help in text }
  }
  assert "Maintained by Joshua Li: https://github.com/joshuarli/boxes" in text
}

test help_wins_over_other_arguments {
  assert asks_for_help([]) and asks_for_help(["-h"]) and asks_for_help(["--help"])
  match options.parse_request(["doctor", "--bogus", "-h"]) {
    options.CommandHelp(name) => { assert name == "doctor" }
    else => { test.fail("doctor -h did not ask for help") }
  }
}

test values_and_the_end_of_options_follow_the_usual_forms {
  match options.parse_request(["new", "--template=native", "--", "box"]) {
    options.New(selected) => { assert selected == options.NewOptions(name: "box", template: "native", snapshot: "", full_copy: false) }
    else => { test.fail("new was not accepted") }
  }
  assert refusal(["rm", "box", "--discard=yes"]) == "rm: --discard takes no value"
  assert refusal(["rm", "--", "--discard", "box"]) == "rm: unexpected argument box"
}

test unknown_and_repeated_arguments_are_refused {
  assert refusal(["frobnicate"]) == "unknown command or option frobnicate"
  assert refusal(["doctor", "--bogus"]) == "doctor: unexpected argument --bogus"
  assert refusal(["doctor", "--json", "--json"]) == "doctor: --json is given twice"
  assert refusal(["new", "box"]) == "new: needs either --template TEMPLATE or --snapshot SNAPSHOT"
  assert refusal(["new", "box", "--template"]) == "new: --template needs TEMPLATE"
  assert refusal(["new", "box", "--template", "native", "--snapshot", "s"]) == "new: needs either --template TEMPLATE or --snapshot SNAPSHOT"
  assert refusal(["new", "box", "--template", "native", "--full-copy"]) == "new: --full-copy needs --snapshot SNAPSHOT"
  assert refusal(["fork", "box"]) == "fork: needs either --name NEW_NAME or --count N"
  assert refusal(["fork", "box", "--name", "a", "--count", "2"]) == "fork: needs either --name NEW_NAME or --count N"
  assert refusal(["fork", "box", "--count", "0"]) == "fork: --count must be a positive number, not 0"
  assert refusal(["snapshot", "save", "box"]) == "snapshot save: missing --name SNAPSHOT"
  assert refusal(["new", "box", "--template", "native", "--snapshot", ""]) == "new: --snapshot needs SNAPSHOT"
  assert refusal(["fork", "box", "--name="]) == "fork: --name needs NEW_NAME"
  assert refusal(["rm"]) == "rm: missing NAME"
  assert refusal(["inspect", "a", "b"]) == "inspect: unexpected argument b"
  assert refusal(["exec", "box", "true"]) == "exec: unexpected argument true"
  assert refusal(["exec", "box", "--"]) == "exec: missing -- COMMAND"
}

test exec_takes_limits_that_are_positive_numbers {
  match options.parse_request(["exec", "--timeout", "5", "--max-output=100", "box", "--", "true"]) {
    options.Exec(selected) => { assert selected == options.ExecOptions(name: "box", argv: ["true"], bounds: limits.Limits(seconds: 5, bytes: 100)) }
    else => { test.fail("exec with limits was not accepted") }
  }
  match options.parse_request(["exec", "box", "--", "true", "--timeout", "5"]) {
    options.Exec(selected) => { assert !limits.any(selected.bounds) and selected.argv == ["true", "--timeout", "5"] }
    else => { test.fail("exec was not accepted") }
  }
  assert refusal(["exec", "--timeout", "0", "box", "--", "true"]) == "exec: --timeout must be a positive number of seconds, not 0"
  assert refusal(["exec", "--max-output", "1k", "box", "--", "true"]) == "exec: --max-output must be a positive number of bytes, not 1k"
  assert refusal(["exec", "--detach", "--timeout", "5", "box", "--", "true"]) == "exec: --timeout and --max-output do not apply to --detach"
  let text = options.reference()
  assert f"after this many seconds, and exit {limits.TIMED_OUT}" in text and f"once it writes more; exit {limits.TOO_MUCH}" in text
}

test the_options_before_a_command_choose_where_and_under_which_id_it_runs {
  let plain = options.parse_invocation(["ls", "--json"], "far")
  assert plain.host == "far" and plain.operation == "" and plain.words == ["ls", "--json"]
  let full = options.parse_invocation(["--operation", "0123456789abcdef", "--host=near", "fork", "box", "--count", "2"], "far")
  assert full.host == "near" and full.operation == "0123456789abcdef" and full.words == ["fork", "box", "--count", "2"]
  assert refusal(["--host"]) == "--host needs HOST" and refusal(["--host=", "ls"]) == "--host needs HOST"
  assert refusal(["--host", "-oProxyCommand=x", "ls"]) == "HOST must not start with a hyphen"
  assert "16 lowercase hexadecimal" in refusal(["--operation", "../x", "rm", "box"])
  assert "changes something" in refusal(["--operation", "0123456789abcdef", "ls"])
  match options.parse_invocation(["--operation", "0123456789abcdef", "rm", "-h"], "").request {
    options.CommandHelp(name) => { assert name == "rm" }
    else => { test.fail("rm -h did not ask for help") }
  }
  assert "needs --host" in refusal(["forward", "box", "80:80"])
  for ports in ["80", "80:", "80:0", "80:65536", "1:2:3", "a:b"] { assert "two port numbers" in refusal(["--host", "far", "forward", "box", ports]) }
}
