##! The proxy with another provider: xsh proxy_to_fake.xsh -- UPSTREAM SOCKET LEDGER SECONDS, with the key in BOX31_KEY.

use gateway

cli main(upstream: Str, socket: Path, ledger: Path, seconds: Int) {
  gateway.serve(gateway.Gateway(socket:, ledger:, upstream:, key: env.get("BOX31_KEY")?, seconds:))
}
