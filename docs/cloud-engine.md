# An experiment: changing Google Cloud resources without OpenTofu

`lib/cloud.xsh` plans and applies changes to networks and firewall rules. It can also adopt and compare subnetworks, disks and instances. Nothing depends on it yet: OpenTofu still owns the resources of boxes.

It changes only networks and firewall rules whose names start with `iac-trial-`. That check sits where requests are sent, so a wrong declaration or state file cannot reach anything else. `plan` and `adopt` refuse to send anything but a read.

## Use

```sh
X="sh bootstrap/pinned xsh tools/cloud.xsh --"
$X plan tests/fixtures/cloud/trial.toml .work/cloud            # prints the plan and its digest
$X apply tests/fixtures/cloud/trial.toml .work/cloud DIGEST
$X settle tests/fixtures/cloud/trial.toml .work/cloud          # after an interruption
$X abandon tests/fixtures/cloud/trial.toml .work/cloud         # if settle says that it cannot find out what happened
$X adopt inventory/cloud/boxes.toml ~/.local/state/iac/cloud/boxes    # record what others made
$X plan inventory/cloud/boxes.toml ~/.local/state/iac/cloud/boxes     # compare; changes nothing
sh bootstrap/pinned xsh tools/cloud_drill.xsh -- .work/drill    # kills real changes at every step
```

Run the drill whenever `lib/cloud.xsh` or `lib/cloud_google.xsh` changes. The owner has allowed that without asking each time: it makes only free `iac-trial-` networks and firewall rules, and deletes them.

### Signing in

```sh
L="sh bootstrap/pinned xsh tools/cloud_login.xsh --"
$L login ACCOUNT ~/Downloads/client.json    # opens nothing itself: it prints the address to open
$L status PROJECT
$L logout PROJECT                           # withdraws the access at Google too
```

This needs an OAuth client once. In Google's console, in the project that is to be managed, open Google Auth Platform, set it up for external users, publish it, and create a client of the type "Desktop app". Download its file and delete it after signing in. While the app is still in testing, Google ends every sign-in after seven days. Google has not reviewed the app, so it shows a warning that has to be clicked through.

A sign-in is kept for the project that the client was made in, and `cloud.xsh` uses it only for declarations of that project. Google itself does not limit it so: the token would work for every project the account can reach.

If `GOOGLE_OAUTH_ACCESS_TOKEN` is set, for example from `gcloud auth print-access-token`, it is used instead. The drill needs it.

### Declarations

`inventory/cloud/boxes.toml` repeats what `infra/main.tf` in boxes declares. Change both together. If a value changes only there, `plan` refuses and names the field; a field added only there shows up as drift.

A resource that the declaration no longer has is deleted, if it may be changed at all. `@network/NAME` in a field links to a declared resource, and these links decide the order.

## How it works

- **No table of defaults.** When a resource is made, changed or adopted, the engine records every field that Google then reports and a client could have set. A later difference in a field nobody declared is reported as drift, and left alone.
- **Adopting records, and changes nothing.** It is also how to accept a resource that someone else made in place of a recorded one. It is refused unless every declared value is what Google has. It prints what Google reports that the declaration leaves open, and from then on a change to any of that is drift.
- **Google adds details inside lists,** such as a disk's device name. A list that is declared as before matches if Google has everything in it; a change to the added details is drift. A list that is now declared differently must match exactly, because leaving out a detail can be the change: a firewall rule without ports opens all of them.
- **Google's description decides what is valid.** `lib/cloud_compute.json` holds the fields of each kind, their types, and which ones only Google sets. `tools/cloud_schema.xsh` extracts it from Google's published API description and records that document's revision and digest. The published address serves only the newest revision.
- **Signing in follows Google's procedure for desktop programs,** with a one-time listener on this machine. It is refused if another account signed in, if the answer was not made by Google for this client or has expired, or if Compute Engine was not allowed. Access that is not kept is withdrawn, and the message says so if that fails. The refresh token is in one file for each project that only its owner can read, an access token stays in the process that asked for it, and no message contains either.
- **What can change in place is written by hand,** because the description says it only in prose. Anything else is refused, since it would need a replacement. Replacing is not implemented.
- **Every change is written down before it is sent,** with a random request ID. Google ignores a second request with the same ID, and lets a client look up the operation that an ID started. So `settle` asks what happened, sends the request again only if Google has no trace of it, and finishes the record. Google does not say for how long it remembers an ID. After ten minutes `settle` therefore sends nothing, and nothing else can be planned until someone has looked and run `abandon`. That keeps the change, and what then had the resource's name, in `abandoned-REQUEST.json`.
- **Planning judges only what was read before.** `observe` reads the declared resources, and `plan` is a pure function of the declaration, the state and those answers.
- **Only the reviewed plan is applied.** Each plan is saved under the SHA-256 of its text, and `apply` must be given that digest. It checks the file against it, reads and plans again, and stops if the result differs. A later plan never takes the place of an earlier one.
- **A resource that was not made or adopted here is never touched,** even if its name matches: the recorded ID must match too, when it is read just before the request (see the first limit).

## Limits

- Google has no conditional update for these two kinds. The values that a change replaces are compared with the plan just before the request. Someone else's change in the instant after that would go unnoticed until the next plan.
- Google keeps operations for a limited time. If a resource was made by a change that is looked into after that, the engine cannot tell: after `abandon`, `plan` says that the resource exists, and `adopt` records it.
- Two machines with a state directory each could both change the same resource. Use one machine; for boxes it is the Mac.
- The ten minutes are measured with this machine's clock. If it is set back after an interruption, a change that Google has forgotten could be sent twice.
- An interrupted change is finished even if the declaration has changed since, because its plan was reviewed.
- Signing in, renewing access and reading with it have been done against Google itself. Withdrawing access and the refusals have been tested against a pretended Google only.
- The engine cannot replace a resource, or read the service account of boxes, which belongs to another API.
- The state directory is the only record of what was made or adopted here. If it is lost, adopt again; drift from before is then no longer visible.
