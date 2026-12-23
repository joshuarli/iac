use doctor

proc fake_ssh(dir: Path, remote: Str) -> Result[Path, Error] {
  let tool = dir / "ssh"
  tool.write(f"#!/bin/sh\n[ \"$1\" = -V ] && {{ echo OpenSSH_fake >&2; exit 0; }}\n{remote}\n")?
  tool.chmod(0o755)?
  Ok(tool)
}

pure outcomes(report: doctor.Report) -> List[Str] {
  [if check.ok { f"{check.name} ok" } else { f"{check.name} failed" } for check in report.checks]
}

test a_healthy_host_passes_every_check {
  tempdir dir {
    let report = doctor.examine(fake_ssh(dir, "[ \"$1 $2\" = '-F none' ] || exit 255; printf 'boxes began\\nboxes 0.3.0\\n\\nboxes ended 0\\n'")?, "far", "boxes 0.3.0")
    assert report.ok
    assert outcomes(report) == ["ssh ok", "host ok", "host-boxes ok"]
  }
}

test an_unreachable_host_is_not_reported_as_missing_boxes {
  tempdir dir {
    let report = doctor.examine(fake_ssh(dir, "echo 'no route to host' >&2; exit 255")?, "far", "boxes 0.3.0")
    assert !report.ok
    assert outcomes(report) == ["ssh ok", "host failed"]
    assert report.checks[1].detail == "far: no route to host"
  }
}

test a_host_without_boxes_is_reachable_but_unhealthy {
  tempdir dir {
    let report = doctor.examine(fake_ssh(dir, f"for last; do :; done; HOME={dir} PATH=/usr/bin:/bin sh -c \"$last\"")?, "far", "boxes 0.3.0")
    assert !report.ok
    assert outcomes(report) == ["ssh ok", "host ok", "host-boxes failed"]
    assert "not installed here" in report.checks[2].detail
  }
}

test without_a_host_no_host_is_contacted {
  tempdir dir {
    let contacted = dir / "contacted"
    let report = doctor.examine(fake_ssh(dir, f"touch {contacted}")?, "", "boxes 0.3.0")
    assert report.ok and outcomes(report) == ["ssh ok"]
    assert !contacted.exists()?
  }
}

test a_missing_ssh_stops_before_the_host_checks {
  tempdir dir {
    let report = doctor.examine(dir / "absent", "far", "boxes 0.3.0")
    assert !report.ok and outcomes(report) == ["ssh failed"]
    assert "make -C boxes setup" in doctor.render(report)
  }
}
