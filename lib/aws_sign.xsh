##! Sign a request so that AWS knows whose it is and that nobody changed it, with Signature Version 4:
##! https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html

use google_login

## Why a request cannot be signed.
export error SignError = Unsupported

## An access key. `token` belongs to a temporary one, and is empty for one that lasts.
export type Keys = {id: Str, secret: Str, token: Str}

## A request before it is signed. The names of `headers` are in lower case.
export type Request = {method: Str, host: Str, path: Str, query: Map[Str], headers: Map[Str], body: Bytes}

# AWS escapes a path twice before it checks the signature, which changes nothing in one like this.
const PATH = rx"^/[A-Za-z0-9._~/-]*$"
const TIME = rx"^[0-9]{8}T[0-9]{6}Z$"
const ALGORITHM = "AWS4-HMAC-SHA256"
## The header with the checksum of the body. A request that has it says itself what is signed for the body.
export const CONTENT = "x-amz-content-sha256"

pure mac(key: Bytes, text: Str) -> Bytes {
  crypto.hmac_sha256(key, bytes.from_text(text))?.base64().base64_decode()?
}

pure digest(text: Str) -> Str {
  hash.sha256(bytes.from_text(text)).hex()
}

## The headers to send with a request, with those that sign it, at a time such as `20150830T123600Z`.
export pure signed(request: Request, keys: Keys, region: Str, service: Str, at: Str) -> Result[Map[Str], SignError] {
  fail .Unsupported(f"cannot sign a request for {request.path} at {at}") unless PATH.matches(request.path) and TIME.matches(at)
  var headers = request.headers.set("host", request.host).set("x-amz-date", at)
  if keys.token != "" { headers = headers.set("x-amz-security-token", keys.token) }
  let names = headers.keys().join(";")
  let listed = [f"{name}:{value.trim()}\n" for {key: name, value: value} in headers].join("")
  let content = headers.get(CONTENT) ?? hash.sha256(request.body).hex()
  # In the order of the escaped names.
  let query = {[pair.split("=")[0]]: pair for pair in google_login.encoded(request.query).split("&")}
  let canonical = [request.method, request.path, query.values().join("&"), listed, names, content].join("\n")
  let day = at.byte_slice(0, length: 8)
  let scope = f"{day}/{region}/{service}/aws4_request"
  let key = [day, region, service, "aws4_request"] |> fold(bytes.from_text(f"AWS4{keys.secret}")) { |found, part| mac(found, part) }
  let signature = mac(key, [ALGORITHM, at, scope, digest(canonical)].join("\n")).hex()
  Ok(headers.set("authorization", f"{ALGORITHM} Credential={keys.id}/{scope}, SignedHeaders={names}, Signature={signature}"))
}
