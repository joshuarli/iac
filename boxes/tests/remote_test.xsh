use remote
use support

type Remote = {client: Path, data: Path, dir: Path}

proc connected(dir: Path) -> Result[Remote, Error] {
  let data = support.data_directory(dir)?
  Ok(Remote(client: support.client(dir)?, data:, dir:))
}

# Run boxes against the pretended host. Its own data directory does not exist, so using it would fail.
proc there(far: Remote, argv: List[Str]) -> Result[support.Outcome, Error] {
  let entry = far.client / "bin/boxes"
  let out = env ({BOXES_HOST: "far", BOXES_DATA: far.dir / "absent"}) { run.capture --text env -u XSH_MODULE_PATH $entry @argv }?
  Ok(support.Outcome(code: out.status.exit_code()?, stdout: out.stdout, stderr: out.stderr))
}

proc succeed(far: Remote, argv: List[Str]) -> Result[Str, Error] {
  let out = there(far, argv)?
  if out.code != 0 { test.fail(f"boxes {argv.join(" ")} exited {out.code}: {out.stderr}") }
  Ok(out.stdout)
}

proc spoil(far: Remote, plan: List[Str]) -> Result[Unit, Error] {
  (far.dir / "plan").write([f"{line}\n" for line in plan].join(""))?
  (far.dir / "calls").write("")?
  Ok()
}

proc calls(far: Remote) -> Result[Int, Error] {
  Ok((far.dir / "calls").read_text()?.lines().len())
}

test commands_act_on_the_host_and_pass_through {
  tempdir dir {
    let far = connected(dir)?
    assert succeed(far, ["new", "box", "--template", "native"])? == ""
    assert succeed(far, ["ls"])? == "box  running  native\n" and support.succeed(far.data, ["ls"])? == "box  running  native\n"
    assert succeed(far, ["exec", "box", "--", "printf", "%s|", "a b", "it's", "$HOME", "", "x\ny", "*"])? == "a b|it's|$HOME||x\ny|*|"
    assert there(far, ["exec", "box", "--", "sh", "-c", "echo no >&2; exit 7"])? == support.Outcome(code: 7, stdout: "", stderr: "no\n")
    let number = succeed(far, ["exec", "--detach", "box", "--", "sh", "-c", "echo hi; exit 9"])?.trim()
    assert there(far, ["jobs", "wait", "box", number])?.code == 9
    assert succeed(far, ["jobs", "logs", "box", number, "-f"])? == "hi\n"
    let missing = there(far, ["rm", "gone"])?
    assert missing.code == 1 and missing.stderr == "boxes: there is no environment gone; see: boxes ls\n"
    spoil(far, [])?
    assert there(far, ["connect", "box"])? == support.Outcome(code: 1, stdout: "", stderr: "boxes: connect needs a terminal\n")
    assert succeed(far, ["--version"])? == "boxes 0.5.0\n" and there(far, ["frobnicate"])?.code == 2 and calls(far)? == 0
  }
}

# Otherwise an older host could misread a command, or answer it in a form that this machine misreads.
test a_host_with_another_version_does_nothing {
  tempdir dir {
    let far = connected(dir)?
    let _ = succeed(far, ["new", "box", "--template", "native"])?
    let entry = far.client / "boxes/lib/release.xsh"
    entry.write(entry.read_text()?.replace("\"0.5.0\"", with: "\"0.6.0\""))?
    for argv in [["rm", "box"], ["ls"], ["exec", "box", "--", "touch", "made"], ["forward", "box", "8080:80"]] {
      let refused = there(far, argv)?
      assert refused.code == 125 and refused.stdout == ""
      assert refused.stderr == "boxes: this machine has boxes 0.5.0, and the command came from 0.6.0. In the older checkout, run: git pull && make -C boxes setup\n"
    }
    assert support.succeed(far.data, ["exec", "box", "--", "ls"])? == ""
    let report = there(far, ["doctor"])?
    assert report.code == 1 and "far has boxes 0.5.0, and this machine has boxes 0.6.0" in report.stdout
  }
}

# A host may still have only the checkout of the time when boxes had a repository of its own.
test a_host_uses_the_iac_checkout_and_else_the_old_one {
  tempdir dir {
    let far = connected(dir)?
    (dir / "home/.local/bin/boxes").remove()?
    for checkout in ["boxes", "iac"] {
      let entry = dir / f"home/repos/{checkout}/bin/boxes"
      entry.parent().mkdir(parents: true)?
      entry.write(f"#!/bin/sh\necho from {checkout}\n")?
      entry.chmod(0o755)?
      assert succeed(far, ["ls"])? == f"from {checkout}\n"
    }
  }
}

