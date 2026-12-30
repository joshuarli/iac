use smol

test smol_configured_capacity_not_average_usage {
  assert smol.compute_hourly(0, 0) == 20000000
  assert smol.compute_hourly(2, 4096) == 150000000
  assert smol.compute_hourly(8, 16384) == 580000000
  assert smol.disk_hourly(0) == 0
  assert smol.disk_hourly(1) == 119048
  assert smol.disk_hourly(200) > smol.disk_hourly(100)
}

test smol_account_uses_effective_not_advertised_limits {
  let answer = json.decode("{\"effectiveMaxCpus\":2,\"effectiveMaxMemoryMb\":5000,\"effectiveMaxDiskGb\":20,\"effectiveMaxMachines\":20,\"effectiveMaxConcurrentMachines\":1,\"runningMachines\":0}")?
  let limits = smol.limits_of(answer)?
  assert limits.effectiveMaxCpus == 2 and limits.effectiveMaxConcurrentMachines == 1
  assert smol.limits_of(json.decode("{}")?) is Err(_)
}
