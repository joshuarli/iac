# Machines from Azure

`lib/azure.xsh` exports `provider()`, which is Azure as a [`compute.Provider`](../lib/compute.xsh), as [AWS](aws.md) is another. It speaks to Azure's Resource Manager over HTTPS and needs neither Azure's CLI nor an SDK. Which machine is wanted, for how long and for how much money is decided by [whoever calls it](compute.md).

The account is [set up](#set-up-an-account) since 2026-12-26, but no machine has been started there yet: no image is named. A free trial may use 4 vCPUs in a region, all kinds together. [What has to be seen there](#tests) is listed at the end.

## Set up an account

This needs the owner once. It registers four resource providers, and makes an application and service principal `iac-compute`, a role with the actions in [`inventory/cloud/azure-role.json`](../inventory/cloud/azure-role.json), its assignment in one subscription, and a secret.

```sh
az login                                              # the owner's sign-in, on Threadripper
export AZURE_TENANT_ID="$(az account show --query tenantId -o tsv)"
export AZURE_SUBSCRIPTION_ID="$(az account show --query id -o tsv)"
export IAC_AZURE_TOKEN="$(az account get-access-token --query accessToken -o tsv)"
export IAC_GRAPH_TOKEN="$(az account get-access-token --resource-type ms-graph --query accessToken -o tsv)"
B="sh bootstrap/pinned xsh tools/azure_bootstrap.xsh --"
$B plan eastus2                                       # prints what is missing; changes nothing
$B apply eastus2                                      # does it, and sees that the service principal can sign in
unset AZURE_TENANT_ID AZURE_SUBSCRIPTION_ID IAC_AZURE_TOKEN IAC_GRAPH_TOKEN
```

- **The regions** are a list with commas. Machines are started only there, and each image is kept in all of them.
- **The secret** is in `~/.local/state/iac/azure/compute.json`, which only its owner can read, and lasts 180 days. In the last 30 of them `apply` makes a new one. No output or error contains it. The token that it gives is kept beside it for less than an hour.
- **Repeat both** after an interruption, or after a change of the regions or of the role. Nothing is deleted. It refuses if the service principal has another role.
- **"The application has another secret"** means one that this computer does not have, perhaps from a run that was interrupted. Delete it in the portal if no other computer uses it.
- **Azure needs some minutes** until a new role is known everywhere. `apply` waits up to ten.

If `AZURE_CLIENT_SECRET` is set, the provider uses that one with `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID` and `AZURE_CLIENT_ID`, for the region in `AZURE_REGION` only.

**Credit** is recorded by a person, because Azure tells it only to [billing profiles of a Microsoft Customer Agreement](https://learn.microsoft.com/en-us/rest/api/consumption/credits/get). Look at it in the portal, and record what is left then, not what it was at first:

```sh
boxes credits record --provider azure --amount AMOUNT --expires DAY --who NAME --source "the Azure portal"
```

Nothing can be leased before that, or if the lease would last beyond the start of that day in UTC.

## Make an image

```sh
sh bootstrap/pinned xsh tools/azure_image.xsh -- upload disk.raw x86_64      # or aarch64
```

It prints the image's name, such as `worker-x86_64/1.5.6`, for `inventory/cloud/compute.toml`. The numbers come from the disk's SHA-256, so the same disk has the same name and is not uploaded twice. The disk must start with UEFI, and have drivers for Hyper-V, NVMe, and the [network cards that Azure passes through](https://learn.microsoft.com/en-us/azure/virtual-network/accelerated-networking-how-it-works), MANA and Mellanox.

The disk is written into a managed disk as a [VHD of a fixed size](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/disks-upload-vhd-to-managed-disk-cli), 16 parts of 4 MiB at a time and without parts of zeros. That becomes a version of an image in the gallery `iac`, in the group `iac-images`. A snapshot would be simpler, but only an image in a gallery can say that it is for [Arm64](https://learn.microsoft.com/en-us/azure/virtual-machines/shared-image-galleries) or for [NVMe](https://learn.microsoft.com/en-us/azure/virtual-machines/enable-nvme-interface). The managed disk is deleted then. If the upload was killed, the next one of the same disk deletes it and begins again.

## What happens

**Offers.** A wish that names no sizes gets those with its number of vCPUs, up to twice as many. Each offer has the price from the [public list](https://learn.microsoft.com/en-us/rest/api/cost-management/retail-prices/azure-retail-prices), vCPUs and cores apart, and every reason why it cannot be had: the subscription, the quotas of the region, the family and Spot, the price, the processor. Azure chooses the zone. A Spot offer's highest price is a quarter above the present one, or less if the wish allows only less.

**Launch.** It checks the order, the image and the network, makes the resource group `iac-LEASE`, and asks for everything in it with one [deployment](https://learn.microsoft.com/en-us/azure/azure-resource-manager/templates/overview): addresses, interface, machine and auto-shutdown. Then it asks for the end. The user data is a secure parameter, which Azure does not keep with the deployment. The machine has no identity, no user and no agent. A Spot machine is deleted when Azure takes it back.

**The network** is one for each region in the group `iac-network-REGION`, made when it is first needed. It costs nothing and stays. Its first rule denies everything that comes in, and a launch is refused if that rule is not as it was made. A machine must have a [private IPv4 address](https://learn.microsoft.com/en-us/azure/virtual-network/ip-services/ipv6-overview#limitations), but the subnet is [private](https://learn.microsoft.com/en-us/azure/virtual-network/ip-services/default-outbound-access), so it leads nowhere. The way out is a public IPv6 address, which is free. With `ipv4` in the order the machine also gets a public IPv4 address, which costs $0.005 an hour.

**The end** has two parts, because an [auto-shutdown](https://learn.microsoft.com/en-us/azure/virtual-machines/auto-shutdown-vm) knows a time of day but no date, and ignores a change in the last half hour before it.

1. The auto-shutdown is made together with the machine. It is due at the lease's end, but at least 45 minutes and at most 23 hours ahead.
2. A [scheduled action](https://learn.microsoft.com/en-us/azure/virtual-machines/scheduled-actions-overview) releases the machine at the exact end, at most 14 days ahead. Only once Azure has accepted it is the auto-shutdown switched off, so a lease of several days does not end early.

`prolong` asks for the new end first and then takes the old one back. Azure cannot list scheduled actions, so the group's tags `iac-end-*` note each with its time and ID. Releasing a machine ends what it costs, except for its disk; `end` deletes the group and with it everything.

**What is left over** are groups of leases without a machine that runs or starts, and in the group of images the disks, snapshots and versions. A machine that was [stopped from inside](https://learn.microsoft.com/en-us/azure/virtual-machines/states-billing) still costs its full price: it is `off`, and its group is left over at that price. Images are always in the list, although they are wanted. The network is never in it.

## When something goes wrong

- **A refusal means that there is no machine.** `LaunchError.Full`, `Dear` and `Refused` are only returned when Azure made none, or its group is being deleted. After any other error nobody knows. Launch again with the same order: names are the same each time, so it finds the machine or makes it, but never makes a second one.
- **"The machine of the lease has ended"** comes when the same lease is launched again after Azure has taken its machine back. Remove its group, or use another lease.
- **"Azure may still end it at ..."** comes when the answer to an end was lost and a later one is asked for. What has no ID cannot be taken back, so the machine may end at the earlier time. `machines` shows that time.
- **Requests that Azure throttles** are repeated five times, after as long as Azure asks, but at most five minutes each.

## Limits

- **One gap is left in the end.** If this program is killed after the deployment is accepted and before the scheduled action is, only the auto-shutdown is there. A lease of less than 45 minutes then ends up to that much late, and one of more than 23 hours ends early. Launching again with the same order gives the machine its exact end. The machine's own timer switches it off on time, but that does not release it.
- **A subscription for this alone.** The role can delete any resource group and any disk in the subscription, because Azure cannot limit that to a tag without [conditions](https://learn.microsoft.com/en-us/azure/role-based-access-control/conditions-overview), which it has only for storage and a few others. Nothing else that matters should be in it.
- **Trusted launch** is off, because it starts only what Microsoft has signed. Sizes for confidential machines are rejected.
- **Snapshots and images are priced by their full size**, which is the most that they can cost.

## What a free account cannot do

- **Start Spot machines.** [They need another kind of subscription](https://learn.microsoft.com/en-us/azure/virtual-machines/spot-vms#limitations). Every Spot offer is rejected with that reason.
- **Get more vCPUs.** It may use few, and [cannot ask for more](https://learn.microsoft.com/en-us/azure/azure-resource-manager/management/azure-subscription-service-limits). Offers show what is left.
- **Go on after its credit.** Microsoft gives [$200 for 30 days, with a spending limit](https://learn.microsoft.com/en-us/azure/cost-management-billing/manage/spending-limit) that disables the subscription when it is reached. Machines are then stopped and nothing can be started. What counts here is only what was recorded.

Changing to pay-as-you-go lifts all three and is the owner's decision.

## Permissions

The role has these actions and no others. `tests/xsh/test-azure-access.xsh` compares it with the requests that the provider sends, in both directions. It can give nobody a right, run no command in a machine and read no console.

| Action | Request that needs it |
| --- | --- |
| `Microsoft.Resources/subscriptions/read` | `offers`: the state of the subscription and its kind |
| `Microsoft.Compute/skus/read`, `locations/usages/read` | `offers`: sizes and quotas |
| `Microsoft.Resources/subscriptions/resourceGroups/read`, `write`, `delete` | `launch`, `machines`, `leftovers`, the upload; `end` and `remove` delete |
| `Microsoft.Resources/deployments/read`, `write` | `launch`, the upload |
| `Microsoft.Resources/tags/write` | `launch`, `prolong`: notes the end |
| `Microsoft.Network/networkSecurityGroups/read`, `write`, `join/action`; `virtualNetworks/read`, `write` | `launch`: finds the network, and makes it the first time in a region |
| `Microsoft.Network/publicIPAddresses/read`, `write`, `join/action`; `networkInterfaces/read`, `write`, `join/action`; `virtualNetworks/subnets/join/action` | `launch`; `machines` and `leftovers` read addresses |
| `Microsoft.Compute/virtualMachines/read`, `write`; `disks/write`; `galleries/images/versions/read` | `launch`; `machines` and `leftovers` read |
| `Microsoft.Compute/virtualMachines/deallocate/action` | goes with the scheduled action, which releases the machine |
| `Microsoft.DevTestLab/schedules/read`, `write` | `launch`, `prolong`, `machines`: the auto-shutdown |
| `Microsoft.ComputeSchedule/locations/virtualMachinesSubmitDeallocate/action`, `virtualMachinesGetOperationStatus/action`, `virtualMachinesCancelOperations/action` | `launch`, `prolong`, `machines`: the end |
| `Microsoft.Compute/disks/read`, `delete`, `beginGetAccess/action`, `endGetAccess/action`; `locations/diskOperations/read` | the upload; `leftovers` reads and `remove` deletes disks |
| `Microsoft.Compute/galleries/read`, `write`; `galleries/images/read`, `write`; `galleries/images/versions/write` | the upload |
| `Microsoft.Compute/snapshots/read`, `delete`; `galleries/images/versions/delete` | `leftovers`, `remove`; the upload deletes a version that failed |

## Tests

`tests/support/fake_azure.xsh` is a pretended Azure that keeps its state in a directory. It checks each request against Azure's own specification in `tests/fixtures/azure/requests.json` and against the role. It can lose requests and answers, throttle, run out of capacity, fail after it accepted something, take a Spot machine back, disable the subscription and lag behind. The tests lose every answer of a launch, a prolongation, a set-up and an upload in turn, and cut each off after every request.

It was written from Azure's documentation, not from recorded answers. These have to be seen at Azure itself:

- that the role allows each request, above all those that a deployment sends in its name;
- that a scheduled action works in the chosen region, for a Spot machine, and for a second time with the same machine;
- that the auto-shutdown happens if it is made 45 minutes before it is due;
- that a machine starts from the image with NVMe and with the user data, that its second network card is renamed, and that `chronyc sources` shows the host's clock;
- that the first question for scheduled events, which can take [two minutes](https://learn.microsoft.com/en-us/azure/virtual-machines/linux/scheduled-events#enabling-and-disabling-scheduled-events), is answered although the machine waits only two seconds each time;
- that Graph makes the application and the service principal as its documentation says.
