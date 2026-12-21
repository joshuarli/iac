use inventory
use transport

proc hosts() [fs, error] -> Result[Map[inventory.Host]] {
  Ok(inventory.load(fs.cwd()?)?.hosts)
}

pure local_host(host: inventory.Host) -> inventory.Host {
  {...host, transport: "local", ssh: null, elevate: "none"}
}

pure plan_error(result: Result[transport.Plan, transport.TransportError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => error.message
  }
}

pure argv_error(result: Result[List[Str], transport.TransportError]) -> Str {
  match result {
    Ok(_) => ""
    Err(error) => error.message
  }
}

test shell_words_are_quoted_only_when_needed {
  assert transport.quote("") == "''"
  assert transport.quote("abc/def-1.2:x@y%z+w=v,u") == "abc/def-1.2:x@y%z+w=v,u"
  assert transport.quote("a b'c") == "'a b'\"'\"'c'"
  assert transport.join(["doas", "-n", "sh", "-c", "umask 077; cat > /x"]) == "doas -n sh -c 'umask 077; cat > /x'"
}

test ssh_run_pipes_stdin_without_arguments {
  let all = hosts()?
  let plan = transport.run_plan(all, all.get("lisa")?, "cat", "synthetic-token", "/home/u")?
  assert plan.stdin == bytes.from_text("synthetic-token")
  assert "synthetic-token" not in plan.argv.join(" ")
  assert plan.argv[0] == "ssh" and plan.argv[plan.argv.len() - 1] == "doas -n sh -c cat"
}

# The inventory as a remote controller sees it: threadripper is a direct ssh host.
proc remote_controller_hosts() [fs, error] -> Result[Map[inventory.Host]] {
  var all = hosts()?
  all["threadripper"] = {...all.get("threadripper")?, transport: "ssh", ssh: "josh@threadripper"}
  Ok(all)
}

test guest_ssh_uses_placement_loopback_without_proxy {
  let all = remote_controller_hosts()?
  let guest = all.get("stats-recovery-vm")?
  let direct: inventory.Host = {...guest, runner: guest.placement, jump: null}
  let plan = transport.run_plan(all, direct, "hostname", null, "/home/u")?
  let at = [index for index in range(plan.argv.len()) if plan.argv[index] == "--"][0]
  assert plan.argv[at + 1] == "josh@threadripper"
  let inner = plan.argv[plan.argv.len() - 1]
  assert "ProxyCommand=none" in inner and "StrictHostKeyChecking=yes" in inner and "root@127.0.0.1" in inner
  assert " -J " not in inner
  let through: inventory.Host = {...guest, jump: "lisa"}
  let jumped = transport.guest_command(all, through, "hostname")?
  assert " -J " in jumped[jumped.len() - 1]
}

test upload_commands {
  let all = remote_controller_hosts()?
  let lisa = transport.upload_command(all, all.get("lisa")?, "/home/josh/.cache/ownership/release.tar", "/home/u")?
  assert lisa[0] == "ssh" and lisa[lisa.len() - 3] == "--" and lisa[lisa.len() - 2] == "josh@lisa"
  assert lisa[lisa.len() - 1] == "doas -n sh -c 'umask 077; cat > /home/josh/.cache/ownership/release.tar'"
  let primary = all.get("stuff-primary")?
  let configured = transport.upload_command(all, primary, "/tmp/release.tar", "/home/u")?
  let at = [index for index in range(configured.len()) if configured[index] == "-F"][0]
  assert configured[at + 1] == transport.expand(primary.ssh_config ?? "", "/home/u")
  assert configured[configured.len() - 2] == "stuff-primary"
  assert configured[configured.len() - 1] == "sh -c 'umask 077; cat > /tmp/release.tar'"
  let guest = transport.upload_command(all, all.get("stats-recovery-vm")?, "/home/josh/.cache/release.tar", "/home/u")?
  let inner = guest[guest.len() - 1]
  assert "StrictHostKeyChecking=yes" in inner and "root@127.0.0.1" in inner and "umask 077; cat > /home/josh/.cache/release.tar" in inner
  assert argv_error(transport.upload_command(all, all.get("lisa")?, "release.tar", "/home/u")) == "lisa: upload destination must be absolute"
  assert argv_error(transport.download_command(all, all.get("lisa")?, "backup.tar", "/home/u")) == "lisa: download source must be absolute"
  let download = transport.download_command(all, all.get("lisa")?, "/var/lib/app/backup.tar", "/home/u")?
  assert "cat -- /var/lib/app/backup.tar" in download[download.len() - 1]
}

