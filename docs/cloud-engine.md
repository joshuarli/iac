# An experiment: changing Google Cloud resources without OpenTofu

`lib/cloud.xsh` plans and applies changes to networks, subnetworks, firewall rules, disks, images and instances, and adopts those that others made. Service accounts it only adopts and compares. Nothing depends on it yet: OpenTofu still owns the resources of boxes.

It changes only resources whose names start with `iac-trial-`. That check sits where requests are sent, so a wrong declaration or state file cannot reach anything else. `plan` and `adopt` refuse to send anything but a read.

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

Run the drill whenever `lib/cloud.xsh` or `lib/cloud_google.xsh` changes. The owner has allowed that without asking each time: it makes only free `iac-trial-` networks and firewall rules, and deletes them. `cloud_drill.xsh -- .work/drill instance` does the same with a virtual machine and its disk. That costs money, so ask the owner first. It has not been run yet.

The tests run against a pretended Google, `tests/support/fake_google.xsh`, which was written by hand. What Google really answers is in `tests/fixtures/cloud/recorded.json`: one test plays that back to the engine, and another checks that the pretended Google says nothing that the real one does not. To record again, after the engine's requests have changed:

```sh
sh bootstrap/pinned xsh tools/cloud_record.xsh -- .work/record
```

This makes and deletes the same free resources as the drill. Project, people, IDs, times and fingerprints are replaced by stand-ins, and nothing is written if one is left.

### Signing in

```sh
L="sh bootstrap/pinned xsh tools/cloud_login.xsh --"
$L login ACCOUNT ~/Downloads/client.json    # opens nothing itself: it prints the address to open
$L login ACCOUNT ~/Downloads/client.json storage    # the same, with access to Cloud Storage for `upload` and `remove`
$L status PROJECT
$L logout PROJECT                           # withdraws the access at Google too
```

This needs an OAuth client once. In Google's console, in the project that is to be managed, open Google Auth Platform, set it up for external users, publish it, and create a client of the type "Desktop app". Download its file and delete it after signing in. While the app is still in testing, Google ends every sign-in after seven days. Google has not reviewed the app, so it shows a warning that has to be clicked through.

A sign-in is kept for the project that the client was made in, and `cloud.xsh` uses it only for declarations of that project. Google itself does not limit it so: the token would work for every project the account can reach.

If `GOOGLE_OAUTH_ACCESS_TOKEN` is set, for example from `gcloud auth print-access-token`, it is used instead. The drill needs it.

### An account of its own

The engine's rule about names protects only against its own mistakes. For Google to refuse everything else, the engine has to act as an account that may do no more than its requests need. `tools/cloud_bootstrap.xsh` makes that account, its roles and their grants. Nobody has run it against Google yet.

```sh
B="sh bootstrap/pinned xsh tools/cloud_bootstrap.xsh --"
E=serviceAccount:iac-engine@PROJECT.iam.gserviceaccount.com
$B plan PROJECT $E SERVICE_ACCOUNT .work/cloud ~/Downloads/client.json    # changes nothing; prints what is missing, and a digest
$B apply .work/cloud DIGEST ~/Downloads/client.json
$B undo PROJECT $E SERVICE_ACCOUNT ~/Downloads/client.json                # takes all of it back, without asking
R="sh bootstrap/pinned xsh tools/cloud_role.xsh --"
$R probe DECLARATION...                       # asks Google what the access in use may do; changes nothing
$R show >inventory/cloud/roles.json           # after the engine's requests or its rule about names have changed
```

`SERVICE_ACCOUNT` is the address of the account that instances run as. It must exist. The second argument says who gets the roles: a service account of the project, which is made if it is missing, or a person, as `user:ADDRESS`.

**This program is not part of the engine.** It can change who may do what, and the engine must never be able to.

