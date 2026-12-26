##! Make the user and the roles at AWS that docs/aws.md needs. The owner runs this once, and again when inventory/cloud/aws-access.json changes.

use lib.aws_api
use lib.aws_bootstrap
use lib.aws_keys

const USAGE = """usage: aws_bootstrap.xsh plan|apply REGION[,REGION...] [spot]

  plan   show what is missing for the user iac-compute and the roles iac-compute and iac-compute-end; changes nothing
  apply  do that, keep the user's key in ~/.local/state/iac/aws/compute.json, and see that it can take on its role

REGIONs are those in which machines may be started. With `spot`, Spot instances are offered too; an account must allow them.
The owner's access comes from AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY and AWS_SESSION_TOKEN, and is not kept. No key is printed.
Both can be repeated. Nothing is deleted.
Exit status: 0 success, 1 failure, 2 usage error.
Example: bootstrap/pinned xsh tools/aws_bootstrap.xsh -- plan us-east-2"""

proc perform(applying: Bool, regions: List[Str], spot: Bool) {
  let world = aws_api.real()
  let owner = aws_keys.from_environment()?
  return Err(aws_api.AwsError.Invalid("AWS_ACCESS_KEY_ID is not set")) when owner == null
  let setup = aws_bootstrap.prepared(world, owner, p"inventory/cloud/aws-access.json".read_text()?, regions, spot)?
  let plan = aws_bootstrap.missing(setup)?
  for line in aws_bootstrap.lines(setup, plan)? { print $line }
  if applying {
    aws_bootstrap.apply(setup, plan)
    print "done: the key can take on its role"
  }
}

if args.len() not in [2, 3] or args[0] not in ["plan", "apply"] or (args.len() == 3 and args[2] != "spot") {
  eprint $USAGE
  exit 2
}
if let Err(failure) = perform(args[0] == "apply", args[1].split(","), args.len() == 3) {
  eprint f"aws-bootstrap: {failure.message}"
  exit 1
}
