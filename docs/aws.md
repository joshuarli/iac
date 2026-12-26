# Machines from AWS

`lib/aws.xsh` exports `provider()`, which is AWS as a [`compute.Provider`](../lib/compute.xsh): it lists offers, starts machines, prolongs and ends them, and finds what is left over. It speaks to AWS over HTTPS and needs neither AWS's CLI nor an SDK. Which machine is wanted, for how long and for how much money is decided by whoever calls it.

## Set up an account

This needs the owner once. It makes a user `iac-compute`, whose key may only take on the role `iac-compute`, that role, and the role `iac-compute-end`, with which AWS ends machines. All three are in [`inventory/cloud/aws-access.json`](../inventory/cloud/aws-access.json). It uses no IAM groups, because AWS forbids them to accounts of the "new AWS experience".

```sh
aws login                                             # the owner's sign-in, on Threadripper
eval "$(aws configure export-credentials --format env)"
B="sh bootstrap/pinned xsh tools/aws_bootstrap.xsh --"
$B plan us-east-2                                     # prints what is missing; changes nothing
$B apply us-east-2                                    # does it, and sees that the key can take on the role
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
```

- **The regions** are a list with commas. Nothing is ever asked of another region, also not for a list of what is left over.
- **The word `spot`** after the regions says that the account may start Spot instances, and makes the role that EC2 needs for them. Leave it out where AWS denies Spot: every account of the new experience whose "advanced features" are off. Then each Spot offer is listed as rejected with that reason.
- **The key** is kept in `~/.local/state/iac/aws/compute.json`, which only its owner can read. No output or error contains it.
- **Repeat both** after an interruption, or after a change of the regions or of `aws-access.json`. Nothing is deleted. It refuses if the user or a role has another policy or a group.
- **To replace the key,** delete it in AWS's console, move the file away and run `apply`.

If `AWS_ACCESS_KEY_ID` is set, the provider uses that key as it is, for the region in `AWS_REGION` only, and not the kept one. Unset it after the set-up.

## Make an image

```sh
sh bootstrap/pinned xsh tools/aws_image.xsh -- upload disk.raw x86_64      # or aarch64, and then a region
```

It prints the image's ID and its name, `iac-ARCH-DIGEST`. Either can be ordered; the name is the same in every region. The disk must start with UEFI, and have drivers for NVMe and ENA. An instance made from the image needs IMDSv2.

EBS takes the disk in blocks of 512 KiB, 16 at a time, each with its SHA-256. Blocks of zeros are sent too: the disk of a machine is encrypted and the snapshot is not, and what was never written is then not zero. An image without them did not start on 2026-12-26, because XFS found no end of its log. The same disk is not uploaded twice. An upload that fails deletes its snapshot, and one that was killed is deleted by the next upload of the same disk. AWS gives up a snapshot that gets no block for an hour.

## What happens

**Offers.** A wish that names no types gets those with its number of vCPUs, up to twice as many. For each type and zone an offer has the price that AWS says now, vCPUs and cores apart, and every reason why it cannot be had: the quota, the zone, the price, the processor, Spot being off. Prices are read again each time. A Spot offer's highest price is a quarter above the present one, or less if the wish allows only less. Spot never becomes on-demand by itself; the wish chooses.

**Launch.** It checks the order, makes the network if it is missing, sends `RunInstances` with the lease as its token, and then makes the schedule for the end. If AWS makes no schedule, the machine is ended again and the launch refused. The disk is gp3 and encrypted, and goes with the machine. The machine's user data is the order's `boot`, at most 16 KiB.

**The network** is one VPC for each region with a subnet for each zone, made when it is first needed. It costs nothing and stays. Machines get a public IPv6 address; no rule lets anything in, and a launch is refused if someone has added one. Each machine also has a private IPv4 address by DHCP, which leads nowhere unless the order has `ipv4`.

**The end.** A one-time schedule of EventBridge Scheduler ends the machine at the time of the order, to the minute, tries for a day if that fails, and then deletes itself. The machine can also end itself: switching off deletes it. `prolong` moves the schedule. `end` ends the machine first and deletes the schedule only after AWS has confirmed it.

**What is left over** are disks, addresses, network interfaces, images, snapshots and open Spot requests with the tag `iac-compute`, and schedules whose lease has no machine. Images are always in that list, without a lease, although they are wanted: whoever cleans up must not remove them by themselves. The network is never in it.

## When something goes wrong

- **A refusal means that there is no machine.** `LaunchError.Full`, `Dear` and `Refused` are only returned when AWS certainly made none or it has been ended. After any other error nobody knows. Launch again with the same order: it finds the machine or makes it, but never makes a second one.
- **A lease is used up once its machine has ended.** AWS remembers the token, so the next machine needs another lease.
- **"a service control policy of the account forbids it"** comes from AWS's own rules for the account. No permission given here changes that, and it is not tried again.
- **Requests that AWS throttles** are repeated five times within 16 seconds.

## Limits

