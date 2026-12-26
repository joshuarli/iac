##! Make an image at Azure of a raw disk. See docs/azure.md.

use lib.azure_api
use lib.azure_image
use lib.azure_login

const USAGE = """usage: azure_image.xsh upload DISK ARCH

Makes an image of DISK, a raw disk that starts with UEFI, and prints its name. ARCH is x86_64 or aarch64. The image is in every
region of the key file. The same disk is not uploaded twice, and an upload that was interrupted is repeated from the start; what
it left is deleted then. Access is that of docs/azure.md.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/azure_image.xsh -- upload disk.raw x86_64"""

proc uploaded(disk: Path, arch: Str) -> Result[Str, Error] {
  let world = azure_api.real()
  azure_image.upload(azure_api.Place(world:, access: azure_login.access(world)?), disk, arch)
}

if args.len() != 3 or args[0] != "upload" {
  eprint $USAGE
  exit 2
}
match uploaded(fp"{args[1]}", args[2]) {
  Ok(image) => print $image
  Err(failure) => {
    eprint f"azure-image: {failure.message}"
    exit 1
  }
}
