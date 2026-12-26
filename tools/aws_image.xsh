##! Make an image at AWS of a raw disk. See docs/aws.md.

use lib.aws_api
use lib.aws_image
use lib.aws_keys

const USAGE = """usage: aws_image.xsh upload DISK ARCH [REGION]

Makes an image of DISK, a raw disk that starts with UEFI, and prints its ID and its name. ARCH is x86_64 or aarch64. REGION is one
of those in the key file; without it, the image is made in the first of them. The same disk is not uploaded twice, and an upload
that was interrupted is repeated from the start; what it left is deleted then. Access is that of docs/aws.md.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/aws_image.xsh -- upload disk.raw x86_64"""

proc uploaded(disk: Path, arch: Str, region: Str) -> Result[aws_image.Image, Error] {
  let world = aws_api.real()
  let access = aws_keys.access(world)?
  let chosen = if region == "" { access.regions[0] } else { region }
  return Err(aws_api.AwsError.Invalid(f"{chosen} is not one of the regions that are used: {access.regions.join(", ")}")) unless chosen in access.regions
  aws_image.upload(aws_api.Place(world:, access:, region: chosen), disk, arch)
}

if args.len() not in [3, 4] or args[0] != "upload" {
  eprint $USAGE
  exit 2
}
match uploaded(fp"{args[1]}", args[2], if args.len() == 4 { args[3] } else { "" }) {
  Ok(image) => print f"{image.id} {image.name}"
  Err(failure) => {
    eprint f"aws-image: {failure.message}"
    exit 1
  }
}
