# An experiment: changing Google Cloud resources without OpenTofu

`lib/cloud.xsh` plans and applies changes to networks and firewall rules. It can also adopt and compare subnetworks, disks and instances. Nothing depends on it yet: OpenTofu still owns the resources of boxes.

It changes only networks and firewall rules whose names start with `iac-trial-`. That check sits where requests are sent, so a wrong declaration or state file cannot reach anything else. `plan` and `adopt` refuse to send anything but a read.

## Use

```sh
export GOOGLE_OAUTH_ACCESS_TOKEN=...   # from gcloud auth print-access-token
X="sh bootstrap/pinned xsh tools/cloud.xsh --"
$X plan tests/fixtures/cloud/trial.toml .work/cloud
$X apply tests/fixtures/cloud/trial.toml .work/cloud
$X settle tests/fixtures/cloud/trial.toml .work/cloud    # after an interruption
$X adopt inventory/cloud/boxes.toml ~/.local/state/iac/cloud/boxes    # record what others made
$X plan inventory/cloud/boxes.toml ~/.local/state/iac/cloud/boxes     # compare; changes nothing
sh bootstrap/pinned xsh tools/cloud_drill.xsh -- .work/drill    # kills real changes at every step
```

`inventory/cloud/boxes.toml` repeats what `infra/main.tf` in boxes declares. Change both together. If a value changes only there, `plan` refuses and names the field; a field added only there shows up as drift.

A resource that the declaration no longer has is deleted, if it may be changed at all. `@network/NAME` in a field links to a declared resource, and these links decide the order.

## How it works

- **No table of defaults.** When a resource is made, changed or adopted, the engine records every field that Google then reports and a client could have set. A later difference in a field nobody declared is reported as drift, and left alone.
- **Adopting records, and changes nothing.** It is refused unless every declared value is what Google has. It prints what Google reports that the declaration leaves open, and from then on a change to any of that is drift.
- **Google adds details inside lists,** such as a disk's device name. A list that is declared as before matches if Google has everything in it; a change to the added details is drift. A list that is now declared differently must match exactly, because leaving out a detail can be the change: a firewall rule without ports opens all of them.
- **Google's description decides what is valid.** `lib/cloud_compute.json` holds the fields of each kind, their types, and which ones only Google sets. `tools/cloud_schema.xsh` extracts it from Google's published API description and records that document's revision and digest. The published address serves only the newest revision.
- **What can change in place is written by hand,** because the description says it only in prose. Anything else is refused, since it would need a replacement. Replacing is not implemented.
- **Every change is written down before it is sent,** with a random request ID. Google ignores a second request with the same ID, and lets a client look up the operation that an ID started. So `settle` asks what happened, sends the request again only if it never arrived, and finishes the record. Google does not say for how long it remembers an ID. After ten minutes `settle` therefore sends nothing: it gives the change up and asks for a new plan.
- **Planning judges only what was read before.** `observe` reads the declared resources, and `plan` is a pure function of the declaration, the state and those answers.
- **Only the reviewed plan is applied.** `apply` reads and plans again and stops if the result differs from the saved plan.
- **A resource that was not made or adopted here is never touched,** even if its name matches: the recorded ID must match too, when it is read just before the request (see the first limit).

## Limits

- Google has no conditional update for these two kinds. Someone else's change in the instant between the last read and the request would go unnoticed until the next plan.
- Google keeps operations for a limited time. If a resource was made by a change that is settled after that, the engine no longer knows that it made it: `plan` says that it exists, and `adopt` records it.
- Two machines with a state directory each could both change the same resource. Use one machine.
- An interrupted change is finished even if the declaration has changed since, because its plan was reviewed.
- Signing in still needs `gcloud`. It cannot replace a resource, or read the service account of boxes, which belongs to another API.
- The state directory is the only record of what was made or adopted here. If it is lost, adopt again; drift from before is then no longer visible.