test local_controller_elevates_with_the_record {
  let all = hosts()?
  let controller = all.get("threadripper")?
  assert controller.transport == "local" and controller.elevate == "doas" and controller.ssh == null
  let plan = transport.run_plan(all, controller, "cat", "synthetic-token", "/home/u")?
  assert plan.argv == ["doas", "-n", "sh", "-c", "cat"] and plan.stdin == bytes.from_text("synthetic-token")
  let sudo: inventory.Host = {...controller, elevate: "sudo"}
  assert transport.run_plan(all, sudo, "id", null, "/home/u")?.argv == ["sudo", "-n", "sh", "-c", "id"]
  let plain: inventory.Host = {...controller, elevate: "root"}
  assert transport.run_plan(all, plain, "id", null, "/home/u")?.argv == ["sh", "-c", "id"]
  let upload = transport.upload_command(all, controller, "/etc/stats-edge/x file", "/home/u")?
  assert upload == ["doas", "-n", "sh", "-c", "umask 077; cat > '/etc/stats-edge/x file'"]
  let download = transport.download_command(all, controller, "/etc/stats-edge/x", "/home/u")?
  assert download == ["doas", "-n", "sh", "-c", "cat -- /etc/stats-edge/x"]
  assert argv_error(transport.upload_command(all, controller, "x", "/home/u")) == "threadripper: upload destination must be absolute"
  assert argv_error(transport.download_command(all, controller, "x", "/home/u")) == "threadripper: download source must be absolute"
  let odd: inventory.Host = {...controller, elevate: "pkexec"}
  assert plan_error(transport.run_plan(all, odd, "id", null, "/home/u")) == "threadripper: unsupported elevation 'pkexec'"
}

test guest_behind_the_local_controller_runs_ssh_from_a_local_shell {
  let all = hosts()?
  let guest = all.get("stats-recovery-vm")?
  let argv = transport.guest_command(all, guest, "rc-service stats status")?
  assert argv.len() == 3 and argv[0] == "sh" and argv[1] == "-c"
  let inner = argv[2]
  assert inner.starts_with("ssh -o BatchMode=yes -o ConnectTimeout=10 -o ProxyCommand=none -i /etc/stats-edge/ssh/deploy ")
  assert "-o HostKeyAlias=stats-native-rehearsal" in inner and "-o UserKnownHostsFile=/etc/stats-edge/ssh/known_hosts" in inner
  assert "StrictHostKeyChecking=yes" in inner and "-p 49177 root@127.0.0.1" in inner
  assert inner.ends_with(" root@127.0.0.1 " + transport.quote("sh -c 'rc-service stats status'"))
  assert "josh@threadripper" not in inner
  let plan = transport.run_plan(all, guest, "cat", "synthetic-token", "/home/u")?
  assert plan.argv[0] == "sh" and "synthetic-token" not in plan.argv.join(" ") and plan.stdin == bytes.from_text("synthetic-token")
  let upload = transport.upload_command(all, guest, "/opt/stats-node/release.tar", "/home/u")?
  assert upload[0] == "sh" and upload[1] == "-c" and "umask 077; cat > /opt/stats-node/release.tar" in upload[2]
  let download = transport.download_command(all, guest, "/opt/stats-node/release.tar", "/home/u")?
  assert download[0] == "sh" and "cat -- /opt/stats-node/release.tar" in download[2]
  let through: inventory.Host = {...guest, jump: "lisa"}
  assert " -J lisa " in transport.guest_command(all, through, "hostname")?[2]
}

test guest_runner_must_be_ssh_or_local {
  let all = hosts()?
  let guest = all.get("stats-recovery-vm")?
  let configured: inventory.Host = {...guest, runner: "stuff-primary", jump: "lisa"}
  assert argv_error(transport.guest_command(all, configured, "hostname")) == "stats-recovery-vm: guest runner 'stuff-primary' is not a direct ssh or local host"
  let missing: inventory.Host = {...guest, runner: "ghost"}
  assert argv_error(transport.guest_command(all, missing, "hostname")) == "stats-recovery-vm: guest runner 'ghost' is not a direct ssh or local host"
}

