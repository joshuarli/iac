##! Take a data directory back to what boxes 0.4.0 can read, for the way back from 0.5.0. Usage: downgrade.xsh DATA
##!
##! It deletes the receipts and nothing else. Remove stats.json first: a job that boxes 0.5.0 started would otherwise use the
##! newer format again when it ends.

proc downgrade(data: Path) -> Result[Unit, Error] {
  fail f"remove {data}/stats.json first" when (data / "stats.json").exists()?
  with db = sqlite.open(data / "state.sqlite", mode: .ReadWrite)? {
    db.begin(mode: .Immediate)?
    fail "this is not the record of boxes 0.5.0" when db.query("PRAGMA user_version")?.rows[0][0] != 5
    for statement in [
      "DROP TABLE receipts", "DROP TABLE receipt_totals", "ALTER TABLE jobs DROP COLUMN state", "ALTER TABLE jobs DROP COLUMN status",
      "ALTER TABLE jobs DROP COLUMN ended_ms", "UPDATE operations SET kind = 'new' WHERE kind = 'new --snapshot'", "PRAGMA user_version = 4",
    ] { let _ = db.execute(statement)? }
    db.commit()?
  }?
  Ok()
}

match downgrade(Path(args[0])) {
  Ok(_) => exit 0
  Err(failure) => {
    eprint f"downgrade: {failure.message}"
    exit 1
  }
}