- It never uses the engine's sign-in. An owner of the project signs in for each run: the program prints an address, the browser ends at a page that does not load, and that page's address is pasted back. The program writes that access nowhere. Instead, a token with the scope `cloud-platform` can be given in `IAC_BOOTSTRAP_TOKEN`, which the engine does not read.
- The access itself ends within an hour, but Google always sends a refresh token along, which does not. The program drops that token without using it, and Google keeps on record that this person allowed this client everything in Google Cloud. The program does not withdraw this: Google then ends all that this person allowed any client of the project, and so the engine's sign-in too, if the same person made it. Another client in the same project would not help. The program says this after each run that had a sign-in. To end it, remove the app at <https://myaccount.google.com/permissions>, and sign the engine in again if needed.
- The client file is the one from [signing in](#signing-in), from the same project. The Service Usage API must be on there. If one of the two other APIs that are needed is off, the first plan only turns it on.
- A test fails if a file of the engine names this program, or if this program uses a module that can read the engine's sign-in. Another fails if a role in `inventory/cloud/roles.json` holds a permission to change policies, roles, service accounts or their keys, or to act as another account than that of the instances. `plan` and `apply` refuse such roles too. Only known kinds of resource are let through, so a permission that Google adds later is refused until someone looks at it.

**What it refuses.** The engine can run programs on its instances, and those can do all that the account of the instances may do. So `plan` and `apply` refuse, and name the grants, if the engine or that account has anything else in the policies of the project and of its service accounts, also through `allUsers` or `allAuthenticatedUsers`. What is granted on a folder, on the organization, on single resources such as buckets, or to a group or another set of accounts is not seen. A disabled account is only reported.

**What it changes, and what it leaves alone.**

- All grants on the project are one document at Google. The program reads it, changes only the grants of these four roles to this member, and sends it back with the etag that it was read with. Google refuses it if someone else changed it in between. Only then does the program start again, at most six times.
- It asks for and sends version 3 of that document. With a lower version Google would drop the conditions of everyone's grants.
- A grant belongs to its condition. So after the rule about names has changed, `plan` shows that the old grant goes and the new one comes.
- If others have one of these roles, it says so and leaves their grants. If the role itself is changed, made or restored, `plan` also says what that changes for them.
- Each run reads the policies of all service accounts of the project. If the engine can still act as another one than the one named, from an earlier run, `plan` takes that away.
- After an interruption, `apply` can be given the same digest again. It does what is left, and refuses if anything else would have to be done by now. `undo` can be repeated too.
- A new account or role can take Google some minutes to know everywhere. A grant that is refused for that reason is not tried again by itself: run `apply` again.
- `undo` keeps a role that others still have on the project or any of its service accounts, an account that it did not make or that others have given more to, and the APIs that were turned on. It refuses if `SERVICE_ACCOUNT` does not exist. If someone else deleted the engine's account, it takes away what Google still lists for it as `deleted:`.
- Google keeps a deleted role for seven days. `apply` restores it, and then changes it if needed. After that its ID stays blocked, for up to 44 days after the deletion, and nothing can be done but wait.

| Role | What it allows | Where |
| --- | --- | --- |
| `iacCloudRead` | reading each kind of resource but the service account, and listing those that `probe` asks about | the whole project |
| `iacCloudChange` | changing networks and subnetworks, looking up operations, listing buckets | the whole project |
| `iacCloudChangeNamed` | changing disks, images, instances, firewall rules, buckets and the objects in them | only what is named `iac-trial-...` |
| `iacCloudActAs` | reading the service account of the instances, and giving it to an instance | only that service account |

Applying needs all four. Planning and adopting need the first, and the last if a service account is declared. The roles follow from one table in `lib/cloud_role.xsh`. A test sends every request to the pretended Google, and fails if one has no entry there or if an entry is never used. It cannot tell whether the permissions in an entry are right: those come from Google's reference, and only a trial proves them.

**Names limit only some of it.** Google's conditions cannot look at the name of a network, a subnetwork, an operation or a service account. So the account can change every network and subnetwork of the project, and delete those that nothing uses. It can also attach firewall rules of its own, named `iac-trial-...`, to any network. It can read every resource of these kinds except service accounts, including the metadata of instances.

Two narrower ways were not taken: conditions on tags, because attaching tags needs further requests and permissions, and IAM policies on single subnetworks, because they would have to be set on each one after it is made and so cannot cover those that the engine makes.

`probe` asks about the project and about each declared disk, image, instance, firewall rule and service account. It fails if something needed is refused, if something is allowed that should not be, or if a question stays open. It also fails if nothing declared is named `iac-trial-...`, because then it has not asked about `iacCloudChangeNamed`. So give it a declaration with something of ours beside the one for boxes. Whatever is declared must exist. Questions about the project and about service accounts need a token with the scope `cloud-platform`, and the Cloud Resource Manager API turned on.

A probe that passes does not show that the account may do nothing else. What should be refused is only a sample; only reading the IAM policies of the project and of its service accounts shows everything that is granted. A condition that is too wide is noticed only if it covers a declared name that is not ours, such as those of boxes. With `i` in place of `iac-trial-` it covers none of them, and the probe passes.

**Signing in as that account** is not decided for a service account, and nothing here does it. As a person it works today: make a Google account that is used for nothing else, give it the roles, and sign in as it with `cloud_login.xsh`. What is then kept on this machine opens only what the roles allow.

For a trial of the roles, with access as that account:

```sh
S=.work/tmp/trial-state
$X plan tests/fixtures/cloud/trial.toml $S               # a network and a firewall rule, both free
$X apply tests/fixtures/cloud/trial.toml $S DIGEST
$R probe inventory/cloud/boxes.toml tests/fixtures/cloud/trial.toml
```

To clean up, plan and apply a declaration that has only the line `project = "PROJECT"`, with the same state directory. `undo` then takes the roles back.

### Keeping a copy of the state

The state directory is the only record of what the engine made. `tools/cloud_backup.xsh` keeps encrypted copies of it on another machine.

```sh
B="sh bootstrap/pinned xsh tools/cloud_backup.xsh --"
$B key KEY_FILE                                        # once: writes the private key, and prints the public one
$B save STATE_DIRECTORY HOST:DIRECTORY PUBLIC_KEY      # prints the name of the new copy
$B list HOST:DIRECTORY
$B check HOST:DIRECTORY                                # compares every copy with the digest in its name; needs no key
$B restore HOST:DIRECTORY NAME STATE_DIRECTORY KEY_FILE
```

Without `HOST:` the directory is on this machine. `ssh` must reach the host without asking anything. Use one directory there for each state directory.

The copies are [age](https://age-encryption.org/v1) files, made by the `rage` that `bootstrap/rage.lock` pins. The first use on a machine downloads it once, as `bootstrap/pinned` does with XSH, and so does the first run of the tests. After that it is taken from `~/.cache/iac-tools` and compared with the lock each time. The state is encrypted before it leaves this machine, and only the private key opens it.

To recover after this machine is lost, these are needed, and none of them is in a copy:

- The private key. Move `KEY_FILE` off this machine right after making it, to where its loss would not be the loss of this machine too. Without it every copy is worthless.
- The public key, to go on making copies. `~/.cache/iac-tools/rage-DIGEST keygen -y KEY_FILE` prints it again.
- This repository, with the declarations, and access to GitHub for `rage`. Without it any other program for age files opens a copy: what is inside is `state.json`.
- Access to the machine that has the copies.
- The client file, and [signing in](#signing-in) again. Access that is kept on this machine is not copied, on purpose.

Then `restore` and `plan`. The plan compares the copy with what Google has, and so shows what was changed after the copy was made. A resource made after it is reported as existing: `adopt` it. If the copy was made after an interrupted change, `settle` comes first, as without a copy.

- The time in a copy's name says when the state last changed, not when it was saved. So a late copy of an old directory does not pass for a new one, and the last in `list` has the newest state.
- Save after each `apply`. Nothing does it by itself.
- A copy has only `state.json`. Plans are not copied; make them anew.
- `save` takes the engine's lock, so it never copies a state in the middle of a change to it. It writes to a hidden name ending in `.partial`, reads that back, and only then renames it. A copy is never changed, and nothing is ever deleted, also not what an interrupted `save` left.
- `restore` refuses if the directory has a state of another project, one that shares no resource with the copy, or one that changed at or after the time in the copy's name. Move such a directory away to restore anyway. Both times come from the file, so a state directory that was itself copied without its times counts as newer than it is.
- `restore` destroys nothing. The state that it replaces stays in the same directory as `replaced-TIME-DIGEST.json`, and it prints that name.
- `check` names each damaged or unreadable copy, looks at the others all the same, and fails if there is one, or no copy at all.
- The digest in a name finds damage, not forgery. Whoever can write to the directory and knows the public key can put a false copy there. Compare the name with the one that `save` printed if that matters.

### Declarations

`inventory/cloud/boxes.toml` repeats what `infra/main.tf` in boxes declares. Change both together. If a value changes only there, `plan` refuses and names the field; a field added only there shows up as drift.

A resource that the declaration no longer has is deleted, if it may be changed at all. `@network/NAME` in a field links to a declared resource, and these links decide the order. Links to anything else, such as a machine type or the default network, must be complete, because Google answers with complete ones. For the same reason an instance's account is given by its address, not as `default`.

Beside `kind`, a resource can have:

- `protected = true`: no plan deletes or replaces it. A disk or an image is protected unless it is declared with `protected = false`. The state remembers this, so taking the resource out of the declaration does not lift it. To lift it, declare `protected = false` (for anything but a disk or an image, leaving it out is the same) and apply that plan first; only a later plan can then delete or replace the resource. Adopting never lifts it.
- `costs = ["e2-micro"]`: everything about it that Google may charge for. The engine works out this list itself and refuses to make or change a resource whose declaration does not say the same. It knows machine types, disks, the storage of images, for which `storageLocations` must name one place, external IPv4 addresses, images of other projects and firewall logs, and refuses fields of disks, instances and subnetworks whose cost it does not know, also inside an instance's disks, network interfaces and scheduling. A reserved external address (`natIP`) is one of them. That keeps out the fields with which Google deletes an instance by itself after some time. It knows no prices, and says nothing about traffic, or about a licence that an image of the same project may have inherited.

### Making an image

Compute Engine makes an image from an archive in Cloud Storage. `tests/fixtures/cloud/trial-image.toml` shows a declaration with both the image and, in `[upload]`, the bucket for its archive. A bucket's name is taken for everyone, and must start with `iac-trial-`.

```sh
$X upload DECLARATION image.tar.gz      # prints the address that the image's rawDisk.source needs
$X plan DECLARATION STATE_DIRECTORY     # then apply, as above
$X remove DECLARATION image.tar.gz      # deletes the archive and then the bucket; the image stays
```

`protected = false` in that file is for a trial only: without it, an image is neither deleted nor replaced.

`upload` and `remove` can be interrupted anywhere and started again. Make the image within a day: some time after that Cloud Storage deletes the archive by itself. Keep the archive on this machine until it is removed there, because its checksums say what may be deleted. This needs a sign-in with `storage`, as above.

## How it works

- **No table of defaults.** When a resource is made, changed or adopted, the engine records every field that Google then reports and a client could have set. A later difference in a field nobody declared is reported as drift, and left alone. It is reported again by each plan until it is declared or undone, also if the engine itself changes something else in the same field.
- **Adopting records, and changes nothing.** It is also how to accept a resource that someone else made in place of a recorded one. It is refused unless every declared value is what Google has. It prints what Google reports that the declaration leaves open, and from then on a change to any of that is drift.
- **Google adds details inside lists,** such as a disk's device name. A list that is declared as before matches if Google has everything in it; a change to the added details is drift. A list that is now declared with more detail only has to match too. One that is declared differently otherwise must match exactly, because leaving out a detail can be the change: a firewall rule without ports opens all of them. For an instance, leaving out a detail is refused instead.
- **A declaration can change without anything to do at Google,** because it already is as now declared. The plan then says that only the records change, and that has to be applied too. Otherwise the next plan would compare with a declaration that nobody has any more.
- **Google's description decides what is valid.** `lib/cloud_compute.json` holds the fields of each kind, their types, and which ones only Google sets. `tools/cloud_schema.xsh` extracts it from Google's published API description and records that document's revision and digest. The published address serves only the newest revision.
- **Signing in follows Google's procedure for desktop programs,** with a one-time listener on this machine. It is refused if another account signed in, if the answer was not made by Google for this client or has expired, or if Compute Engine was not allowed. Access that is not kept is withdrawn, and the message says so if that fails. The refresh token is in one file for each project that only its owner can read, an access token stays in the process that asked for it, and no message contains either.
- **What can change in place is written by hand,** because the description says it only in prose. For an instance these are labels, tags, metadata, its deletion protection and whether a disk is deleted with it. For an image they are labels, description and family. Each is a request of its own, and is recorded on its own.
- **An instance is replaced when something else about it changes.** The plan says so, and shows a deletion and a creation. These are two changes: after a crash between them, the next plan makes the instance. Images are replaced too, as said below. Other kinds are never replaced; declare a new one with another name, and link to that.
- **A disk is never deleted as a side effect.** An instance that would take a disk with it, or whose deletion protection at Google is on, is neither deleted nor replaced. This is looked at again just before the request. An instance cannot bring its own disks either: each is a declared resource. Instances that are no longer declared, or are replaced, are deleted before anything else happens, so that another one can have their disks.
- **Google's fingerprints are used where it has them:** for labels, tags, metadata and subnetworks. The plan holds the one that was read, and Google refuses the change if the resource has another one by then.
- **Every change is written down before it is sent,** with a random request ID. Google ignores a second request with the same ID, and lets a client look up the operation that an ID started. So `settle` asks what happened, sends the request again only if Google has no trace of it, and finishes the record. Google does not say for how long it remembers an ID. After ten minutes `settle` therefore sends nothing. Ten minutes later, when nothing can be on its way any more, someone can look and run `abandon`; until then nothing else can be planned.
- **Google's clock measures those minutes.** The engine asks Google for the time before it writes a change down and before it sends one again. Without an answer that has a time, it does neither. It also sends nothing if this machine slept for more than a minute since the answer.
- **Giving up is one write.** The state file holds both the interrupted change and the list of those given up, so a crash leaves a change in one or the other.
- **What may still arrive blocks everything else.** If `settle` finds that an interrupted change cannot be sent again, for example because someone else has changed the resource since, the change stays pending until it can be abandoned. A deletion names a resource, not its ID, so one that arrives late would otherwise delete whatever has been made under that name since.
- **An image is replaced only if `protected = false` was applied first.** Anything but labels, description and family needs that. The old image is deleted before the new one is made, so the plan says that the archive must be in Cloud Storage. Disks made from an image stay.
- **What an image was made from is compared with the earlier declaration.** Google is not known to report `rawDisk.source`. Adopting an image takes it from the declaration if Google leaves it out, and says so; if Google reports another one, adopting is refused.
- **Labels of an image are the one change without a request ID,** because Google takes none for it. If it was interrupted, `settle` looks at the image: if it has the new labels, the change is done. If it still has the old ones, the request is sent again for at most ten minutes, and Google's fingerprint lets only one of the two through.
- **Uploading and removing keep no record,** because Cloud Storage takes no request ID. Each step follows from what Cloud Storage has now, is tried once, and is then looked at again, whether an answer came or not. What makes this safe is in the requests:
  - The archive is named by its SHA-256, and is written only if nothing has that name. What is there must have the size and MD5 of the local archive, or it is left alone.
  - It is deleted by the number that Cloud Storage gave this very copy, so a deletion that comes late cannot hit a later one.
  - The bucket is public to nobody, keeps nothing of what is deleted, and deletes everything after a day. An upload that arrives after the clean-up therefore disappears too. A bucket that differs, or that belongs to another project, is refused and left alone.
  - The address that Google gives for an upload lets anyone write there for a week. It is kept in memory only, and no message contains it. An interrupted upload starts from the beginning.
- **The order of uploading and removing is a checked model too.** `tests/xsh/test-cloud-upload-model.xsh` takes the engine's own decisions and requests, and lets them arrive late, get lost or be interrupted in every order, with one deed of someone else in between. It finds none in which another archive is replaced or deleted, or ours stays for good, unless someone else takes the rule off the bucket. It finds a failure if one of these is left out: the precondition of the upload or of either deletion, the comparison of the bucket or of the archive, the rule that deletes after a day, the switch that turns soft delete off, or the list that tells projects apart. It assumes that Cloud Storage's answers are true and complete. That unreadable or partial ones are refused, and how parts are sent, is checked by ordinary tests in `test-cloud-upload.xsh`.
- **The order of these steps is a checked model.** `tests/xsh/test-cloud-model.xsh` visits every order of crashes, lost and late requests, waiting and forgetting for one change, and finds none in which it is done twice, done after it was given up, or done without a trace. It decides by age with the engine's own functions. Leaving out any one of the rules makes it find a failure. It assumes that Google remembers an ID for twenty minutes and that a request arrives within eight; with five minutes of memory it finds a change that is done twice.
- **Planning judges only what was read before.** `observe` reads the declared resources, and `plan` is a pure function of the declaration, the state and those answers.
- **Only the reviewed plan is applied.** Each plan is saved under the SHA-256 of its text, and `apply` must be given that digest. It checks the file against it, reads and plans again, and stops if the result differs. A later plan never takes the place of an earlier one.
- **A resource that was not made or adopted here is never touched,** even if its name matches: the recorded ID must match too, when it is read just before the request (see the first limit).

## Limits

- Google has no fingerprint to check for networks, firewall rules, or whether a disk is deleted with its instance, and none for any deletion. The values that a change replaces are compared with the plan just before the request. Someone else's change in the instant after that is overwritten if it is to the same field. If it is to another one, the next plan reports it.
- Google keeps operations for a limited time. If a resource was made by a change that is looked into after that, the engine cannot tell: after `abandon`, `plan` says that the resource exists, and `adopt` records it.
- Two machines with a state directory each could both change the same resource. Use one machine; for boxes it is the Mac.
- How long Google remembers a request ID is a guess (see [how it works](#how-it-works)). If it is less than the engine waits, a change could be sent twice.
- An interrupted change is finished even if the declaration has changed since, because its plan was reviewed.
- Signing in, renewing access and reading with it have been done against Google itself. Withdrawing access and the refusals have been tested against a pretended Google only.
- While an instance is being replaced there is none. If Google then refuses to make the new one, only its disks are left.
- A new instance is made from the declaration only. What someone else added to the old one, and nobody declared, is lost.
- A label can be changed but not removed, and what only others declared as labels stays.
- Anything that others attach to an instance, such as another disk, makes the plan replace it, unless it is declared too. The plan says so, and is refused if the instance is protected.
- Changing and replacing subnetworks, disks and instances has been tested against a pretended Google only. It accepts just the requests that Google's description lists, but what it answers for these kinds was written by hand.
- A service account is only compared. Reading it needs the scope `cloud-platform`, which opens everything that the account may do, so signing in does not ask for it. (Google's reference page also names `iam`, which its API description does not.) A plan without it says that the account was not looked at. To adopt or compare it, set `GOOGLE_OAUTH_ACCESS_TOKEN` to a token that has that scope. Whether the account is disabled is not compared.
- Images, uploads and service accounts have been tested against a pretended Google only. What it answers was written from Google's documentation. If Google reports a bucket or an image in another form than expected, the engine refuses to go on, or wants to make the image anew; it does not change anything by mistake.
- A bucket can be named in a request only by its name. If a deletion of the bucket arrives late, and the same account has by then made another empty one of that name, also in another project, that one is deleted. The model shows this.
- An archive that nobody removes goes away at an unknown time. Google says that a new rule can take up to 24 hours to take effect, and that it deletes some time after an object is a day old, without naming a limit. It also says that it does not charge for the time after that day.
- Replacing an image needs its archive in Cloud Storage at that moment. The engine does not look whether it is there. If it is not, the old image is deleted and the new one cannot be made until the archive is uploaded again.
- The roles and the probe have been tested against a pretended Google only. Google documents for instances and disks that a condition is checked with the name of what is being made, and not for the other kinds. It does not name the permission for reading the archive of an image; the role allows reading the objects of our own buckets. If one of these is different, Google refuses the request.
- The account's setup has been tested against a pretended Google only, `tests/support/fake_iam.xsh`. It accepts just the requests and fields that Google's API descriptions list, as copied into `tests/fixtures/cloud/iam_requests.json`. What it answers was written from Google's guides. Those do not say what Google answers about a role whose ID is blocked.
- `probe` cannot ask whether something may be made under a name, nor about buckets. Only a trial shows that.
- The state directory is the only record of what was made or adopted here. If it is lost and there is no [copy](#keeping-a-copy-of-the-state), adopt again; a test shows that this gives the same records, with protection as declared. Drift from before, and changes that were given up, are then no longer visible.
