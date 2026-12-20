# An experiment: changing Google Cloud resources without OpenTofu

`lib/cloud.xsh` plans and applies changes to networks and firewall rules. Nothing uses it yet. It changes only resources whose names start with `iac-trial-`, and the check sits where requests are sent, so a wrong declaration or state file cannot reach anything else.

## Use

```sh
export GOOGLE_OAUTH_ACCESS_TOKEN=...   # from gcloud auth print-access-token
X="sh bootstrap/pinned xsh tools/cloud.xsh --"
$X plan tests/fixtures/cloud/trial.toml .work/cloud
$X apply tests/fixtures/cloud/trial.toml .work/cloud
$X settle tests/fixtures/cloud/trial.toml .work/cloud    # after an interruption
sh bootstrap/pinned xsh tools/cloud_drill.xsh -- .work/drill    # kills real changes at every step
```

A resource that the declaration no longer has is deleted. `@network/NAME` in a field links to a declared resource, and these links decide the order.

## How it works

- **No table of defaults.** When a resource is made or changed, the engine records every field that Google then reports and a client could have set. A later difference in a field nobody declared is reported as drift, and left alone.
- **Google's description decides what is valid.** `lib/cloud_compute.json` holds the fields of each kind, their types, and which ones only Google sets. `tools/cloud_schema.xsh` extracts it from Google's published API description and records that document's revision and digest. The published address serves only the newest revision.
- **What can change in place is written by hand,** because the description says it only in prose. Anything else is refused, since it would need a replacement. Replacing is not implemented.
- **Every change is written down before it is sent,** with a random request ID. Google ignores a second request with the same ID, and lets a client look up the operation that an ID started. So `settle` asks what happened, sends the request again only if it never arrived, and finishes the record.
- **Only the reviewed plan is applied.** `apply` plans again and stops if the result differs from the saved plan.
- **A resource that was not made here is never touched,** even if its name matches: the recorded ID must match too, when it is read just before the request (see the first limit).

## Limits

- Google has no conditional update for these two kinds. Someone else's change in the instant between the last read and the request would go unnoticed until the next plan.
- Google keeps operations for a limited time. An interrupted change that is settled after that is sent again: Google then refuses to make what exists, and the engine says so.
- An interrupted change is finished even if the declaration has changed since, because its plan was reviewed.
- Signing in still needs `gcloud`. It cannot adopt existing resources, replace them, or manage other kinds.
- The state directory is the only record of what was made here.
