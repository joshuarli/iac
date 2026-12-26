##! With which key AWS is asked. The key that lasts may do nothing but take on a role, whose key ends within an hour. No message contains a key.

use aws_api
use aws_sign
use aws_xml
use files

## What is kept between runs, in a file that only its owner can read. `regions` are those that are used, and `spot` is whether the account may start Spot instances.
export type Kept = {account: Str, access_key_id: Str, secret_access_key: Str, regions: List[Str], spot: Bool}

## The role that every request is made with.
export const ROLE = "iac-compute"
const FILE = "compute.json"
const ACCOUNT = rx"^[0-9]{12}$"

## The directory for the key and for what may be remembered of prices and machines.
export proc place() [env, error] -> Result[Path, Error] {
  let home = env.get_or("HOME", "")?
  return Err(aws_api.AwsError.Invalid("HOME is not set")) unless home.starts_with("/")
  Ok(fp"{home}/.local/state/iac/aws")
}

## The file with the key that lasts.
export proc source() [env, error] -> Result[Path, Error] {
  Ok(place()? / FILE)
}

## Write that file, which only its owner can read then.
export proc keep(all: Kept) [env, fs, process, error] -> Result[Unit, Error] {
  let _ = files.write_atomic(place()?, FILE, json.encode(all, pretty: true)? + "\n")?
}

## What is wrong with settings, or an empty text.
export pure mistaken(account: Str, regions: List[Str]) -> Str {
  guard ACCOUNT.matches(account) else { return "the account is not twelve digits" }
  if regions.is_empty() or false in [aws_api.is_region(name) for name in regions] { return "the regions are missing or not names of regions" }
  ""
}

## What is kept, or null if there is nothing.
export proc kept() [env, fs, error] -> Result[Kept?, Error] {
  let file = source()?
  return Ok(null) unless file.exists()
  let info = fs.stat(file, follow_symlinks: false)?
  return Err(aws_api.AwsError.Invalid(f"{file} must be a file that only you can read; run: chmod 600 {file}")) when info.kind != "file" or info.mode % 64 != 0 or info.uid != user.current()?.uid
  # The reason would quote what is in the file.
  guard let found = json.decode(file.read_text()?)?.require(Kept) else { return Err(aws_api.AwsError.Invalid(f"{file} is not what tools/aws_bootstrap.xsh writes")) }
  let wrong = mistaken(found.account, found.regions)
  return Err(aws_api.AwsError.Invalid(f"{file}: {wrong}")) when wrong != ""
  Ok(found)
}

pure given(answer: Any) -> Result[aws_sign.Keys, aws_api.AwsError] {
  let found = aws_xml.at(answer, "AssumeRoleResult/Credentials")
  let keys = aws_sign.Keys(id: aws_xml.text_at(found, "AccessKeyId"), secret: aws_xml.text_at(found, "SecretAccessKey"), token: aws_xml.text_at(found, "SessionToken"))
  if "" in [keys.id, keys.secret, keys.token] { Err(.Unsure("sts AssumeRole: the answer has no key")) } else { Ok(keys) }
}

## The account that a key belongs to. Every key may ask this.
export proc account_of(world: aws_api.World, keys: aws_sign.Keys, region: Str) -> Result[Str, Error] {
  Ok(aws_xml.text_at(aws_api.query(world, keys, .Sts, region, "GetCallerIdentity", {})?, "GetCallerIdentityResult/Account"))
}

## The key in the usual variables, or null.
export proc from_environment() [env, error] -> Result[aws_sign.Keys?, Error] {
  let id = env.get_or("AWS_ACCESS_KEY_ID", "")?
  let secret = env.get_or("AWS_SECRET_ACCESS_KEY", "")?
  return Ok(null) when id == ""
  return Err(aws_api.AwsError.Invalid("AWS_ACCESS_KEY_ID is set, but AWS_SECRET_ACCESS_KEY is not")) when secret == ""
  Ok(aws_sign.Keys(id:, secret:, token: env.get_or("AWS_SESSION_TOKEN", "")?))
}

## Take on the role with the key that lasts.
export proc assumed(world: aws_api.World, all: Kept) -> Result[aws_api.Access, Error] {
  let lasting = aws_sign.Keys(id: all.access_key_id, secret: all.secret_access_key, token: "")
  let answer = aws_api.query(world, lasting, .Sts, all.regions[0], "AssumeRole", {RoleArn: f"arn:aws:iam::{all.account}:role/{ROLE}", RoleSessionName: "iac", DurationSeconds: 3600})?
  Ok(aws_api.Access(given(answer)?, all.account, all.regions, all.spot))
}

## Get access: with the key in the usual variables as it is, for the region in AWS_REGION, or else with the kept one through the role.
export proc access(world: aws_api.World) [env, fs, net, time, error] -> Result[aws_api.Access, Error] {
  let keys = from_environment()?
  if keys != null {
    let region = env.get_or("AWS_REGION", "")?
    return Err(aws_api.AwsError.Invalid("AWS_REGION does not name a region")) unless aws_api.is_region(region)
    return Ok(aws_api.Access(keys:, account: account_of(world, keys, region)?, regions: [region], spot: true))
  }
  let found = kept()?
  if found == null { return Err(aws_api.AwsError.Invalid(f"there is no key for AWS: {source()?} is missing; see docs/aws.md")) }
  assumed(world, found)
}