test a_command_whose_answer_is_lost_acts_once {
  tempdir dir {
    let far = connected(dir)?
    let full = support.copy_flags(dir)?
    for step in [
      {fault: "lose", argv: ["new", "box", "--template", "native"], answer: ""},
      {fault: "cut", argv: ["fork", "box", "--count", "2"] + full, answer: "box-1\nbox-2\n"},
      {fault: "cut", argv: ["exec", "--detach", "box", "--", "sleep", "300"], answer: "1\n"},
      {fault: "lose", argv: ["jobs", "kill", "box", "1"], answer: ""},
      {fault: "lose", argv: ["ls"], answer: "box  running  native\nbox-1  running  native\nbox-2  running  native\n"},
      {fault: "cut", argv: ["rm", "box-2"], answer: ""},
    ] {
      spoil(far, [step.fault])?
      assert succeed(far, step.argv)? == step.answer and calls(far)? == 2
    }
    assert support.succeed(far.data, ["ls"])?.lines().len() == 2
    assert support.succeed(far.data, ["jobs", "ls", "box"])? == "1  killed 143  sleep 300\n"
  }
}

test a_cut_answer_is_never_taken_for_a_whole_one {
  tempdir dir {
    let tool = dir / "ssh"
    for cut in ["", "boxes began\\nbox-1\\n", "boxes began\\nbox-1\\n\\nboxes ended ", "boxes began\\nbox-1\\n\\nboxes ended 12"] {
      (dir / "calls").write("")?
      tool.write(f"#!/bin/sh\necho call >>'{dir}/calls'\necho boxes connected\n[ $(wc -l <'{dir}/calls') = 2 ] && {{ printf 'boxes began\\nboxes ended 0\\n\\nboxes ended 125\\n'; exit 0; }}\nprintf '{cut}'; exit 255\n")?
      tool.chmod(0o755)?
      let answer = remote.call(tool, "far", ["ls"])?
      assert answer.status == 125 and answer.stdout == "boxes ended 0\n"
    }
  }
}

test a_lasting_failure_says_how_to_learn_the_result {
  tempdir dir {
    let far = connected(dir)?
    let _ = succeed(far, ["new", "box", "--template", "native"])?
    spoil(far, ["lose", "refuse", "lose"])?
    let lost = there(far, ["fork", "box", "--count", "2"] + support.copy_flags(dir)?)?
    assert lost.code == 255 and lost.stdout == "" and calls(far)? == 3 and "lost the connection to far" in lost.stderr
    let advice = lost.stderr.lines()[-1].trim().split(" ")
    assert advice[..4] == ["boxes", "--host", "far", "--operation"]
    assert succeed(far, advice[1..])? == "box-1\nbox-2\n"
    assert support.names(far.data / "environments")?.len() == 3
  }
}

test a_host_that_was_never_reached_is_not_tried_again {
  tempdir dir {
    let far = connected(dir)?
    spoil(far, ["refuse"])?
    let refused = there(far, ["new", "box", "--template", "native"])?
    assert refused.code == 255 and refused.stderr == "boxes: far: ssh: no route to host\n" and calls(far)? == 1
  }
}

# Killing the pretended ssh leaves the host's command running with its output still open, as Tailscale's SSH server does.
test a_host_stops_waiting_when_the_client_is_gone {
  tempdir dir {
    let far = connected(dir)?
    let _ = succeed(far, ["new", "box", "--template", "native"])?
    let number = succeed(far, ["exec", "--detach", "box", "--", "sh", "-c", "echo ready; sleep 300"])?.trim()
    for argv in [["jobs", "logs", "box", number, "-f"], ["jobs", "wait", "box", number]] {
      spoil(far, ["hold"])?
      let entry = far.client / "bin/boxes"
      let script = r""""$@" >/dev/null 2>&1 & p=$!; n=0; while [ ! -s "$D/ssh" ]; do sleep 0.05; n=$((n+1)); [ $n -lt 200 ] || exit 2; done
sleep 1; kill -0 "$(cat "$D/host")" || exit 3; kill -KILL $p "$(cat "$D/ssh")"; wait $p; exit 0"""
      let out = env ({BOXES_HOST: "far", BOXES_DATA: far.dir / "absent", D: dir}) { run.capture --text sh -c $script sh $entry @argv }?
      assert out.status.exit_code()? == 0, out.stderr
      support.disappears(dir / "host")?
      for name in ["ssh", "host"] { (dir / name).remove()? }
    }
    assert succeed(far, ["jobs", "ls", "box"])?.starts_with("1  running")
    let _ = succeed(far, ["stop", "box"])?
  }
}

test forward_binds_this_machine_only_and_needs_a_running_environment {
  tempdir dir {
    let far = connected(dir)?
    let _ = succeed(far, ["new", "box", "--template", "native"])?
    let tunnel = succeed(far, ["forward", "box", "8080:3000"])?
    assert "-L 127.0.0.1:8080:127.0.0.1:3000" in tunnel and "ExitOnForwardFailure=yes" in tunnel
    assert there(far, ["forward", "gone", "8080:3000"])?.code == 1
    let _ = succeed(far, ["stop", "box"])?
    assert "is stopped" in there(far, ["forward", "box", "8080:3000"])?.stderr
  }
}
