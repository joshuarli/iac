use tailnet_key

# A name that a machine of somebody else, or one that was not made here, cannot have.
proc status(tags: Str, created = "2026-12-26T07:40:28.579189053Z") -> Result[Str, Error] {
  Ok(r"""{"BackendState": "Running", "Peer": {"nodekey:1": {"ID": "n1", "DNSName": "w-7f3k2m.tail.ts.net.", "Tags": TAGS, "TailscaleIPs": ["100.64.0.9", "fd7a::9"], "Created": "CREATED", "Online": true, "HostName": "claimed"}}}""".replace("TAGS", with: tags).replace("CREATED", with: created))
}

test a_key_is_for_one_worker_only {
  let made = json.encode(tailnet_key.wanted("w-7f3k2m"))?
  for part in ["\"reusable\":false", "\"ephemeral\":true", "\"preauthorized\":true", "\"tags\":[\"tag:cloud-worker\"]", "\"expirySeconds\":600"] { assert part in made, part }
}

test only_nodes_with_the_tag_are_leased_machines {
  let found = tailnet_key.parse(status("[\"tag:cloud-worker\"]")?)?
  assert found.len() == 1 and found[0].name == "w-7f3k2m" and found[0].address == "100.64.0.9" and found[0].created == 1798270828 and found[0].online
  for tags in ["null", "[]", "[\"tag:other\"]", "[\"tag:cloud-worker\", \"tag:other\"]"] { assert tailnet_key.parse(status(tags)?)? == [], tags }
  assert tailnet_key.parse(r"""{"BackendState": "Stopped", "Peer": null}""") is Err(_)
}

test a_missing_client_says_what_to_make_and_where_to_put_it { |ctx|
  for script in ["exit 1", "exit 0", "echo tskey-auth-something"] {
    (ctx.temp_root / "vault").write(f"#!/bin/sh\n{script}\n", mode: 0o700)
    env ({PATH: f"{ctx.temp_root}:/bin:/usr/bin"}) {
      match tailnet_key.access() {
        Ok(_) => { fail "there is no client" }
        Err(failure) => { assert tailnet_key.CLIENT in failure.message and "tskey-auth-something" not in failure.message }
      }
    }
  }
}
