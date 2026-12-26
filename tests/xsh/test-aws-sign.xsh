use aws_sign

type Case = {
  name: Str, method: Str, host: Str, path: Str, query: Map[Str], headers: Map[Str], body: Str, token: Str, region: Str, service: Str, signed: Str,
}
type Vectors = {source: Str, cases: List[Case]}

const SECRET = "wJalrXUtnFEMI/K7MDENG+bPxRfiCYEXAMPLEKEY"

pure request(path: Str) -> aws_sign.Request {
  aws_sign.Request(method: "GET", host: "ec2.us-east-2.amazonaws.com", path:, query: {}, headers: {}, body: b"")
}

test requests_are_signed_as_awss_own_test_vectors_and_curl_sign_them { |_|
  let vectors = json.decode(p"tests/fixtures/aws/signing.json".read_text()?)?.require(Vectors)?
  assert vectors.cases.len() == 19
  for item in vectors.cases {
    let keys = aws_sign.Keys(id: "AKIDEXAMPLE", secret: SECRET, token: item.token)
    let asked = aws_sign.Request(method: item.method, host: item.host, path: item.path, query: item.query, headers: item.headers, body: bytes.from_text(item.body))
    let found = aws_sign.signed(asked, keys, item.region, item.service, "20150830T123600Z")?
    assert f"{item.name}: {found.get("authorization")?}" == f"{item.name}: {item.signed}"
    assert (found.get("x-amz-security-token") ?? "") == item.token
  }
}

test a_request_that_would_be_escaped_differently_by_aws_is_not_signed { |_|
  let keys = aws_sign.Keys(id: "AKIDEXAMPLE", secret: SECRET, token: "")
  for path in ["", "schedules", "/a b", "/a%20b", "/a?b", "/a\nb", "/ä"] {
    if let Err(aws_sign.SignError.Unsupported {message}) = aws_sign.signed(request(path), keys, "us-east-2", "ec2", "20150830T123600Z") {
      assert SECRET not in message
    } else {
      fail f"signed {path}"
    }
  }
  for at in ["", "2015-08-30T12:36:00Z", "20150830T123600"] {
    if let Ok(_) = aws_sign.signed(request("/"), keys, "us-east-2", "ec2", at) { fail f"signed at {at}" }
  }
}
