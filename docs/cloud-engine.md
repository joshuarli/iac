# An experiment: changing Google Cloud resources without OpenTofu

`lib/cloud.xsh` plans and applies changes to networks, subnetworks, firewall rules, disks, images and instances, and adopts those that others made. Service accounts it only adopts and compares. It owns the resources of boxes since 2026-12-22.

It changes only resources whose names start with `iac-trial-`, and five of boxes by their exact names: the instance `boxes`, the disks `boxes`, `boxes-alpine` and `boxes-data`, and the firewall rule `boxes-ssh`. The disk `boxes` and the rule `boxes-ssh` no longer exist; the rule stays allowed, because declaring it again is the way back to a host that Tailscale no longer reaches. `EXACT` in `lib/cloud.xsh` lists all five with their project and location, so nothing of the same name elsewhere is meant. The network, the subnetwork and the service account of boxes are only compared. That check sits where requests are sent, so a wrong declaration or state file cannot reach anything else. `plan` and `adopt` refuse to send anything but a read.

## Use

```sh
X="sh bootstrap/pinned xsh tools/cloud.xsh --"
$X plan tests/fixtures/cloud/trial.toml .work/cloud            # prints the plan and its digest
$X plan tests/fixtures/cloud/trial-instance.toml .work/cloud 0.50 24    # the same, but refuses if that would cost more than $0.50 in 24 hours
$X apply tests/fixtures/cloud/trial.toml .work/cloud DIGEST
$X settle tests/fixtures/cloud/trial.toml .work/cloud          # after an interruption
$X abandon tests/fixtures/cloud/trial.toml .work/cloud         # if settle says that it cannot find out what happened
$X adopt inventory/cloud/boxes.toml ~/.local/state/iac/cloud/boxes    # record what others made
$X plan inventory/cloud/boxes.toml ~/.local/state/iac/cloud/boxes     # compare; changes nothing
sh bootstrap/pinned xsh tools/cloud_drill.xsh -- .work/drill    # kills real changes at every step
```

