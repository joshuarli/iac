##! The commands of boxes that lease machines, with the pretended provider. Usage: IAC_FAKE_COMPUTE=DIRECTORY xsh tests/support/leases.xsh -- COMMAND...

use boxes.lib.options
use lib.compute_command
use tests.support.fake_provider

match options.parse_request(args) {
  options.Lease(called) => { exit compute_command.run_command(fake_provider.setup()?, compute_command.Called(called.name, called.operands, called.flags))? }
  options.Misuse(message) => {
    eprint $message
    exit 2
  }
  else => { exit 2 }
}