test docker_plans {
  let all = hosts()?
  let docker: inventory.Host = {...all.get("lisa")?, transport: "docker", ssh: null, elevate: "none", container: "proof"}
  let plan = transport.run_plan(all, docker, "hostname", null, "/home/u")?
  assert plan.argv == ["docker", "exec", "-i", "proof", "sh", "-s"] and plan.stdin == bytes.from_text("hostname")
  let fed = transport.run_plan(all, docker, "cat", "input", "/home/u")?
  assert fed.argv == ["docker", "exec", "-i", "proof", "sh", "-c", "cat"] and fed.stdin == bytes.from_text("input")
  let bare: inventory.Host = {...docker, container: null}
  assert plan_error(transport.run_plan(all, bare, "hostname", null, "/home/u")) == "lisa: missing container name"
  assert transport.download_command(all, docker, "/state/x", "/home/u")? == ["docker", "exec", "proof", "cat", "--", "/state/x"]
}

test local_transport_runs_uploads_and_downloads { |ctx|
  let dir = test.temp_dir(ctx)?
  let all = hosts()?
  let host = local_host(all.get("lisa")?)
  let echoed = transport.command(all, host, "cat; echo note >&2", stdin: "piped\n")?
  assert echoed.stdout == "piped\n" and echoed.stderr == "note\n"
  match transport.command(all, host, "echo first >&2; echo 'no space left' >&2; exit 3") {
    Ok(_) => assert false, "nonzero exit accepted"
    Err(error) => assert error.message == "lisa: command exited 3: no space left"
  }
  match transport.command(all, host, "sleep 5", timeout: 1) {
    Ok(_) => assert false, "timeout ignored"
    Err(error) => assert error.message == "lisa: timed out after 1s"
  }
  let source = fp"{dir}/release.tar"
  source.write("artifact bytes")?
  transport.upload(all, host, source, f"{dir}/copy.tar")?
  assert fp"{dir}/copy.tar".read_text()? == "artifact bytes"
  transport.download(all, host, f"{dir}/copy.tar", fp"{dir}/back.tar")?
  assert fp"{dir}/back.tar".read_text()? == "artifact bytes"
}

test local_elevation_reaches_the_shell_for_commands_and_copies { |ctx|
  let dir = test.temp_dir(ctx)?
  let bin = fp"{dir}/bin"
  bin.mkdir(parents: true)?
  fp"{bin}/doas".write("#!/bin/sh\necho \"doas $*\" >> \"$DOAS_LOG\"\n[ \"$1\" = -n ] || exit 9\nshift\nexec \"$@\"\n")?
  fp"{bin}/doas".chmod(0o755)?
  let all = hosts()?
  let host = all.get("threadripper")?
  let log = fp"{dir}/doas.log"
  let inherited = env.get("PATH")?
  let search = f"{bin}:{inherited}"
  let source = fp"{dir}/release.tar"
  source.write("artifact bytes")?
  let outcome = env ({PATH: search, DOAS_LOG: f"{log}"}) {
    let said = transport.command(all, host, "cat", stdin: "piped\n")?
    assert said.stdout == "piped\n"
    transport.upload(all, host, source, f"{dir}/copy.tar")?
    transport.download(all, host, f"{dir}/copy.tar", fp"{dir}/back.tar")?
  }?
  assert outcome is Ok(_)
  assert fp"{dir}/back.tar".read_text()? == "artifact bytes"
  assert log.read_text()?.lines() == [
    "doas -n sh -c cat",
    f"doas -n sh -c umask 077; cat > {dir}/copy.tar",
    f"doas -n sh -c cat -- {dir}/copy.tar",
  ]
}

test failed_download_leaves_no_file { |ctx|
  let dir = test.temp_dir(ctx)?
  let bin = fp"{dir}/bin"
  bin.mkdir(parents: true)?
  fp"{bin}/ssh".write("#!/bin/sh\nprintf partial\necho 'cat: no such file' >&2\nexit 1\n")?
  fp"{bin}/ssh".chmod(0o755)?
  let all = hosts()?
  let destination = fp"{dir}/backup"
  let inherited = env.get("PATH")?
  let search = f"{bin}:{inherited}"
  let outcome = env ({PATH: search}) {
    transport.download(all, all.get("lisa")?, "/var/lib/app/backup.tar", destination)
  }?
  match outcome {
    Ok(_) => assert false, "failed download accepted"
    Err(error) => assert error.message == "lisa: command exited 1: cat: no such file"
  }
  assert !destination.exists()?
}