- **One gap is left in the end.** If this program is killed between `RunInstances` and `CreateSchedule`, the machine runs without a schedule. Its own timer still ends it, as its user data has the time. `machines` shows it with `until` as null, so whoever cleans up can end it, and launching with the same order gives it its schedule.
- **A quota of zero or a small one** shows as a rejected offer. This does not ask AWS for more.
- **Only the standard families** (C, M, R and others in the quota's name) are offered. Those with a quota of their own, such as G and P, are rejected.
- **The free plan starts only types of the Free Tier**, which `DescribeInstanceTypes` marks with `freeTierEligible`. For x86-64 the largest in December 2026 are `m7i-flex.large` (2 vCPUs, 8 GiB) and `c7i-flex.large` (2 vCPUs, 4 GiB). All others are rejected offers. Larger machines need the paid plan, and only the owner may choose that.
- **Snapshots are priced by their full size**, which is the most that they can cost.
- **AWS's lists lag** behind by some seconds. A machine may be missing from `machines` right after its launch, and an ended one's network interface stays listed for about three minutes. `release` waits for that.

## Permissions

The role may do what this table says and nothing else. `tests/xsh/test-aws-access.xsh` compares the policy with the requests that the provider sends, in both directions. "Tagged" means that the resource has the tag `iac-compute`, "tagging" that the request gives it one.

| Permission | Request that needs it | Limited to |
| --- | --- | --- |
| `sts:AssumeRole` (the user's only one) | every run, for a key that lasts an hour | the role `iac-compute` |
| `freetier:GetAccountPlanState` | `credits` and `offers`: plan and credit | reads only |
| `servicequotas:GetServiceQuota` | `offers`: how many vCPUs may run | reads only |
| `pricing:GetProducts` | `offers` and `leftovers`: prices on demand, of disks, snapshots and addresses | reads only |
| `ec2:DescribeInstanceTypes`, `DescribeInstanceTypeOfferings`, `DescribeAvailabilityZones`, `DescribeSpotPriceHistory` | `offers` | reads only |
| `ec2:DescribeInstances` | `offers`: vCPUs in use; `machines` | reads only |
| `ec2:DescribeVpcs`, `DescribeSubnets`, `DescribeInternetGateways`, `DescribeRouteTables`, `DescribeSecurityGroups` | `launch`: finds the network | reads only |
| `ec2:DescribeImages` | `launch`, `leftovers`, the upload | reads only |
| `ec2:DescribeVolumes`, `DescribeAddresses`, `DescribeNetworkInterfaces`, `DescribeSnapshots`, `DescribeSpotInstanceRequests` | `leftovers`; the upload uses `DescribeSnapshots` | reads only |
| `ec2:CreateVpc`, `CreateInternetGateway` | first `launch` in a region | tagging |
| `ec2:CreateSubnet`, `CreateRouteTable`, `CreateSecurityGroup` | first `launch` in a region or zone | tagging, in a tagged VPC |
| `ec2:AttachInternetGateway`, `CreateRoute`, `AssociateRouteTable`, `AuthorizeSecurityGroupEgress` | the same | tagged |
| `ec2:RunInstances` | `launch` | tagging, in a tagged subnet and security group, with IMDSv2; from any image |
| `ec2:CreateTags` | goes with every request that makes something | only while something is made; for snapshots, only with the tag |
| `ec2:TerminateInstances` | `end`, and `launch` if there is no schedule. The role `iac-compute-end` has only this one | tagged |
| `scheduler:CreateSchedule`, `UpdateSchedule`, `GetSchedule`, `DeleteSchedule` | `launch`, `prolong`, `machines`, `end` | schedules named `iac-*` |
| `scheduler:ListSchedules` | `leftovers` | reads only |
| `iam:PassRole` | goes with `CreateSchedule` and `UpdateSchedule` | `iac-compute-end`, to the Scheduler |
| `ec2:DeleteVolume`, `ReleaseAddress`, `DeleteNetworkInterface`, `DeregisterImage`, `DeleteSnapshot`, `CancelSpotInstanceRequests` | `remove`; the upload uses `DeleteSnapshot` | tagged |
| `ebs:StartSnapshot` | the upload | tagging |
| `ebs:PutSnapshotBlock`, `CompleteSnapshot` | the upload | tagged |
| `ec2:RegisterImage` | the upload | tagging, from a tagged snapshot |

One part is wider than it should be. AWS does not say which `ec2:CreateAction` an EBS snapshot is tagged with, so the role can put the tag on any snapshot in the account, and then delete it. The account must hold no other snapshots that matter.

## Tests

`tests/support/fake_aws.xsh` is a pretended AWS that keeps its state in a directory. It checks each request's signature, and its parameters against AWS's service models in `tests/fixtures/aws/requests.json`. It can lose requests and answers, throttle, run out of capacity, take a Spot instance back and lag behind. The tests lose every answer of a launch, a set-up and an upload in turn, and cut each launch and upload off after every request. Signatures are checked with AWS's published examples.

It was written from AWS's documentation, not from recorded answers. On 2026-12-26 AWS itself was tried, and three things were different: the Scheduler refuses a change without a `ClientToken`, the free plan refuses most types, and blocks that were not uploaded are not zero on an encrypted disk. The pretended AWS now does the first two as well. The upload, a launch, joining the tailnet, the end by `release`, and the encrypted disk worked.

These are still to be seen at AWS:

- that a snapshot can be deleted while it is still being written;
- that the schedule alone ends a machine, and that a machine that switches itself off is gone.
