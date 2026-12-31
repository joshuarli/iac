# Machines from Google Cloud

`lib/google.xsh` exports `provider()`, which is Google as a [`compute.Provider`](../lib/compute.xsh), as [AWS](aws.md) and [Azure](azure.md) are others. Which machine is wanted, for how long and for how much money is decided by [whoever calls it](compute.md). [The cloud engine](cloud-engine.md) manages what stays, such as boxes itself. The provider only starts and ends leased machines, but uses the engine's sign-in, role and budget.

No machine has been leased from Google yet: no image is named. [What has to be seen there](#tests) is listed at the end.

## Set up

1. The engine's sign-in, as in [its document](cloud-engine.md). The role needs nothing more for leases.
2. The credit, which Google tells to no API. Look at it in the console, and record what is left then:

   ```sh
   boxes credits record --provider google --amount AMOUNT --expires DAY --who NAME --source "the Google Cloud console"
   ```
3. The Spot price in `lib/cloud_prices.xsh`. Nothing reads it by itself, and nothing is leased at one older than seven days.
4. An image. Build it with `make worker` in `boxes`, on a computer with the same architecture. [Make an image of it](cloud-engine.md#making-an-image) whose name starts with `iac-trial-`, and put that name into `inventory/cloud/compute.toml`.

## What happens

**Offers.** There is one type, `n4a-standard-8` in `us-west1-b`: 8 vCPUs, each of which is [a whole core](https://docs.cloud.google.com/compute/docs/general-purpose-machines#n4a_series), and 32 GB. Google is not asked. The prices are those in `lib/cloud_prices.xsh`, and an offer without one is rejected. A Spot offer counts in the budget at the price of an on-demand machine, because Google may raise it that far. To add a type, add its prices there and a line to `KINDS` in `lib/google_machines.xsh`.

**Launch.** One request makes the instance and its disk. It carries the end of the lease as [`terminationTime`](https://docs.cloud.google.com/compute/docs/instances/limit-vm-runtime) with the action `DELETE`, so there is never a machine that Google would not end. Then the provider reads what Google made. If the end, the kind or the addresses are not as ordered, it deletes the machine and refuses. The machine has no service account, and keys of the project do not open it.

**Spot.** Google deletes the machine when it takes it back, and tells it [two minutes before](https://docs.cloud.google.com/compute/docs/instances/create-use-spot). The worker then takes no new work and stops what runs.

**The network** is the one of boxes, whose firewall lets nothing in from outside. The machine has an external IPv6 address, which is free. IPv4 goes through Threadripper. With `--ipv4` it gets an external IPv4 address, which costs money.

**What is left over** is a disk without an instance. Google normally deletes it with its instance.

## Limits

- **A lease cannot be renewed.** Google takes a new end only while the machine is stopped, and forgets the end when it stops. `boxes renew` refuses before it changes anything. Ask for enough time at the start, or lease another machine.
- **A machine that switches itself off** stays with its disk until `boxes gc` or its end deletes it.
- **One zone.** If it has no room, `acquire` says so. Nothing is tried elsewhere, and no on-demand machine is taken instead of Spot.
- **Two programs share the ledger.** `cloud.xsh costs reconcile` leaves leased machines to `boxes gc`.

## Tests

`tests/support/fake_google.xsh` is a pretended Google that keeps its state in a directory and deletes machines at their end. `tests/xsh/test-google-machines.xsh` uses it. `tests/xsh/test-cloud-role.xsh` compares the requests with the role.

It was written from Google's documentation and API description. These have to be seen at Google itself:

- that the role allows the request that makes an instance together with its disk;
- that Google reports `terminationTime` as the moment that was asked for, and deletes the instance and its disk then;
- that a machine reads its user data, joins the tailnet, and can be used over IPv6 alone;
- that the notice of two minutes arrives.