Run the drill whenever `lib/cloud.xsh` or `lib/cloud_google.xsh` changes. The owner has allowed that without asking each time: it makes only free `iac-trial-` networks and firewall rules, and deletes them. `cloud_drill.xsh -- .work/drill instance` does the same with a virtual machine: it makes one, gives it another boot disk together with a data disk and Secure Boot, takes all that back, replaces it, and deletes it with its disks. It checks that the machine runs after each part and keeps its ID and internal address until it is replaced. That costs money, so ask the owner first, and it has to fit [the budget](#the-budget). Its first run against Google got through three quarters of it in fifty minutes, and then stopped at a deletion of the machine that had ended on its own; what that change said was not kept then. The second run, with a new token for each change, reached the last deletion of the machine after about seventy minutes. Google then took more than the five minutes the engine waits, so the engine left the change for `settle`, which finished it.

To try the drill itself without Google or a token, set `IAC_FAKE_GOOGLE` to a directory, for example `.work/drill/google`. It then uses the pretended Google of the tests. The drill stops if a change ends on its own before it can be killed, for example because Google refused it or a token expired, and prints what that change said. A change that the engine left for `settle`, because its connection failed, its answer was lost or Google had not finished it in time, is settled and counted as left unfinished instead. The third run against Google lost a connection while stopping the machine, about forty minutes in: the engine reported the network error as a plain failure then, although the change was recorded and `settle` finished it. A failed connection now leaves the change unfinished, as a lost answer always did. The fourth run got through all but the last few changes in about seventy minutes. It stopped at the deletion of a disk that Google had done in 150 milliseconds but did not list yet when `settle` asked, less than a second later, so `settle` said that nobody could know whether it happened. Twenty seconds later Google listed it, and `settle` finished it. While a change could still be sent again, a deletion of something that is gone but not listed now leaves the change unfinished, and the drill settles it again until Google lists it. The fifth run, with that change, killed and settled 94 of the 165 changes before it was stopped because the work was paused. The sixth, the first on Threadripper, stopped after nine changes, when a read before the change timed out: nothing had been sent, but the drill took the change for one that ended on its own. The drill now asks again when a read cannot reach Google. The seventh killed and settled all 132 changes of the four steps, and four more killed midway, in an hour. It then stopped at turning on the machine's deletion protection: Google did that 1.3 seconds after the change was written down and took 112 milliseconds, but did not list it yet when `settle` asked, so `settle` took the engine's own change for someone else's and told to give it up. Two minutes later Google listed it, and `settle` finished it. While a change could still be sent again, an update after which everything it would replace is already as it makes it now leaves the change unfinished too, and the drill settles it again until Google lists it; if Google never does, it is given up like any other change that nobody knows about. The eighth run, with that change, killed all 165 changes in 75 minutes, settled each and left nothing; none of its reads failed, and Google listed every change before `settle` asked, so that run did not need the new wait.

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

On a machine without a browser, open the printed address on any device. After the consent, that browser ends at a page that does not load, because its address, `http://127.0.0.1:PORT/?...`, means the machine that waits. Copy it and run `curl 'ADDRESS'` on that machine within five minutes. The code in it works once, and only for the login that waits.

A sign-in is kept for the project that the client was made in, and `cloud.xsh` uses it only for declarations of that project. Google itself does not limit it so: the token would work for every project the account can reach.

If `GOOGLE_OAUTH_ACCESS_TOKEN` holds an access token, that is used instead, and kept nowhere. The recorder does not use the sign-in, so it needs one. Nor does the drill if one is given; otherwise it gets a new token from the sign-in for each change, because a token lasts an hour and the drill with a machine takes longer.

### An account of its own

The engine's rule about names protects only against its own mistakes. For Google to refuse everything else, the engine has to act as an account that may do no more than its requests need. `tools/cloud_bootstrap.xsh` makes that account, its roles and their grants, and lets one person sign in as it. It was applied to the project of boxes on 2026-12-20, before that last part existed.

```sh
B="sh bootstrap/pinned xsh tools/cloud_bootstrap.xsh --"
E=serviceAccount:iac-engine@PROJECT.iam.gserviceaccount.com
$B plan PROJECT $E SERVICE_ACCOUNT user:ADDRESS .work/cloud ~/Downloads/client.json    # changes nothing; prints what is missing, and a digest
$B apply .work/cloud DIGEST ~/Downloads/client.json
$B undo PROJECT $E SERVICE_ACCOUNT user:ADDRESS ~/Downloads/client.json                # takes all of it back, without asking
R="sh bootstrap/pinned xsh tools/cloud_role.xsh --"
$R probe DECLARATION...                       # asks Google what the access in use may do; changes nothing
$R show >inventory/cloud/roles.json           # after the engine's requests or its rule about names have changed
```

`SERVICE_ACCOUNT` is the address of the account that instances run as. It must exist. The second argument says who gets the roles: a service account of the project, which is made if it is missing, or a person, as `user:ADDRESS`. The one after `SERVICE_ACCOUNT` says which person may sign in as that service account, or `nobody`.

**This program is not part of the engine.** It can change who may do what, and the engine must never be able to.

- It never uses the engine's sign-in. An owner of the project signs in for each run: the program prints an address, the browser ends at a page that does not load, and that page's address is pasted back. The program writes that access nowhere. Instead, a token with the scope `cloud-platform` can be given in `IAC_BOOTSTRAP_TOKEN`, which the engine does not read.
- The access itself ends within an hour, but Google always sends a refresh token along, which does not. The program drops that token without using it, and Google keeps on record that this person allowed this client everything in Google Cloud. The program does not withdraw this: Google then ends all that this person allowed any client of the project, and so the engine's sign-in too, if the same person made it. Another client in the same project would not help. The program says this after each run that had a sign-in. To end it, remove the app at <https://myaccount.google.com/permissions>, and sign the engine in again if needed.
- The client file is the one from [signing in](#signing-in), from the same project. The Service Usage API must be on there. If one of the other APIs that are needed is off, the first plan only turns it on.
- A test fails if a file of the engine names this program, or if this program uses a module that can read the engine's sign-in. Another fails if a role in `inventory/cloud/roles.json` holds a permission to change policies, roles, service accounts or their keys, or to act as another account than that of the instances. `plan` and `apply` refuse such roles too. Only known kinds of resource are let through, so a permission that Google adds later is refused until someone looks at it.

**What it refuses.** The engine can run programs on its instances, and those can do all that the account of the instances may do. So `plan` and `apply` refuse, and name the grants, if the engine or that account has anything else in the policies of the project and of its service accounts, also through `allUsers` or `allAuthenticatedUsers`. What is granted on a folder, on the organization, on single resources such as buckets, or to a group or another set of accounts is not seen. A disabled account is only reported.

**What it changes, and what it leaves alone.**

- All grants on the project are one document at Google. The program reads it, changes only the grants of these four roles to this member, and sends it back with the etag that it was read with. Google refuses it if someone else changed it in between. Only then does the program start again, at most six times.
- It asks for and sends version 3 of that document. With a lower version Google would drop the conditions of everyone's grants.
- A grant belongs to its condition. So after the rule about names has changed, `plan` shows that the old grant goes and the new one comes.
- The person who may sign in as the engine's account gets `roles/iam.serviceAccountTokenCreator` on that account only, never on the project or on another account. If others have any role on the engine's account, `plan` says so and leaves it: they may be able to act as the engine. That includes a person who was named in an earlier run.
- If others have one of these roles, it says so and leaves their grants. If the role itself is changed, made or restored, `plan` also says what that changes for them.
- Each run reads the policies of all service accounts of the project. If the engine can still act as another one than the one named, from an earlier run, `plan` takes that away.
- After an interruption, `apply` can be given the same digest again. It does what is left, and refuses if anything else would have to be done by now. `undo` can be repeated too.
- A new account or role can take Google some minutes to know everywhere. A grant that is refused for that reason is not tried again by itself: run `apply` again.
- `undo` keeps a role that others still have on the project or any of its service accounts, an account that it did not make or that others have given more to, and the APIs that were turned on. It refuses if `SERVICE_ACCOUNT` does not exist. If someone else deleted the engine's account, it takes away what Google still lists for it as `deleted:`.
- Google keeps a deleted role for seven days. `apply` restores it, and then changes it if needed. After that its ID stays blocked, for up to 44 days after the deletion, and nothing can be done but wait.

| Role | What it allows | Where |
| --- | --- | --- |
| `iacCloudRead` | reading each kind of resource but the service account, listing reserved addresses, and listing those that `probe` asks about | the whole project |
| `iacCloudChange` | changing networks and subnetworks, looking up operations, listing buckets | the whole project |
| `iacCloudChangeNamed` | changing disks, images, instances, firewall rules, buckets and the objects in them, and stopping, starting and rewiring the disks of instances, and giving them an external IPv4 address or taking it away | only what is named `iac-trial-...`, and what `EXACT` lists |
| `iacCloudActAs` | reading the service account of the instances, and giving it to an instance | only that service account |

If the table of roles has changed, `cloud_bootstrap.xsh` has to be planned and applied again before the engine can use what is new. Until then Google refuses it, and nothing is changed.

Applying needs all four. Planning and adopting need the first, and the last if a service account is declared. The roles follow from one table in `lib/cloud_role.xsh`. A test sends every request to the pretended Google, and fails if one has no entry there or if an entry is never used. It cannot tell whether the permissions in an entry are right: those come from Google's reference, and only a trial proves them.

**Names limit only some of it.** Google's conditions cannot look at the name of a network, a subnetwork, an operation or a service account. So the account can change every network and subnetwork of the project, and delete those that nothing uses. It can also attach firewall rules that it may change to any network. It can read every resource of these kinds except service accounts, including the metadata of instances.

Google takes [12 logical operators](https://docs.cloud.google.com/iam/quotas) in a condition. Comparing the type of each resource would need more, so the condition compares the service, which has the same effect here: the role has no permission for other kinds of Compute Engine, and a name says what kind it is. The condition has 10 now, so two more exact names fit. A test counts them.

Two narrower ways were not taken: conditions on tags, because attaching tags needs further requests and permissions, and IAM policies on single subnetworks, because they would have to be set on each one after it is made and so cannot cover those that the engine makes.

`probe` asks about the project and about each declared disk, image, instance, firewall rule and service account. It fails if something needed is refused, if something is allowed that should not be, or if a question stays open. It also fails if the engine may change nothing that is declared, because then it has not asked about `iacCloudChangeNamed`. The declaration of boxes is enough for its disks, instance and firewall rule; one with an image named `iac-trial-...` adds the images. Whatever is declared must exist. Questions about the project and about service accounts need a token with the scope `cloud-platform`, and the Cloud Resource Manager API turned on.

A probe that passes does not show that the account may do nothing else. What should be refused is only a sample; only reading the IAM policies of the project and of its service accounts shows everything that is granted. A condition that is too wide is noticed only if it covers a declared disk, image, instance or firewall rule that the engine may not change. The declaration of boxes has none, so the probe says nothing about that unless another declaration names one that exists.

**Signing in as that account.** A service account cannot sign in by itself, so a person does it for the account, without a key:

```sh
$L logout PROJECT                                       # only if signed in already
$L login ACCOUNT ~/Downloads/client.json as iac-engine@PROJECT.iam.gserviceaccount.com
$L status PROJECT                                       # asks Google for access as the account
```

- `ACCOUNT` must be the person that `cloud_bootstrap.xsh` was given. After a new grant it can take some minutes until Google knows it.
- For each command the engine then asks Google for a token of the service account with [`generateAccessToken`](https://docs.cloud.google.com/iam/docs/reference/credentials/rest/v1/projects.serviceAccounts/generateAccessToken). It ends after an hour, is printed nowhere and written to no file. If Google gives none, the command fails; the person's own access is never used instead.
- That token has the scope `cloud-platform`, so the engine can also upload archives, look at the service account of the instances and run `probe`. The roles limit what it can do.
- What is kept on this machine covers only the address of the person and the scope `iam`, not Compute Engine or Cloud Storage. It is still the person's own: whoever has it can use IAM as that person, for an owner also to change service accounts and roles. Google's reference names this scope for the request, but its API description names only `cloud-platform`. Google offers it when signing in (shown on 2026-12-23).
- Without `as`, the engine acts as the person who signed in, as before.

The other way is a Google account for a person that is used for nothing else. Give it the roles, and sign in as it without `as`.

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
$B enable STATE_DIRECTORY HOST:DIRECTORY PUBLIC_KEY    # once per state directory: saves a copy now and after every change
$B save STATE_DIRECTORY [HOST:DIRECTORY PUBLIC_KEY]    # prints the name of the new copy
$B list HOST:DIRECTORY
$B check HOST:DIRECTORY                                # compares every copy with the digest in its name; needs no key
$B restore HOST:DIRECTORY NAME STATE_DIRECTORY KEY_FILE
```

Without `HOST:` the directory is on this machine. `ssh` must reach the host without asking anything. Use one directory there for each state directory.

`enable` writes the destination and the public key into `backup.json` in the state directory. These are references only, never a key that opens a copy. From then on `cloud.xsh` saves a copy after every `apply`, `settle`, `abandon` or `adopt` that changed the state, also one that stopped with an error partway, because the state then holds the change to settle. A process that is killed saves nothing; the `settle` that follows changes the state and saves a copy. When the change succeeded but the copy could not be saved, `cloud.xsh` says that the change was made, names the `save` command that makes up for it, and exits 1. Nothing retries it later. A state directory without `backup.json` gets a note that it is not backed up.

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

`inventory/cloud/boxes.toml` owns the resources of boxes since 2026-12-22, when it gave the instance its Alpine boot disk. If a value changes outside, `plan` names it as drift. A virtual machine in `inventory/hosts.toml` names its declaration with `cloud = "boxes"`, in place of the `placement` host of a machine that runs on ours.

A resource that the declaration no longer has is deleted, if it may be changed at all. `@network/NAME` in a field links to a declared resource, and these links decide the order. Links to anything else, such as a machine type or the default network, must be complete, because Google answers with complete ones. For the same reason an instance's account is given by its address, not as `default`.

Beside `kind`, a resource can have:

- `protected = true`: no plan deletes or replaces it. A disk or an image is protected unless it is declared with `protected = false`. A protected instance gives up a disk only with `detach`, below. The state remembers this, so taking the resource out of the declaration does not lift it. To lift it, declare `protected = false` (for anything but a disk or an image, leaving it out is the same) and apply that plan first; only a later plan can then delete or replace the resource. Adopting never lifts it.
- `detach = "@disk/OLD"`: for a protected instance, allows one thing: that its disk OLD, and no other, is taken off. If that is its boot disk, the instance is stopped for it. See [another boot disk](#another-boot-disk).
- `costs = ["e2-micro"]`: everything about it that Google may charge for. The engine works out this list itself and refuses to make or change a resource whose declaration does not say the same. It knows machine types, disks, the storage of images, for which `storageLocations` must name one place, external IPv4 addresses, images of other projects and firewall logs, and refuses fields of disks, instances and subnetworks whose cost it does not know, also inside an instance's disks, network interfaces and scheduling. A reserved external address (`natIP`) is one of them. This list has no prices; see [what it costs](#what-it-costs). It says nothing about traffic, or about a licence that an image of the same project may have inherited.

### What it costs

The amount is an estimate. It is worked out from list prices over the hours given, before anything is asked of Google. Google is told nothing about it, and nothing stops or deletes a resource when the hours are over, except [an instance with an end](#an-instance-that-google-ends). What the engine may make in a month is limited by [the budget](#the-budget). Neither is a cap on the bill: use a budget in Google's billing console too, to be warned about what is actually charged.

`plan` prints what everything declared costs for a month of 744 hours at Google's list prices, whether it exists already or not. With an amount and a number of hours it refuses, before it asks Google anything, if that would cost more. Disks that are no longer declared but [not deleted yet](#another-boot-disk) count too, as they are recorded; `plan` knows them only after it has asked Google, and then refuses. The limit is saved with the plan, and `apply` holds all of this against it once more before it asks Google anything.

The prices are in `lib/cloud_prices.xsh`, each with its day and page. Look them up again before relying on them; nothing does that by itself. They are for Oregon (`us-west1`) only. Anything without a price there is refused, with or without a limit: other regions and machine types, images of other projects, firewall logs, and an image without `archive`, because that says how large it is. To add one, add a line to the table. For a `hyperdisk-balanced` volume `provisionedIops` and `provisionedThroughput` must be declared, because Google otherwise gives it more of both the larger it is, and charges for what is above 3,000 IOPS and 140 MBps. A Spot instance (`provisioningModel = "SPOT"`) has a price of its own, such as `n4a-standard-8 Spot`, which Google can change every day. An archive in Cloud Storage counts with the size in `[upload]`, such as `costs = ["1 GB Cloud Storage in US-WEST1"]`, which `upload` insists on, or with what the declared images are made from, if that is more. So a declaration without an image yet can be planned too.

Where something is in doubt, the higher amount counts: a month is the longest one, amounts are rounded up, an instance counts as running all the time, and an archive as if it stayed. The free allowance is printed but not subtracted, because it is for all projects of a billing account together, and boxes may already use it up. Not in the sum are:

- traffic to the internet, and the requests to Cloud Storage;
- what this plan deletes or replaces, for the short time until it is applied;
- what is not declared, including what a change that was given up may have left.

### Another boot disk

To give an instance another boot disk, declare the new disk and name it in the instance:

```toml
detach = "@disk/boxes-vm-1"                      # only if the instance is protected
disks = [{ boot = true, autoDelete = false, source = "@disk/boxes-vm-2" }]
```

The plan makes the new disk, stops the instance, detaches the old disk, attaches the new one and starts the instance. These are changes of their own, and each is written down, can be interrupted and is settled like any other. To go back, declare the old disk again, with `detach` naming the new one.

- **Other disks and `shieldedInstanceConfig` can change in the same plan.** Further disks are attached after the new boot disk, and Secure Boot, the virtual TPM and integrity monitoring are changed before the instance starts again, because Google allows that only while it is stopped. So an instance can move to a system that does not start with Secure Boot in one plan.
- **A data disk alone needs no stop.** Declaring a further disk attaches it to the instance as it is, also if that is protected, because it takes nothing away. Leaving one out takes it off without a stop. On a protected instance that needs `detach` with its name, one disk in each plan. The engine does not know whether the system in the instance uses the disk: unmount it there first.
- **`shieldedInstanceConfig` alone** stops and starts an instance that is not protected. A protected one is not stopped for it; change it together with the boot disk, or stop the instance yourself before.
- **The instance stays the same.** It keeps its ID, its internal address, its service account and its other disks. An external address is kept only if it is reserved; Google takes back any other when the instance stops, and gives it a new one when it starts. The plan names every external address that may be lost, IPv4 and IPv6, and the new ones are recorded. Whoever uses such an address from outside, for example in DNS, has to be told the new one; or reserve it before, which Google allows for an address that is in use.
- **The old disk stays.** The engine never deletes it as part of this, also if it is not declared any more. A plan deletes no disk if it makes, stops or starts an instance or changes which disks it has, nor while any declared instance is not running, because that one may never have started from its new disk. It names the disks that it keeps for now, with the reason. So an instance that is meant to stay off keeps every disk from being deleted until it has run or is no longer declared. If Google would delete either disk with the instance, that is switched off first. The new disk must be declared with `autoDelete = false`.
- **It runs afterwards if the engine stopped it.** That it ran is written to the state file together with the request that stops it, and stays there until it has been started. If it turns out that this request did nothing, for example because Google refused it, that is taken back. One that was off stays off. Declaring the old disk again after an interruption leads back by the same rules.
- **You can stop or start the instance meanwhile.** If you stop it before the engine does, it stays off. If you start it after the engine has stopped it, nothing is left to start; stopping it again is then your decision too. The engine notices this because Google reports when an instance was last started. While Google is still starting or stopping it, the plan is refused if the engine owes a start, and asks you to plan again. Only if an interrupted stop can never be settled, and the instance is off when you abandon it, is it taken as stopped by the engine: the next plan starts it, and says that someone else may have stopped it. Check that before you apply it.
- **The plan says how the instance is** while it is stopped for this or has no boot disk, also if the plan is refused. `settle`, and an `apply` that fails, say it too, with what leads on or back. `settle` can itself stop the instance, if that was the interrupted change, and prints which change it has finished.
- **`detach` names a disk, because that is the smallest permission that ends by itself.** A switch such as "may be stopped" would stay on for every later change. Once the named disk is off, it allows nothing more, and can stay in the declaration. Lifting `protected` instead would also allow deleting and replacing the instance, which is what this is meant to avoid.

### An external IPv4 address

An instance has none unless its declaration says why, because one costs about $3.72 a month and is open to everyone. To let an instance reach what has only IPv4, give its network interface an entry, and declare the cost and the reason beside `kind`:

```toml
costs = ["e2-micro", "external IPv4 address"]
external_ipv4 = "to reach api.github.com, which has no IPv6"
networkInterfaces = [{ subnetwork = "@subnetwork/boxes-subnet", accessConfigs = [{ type = "ONE_TO_ONE_NAT" }] }]
```

- **It is added while the instance runs,** by [`addAccessConfig`](https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/addAccessConfig), also if that is protected, because the instance stays as it is otherwise. The plan is refused while the instance is off. If the same plan stops the instance, the address comes after the start.
- **Only that is done in place.** Anything else about the interfaces, such as another network tier or an address in place of one that is there, still needs a replacement, which protection refuses.
- **Google chooses the address,** and another one after each stop. A reserved one cannot be declared.
- **To take it away,** declare `accessConfigs = []`, and leave out the cost and the reason. That is done while the instance runs, by [`deleteAccessConfig`](https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances/deleteAccessConfig), and before anything in the same plan that stops the instance. Leaving out `accessConfigs` altogether is refused. If the address is gone already, only the records change.
- **The plan names the address that is lost.** Google gives it to others, so it cannot be had again. The engine asks whether someone has [reserved](https://docs.cloud.google.com/compute/docs/reference/rest/v1/addresses/list) it. A reserved one stays, and Google goes on charging for it: $0.01 an hour while nothing uses it, twice as much as in use. The plan says so; releasing it is not done here.
- **An IPv6 address must be left.** The plan names it, and is refused if there is none, unless the instance declares `internal_only = "..."` with the reason. That Google reports an IPv6 address doesn't show that anyone can reach the instance by it, so try that first.
- **Google finds the entry by its name.** So just before the request the engine looks whether that name still means this address, whether no IPv6 entry has the same one, and whether the IPv6 address is still there. If not, it sends nothing.
- **It opens nothing by itself.** What may come in is decided by the firewall rules of the network. Without one that allows it, Google [denies all incoming traffic](https://docs.cloud.google.com/firewall/docs/firewalls), also to an instance with an external address.

### Reaching IPv4 without an address

Threadripper is the tailnet's exit node, so an instance with only an IPv6 address can still reach GitHub and other places that have no IPv6. The [policy](../render/tailscale/policy.json) lets only `boxes` and machines with `tag:cloud-worker` use it; everyone else keeps reaching the machines of the tailnet and nothing beyond.

- **On Threadripper:** [`exit-node.sysctl.conf`](../render/tailscale/exit-node.sysctl.conf) is `/etc/sysctl.d/91-exit-node.conf`, and `tailscale set --advertise-exit-node` was run once. The order in that file matters: with IPv6 forwarding on and `accept_ra` still 1, the host loses its own IPv6 route.
- **In Tailscale:** the owner applies the policy, and then approves the exit node under the machine's route settings. In the other order, every machine of the tailnet could use it meanwhile.
- **On an instance:** `tailscale set --exit-node=threadripper --exit-node-allow-lan-access`. Public traffic then depends on Threadripper, so `boxes` turns it on only for work that needs GitHub: Tailscale itself, Alpine's packages, Google's APIs and Docker Hub answer over IPv6.

On Google guests, route `169.254.169.254/32` through the main table at priority 5000, ahead of Tailscale. The image installs this rule at boot. On an older host first check `ip -4 rule show` and add the missing rule with `doas ip rule add to 169.254.169.254/32 priority 5000 table main`. With the exit enabled, `ip -4 route get 169.254.169.254` must use the local Ethernet interface. Check that `curl -fsS --max-time 5 -H 'Metadata-Flavor: Google' http://169.254.169.254/computeMetadata/v1/instance/name` returns the expected name. LAN access alone left this request timing out on the control host.

### The budget

`inventory/cloud/budget.toml` says how much Google Cloud may cost in a calendar month for the whole billing account, and how much of that may be planned: $8.50 of $10. The same file and ledger also hold what [leased machines](compute.md#the-budget) of other providers may cost, and one limit for all providers together, which counts here too. Before `apply` or `upload` sends anything, everything that it would make, start or give an external IPv4 address has to fit, all of it together. `settle` sends nothing that was not admitted.

```sh
$X costs                    # this month; or --month 2027-01, and --json with amounts in billionths of a dollar
$X costs reconcile          # ask Google what is gone, so that it no longer counts
$X budget status            # how much may still be planned, and what is missing
$X budget credit WHO DOLLARS EXPIRES "where it was seen"    # EXPIRES is a day such as 2027-01-31
```

Three amounts are kept apart:

- **estimate**: the prices that were read, for as long as everything was planned to last;
- **committed**: the most that it can still cost. This is what has to fit. A Spot instance counts at the price of one that is not Spot, because Google can change the Spot price every day and promises no more than that it is lower. An instance that Google deletes by itself counts for its time and an hour more. Everything else, also a disk that is to go with its instance, counts until the end of the month, and in every later month, until Google says that it does not exist;
- **reported**: what Google has charged, with the free allowance and other credits listed separately.

What exists all the time, which is the declaration of boxes, is subtracted first, less the free allowance. That is $3.72 a month while boxes has its external IPv4 address, and nothing without it. Starting an instance of that declaration again is never refused.

The engine refuses if a price is missing, there is more than one, or it was read too long ago: 60 days, or 7 for Spot. It also refuses something without an end, so plan with DOLLARS and HOURS. And it refuses if nobody has recorded the credit in the last 35 days, or if the credit expires before the end or is less than what can still be needed. No API of Google's tells the credit, so somebody has to look at it in the console and record it with `budget credit`.

**The ledger** is `~/.local/state/iac/cloud/budget/ledger.json`, the same for all state directories. What is admitted is written there as a lease before the request is sent, under a lock, so two commands at once cannot both use the same money. A lease ends only when `costs reconcile` gets a 404 from Google, or `remove` has deleted the archive. A crash leaves it open. While a change is interrupted, `costs reconcile` leaves its leases alone; settle it first. Run it after a worker has ended, or the worker's disk goes on counting.

**Enable shared budget backups separately on the controller.** Choose a trusted destination for the ledger and keep the recovery key elsewhere. Enabling saves an existing ledger immediately. If there is no ledger yet, the first change creates the first copy. The encrypted copy includes open leases, credits and reported charges.

```sh
sh bootstrap/pinned xsh tools/cloud_backup.xsh -- enable-ledger "$destination" "$public_key"
sh bootstrap/pinned xsh tools/cloud_backup.xsh -- check "$destination"
```

The cloud and Boxes commands check for a changed ledger on return, even after a command error. They hold the writer lock only to read the snapshot. A missing setting produces a warning on change. A failed configured backup makes the command fail even if the financial change succeeded. Inspect the ledger before taking further action. Retry only the copy with `sh bootstrap/pinned xsh tools/cloud_backup.xsh -- save-ledger`. Use the same command after an interruption since a killed process can miss the check. Supplying a destination and public key to `save-ledger` still makes a single copy without changing the setting.

To rehearse recovery, select a verified `ledger-*.age` name from `list` and use a fresh private directory.

```sh
sh bootstrap/pinned xsh tools/cloud_backup.xsh -- restore-ledger "$destination" "$name" "$recovery_directory" "$private_key"
```

Restore refuses to replace an existing ledger. Keep admission stopped during a real recovery. Compare the copy with current provider resources and billing before using it. Newer leases and charges can be missing even from the latest copy.

**What Google reports** can be read from the standard [export of billing data to BigQuery](https://docs.cloud.google.com/billing/docs/how-to/export-data-bigquery-tables/standard-usage). This is off. To use it, turn the export on in the console, write the table's name into `export`, and let whoever runs `costs reconcile` read the table and run queries in its project (`roles/bigquery.dataViewer` on the dataset, `roles/bigquery.jobUser`, and the scope `bigquery.readonly` or `cloud-platform`); the engine's own roles do not have that. Up to the time that a report covers, the larger of the report and the ledger counts, so nothing counts twice. A report that comes late never leaves more to plan than there was.

### An instance that Google ends

An instance bigger than `e2-small` is made only if Google deletes it by itself, so that it ends even if this machine does not run any more:

```toml
disks = [{source = "@disk/NAME", boot = true, autoDelete = true}]
scheduling = {maxRunDuration = {seconds = "28800"}, instanceTerminationAction = "DELETE", automaticRestart = false}
```

`plan` refuses to make it without all three of these scheduling fields, for more than 86400 seconds, with deletion protection, or with a disk that is protected or not tied to it with `autoDelete`. Smaller instances may have an end too, by the same rules.

- **It works for ordinary instances, not only for Spot.** [Google's guide](https://docs.cloud.google.com/compute/docs/instances/limit-vm-runtime) requires the action for them, allows 30 seconds to 120 days, and says that the deletion can begin up to 30 seconds late. It logs that deletion as `compute.instances.deferredDelete`. The [API reference](https://docs.cloud.google.com/compute/docs/reference/rest/v1/instances) says that a disk with `autoDelete` goes when its instance is deleted; it says nothing special about this kind of deletion. All read on 2026-12-23, and seen the same day in [the trial](#what-the-trial-showed): the deletion began within six seconds of the announced time and took the disk with it.
- **The time counts from when the instance runs.** Rebooting changes nothing. Stopping it clears the time, also from inside with `poweroff` or by a host error. Then the machine costs nothing, but its disk does, and nothing deletes either. Starting it again begins the whole time anew, which is why `automaticRestart` has to be off.
- **Only the instance and its disks end.** A disk whose instance was never made, because the plan was interrupted before that, stays. So do images and firewall rules.
- **To end it earlier,** first apply the declaration with `autoDelete = false`, then one without the instance and its disks.
- **Afterwards the state still has what Google deleted.** Apply a declaration without it: that sends no deletion for what is gone, and takes it out of the records. Planning the old declaration again would make a new instance.

#### The trial worker

`tests/fixtures/cloud/trial-worker.toml` declares one `e2-standard-2` (2 vCPUs, 8 GB) with a 20 GB disk for eight hours. It has no external address, so it causes no internet traffic, whose cost no limit here covers. It is reached through boxes, which is in the same network, and everything a job needs is pushed that way from Threadripper. Starting it costs money, so ask the owner first. On Threadripper, in this repository:

```sh
X="sh bootstrap/pinned xsh tools/cloud.xsh --"
D=tests/fixtures/cloud/trial-worker.toml
S=~/.local/state/iac/cloud/worker
A=~/alpine/images/20261222T163137Z/disk.tar.gz
W=.work/worker; mkdir -p $W

# Start
$X upload $D $A
$X plan $D $S 3 24                      # prints DIGEST; the budget has to allow it too
$X apply $D $S DIGEST                   # if interrupted: $X settle $D $S, then plan and apply again
$X remove $D $A                         # the archive is not needed once the image is made

# Check: what Google reported when it was made has the end
$X show $D $S | jaq '.resources[] | select(.kind == "instance").settled | {scheduling, disks}'
$X plan $D $S 3 24                      # says "nothing to change" while it runs

# Reach it
cat >$W/ssh_config <<EOF
Host worker
  HostName 10.42.0.77
  User josh
  IdentityFile ~/.ssh/boxes
  IdentitiesOnly yes
  ProxyCommand ssh josh@boxes nc %h %p
  UserKnownHostsFile $PWD/$W/known_hosts
  StrictHostKeyChecking accept-new
EOF
ssh -F $W/ssh_config worker nproc

# End it early
sed 's/autoDelete = true/autoDelete = false/' $D >$W/untied.toml
$X plan $W/untied.toml $S               # one change: setDiskAutoDelete
$X apply $W/untied.toml $S DIGEST

# After that, or after Google has ended it: delete what is left
echo 'project = "default-512823"' >$W/none.toml
$X plan $W/none.toml $S
$X apply $W/none.toml $S DIGEST
$X remove $D $A                         # again, in case the first one was missed
$X costs reconcile                      # so that none of it counts any more

# Proof: each of the four is to be made anew, so Google has none of them. Do not apply this one.
$X plan $D $W/proof 3 24
```

Never run `poweroff` in it; that stops the clock.

#### What the trial showed

One worker ran on 2026-12-23 from 17:51 to 20:52 UTC, from `8259ac9`, with `maxRunDuration` set to three hours in a copy of the declaration, so that Google's own deletion could be seen. All else was as declared above.

**Workers on demand are not worth having now.** The long job took three times as long as on Threadripper, with the wait for memory there counted. The short one won only while it asked Threadripper for too much: `xsht test` of this repository waited 9.5 minutes for 4 GB, but uses at most 1.3 GB, and the one time it asked for 2 GB it started at once and was done in 92 seconds. So asking for no more than a job needs gains more than a worker does. Consider workers again if jobs that need 7 GB regularly wait longer than about 90 minutes.

| Job | Threadripper: wait, run | Worker: run | Largest memory use | Result on the worker |
| --- | --- | --- | --- | --- |
| `xsht test` here, 695 tests | 571 s, then 387 s on two cores; 0 s, then 92 s on all | 747, 641, 616 and 617 s | 1.3 GB there, 0.95 GB here | the last two passed, as on Threadripper; the first two failed 4 and 3 tests, for want of what is named below |
| xsh at `4c92155eb`: build of its programs from crates fetched beforehand, and its native suite, 18373 tests | 272 s, then 2370 s on two cores | 7722 s | 5.8 GB there while building, not counting file cache; the 7 GB limit held here | 24 tests failed that pass on Threadripper. There one other test failed, only while the host was busy |

- **Cost.** Everything declared is $0.07 an hour at list prices, so the three hours cost about $0.21. That is $0.04 for each of the five jobs that ran to the end, or $0.11 for each of the two that passed. By run time alone, one `xsht test` costs $0.01 and the xsh job $0.15. These are list prices and not the bill, which was not looked at.
- **Its two vCPUs are one core.** `xsht` runs one test for each physical core, so the first run and the xsh job used about half of the machine. With `-j 2`, `xsht test` took about 620 s instead of 747.
- **Setting up.** 46 s to upload the image's archive, under two minutes to make everything, and half a minute until SSH answered. The 1.5 GB for the xsh job took 105 s through boxes, and unpacking it 129 s.
- **The whole of xsh's tests does not fit.** Compiling the unit tests of its library was killed at 7 GB on Threadripper, even as the only job. The native suite is the largest part that fits. It ran in the root filesystem of xsh's pinned test image, without network.
- **The 24 failures come from the machine and the set-up,** going by their messages. 21 tests expect a filesystem that cannot share blocks between copies, and the image's XFS can. Two expect CPU features that the worker does not report. One found another `USER` than the account that ran it.
- **`xsht test` here needs `python3`,** for the snapshot schedule of discover, which the image does not have. One of its tests also takes longer than the default limit of two minutes on the worker, so the later runs had `--timeout 600s`.
- **Threadripper was busy with other work,** so its times are what a job gets there, not what the machine can do. Each was measured once. The two-core time of the xsh job is from a run whose set-up failed 80 tests; the result is from a later run in xsh's test container, with the programs already built.

**The end.** Right after the start Google reported the action `DELETE`, the end at 20:51:48, a disk with `autoDelete`, and no external address. The instance was stopping at 20:51:54. The disk was gone at 20:52:10 and the instance at 20:52:15. Then the image and the firewall rule were deleted as above. Google answered 404 for all four, and the bucket was gone too.

### The ARM worker

`tests/fixtures/cloud/arm-worker.toml` declares one `n4a-standard-8` (8 Arm Neoverse N3 vCPUs, 32 GB) with a 30 GB `hyperdisk-balanced` disk for eight hours. It is a Spot instance: Google may take it back at any time, and then deletes it with its disk, as at the end of its time. It is used like [the trial worker](#the-trial-worker), with this declaration, a state directory of its own, and the address `10.42.0.78`. Build the [ARM64 image](boxes/development.md#an-image-for-arm64) on Apple silicon. Leave the zeros in the declaration until `upload` returns the actual archive details. The engine refuses the placeholders.

For a short trial, set `scheduling.maxRunDuration.seconds` to `"900"` in a private copy before planning. On 2026-12-27 a worker in `us-west1-b` booted the Apple silicon build with the `gve` driver and NVMe root. It rendered XWeb's Stats Fleet page over SSH with no external address. The temporary upload and bucket were removed, then the instance, disk, firewall rule and image. Reconciliation showed no open Google leases. The ledger estimated $0.007461026 above the standing IPv4 charge. Billing export was off, so this estimate remains unverified against the invoice.

It costs $0.11 an hour at the Spot price that was read, but counts $0.31 an hour in [the budget](#the-budget), for nine hours, and its disk $2.45 for a whole month until Google says that it is gone. So at the beginning of a month it does not fit while boxes has its external IPv4 address: that would be about $9 of $8.50. Without the address a single worker can last about 18 hours. Run `costs reconcile` when it has ended; from then on it and its disk count only for the time that they existed.

What runs, on which architecture, what it costs and when it ends is in the ledger, not in Git, and not in the host registry:

```sh
$X costs --json | jaq '.leases[] | select(.released == null) | {name, machine, architecture, list, most, until, ends}'
```

- **If Google stops it instead of deleting it,** or someone runs `poweroff`, its time is cleared and its disk goes on costing money. It counts until it is deleted by hand, as in "End it early"; `costs reconcile` says that it is still there although it was to be gone.
- **If it was never made,** its disk may exist alone. Apply a declaration without it.
- **If Google deletes it while the engine is deleting it** and the engine is interrupted just then, `settle` cannot tell who did it. After 20 minutes `abandon` gives that change up, and the next plan only forgets it.

`tests/models/test-cloud-lease-model.xsh` goes through every order of these events for two workers at once.

### Making an image

Compute Engine makes an image from an archive in Cloud Storage. `tests/fixtures/cloud/trial-image.toml` shows a declaration with both the image and, in `[upload]`, the bucket for its archive. A bucket's name is taken for everyone, and must start with `iac-trial-`.

```sh
$X upload DECLARATION image.tar.gz      # prints what the image's declaration needs: rawDisk, and archive beside kind
$X plan DECLARATION STATE_DIRECTORY     # then apply, as above
$X remove DECLARATION image.tar.gz      # deletes the archive and then the bucket; the image stays
```

`protected = false` in that file is for a trial only: without it, an image is neither deleted nor replaced.

**A new archive gets a new image with another name,** such as `iac-trial-image-2`. Declare it beside the old one, with a new disk made from it, and give the instance [that disk](#another-boot-disk). If the new image cannot be made, nothing else has changed. The old image stays as long as it is declared. Once nothing needs it, declare it with `protected = false`, apply that, and take it out of the declaration; images are deleted last in a plan.

Replacing an image under its name deletes the old one first, so for a while there is none, and if the new one cannot be made there is nothing to go back to. It is still useful if something outside the declaration refers to the image by its name, or for trials, where nobody needs the old one. It needs `protected = false` and `archive = {bytes = ..., md5 = "..."}` beside `kind`, as `upload` prints it.

Just before an image with `archive` is made, or deleted to be made anew, also when an interrupted request is sent again, the engine asks Cloud Storage for the archive. Unless it is there with that size and MD5, nothing is sent. So what the image costs is also right the first time. This needs a sign-in with `storage`.

`upload` and `remove` can be interrupted anywhere and started again. Make the image within a day: some time after that Cloud Storage deletes the archive by itself. Keep the archive on this machine until it is removed there, because its checksums say what may be deleted. This needs a sign-in with `storage`, as above.

## How it works

- **No table of defaults.** When a resource is made, changed or adopted, the engine records every field that Google then reports and a client could have set. A later difference in a field nobody declared is reported as drift, and left alone. It is reported again by each plan until it is declared or undone, also if the engine itself changes something else in the same field.
- **Adopting records, and changes nothing.** It is also how to accept a resource that someone else made in place of a recorded one. It is refused unless every declared value is what Google has. It prints what Google reports that the declaration leaves open, and from then on a change to any of that is drift.
- **Google adds details inside lists,** such as a disk's device name. A list that is declared as before matches if Google has everything in it; a change to the added details is drift. A list that is now declared with more detail only has to match too. One that is declared differently otherwise must match exactly, because leaving out a detail can be the change: a firewall rule without ports opens all of them. For an instance, leaving out a detail is refused instead.
- **A declaration can change without anything to do at Google,** because it already is as now declared. The plan then says that only the records change, and that has to be applied too. Otherwise the next plan would compare with a declaration that nobody has any more.
- **Google's description decides what is valid.** `lib/cloud_compute.json` holds the fields of each kind, their types, and which ones only Google sets. `tools/cloud_schema.xsh` extracts it from Google's published API description and records that document's revision and digest. The published address serves only the newest revision.
- **Signing in follows Google's procedure for desktop programs,** with a one-time listener on this machine. It is refused if another account signed in, if the answer was not made by Google for this client or has expired, or if Compute Engine was not allowed. Access that is not kept is withdrawn, and the message says so if that fails. The refresh token is in one file for each project that only its owner can read, an access token stays in the process that asked for it, and no message contains either.
- **What can change in place is written by hand,** because the description says it only in prose. For an instance these are labels, tags, metadata, its deletion protection, `shieldedInstanceConfig`, whether a disk is deleted with it, [which disks it has](#another-boot-disk), and whether it has [an external IPv4 address](#an-external-ipv4-address). Disks are compared by what they are, because Google does not say in which order it lists them. For an image they are labels, description and family. Each is a request of its own, and is recorded on its own.
- **An instance is replaced when something else about it changes.** The plan says so, and shows a deletion and a creation. These are two changes: after a crash between them, the next plan makes the instance. Images are replaced too, as said below. Other kinds are never replaced; declare a new one with another name, and link to that.
- **The engine never deletes a disk as a side effect.** Google does, with [an instance that it ends](#an-instance-that-google-ends). An instance that would take a disk with it, or whose deletion protection at Google is on, is neither deleted nor replaced. This is looked at again just before the request. An instance cannot bring its own disks either: each is a declared resource. Instances that are no longer declared, or are replaced, are deleted before anything else happens, and disks are detached before any is attached, so that another instance can have them. A disk that is no longer declared is deleted only by a plan that neither makes, stops nor starts an instance, and only while every declared instance runs. So it is never deleted by one in which an instance gives it up, or before that instance has started from another one.
- **A disk is taken off by its device name, because Google knows no other way.** So just before the request the engine looks whether that name still belongs to the disk that was planned, and sends nothing if it does not.
- **What would keep an instance off is looked for before it is stopped:** whether each new disk is declared in its zone, is declared for no other instance and is used by none that keeps it, whether each device name can be put into a request and belongs to no other disk of the instance, and whether the new boot disk has the same architecture as the present one and starts in the same way (UEFI or not), as far as Google or the declaration says that for both. Only a data disk that each instance just reads can belong to several. Before an instance is made or replaced, the same is looked for as far as it applies, and that exactly one boot disk is declared. The plan is refused otherwise.
- **Google's fingerprints are used where it has them:** for labels, tags, metadata and subnetworks. The plan holds the one that was read, and Google refuses the change if the resource has another one by then.
- **Every change is written down before it is sent,** with a random request ID. Google ignores a second request with the same ID, and lets a client look up the operation that an ID started. So `settle` asks what happened, sends the request again only if Google has no trace of it, and finishes the record. Google does not say for how long it remembers an ID. After ten minutes `settle` therefore sends nothing. Ten minutes later, when nothing can be on its way any more, someone can look and run `abandon`; until then nothing else can be planned.
- **Google's clock measures those minutes.** The engine asks Google for the time before it writes a change down and before it sends one again. Without an answer that has a time, it does neither. It also sends nothing if this machine slept for more than a minute since the answer.
- **Giving up is one write.** The state file holds both the interrupted change and the list of those given up, so a crash leaves a change in one or the other.
- **What may still arrive blocks everything else.** If `settle` finds that an interrupted change cannot be sent again, for example because someone else has changed the resource since, the change stays pending until it can be abandoned. A deletion names a resource, not its ID, so one that arrives late would otherwise delete whatever has been made under that name since.
- **An image is replaced only if `protected = false` was applied first.** Anything but labels, description and family needs that, and the archive has to be there, [as said above](#making-an-image). Disks made from an image stay.
- **What an image was made from is compared with the earlier declaration.** Google is not known to report `rawDisk.source`. Adopting an image takes it from the declaration if Google leaves it out, and says so; if Google reports another one, adopting is refused.
- **Labels of an image are the one change without a request ID,** because Google takes none for it. If it was interrupted, `settle` looks at the image: if it has the new labels, the change is done. If it still has the old ones, the request is sent again for at most ten minutes, and Google's fingerprint lets only one of the two through.
- **Uploading and removing keep no record,** because Cloud Storage takes no request ID. Each step follows from what Cloud Storage has now, is tried once, and is then looked at again, whether an answer came or not. What makes this safe is in the requests:
  - The archive is named by its SHA-256, and is written only if nothing has that name. What is there must have the size and MD5 of the local archive, or it is left alone.
  - It is deleted by the number that Cloud Storage gave this very copy, so a deletion that comes late cannot hit a later one.
  - The bucket is public to nobody, keeps nothing of what is deleted, and deletes everything after a day. An upload that arrives after the clean-up therefore disappears too. A bucket that differs, or that belongs to another project, is refused and left alone.
  - The address that Google gives for an upload lets anyone write there for a week. It is kept in memory only, and no message contains it. An interrupted upload starts from the beginning.
- **The order of uploading and removing is a checked model too.** `tests/models/test-cloud-upload-model.xsh` takes the engine's own decisions and requests, and lets them arrive late, get lost or be interrupted in every order, with one deed of someone else in between. It finds none in which another archive is replaced or deleted, or ours stays for good, unless someone else takes the rule off the bucket. It finds a failure if one of these is left out: the precondition of the upload or of either deletion, the comparison of the bucket or of the archive, the rule that deletes after a day, the switch that turns soft delete off, or the list that tells projects apart. It assumes that Cloud Storage's answers are true and complete. That unreadable or partial ones are refused, and how parts are sent, is checked by ordinary tests in `test-cloud-upload.xsh`.
- **The order of these steps is a checked model.** `tests/models/test-cloud-model.xsh` visits every order of crashes, lost and late requests, waiting and forgetting for one change, and finds none in which it is done twice, done after it was given up, or done without a trace. It decides by age with the engine's own functions. Leaving out any one of the rules makes it find a failure. It assumes that Google remembers an ID for twenty minutes and that a request arrives within eight; with five minutes of memory it finds a change that is done twice.
- **Changing a boot disk is a checked model as well.** The single steps are safe by the rules above, but a detach or an attach that arrives late could meet an instance that is already further on. `tests/models/test-cloud-swap-model.xsh` lets every request of the sequence arrive late or get lost, kills the engine anywhere, and lets others do something in between: the other disk is declared, someone attaches the new one by hand, a label is declared that Google already has, or someone stops or starts the instance, also twice, which takes Google a while and can fail. It uses the engine's own plan and decisions and the pretended Google's rules. It finds no order in which an instance that should run is left off, one that someone stopped is started, a disk could be deleted with the instance, a step hits another disk than planned, or the former disk could be deleted before the instance has run from its new one. If someone stops or starts the instance in the very moment in which the engine's own request to do so arrives, either outcome counts as right. It finds a failure if one of these is left out: writing down that the instance ran together with its stop, taking that back when the stop did nothing, noticing a start by someone else, planning nothing for an instance that is owed a start while Google is still starting or stopping it, starting as a step that is still owed later, switching auto-delete off first, comparing before sending, the same request ID, the age before a change is given up, or the rule that an open change blocks the next plan.
- **Taking an external IPv4 address away is a checked model too.** A removal that arrives late could hit another address that the instance has got meanwhile. `tests/models/test-cloud-address-model.xsh` kills the engine anywhere, lets requests arrive late or get lost, and lets others change the declaration or the address twice in between. It finds no order in which another address or the IPv6 one is taken away, or in which one is left that is not declared. It finds a failure without comparing before sending, the same request ID, the age before a change is given up, or the rule that an open change blocks the next plan. If someone gives the instance another address in the very moment in which a request is on its way, that one can be hit.
- **These models share one search,** `tests/support/explore.xsh`. A model gives it a state's problem and the events that can follow. It visits every reachable state, nearest first, and returns a shortest order of events that ends in a problem. A search that stops at its limit is reported as incomplete and never as a pass. It knows nothing of clouds, so another model can use it.
- **Planning judges only what was read before.** `observe` reads the declared resources, and `plan` is a pure function of the declaration, the state and those answers.
- **Only the reviewed plan is applied.** Each plan is saved under the SHA-256 of its text, and `apply` must be given that digest. It checks the file against it, reads and plans again, and stops if the result differs. A later plan never takes the place of an earlier one.
- **A resource that was not made or adopted here is never touched,** even if its name matches: the recorded ID must match too, when it is read just before the request (see the first limit).

## Compared with OpenTofu and Terraform

```sh
make cloud-compare    # about a minute; the first time it downloads 145 MB, and it keeps 640 MB under .work/cloud-compare
```

This asks the engine, OpenTofu and Terraform what they would do about the same change, for each case in `tests/fixtures/cloud/compare/cases.toml`, and compares the answers: nothing, change in place, replace, create, delete or refuse, with the fields. The cases cover every kind of resource, changes of the declaration, and what someone else did at Google. Every difference has to be in `differences.toml` beside them, with its reason. The command fails if there is another one, and also if one that is listed does not occur.

- **It needs no Google.** The programs read from a pretended one on this machine, which answers with `live.json` and accepts nothing but reads. They see none of this user's settings or sign-ins, and any other way out is blocked.
- **Values are compared too.** The engine also carries out its plan, against the pretended Google of the tests. Of each resource that it and another program make or change, what Google then has must be what the other plans, for every declared field and for all labels and metadata. Such a difference cannot be reviewed away. Not compared are what the others know only once they apply, such as a link to something new, what nobody declared, and the archive of an image, which Google does not report.
- **The declarations are translated by rule:** Google's names with underscores, the few names that the provider chose otherwise, and links as references. So a case is written only once.
- **The state is the programs' own.** They import the resources from the pretended Google, and each case begins there. Only the archive of the image is added by hand, because Google does not report it and the provider would otherwise make a new image.
- **`tools/cloud_compare.lock.toml` pins all of it** by address, size and the SHA-256 that the publishers give, and each run compares the archives with that and unpacks them anew: OpenTofu in the version of boxes, Terraform, and each one's own build of Google's provider. Terraform is here only to test against. `iac` never needs it to run. Its licence, the BUSL, allows such internal use.

If the message of a refusal in `lib/cloud.xsh` changes, the table has to follow, because it has those messages in full.

The answers for the network and the firewall rule are real ones, from `recorded.json`. Those for the other kinds were written by hand, after what the provider recorded for boxes. OpenTofu and Terraform only plan here; what applying does at the real Google is not compared. For a resource that is replaced, the table names only the fields that force it. The comparison has run on macOS, and on Linux x86_64 since 2026-12-23.

## Types made from Google's description

`lib/cloud_types.xsh` has a record for each kind that this engine can change: the fields that a declaration may have, and the values of those for which Google lists them. None of the fields is required, because Google's description requires only the name. Service accounts have no record: nothing about them has listed values or costs money.

Which fields there are is decided in `FIELDS` in `tools/cloud_schema.xsh`: for subnetworks, disks, images and instances those that cost nothing or whose cost the engine names, and for networks and firewall rules all that a client can set. The rest comes from Google.

The engine reads each declaration as such a record. A value that Google does not list is refused at once, and so is a field that the record does not have when a change is planned, because nobody knows whether it costs something. If Google adds a value, the file has to be made again before that value can be declared. What Google answers is not held to these lists.

To make all three files again from the newest descriptions, always together, because their revisions have to agree:

```sh
curl -fsS 'https://www.googleapis.com/discovery/v1/apis/compute/v1/rest' >COMPUTE_JSON
curl -fsS 'https://iam.googleapis.com/$discovery/rest?version=v1' >IAM_JSON
sh bootstrap/pinned xsh tools/cloud_schema.xsh -- schema COMPUTE_JSON IAM_JSON >lib/cloud_compute.json
sh bootstrap/pinned xsh tools/cloud_schema.xsh -- reduce COMPUTE_JSON >tools/cloud_types.json
sh bootstrap/pinned xsh tools/cloud_schema.xsh -- types tools/cloud_types.json >lib/cloud_types.xsh
```

`tools/cloud_types.json` is the part of the description that the types need. With it, `make xsh-check` makes the file again without Google, and fails if a single byte differs or if `lib/cloud_compute.json` is of another revision. `types` also takes COMPUTE_JSON itself, and gives the same. Google sends its description with the fields in another order each time. That changes nothing: the digests in `lib/cloud_compute.json` are of the description with its fields in order, so a later fetch of the same revision gives the same ones.

## Limits

- State copies omit the shared budget. If its [separate backup](#the-budget) is unavailable, inventory all billable resources and outstanding obligations across providers before recording credit again.
- The budget knows only what this engine makes on this machine for this user. What others make, what `adopt` records, traffic and taxes are not in it, except in what Google reports. Months are in UTC there, while Google's bill goes by Pacific time.
- The billing export has been read from written examples only, never from BigQuery.
- Google has no fingerprint to check for networks, firewall rules, or whether a disk is deleted with its instance, and none for any deletion. The values that a change replaces are compared with the plan just before the request. Someone else's change in the instant after that is overwritten if it is to the same field. If it is to another one, the next plan reports it.
- Google keeps operations for a limited time. If a resource was made by a change that is looked into after that, the engine cannot tell: after `abandon`, `plan` says that the resource exists, and `adopt` records it.
- Two machines with a state directory each could both change the same resource. Use one machine; for boxes it is Threadripper, since 2026-12-21.
- How long Google remembers a request ID is a guess (see [how it works](#how-it-works)). If it is less than the engine waits, a change could be sent twice.
- An interrupted change is finished even if the declaration has changed since, because its plan was reviewed.
- Signing in, renewing access and reading with it have been done against Google itself. Withdrawing access and the refusals have been tested against a pretended Google only.
- Changing a boot disk has been done against Google itself, by the instance drill. Google documents that a boot disk can be changed only while the instance is stopped, and that both disks must be of the same architecture and start in the same way (UEFI or not). The engine compares the last two only if they are known for both disks, and does not check whether a system starts with the declared `shieldedInstanceConfig`. If Google refuses the attaching, the instance is already off; the plan afterwards says so, and declaring the old disk again leads back.
- The engine takes it that Google changes the time of an instance's last start only when the instance runs. Google's documentation does not say so. If a start by someone else that fails changes it too, the engine no longer starts an instance that it had stopped, and a plan then need not say that it is off.
- Google refuses to make an instance whose `ipv6AccessConfigs` entry has no `type`: "Only DIRECT_IPV6 currently supported" (seen on 2026-12-20). The engine sends what is declared and adds no default, so a declaration that makes an instance with IPv6 has to say `type = "DIRECT_IPV6"`. The boxes declaration does not yet, because its instance already exists.
- What Google lists for an external address while an instance is off is not known. If it leaves out the whole entry (`accessConfigs` or `ipv6AccessConfigs`), the engine goes on or back as if it were there. If an entry is still missing when the instance runs, also because someone has removed it, a declared IPv4 address is [added again](#an-external-ipv4-address). A missing IPv6 entry is reported by each plan as drift, also if it is declared; the engine neither adds it again nor replaces the instance for it.
- Adding an external IPv4 address and taking it away have been tested against a pretended Google only. Google's reference does not say whether the instance has to run or be stopped for either, and names no fingerprint. If someone else adds an address just before the engine does, Google refuses the second.
- While an instance is being replaced there is none. If Google then refuses to make the new one, only its disks are left.
- A new instance is made from the declaration only. What someone else added to the old one, and nobody declared, is lost.
- A label can be changed but not removed, and what only others declared as labels stays.
- A disk that others attach to an instance makes the plan replace it, unless the disk is declared. The plan says so, and is refused if the instance is protected.
- Changing and replacing subnetworks, disks and instances has been tested against a pretended Google only. It accepts just the requests that Google's description lists, but what it answers for these kinds was written by hand. Like Google, it answers a stop or a deletion of an instance while it is still stopping it, and says `STOPPING` until then.
- A service account is only compared. Reading it needs the scope `cloud-platform`, which opens everything that the account may do, so signing in as a person does not ask for it. Access [as the engine's account](#an-account-of-its-own) has it. (Google's reference page also names `iam`, which its API description does not.) A plan without it says that the account was not looked at. To adopt or compare it, set `GOOGLE_OAUTH_ACCESS_TOKEN` to a token that has that scope. Whether the account is disabled is not compared.
- Uploading an archive to Cloud Storage, making an image from it, and attaching a data disk to an instance were done against Google itself on 2026-12-20, with `tests/fixtures/cloud/trial-image.toml`. Service accounts have been tested against a pretended Google only. What it answers was written from Google's documentation. If Google reports a bucket or an image in another form than expected, the engine refuses to go on, or wants to make the image anew; it does not change anything by mistake.
- A bucket can be named in a request only by its name. If a deletion of the bucket arrives late, and the same account has by then made another empty one of that name, also in another project, that one is deleted. The model shows this.
- An archive that nobody removes goes away at an unknown time. Google says that a new rule can take up to 24 hours to take effect, and that it deletes some time after an object is a day old, without naming a limit. It also says that it does not charge for the time after that day.
- The archive of an image is looked at just before the old image is deleted. If it disappears between that and the making of the new one, which are seconds apart unless the engine is interrupted there, the new one cannot be made until the archive is uploaded again. So upload it on the same day. Whether Google can make an image of it shows only when it does.
- The roles and the probe have been tested against a pretended Google only. Google documents for instances and disks that a condition is checked with the name of what is being made, and not for the other kinds. It does not name the permission for reading the archive of an image; the role allows reading the objects of our own buckets. If one of these is different, Google refuses the request.
- The account's setup was applied to the boxes project on 2026-12-20, and a second plan showed no change. The probe has not yet been run as that account. Granting a person to sign in as the account, and getting a token of it, have been tested against a pretended Google only. The tests use one, `tests/support/fake_iam.xsh`. It accepts just the requests and fields that Google's API descriptions list, as copied into `tests/fixtures/cloud/iam_requests.json`. What it answers was written from Google's guides. Those do not say what Google answers about a role whose ID is blocked.
- `probe` cannot ask whether something may be made under a name, nor about buckets. Only a trial shows that.
- The state directory is the only record of what was made or adopted here. If it is lost and there is no [copy](#keeping-a-copy-of-the-state), adopt again; a test shows that this gives the same records, with protection as declared. Drift from before, and changes that were given up, are then no longer visible.

