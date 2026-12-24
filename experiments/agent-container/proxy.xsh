##! The proxy of a paid run. Start it as: vault NAME -- xsh proxy.xsh -- NAME SOCKET LEDGER SECONDS

use gateway

cli main(name: Str, socket: Path, ledger: Path, seconds: Int) {
  gateway.serve(gateway.Gateway(socket:, ledger:, upstream: "https://ai-gateway.vercel.sh", key: env.get(name)?, seconds:))
}
