use aws_xml

const ANSWER = """<?xml version="1.0" encoding="UTF-8"?>
<DescribeThingsResponse xmlns="http://ec2.amazonaws.com/doc/2016-11-15/">
  <requestId>r-1</requestId>
  <thingSet>
    <item><thingId>a</thingId><size>12</size><good>true</good><state><name>x &lt;&amp;&gt; &quot;y&quot;</name></state><tagSet/></item>
    <item><thingId>b</thingId><tagSet><item><key>k</key><value></value></item></tagSet></item>
  </thingSet>
  <empty/>
</DescribeThingsResponse>
"""

test an_answer_is_read_with_its_lists_texts_and_entities { |_|
  let root = aws_xml.at(aws_xml.read(ANSWER)?, "DescribeThingsResponse")
  let things = aws_xml.list_at(root, "thingSet")
  assert [aws_xml.text_at(thing, "thingId") for thing in things] == ["a", "b"]
  assert aws_xml.number_at(things[0], "size") == 12
  assert aws_xml.flag_at(things[0], "good")
  assert !aws_xml.flag_at(things[1], "good")
  assert aws_xml.text_at(things[0], "state/name") == "x <&> \"y\""
  assert aws_xml.list_at(things[0], "tagSet").is_empty()
  assert aws_xml.text_at(aws_xml.list_at(things[1], "tagSet")[0], "key") == "k"
  assert aws_xml.text_at(root, "empty") == ""
  assert aws_xml.text_at(root, "missing/further") == ""
}

test what_is_not_such_an_answer_is_refused { |_|
  let deep = "<a>".repeat(60)? + "x" + "</a>".repeat(60)?
  let hostile = [
    "", "text", "<a>", "</a>", "<a></b>", "<a><b></a></b>", "<a/><b/>", "<a/>text", "text<a/>", "<a>x</a", "<a", "<a><",
    "<!DOCTYPE a [<!ENTITY x \"y\">]><a>&x;</a>", "<!DOCTYPE a SYSTEM \"file:///etc/passwd\"><a/>", "<a>&x;</a>", "<a>&#0;</a>", "<a>&amp</a>", "<a>& b</a>",
    "<a><!-- x --></a>", "<a><![CDATA[x]]></a>", "<a><?php x ?></a>", "<a/><?xml version=\"1.0\"?>", "<a b=c/>", "<a b=\"<\"/>", "<1a/>", "< a/>",
    "<a><b>1</b><b>2</b></a>", "<a>x<b>1</b></a>", "<a><item>1</item><b>2</b></a>", deep,
  ]
  for document in hostile {
    if let Err(aws_xml.XmlError.Malformed) = aws_xml.read(document) {} else { fail f"it was read: {document}" }
  }
}

test a_long_answer_is_read_in_time { |_|
  let items = "<item><id>i</id></item>".repeat(4000)?
  assert aws_xml.list_at(aws_xml.read(f"<a><set>{items}</set></a>")?, "a/set").len() == 4000
}
