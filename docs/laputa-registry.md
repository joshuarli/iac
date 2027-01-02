# The Laputa registry on R2

`https://laputa.17166969.xyz` serves the R2 bucket `laputa-mirror`, without a
tunnel, VM or server (LAP-260). The owner approved these steps. All except step 5
were applied on 2027-01-02, and the bucket is still empty.
The design is [LAP-256](https://github.com/laputa-systems/laputa/blob/master/docs/rfc/LAP-256-distribution.md).

iac only reads the Cloudflare zone (IAC-4). These steps are one-time commands
that the owner approves. Don't run them again: steps 2 and 3 would add second rules.

## State before the change

| Item | State |
| --- | --- |
| R2 | On. The bucket `laputa-mirror` exists since May. It is empty, has no lock and no public address. |
| `laputa.17166969.xyz` | Returns 530. Its record points at the `laputa-mirror` tunnel, which is down. |
| Rate rules | The Free plan allows one, and it can match only the path. A rule for `/ingest/` uses it. |
| `/ingest/` | Only the Stats receiver serves it. Its record is not proxied, so the rule does nothing there. |
| Custom firewall rules | One of five in use. |
| Billing alert | Exists, at 1, 2, 5 and 10 dollars. |

## Before a change

Run the commands from a shell where `cf auth whoami` names the account. Save
the current rules, so that a rollback has them:

```sh
for phase in http_ratelimit http_request_cache_settings http_request_firewall_custom; do
  cf rulesets entrypoint get "$phase" --zone 5b0f14ed108348cf6a92151578431199 >"$phase.json"
done
```

## Steps

Steps 1 to 5 change nothing that a reader can see. Steps 6 and 7 move the address.

1. **Lock objects.** Nobody can overwrite or delete an object for 90 days.

```sh
cf r2 buckets locks replace laputa-mirror --rules '[{"id":"objects-90d","enabled":true,"prefix":"v3/objects/","condition":{"type":"Age","maxAgeSeconds":7776000}}]'
```

2. **Cache objects for a year, and never cache heads.**

```sh
cf rulesets rules create 751e40e0df3d41b08f7be52a480d061a --zone 5b0f14ed108348cf6a92151578431199 --body '{"action":"set_cache_settings","description":"laputa objects: immutable, 200/206 for a year, misses never cached (LAP-260)","enabled":true,"expression":"(http.host eq \"laputa.17166969.xyz\" and starts_with(http.request.uri.path, \"/v3/objects/\"))","action_parameters":{"cache":true,"browser_ttl":{"mode":"respect_origin"},"edge_ttl":{"mode":"override_origin","default":31536000,"status_code_ttl":[{"status_code":200,"value":31536000},{"status_code":206,"value":31536000},{"status_code_range":{"from":300,"to":599},"value":-1}]}}}'
```

```sh
cf rulesets rules create 751e40e0df3d41b08f7be52a480d061a --zone 5b0f14ed108348cf6a92151578431199 --body '{"action":"set_cache_settings","description":"laputa heads: never cached (LAP-260)","enabled":true,"expression":"(http.host eq \"laputa.17166969.xyz\" and starts_with(http.request.uri.path, \"/v3/heads/\"))","action_parameters":{"cache":false}}'
```

3. **Refuse every other request.** Only `GET` and `HEAD` pass, for `/`,
   heads and full object names, without a query string.

```sh
cf rulesets rules create 464fa7b9957a4d568d28301a4fcc0002 --zone 5b0f14ed108348cf6a92151578431199 --body '{"action":"block","description":"laputa registry serves only heads and objects (LAP-260)","enabled":true,"expression":"(http.host eq \"laputa.17166969.xyz\" and not (http.request.method in {\"GET\" \"HEAD\"} and http.request.uri.query eq \"\" and (http.request.uri.path eq \"/\" or starts_with(http.request.uri.path, \"/v3/heads/\") or (starts_with(http.request.uri.path, \"/v3/objects/\") and len(http.request.uri.path) eq 76))))"}'
```

4. **Give the one rate rule to the registry.** It allows 300 requests in 10
   seconds for each address. This replaces the unused `/ingest/` rule.

```sh
cf rulesets rules update 1fdedac375fa4f81bea0500143720749 --ruleset-id 4a8e4b35ede94307a02e775ef36e5bde --zone 5b0f14ed108348cf6a92151578431199 --body '{"action":"block","description":"Rate limit registry reads per source IP (LAP-260)","enabled":true,"expression":"starts_with(http.request.uri.path, \"/v3/\")","ratelimit":{"characteristics":["ip.src","cf.colo.id"],"period":10,"requests_per_period":300,"mitigation_timeout":10}}'
```

5. **Still open: create the publisher's credential** in the dashboard: an R2 API token with
   object read and write on `laputa-mirror` only. Keep it on the publishing
   host. CI never gets it.

6. **Remove the record of the dead tunnel.** R2 can't attach a name that has one.

```sh
cf dns records delete 0c138a9f347c00b25abcdf8de6ed815e --zone 5b0f14ed108348cf6a92151578431199
```

7. **Attach the address to the bucket.**

```sh
cf r2 buckets domains custom create laputa-mirror --body '{"domain":"laputa.17166969.xyz","zoneId":"5b0f14ed108348cf6a92151578431199","enabled":true,"minTLS":"1.2"}'
```

## Check

On 2027-01-02 a missing head and a missing object returned 404, and neither was
cached. A query string, a `POST` and `/v3/other` returned 403.

The rest waits for step 5. Upload one object under its SHA-256 name with the publisher's credential. Then:

- `GET /v3/objects/<sha256>` returns 200, and its second response has `cf-cache-status: HIT`.
- A second upload to the same name fails because of the lock.

Heads, signing and the second copy on GitHub belong to the publisher
(LAP-261). The outside watch in Stuff starts after the first signed head.

## Roll back

Remove the domain from the bucket, which also removes its record:

```sh
cf r2 buckets domains custom delete laputa.17166969.xyz --bucket-name laputa-mirror
```

Then delete the three rules marked LAP-260 with `cf rulesets rules delete`. The old tunnel
record served nothing, so don't restore it.

## Cost

R2 charges nothing for the first 10 GB and for downloads. A request that misses
the cache costs $0.36 per million after the first 10 million each month. The
Free plan doesn't cache files above 512 MB, so each installer download is one
such request.
