test the_stats_producer_is_the_pinned_copy {
  let pin = p"lib/stats_producer.lock".read_text()?.fields()
  assert pin.len() == 2 and rx"^[0-9a-f]{40}$".matches(pin[0])
  assert hash.sha256(p"lib/stats_producer.xsh")?.hex() == pin[1], "copy lib/stats_producer.xsh from Stats again"
}
