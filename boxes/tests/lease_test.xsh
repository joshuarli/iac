use options
use support

pure understood(words: Str) -> options.LeaseOptions? {
  if let .Lease(found) = options.parse_request(words.split(" ")) {
    found
  } else {
    null
  }
}

test a_lease_says_what_for_how_long_and_for_how_much {
  let found = understood("acquire --on-demand --arch amd64 --cpus 16 --ttl 60m --max-cost 5USD --campaign first")
  assert found != null and found.name == "acquire" and found.flags["--on-demand"] == "" and found.flags["--ttl"] == "60m" and found.flags["--max-cost"] == "5USD"
  for missing in ["--ttl 60m", "--max-cost 5USD", "--campaign first", "--arch amd64", "--cpus 16"] {
    let words = "acquire --spot --arch amd64 --cpus 16 --ttl 60m --max-cost 5USD --campaign first".replace(f" {missing}", with: "")
    assert understood(words) == null, missing
  }
  assert understood("credits")?.name == "credits" and understood("credits record --provider aws --amount 1USD --expires 2027-01-31 --who a --source b")?.name == "credits record"
  assert understood("renew w-7f3k2m --ttl 4h")?.operands == ["w-7f3k2m"] and understood("release") == null
  # Nothing is sent again by itself when a connection is lost.
  assert options.transport(options.parse_request(["gc"])) == .Attached
}

test boxes_starts_the_program_of_its_checkout_or_says_that_there_is_none { |ctx|
  let data = support.data_directory(ctx.temp_root)?
  let refused = support.boxes(data, ["costs", "--month", "2026-13"])?
  assert refused.code == 2 and "--month must be a month" in refused.stderr
  let alone = support.with_engine(ctx.temp_root)?
  let missing = support.boxes_of(alone, data, ["hosts"])?
  assert missing.code == 1 and "a checkout of the whole repository" in missing.stderr
}
